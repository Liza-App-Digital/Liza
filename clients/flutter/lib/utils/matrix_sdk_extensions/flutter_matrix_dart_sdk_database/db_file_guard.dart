import 'dart:io';

import 'package:flutter/services.dart';

import 'package:matrix/matrix.dart';

import 'password_witness.dart';

/// Причины событий хранилища. Закрытый перечень: значение уходит в заголовок
/// алёрта, поэтому туда не попадают пути, имена клиентов и тексты ошибок.
enum DbStorageEvent {
  quarantineOpen('quarantine-open'),
  quarantineEncrypt('quarantine-encrypt'),
  quarantineNoKeystore('quarantine-nokeystore'),

  /// Пароль БД пересоздан: база со старым паролем не откроется никогда.
  quarantineRekeyed('quarantine-rekeyed'),
  cipherUnavailable('cipher-unavailable'),

  /// «file is not a database»: формат SQLCipher не прочитан — файл не трогаем.
  cipherIncompatible('cipher-incompatible'),
  platformException('platform-exception'),

  /// SQLITE_BUSY/LOCKED: файл временно занят другим процессом или изолятом —
  /// файл исправен, карантин ему только навредил бы.
  databaseBusy('database-busy'),
  renameFallbackDelete('rename-fallback-delete'),
  pathNotFreed('path-not-freed'),

  /// Файл не открылся после смены схемы — вернули копию, снятую до `open()`.
  backupRestored('backup-restored'),

  /// В базе после карантина не было токена — сессию подняли из зеркала в
  /// хранилище ключей ОС (тот же device_id, без нового входа).
  mirrorRestored('mirror-restored'),

  /// Пароль БД не прочитан при существующей БД и пересоздан: локальные
  /// E2EE-ключи, не попавшие в online backup, потеряны.
  passwordRegenerated('password-regenerated'),

  /// То же, но свидетель пароля говорит, что пароль БЫЛ — сбой хранилища
  /// (апгрейд плагина, переподпись), а не первый запуск.
  passwordRegeneratedWitnessed('password-regenerated-witnessed');

  const DbStorageEvent(this.wire);
  final String wire;
}

/// Путь к файлу БД не удалось освободить (Windows держит файл). Бросаем явно:
/// тихий проход дал бы ту же ошибку открытия на каждом запуске.
class DatabasePathNotFreedException implements Exception {
  DatabasePathNotFreedException(this.cause);
  final Object cause;

  @override
  String toString() => 'DatabasePathNotFreedException(cause: $cause)';
}

enum OpenFailureAction {
  /// Временная ошибка платформы (Keychain залочен) — файл исправен.
  keepPlatform,

  /// Файл занят (SQLITE_BUSY/LOCKED): исправен, повтор на следующем запуске.
  keepBusy,

  /// Не загрузился SQLCipher — файл исправен, свежая БД упадёт так же.
  keepCipherUnavailable,

  /// «file is not a database»: скорее несовместимость формата SQLCipher (или
  /// чужой ключ), чем порча. Файл не трогаем — откат на прежнюю сборку его
  /// откроет; карантин только после [maxNotADatabaseStreak] запусков подряд.
  keepCipherIncompatible,

  /// Файл не трогаем без метрики: фоновый изолят или уже разобранный путь.
  keep,

  /// Файл не открывается — уводим в карантин, чтобы следующий старт был чистым.
  quarantine,
}

/// Сколько запусков подряд «file is not a database» терпим без карантина.
/// Дальше вечная ошибка открытия хуже: карантин переименовывает, а не удаляет.
const int maxNotADatabaseStreak = 3;

/// Что делать с файлом БД после ошибки открытия. [allowQuarantine] = false в
/// фоновых изолятах: основной изолят может держать файл открытым.
/// [notADatabaseStreak] — номер запуска подряд с «file is not a database»
/// (0 — не считали).
OpenFailureAction decideOpenFailure(
  Object error, {
  required bool allowQuarantine,
  int notADatabaseStreak = 0,
}) {
  if (error is PlatformException) return OpenFailureAction.keepPlatform;
  if (isDatabaseBusyError(error)) return OpenFailureAction.keepBusy;
  if (isCipherUnavailableError(error)) {
    return OpenFailureAction.keepCipherUnavailable;
  }
  if (isNotADatabaseError(error) &&
      (!allowQuarantine || notADatabaseStreak < maxNotADatabaseStreak)) {
    return OpenFailureAction.keepCipherIncompatible;
  }
  if (error is DatabasePathNotFreedException || !allowQuarantine) {
    return OpenFailureAction.keep;
  }
  return OpenFailureAction.quarantine;
}

/// SQLITE_BUSY (5) / SQLITE_LOCKED (6): временная блокировка файла. Ищем и код
/// (`sqlite_error: 5`, `SqliteException(5)`, `result code: 5`), и текст SQLite —
/// обёртки sqflite/ffi/sqlite3 формулируют по-разному.
bool isDatabaseBusyError(Object e) {
  final text = e.toString().toLowerCase();
  if (text.contains('database is locked') ||
      text.contains('database table is locked')) {
    return true;
  }
  return RegExp(
    r'(sqlite_error: |sqliteexception\(|result code: )(5|6|261|517)\b',
  ).hasMatch(text);
}

/// `applyPragmaKey` SDK бросает это, когда `PRAGMA cipher_version` пуст.
bool isCipherUnavailableError(Object e) =>
    e is StateError && e.message.contains('SQLCipher library is not available');

/// SQLITE_NOTADB (26): ключ не подошёл к формату страниц или файл — не БД.
bool isNotADatabaseError(Object e) {
  final text = e.toString().toLowerCase();
  if (text.contains('file is not a database')) return true;
  return RegExp(
    r'(sqlite_error: |sqliteexception\(|result code: )26\b',
  ).hasMatch(text);
}

String _notADatabaseStreakPath(String dbPath) =>
    '${schemaMarkerPath(dbPath)}-notadb';

/// +1 к счётчику запусков подряд с «file is not a database»; вернуть новое
/// значение. Запуск считается, только если с прошлого учтённого прошло не меньше
/// [launchCountMinGap]: крэш-луп из нескольких быстрых перезапусков — один сбой,
/// а не три, и не должен отправлять базу в карантин. Файл — `N,<мс эпохи>`;
/// старый формат (одно число) читается как «время неизвестно». Не читается — 1.
/// Никогда не бросает.
Future<int> bumpNotADatabaseStreak(String dbPath, {DateTime? now}) async {
  final f = File(_notADatabaseStreakPath(dbPath));
  final nowMs = (now ?? DateTime.now()).millisecondsSinceEpoch;
  var streak = 1;
  try {
    if (await f.exists()) {
      final parts = (await f.readAsString()).trim().split(',');
      final current = int.tryParse(parts.first) ?? 0;
      final lastMs = parts.length > 1 ? int.tryParse(parts[1]) : null;
      streak = nextLaunchCount(current: current, lastMs: lastMs, nowMs: nowMs);
      if (streak == current) return streak;
    }
    await f.writeAsString('$streak,$nowMs', flush: true);
  } catch (e) {
    Logs().w('DB not-a-database streak: write failed', e);
  }
  return streak;
}

/// База открылась или ушла в карантин — счёт заново. Никогда не бросает.
Future<void> resetNotADatabaseStreak(String dbPath) async {
  try {
    final f = File(_notADatabaseStreakPath(dbPath));
    if (await f.exists()) await f.delete();
  } catch (e) {
    Logs().w('DB not-a-database streak: reset failed', e);
  }
}

String _orphanedPath(String dbPath) => '${schemaMarkerPath(dbPath)}-orphaned';

/// Заголовок открытой (незашифрованной) базы SQLite.
const String _plainSqliteHeader = 'SQLite format 3\u0000';

/// Пароль БД пересоздан (или готовится к пересозданию): пометить
/// зашифрованные базы каталога как нечитаемые. Возвращает `true`, только если
/// все маркеры записаны без ошибок (LABA-3371 P0-2).
Future<bool> markDatabasesOrphaned(String dir) async {
  var ok = true;
  try {
    await for (final entity in Directory(dir).list(followLinks: false)) {
      if (entity is! File || !entity.path.endsWith('.sqlite')) continue;
      try {
        if (await entity.length() == 0) continue;
        final head = await entity
            .openRead(0, _plainSqliteHeader.length)
            .expand((chunk) => chunk)
            .toList();
        if (String.fromCharCodes(head) == _plainSqliteHeader) continue;
        await File(_orphanedPath(entity.path)).writeAsString('1', flush: true);
      } catch (e) {
        ok = false;
        Logs().w('DB orphaned marker: write failed: ${e.runtimeType}');
      }
    }
  } catch (e) {
    ok = false;
    Logs().w('DB orphaned marker: listing failed: ${e.runtimeType}');
  }
  return ok;
}

/// Помеченную базу — в карантин до открытия. Зовёт только основной изолят.
/// Бросает [DatabasePathNotFreedException], если путь не освободился: пометка
/// остаётся до следующего запуска.
Future<void> quarantineOrphanedDatabase(
  String dbPath, {
  void Function(DbStorageEvent event)? onEvent,
  bool allowDeleteFallback = false,
}) async {
  final marker = File(_orphanedPath(dbPath));
  if (!await marker.exists()) return;
  if (await File(dbPath).exists()) {
    onEvent?.call(DbStorageEvent.quarantineRekeyed);
    if (!await quarantineDatabaseFiles(
      dbPath,
      onEvent: onEvent,
      allowDeleteFallback: allowDeleteFallback,
    )) {
      throw DatabasePathNotFreedException('password regenerated');
    }
  }
  // Копии до миграции зашифрованы тем же потерянным паролем: возвращённая на
  // место, такая копия снова дала бы экран сбоя.
  await deleteSchemaBackups(dbPath);
  await resetNotADatabaseStreak(dbPath);
  await marker.delete();
}

/// Префикс резервных копий перед регенерацией пароля. Сознательно НЕ содержит
/// `.pre-`, чтобы `deleteSchemaBackups()` (`_listSchemaBackups`) никогда не
/// удалил копию до ручного восстановления (LABA-3371 NEW-P0-2).
const String rekeyBackupMarker = '.rekey-bak-';

/// Снимает проверенную резервную копию всех непустых `.sqlite` БД (и их
/// `-wal`/`-journal` спутников) в [dirPath] ДО регенерации пароля (LABA-3371
/// P0-2). Возвращает `false`, если каталог недоступен или копирование/сверка
/// размера не удались — в этом случае регенерация пароля запрещена.
Future<bool> backupDatabasesBeforeRekey(
  String dirPath, {
  DateTime Function() now = DateTime.now,
}) async {
  try {
    final dir = Directory(dirPath);
    if (!await dir.exists()) return false;
    final stamp = _stamp(now());
    final entries = await dir.list().toList();
    for (final entity in entries) {
      if (entity is! File) continue;
      if (!entity.path.endsWith('.sqlite')) continue;
      final size = await entity.length();
      if (size == 0) continue;
      final baseTarget = '${entity.path}$rekeyBackupMarker$stamp';
      for (final suffix in ['', ..._dataSidecars]) {
        final src = File('${entity.path}$suffix');
        if (!await src.exists()) continue;
        final expectedSize = await src.length();
        final dst = File('$baseTarget$suffix');
        await src.copy(dst.path);
        if (!await dst.exists() || await dst.length() != expectedSize) {
          return false;
        }
      }
    }
    return true;
  } catch (e) {
    Logs().w('DB pre-rekey backup failed: ${e.runtimeType}');
    return false;
  }
}

/// Откатывает `.orphaned`-маркеры в [dirPath], если запись нового пароля
/// в Keychain не подтвердилась (LABA-3371 P0-2).
Future<void> clearDatabasesOrphaned(String dirPath) async {
  try {
    final dir = Directory(dirPath);
    if (!await dir.exists()) return;
    await for (final entity in dir.list()) {
      if (entity is File && entity.path.endsWith('.sqlite')) {
        final marker = File(_orphanedPath(entity.path));
        if (await marker.exists()) {
          await marker.delete();
        }
      }
    }
  } catch (e) {
    Logs().w('DB orphaned marker rollback failed: ${e.runtimeType}');
  }
}

typedef RenameFile = Future<void> Function(String from, String to);

const Duration quarantineMaxAge = Duration(days: 30);

const String _bakMarker = '.bak-';

/// Спутники, в которых могут лежать закоммиченные данные: их переносим вместе
/// с основным файлом. `-shm` — производный индекс, его удаляем.
const List<String> _dataSidecars = ['-wal', '-journal'];
const List<String> _disposableSidecars = ['-shm', '.encrypted'];

Future<void> _defaultRename(String from, String to) async {
  await File(from).rename(to);
}

String _stamp(DateTime t) {
  String two(int v) => v.toString().padLeft(2, '0');
  final u = t.toUtc();
  return '${u.year}${two(u.month)}${two(u.day)}T'
      '${two(u.hour)}${two(u.minute)}${two(u.second)}';
}

/// Убирает файлы БД с пути [path], ничего не уничтожая без нужды.
///
/// Непустой основной файл и его `-wal`/`-journal` переименовываются в
/// `<path>.bak-<UTC>`; `-shm` и обрезок шифрования удаляются. Не вышло
/// переименовать — файл удаляется: чужой `-wal` рядом со свежей БД хуже потери
/// хвоста. Возвращает `true`, если у [path] больше ничего не осталось.
/// Никогда не бросает: вызывается из обработчика ошибки открытия.
Future<bool> quarantineDatabaseFiles(
  String path, {
  RenameFile rename = _defaultRename,
  DateTime Function() now = DateTime.now,
  void Function(DbStorageEvent event)? onEvent,
  bool allowDeleteFallback = true,
}) async {
  var freed = true;
  try {
    final main = File(path);
    final mainSize = await main.exists() ? await main.length() : 0;
    var hasNonEmptyDataSidecar = false;
    for (final suffix in _dataSidecars) {
      final sidecar = File('$path$suffix');
      if (await sidecar.exists() && await sidecar.length() > 0) {
        hasNonEmptyDataSidecar = true;
        break;
      }
    }

    if (mainSize == 0 && !hasNonEmptyDataSidecar) {
      // Пустую БД без непустых WAL/journal хранить незачем.
      for (final suffix in ['', ..._dataSidecars, ..._disposableSidecars]) {
        if (!await _deleteIfExists('$path$suffix')) freed = false;
      }
    } else {
      final t = now();
      var target = '$path$_bakMarker${_stamp(t)}';
      if (await _anyExists(target)) {
        target = '$target${t.millisecond.toString().padLeft(3, '0')}';
      }
      // Спутники с данными — первыми: если основной файл уедет, а `-wal`
      // останется, SQLite применит его к следующей, чужой БД. При
      // `allowDeleteFallback == false` и отказе любого `rename` откатываем
      // уже перенесённые файлы, чтобы БД и WAL не разошлись (LABA-3371 P0-1).
      final moved = <(String from, String to)>[];
      var rolledBack = false;
      for (final suffix in [..._dataSidecars, '']) {
        final from = '$path$suffix';
        if (!await File(from).exists()) continue;
        final to = '$target$suffix';
        try {
          await rename(from, to);
          moved.add((from, to));
        } catch (e) {
          if (!allowDeleteFallback) {
            Logs().w(
              'DB quarantine: rename failed, rolling back ${moved.length} '
              'moved files to preserve DB+WAL integrity',
            );
            for (final (orig, dest) in moved.reversed) {
              try {
                await rename(dest, orig);
              } catch (rollbackErr) {
                Logs().e(
                  'DB quarantine: rollback rename failed: '
                  '${rollbackErr.runtimeType}',
                );
              }
            }
            freed = false;
            rolledBack = true;
            break;
          }
          Logs().w('DB quarantine: rename failed, deleting instead', e);
          onEvent?.call(DbStorageEvent.renameFallbackDelete);
          if (!await _deleteIfExists(from)) freed = false;
        }
      }
      if (!rolledBack) {
        for (final suffix in _disposableSidecars) {
          if (!await _deleteIfExists('$path$suffix')) freed = false;
        }
        if (await File(target).exists()) {
          Logs().w(
            'DB quarantined to ${target.split(Platform.pathSeparator).last}',
          );
        }
      }
    }

    await _pruneQuarantine(path, now());
  } catch (e, s) {
    Logs().e('DB quarantine failed unexpectedly', e, s);
  }

  try {
    for (final suffix in ['', ..._dataSidecars, ..._disposableSidecars]) {
      if (await File('$path$suffix').exists()) freed = false;
    }
  } catch (_) {
    freed = false;
  }
  if (!freed) onEvent?.call(DbStorageEvent.pathNotFreed);
  return freed;
}

DateTime? _parseStamp(String raw) {
  if (raw.length < 15) return null;
  final m = RegExp(
    r'^(\d{4})(\d{2})(\d{2})T(\d{2})(\d{2})(\d{2})(\d{3})?',
  ).firstMatch(raw);
  if (m == null) return null;
  int g(int i) => int.parse(m.group(i) ?? '0');
  return DateTime.utc(g(1), g(2), g(3), g(4), g(5), g(6), g(7));
}

Future<bool> _anyExists(String base) async {
  for (final suffix in ['', ..._dataSidecars]) {
    if (await File('$base$suffix').exists()) return true;
  }
  return false;
}

Future<bool> _deleteIfExists(String p) async {
  final f = File(p);
  try {
    if (await f.exists()) await f.delete();
    return true;
  } catch (e) {
    Logs().w('DB quarantine: cannot delete a database file', e);
    return false;
  }
}

class _QuarantineSet {
  _QuarantineSet(this.base, this.size, this.quarantinedAt);
  final String base;
  final int size;
  final DateTime quarantinedAt;
}

/// Чистит копии на старте основного изолята: без нового сбоя иначе ничего не
/// истекало бы. Никогда не бросает.
Future<void> pruneQuarantinedDatabases(
  String path, {
  DateTime Function() now = DateTime.now,
}) async {
  try {
    await _pruneQuarantine(path, now());
  } catch (e) {
    Logs().w('DB quarantine: prune failed', e);
  }
}

/// Выход из аккаунта: копия хранит историю чатов (в ветке без Keystore — без
/// шифрования), после логаута держать её незачем. Никогда не бросает.
Future<void> deleteQuarantinedDatabases(String path) async {
  try {
    for (final set in await _listQuarantine(path)) {
      await _deleteSet(set.base);
    }
  } catch (e) {
    Logs().w('DB quarantine: delete on logout failed', e);
  }
}

/// Есть ли рядом с базой её карантинная копия. Вызывается на старте до
/// открытия базы — поэтому не бросает: сбой листинга = «копии нет».
Future<bool> hasQuarantinedDatabase(String path) async {
  try {
    return (await _listQuarantine(path)).isNotEmpty;
  } catch (e) {
    Logs().w('DB quarantine: listing failed', e);
    return false;
  }
}

Future<List<_QuarantineSet>> _listQuarantine(String path) async {
  final dir = File(path).parent;
  final prefix = '${File(path).uri.pathSegments.last}$_bakMarker';
  final sets = <_QuarantineSet>[];
  if (!await dir.exists()) return sets;
  await for (final entity in dir.list(followLinks: false)) {
    if (entity is! File) continue;
    final name = entity.uri.pathSegments.last;
    if (!name.startsWith(prefix)) continue;
    if (_dataSidecars.any(name.endsWith)) continue;
    // Время — из имени, а не mtime: rename сохраняет mtime исходного файла.
    final quarantinedAt = _parseStamp(name.substring(prefix.length));
    if (quarantinedAt == null) continue;
    sets.add(_QuarantineSet(entity.path, await entity.length(), quarantinedAt));
  }
  return sets;
}

Future<void> _deleteSet(String base) async {
  for (final suffix in ['', ..._dataSidecars]) {
    await _deleteIfExists('$base$suffix');
  }
}

/// Всё старше [quarantineMaxAge] удаляется; из остального хранятся набор с
/// самым большим основным файлом (скорее всего — настоящая история) и самый
/// новый.
Future<void> _pruneQuarantine(String path, DateTime now) async {
  final all = await _listQuarantine(path);
  final sets = <_QuarantineSet>[];
  for (final set in all) {
    if (now.toUtc().difference(set.quarantinedAt) > quarantineMaxAge) {
      await _deleteSet(set.base);
    } else {
      sets.add(set);
    }
  }
  if (sets.isEmpty) return;

  final keep = <String>{};
  sets.sort((a, b) => b.size.compareTo(a.size));
  keep.add(sets.first.base);
  final newest = [...sets]
    ..sort((a, b) => b.quarantinedAt.compareTo(a.quarantinedAt));
  keep.add(newest.first.base);

  for (final set in sets) {
    if (!keep.contains(set.base)) await _deleteSet(set.base);
  }
}

// ---------------------------------------------------------------------------
// Копия до open() при смене схемы (С1, schema 10 → 11)
// ---------------------------------------------------------------------------
//
// Миграция SDK меняет файл необратимо (10 → 11 — `clearCache`). Пока новая
// сборка не доказала, что открывает и синкает базу, держим копию старого
// файла: при сбое открытия её возвращаем на место (откат на прежнюю сборку
// открывает свою базу без релогина). Схема, которой файл открыт последний раз,
// — в маркере `<clientName>.schema` рядом с БД: файл зашифрован, прочитать
// версию до `open()` больше неоткуда, а маркер по `clientName` не путает
// аккаунты мультиаккаунта.

typedef CopyFile = Future<void> Function(String from, String to);

const String _preMarker = '.pre-';

/// Схема файлов, созданных до появления маркера (все сборки на matrix 4.1).
const String legacySchemaLabel = 'legacy';

Future<void> _defaultCopy(String from, String to) async {
  await File(from).copy(to);
}

/// `<dir>/<clientName>.sqlite` → `<dir>/<clientName>.schema`.
String schemaMarkerPath(String dbPath) => dbPath.endsWith('.sqlite')
    ? '${dbPath.substring(0, dbPath.length - '.sqlite'.length)}.schema'
    : '$dbPath.schema';

/// Схема из маркера или null (маркера нет / не читается). Никогда не бросает.
Future<String?> readSchemaMarker(String dbPath) async {
  try {
    final f = File(schemaMarkerPath(dbPath));
    if (!await f.exists()) return null;
    final raw = (await f.readAsString()).trim();
    return RegExp(r'^\d{1,4}$').hasMatch(raw) ? raw : null;
  } catch (e) {
    Logs().w('DB schema marker: read failed', e);
    return null;
  }
}

/// Записать маркер после успешного открытия. Никогда не бросает: без маркера
/// следующий старт просто снимет лишнюю копию.
Future<void> writeSchemaMarker(String dbPath, int schema) async {
  try {
    await File(schemaMarkerPath(dbPath)).writeAsString('$schema', flush: true);
  } catch (e) {
    Logs().w('DB schema marker: write failed', e);
  }
}

/// Маркер говорит «схема SDK», а в самой базе записана другая. Так бывает
/// после отката на сборку без маркера (4.1): она делает `clearCache`, пишет
/// свою схему в базу, а маркер новой сборки оставляет как был. Верить ему
/// при повторном обновлении — открыть базу без копии.
bool schemaMarkerIsStale({
  required String? marker,
  required int? storedSchema,
  required int sdkSchema,
}) =>
    marker == '$sdkSchema' && storedSchema != null && storedSchema != sdkSchema;

/// Копия файлов БД до `open()`, если схема файла ≠ [sdkSchema].
///
/// Схема файла — [storedSchema] (прочитана из открытой базы), иначе маркер.
/// Возвращает базовый путь копии (`<path>.pre-<схема>-<UTC>`) или null: файла
/// нет/пуст, схема совпадает, копия не удалась (нет места). Неудача копии не
/// мешает открытию — частичная копия удаляется. Прежние pre-копии удаляются
/// только после успешной новой. Никогда не бросает.
Future<String?> backupBeforeSchemaChange(
  String dbPath, {
  required int sdkSchema,
  int? storedSchema,
  CopyFile copy = _defaultCopy,
  DateTime Function() now = DateTime.now,
}) async {
  try {
    final main = File(dbPath);
    if (!await main.exists() || await main.length() == 0) return null;
    final marker = storedSchema != null
        ? '$storedSchema'
        : await readSchemaMarker(dbPath);
    if (marker == '$sdkSchema') return null;

    final previous = await _listSchemaBackups(dbPath);
    final t = now();
    var target =
        '$dbPath$_preMarker${marker ?? legacySchemaLabel}-'
        '${_stamp(t)}';
    if (await _anyExists(target)) {
      target = '$target${t.millisecond.toString().padLeft(3, '0')}';
    }
    try {
      for (final suffix in [..._dataSidecars, '']) {
        final from = '$dbPath$suffix';
        if (!await File(from).exists()) continue;
        await copy(from, '$target$suffix');
      }
    } catch (e) {
      Logs().w('DB schema backup: copy failed, opening without a copy', e);
      await _deleteSet(target);
      return null;
    }
    for (final set in previous) {
      await _deleteSet(set.base);
    }
    Logs().i(
      'DB schema backup ${marker ?? legacySchemaLabel} → $sdkSchema: '
      '${target.split(Platform.pathSeparator).last}',
    );
    return target;
  } catch (e, s) {
    Logs().e('DB schema backup failed unexpectedly', e, s);
    return null;
  }
}

/// Вернуть копию [backupBase] на место [dbPath] (путь уже освобождён
/// карантином). Копия остаётся до первой синхронизации — повторный сбой
/// восстановится снова. Возвращает `true`, если основной файл на месте.
/// Никогда не бросает.
Future<bool> restoreSchemaBackup(
  String dbPath,
  String backupBase, {
  CopyFile copy = _defaultCopy,
}) async {
  try {
    if (!await File(backupBase).exists()) return false;
    for (final suffix in [..._dataSidecars, '']) {
      final from = '$backupBase$suffix';
      if (!await File(from).exists()) continue;
      await copy(from, '$dbPath$suffix');
    }
    return await File(dbPath).exists();
  } catch (e) {
    Logs().w('DB schema backup: restore failed', e);
    for (final suffix in ['', ..._dataSidecars]) {
      await _deleteIfExists('$dbPath$suffix');
    }
    return false;
  }
}

String _restoredFlagPath(String dbPath) =>
    '${schemaMarkerPath(dbPath)}-restored';

/// Восстановление уже было и не помогло (база снова не открылась) — второй
/// раз не возвращаем копию: иначе новая сборка навсегда застрянет на ошибке
/// открытия, а прежнее поведение — свежая база и вход заново.
Future<bool> schemaRestoreAlreadyTried(String dbPath) async {
  try {
    return await File(_restoredFlagPath(dbPath)).exists();
  } catch (_) {
    return false;
  }
}

Future<void> markSchemaRestoreTried(
  String dbPath, {
  required bool tried,
}) async {
  try {
    final f = File(_restoredFlagPath(dbPath));
    if (tried) {
      await f.writeAsString('1', flush: true);
    } else if (await f.exists()) {
      await f.delete();
    }
  } catch (e) {
    Logs().w('DB schema backup: restore flag failed', e);
  }
}

/// Удалить pre-копии: база открыта и прошла первую синхронизацию, либо выход
/// из аккаунта. Никогда не бросает.
Future<void> deleteSchemaBackups(String dbPath) async {
  try {
    for (final set in await _listSchemaBackups(dbPath)) {
      await _deleteSet(set.base);
    }
  } catch (e) {
    Logs().w('DB schema backup: delete failed', e);
  }
}

/// Старт без синхронизации месяцами: копия старше [quarantineMaxAge] уже не
/// нужна откату. Никогда не бросает.
Future<void> pruneSchemaBackups(
  String dbPath, {
  DateTime Function() now = DateTime.now,
}) async {
  try {
    final t = now().toUtc();
    for (final set in await _listSchemaBackups(dbPath)) {
      if (t.difference(set.quarantinedAt) > quarantineMaxAge) {
        await _deleteSet(set.base);
      }
    }
  } catch (e) {
    Logs().w('DB schema backup: prune failed', e);
  }
}

Future<List<_QuarantineSet>> _listSchemaBackups(String dbPath) async {
  final dir = File(dbPath).parent;
  final prefix = '${File(dbPath).uri.pathSegments.last}$_preMarker';
  final sets = <_QuarantineSet>[];
  if (!await dir.exists()) return sets;
  await for (final entity in dir.list(followLinks: false)) {
    if (entity is! File) continue;
    final name = entity.uri.pathSegments.last;
    if (!name.startsWith(prefix)) continue;
    if (_dataSidecars.any(name.endsWith)) continue;
    final rest = name.substring(prefix.length);
    final dash = rest.lastIndexOf('-');
    if (dash < 0) continue;
    final createdAt = _parseStamp(rest.substring(dash + 1));
    if (createdAt == null) continue;
    sets.add(_QuarantineSet(entity.path, await entity.length(), createdAt));
  }
  return sets;
}

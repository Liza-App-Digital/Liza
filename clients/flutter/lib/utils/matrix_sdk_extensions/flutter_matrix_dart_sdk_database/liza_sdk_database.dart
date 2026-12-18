import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show visibleForTesting;

import 'package:matrix/matrix.dart';
import 'package:path/path.dart' show join;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:liza/utils/atomic_write.dart';
import 'db_file_guard.dart';
import 'secure_mirror.dart';

/// Миграция схемы SDK (`open()` → `_migrateFromVersion` → `clearCache()`)
/// стирает `box_events` целиком — вместе с сообщениями, которые человек
/// набрал офлайн и которые ещё не ушли. После обновления сборки они молча
/// пропадали (golden v10 → 8.1, задача 30). Здесь неотправленные события
/// (фрагмент `<roomId>|SENDING` и их записи) переносятся через очистку.
///
/// Только для очистки внутри `open()`: пользовательский `Client.clearCache`
/// (игнор пользователя) ведёт себя как в SDK — его не трогаем.
///
/// Очистка SDK и возврат строк — две разные транзакции, а общей не сделать:
/// SDK пишет батчем на том же соединении, вложенная транзакция sqflite его
/// заблокировала бы. Поэтому строки сначала пишутся в журнал
/// [_carry] и стираются из него только вместе с возвратом. Обрыв между
/// очисткой и возвратом (Android убил процесс) не теряет их: строки остаются
/// в журнале, и следующий `open()` возвращает их сам ([restoreLeftoverCarry]).
/// Повтора миграции ждать нельзя: matrix ≥12 ставит метку новой схемы ДО
/// `clearCache` (16.0.4 `_migrateFromVersion`, шаг `< 12`). Файловая блокировка от гонки с фоновым изолятом
/// тапа по уведомлению не помогла бы: изоляты живут в одном процессе, а
/// fcntl-блокировка принадлежит процессу.
class LizaSdkDatabase extends MatrixSdkDatabase {
  LizaSdkDatabase.buildWithoutOpen(
    super.name, {
    super.database,
    super.maxFileSize,
    super.fileStorageLocation,
    super.deleteFilesAfterDuration,
    this.restoreLeftover = true,
    this.mirror,
    this.mirrorRestoreAllowed = false,
    this.onMirrorRestored,
  }) : super.buildWithoutOpen(secureStorage: mirror?.forSdk);

  /// false в фоновых изолятах (пуш, тап по уведомлению). Иначе фоновый
  /// `open()` мог вернуть строки журнала, пока основной изолят ещё между
  /// записью журнала и `clearCache`, — очистка стёрла бы их, а журнал уже
  /// пуст. Остаток после обрыва возвращает следующий запуск основного.
  final bool restoreLeftover;

  /// Зеркало сессии в хранилище ключей ОС; null — платформа без него.
  final SecureSessionMirror? mirror;

  /// Поднимать сессию из зеркала, когда в базе нет токена. true только если
  /// рядом лежит карантинная копия базы: так зеркало чинит именно потерю
  /// базы, а не воскрешает аккаунт после переустановки (Keychain iOS
  /// переживает удаление приложения, каталог с базой — нет).
  final bool mirrorRestoreAllowed;

  final void Function()? onMirrorRestored;

  static Future<LizaSdkDatabase> init(
    String name, {
    required Database database,
    int maxFileSize = 0,
    Uri? fileStorageLocation,
    Duration? deleteFilesAfterDuration,
    bool restoreLeftover = true,
    SecureSessionMirror? mirror,
    bool mirrorRestoreAllowed = false,
    void Function()? onMirrorRestored,
  }) async {
    final db = LizaSdkDatabase.buildWithoutOpen(
      name,
      database: database,
      maxFileSize: maxFileSize,
      fileStorageLocation: fileStorageLocation,
      deleteFilesAfterDuration: deleteFilesAfterDuration,
      restoreLeftover: restoreLeftover,
      mirror: mirror,
      mirrorRestoreAllowed: mirrorRestoreAllowed,
      onMirrorRestored: onMirrorRestored,
    );
    await db.open();
    return db;
  }

  bool _opening = false;

  /// Точка между очисткой и возвратом строк — для стражей обрыва и гонки.
  @visibleForTesting
  Future<void> Function()? debugAfterClear;

  /// Вместо прямой записи SDK: обрубок в кэше SDK не перезаписывает никогда
  /// (`if (await file.exists()) return`). Сбой записи не роняет операцию —
  /// байты уже в памяти, кэш лишь ускоряет повтор.
  @override
  Future<void> storeFile(Uri mxcUri, Uint8List bytes, int time) async {
    final location = fileStorageLocation;
    if (location == null) return;
    try {
      final file = File(
        join(Directory.fromUri(location).path, mediaCacheFileName(mxcUri)),
      );
      if (await file.exists()) return;
      await writeFileAtomically(file, bytes);
    } on FileSystemException catch (e) {
      Logs().w('storeFile: кэш медиа не записан (${e.osError?.errorCode})', e);
    }
  }

  @override
  Future<void> open() async {
    _opening = true;
    try {
      await super.open();
    } finally {
      _opening = false;
    }
    final db = database;
    if (db != null && restoreLeftover) await restoreLeftoverCarry(db);
  }

  @override
  Future<void> clearCache() async {
    final db = database;
    if (!_opening || db == null) return super.clearCache();
    final kept = await carryUnsentRows(db);
    await super.clearCache();
    await debugAfterClear?.call();
    await restoreCarriedRows(db, kept);
    if (kept.isNotEmpty) {
      Logs().i('Schema migration kept ${kept.length} unsent rows');
    }
  }

  /// Живая база всегда первая: SDK кладёт зеркало поверх неё, и отставшее
  /// зеркало подменило бы актуальный olm-аккаунт. Зеркало читается, только
  /// когда в базе нет токена и восстановление разрешено; после удачного
  /// подъёма чтение остаётся включённым — база пуста, кэш SSSS тоже берётся
  /// из зеркала (ключ резервной копии → история расшифровывается).
  @override
  Future<Map<String, dynamic>?> getClient(String name) {
    final mirror = this.mirror;
    if (mirror == null) return super.getClient(name);
    // Флаг чтения зеркала общий, а SDK читает client_data и olm_account двумя
    // await подряд. Параллельный getClient (пуш на холодном старте после
    // карантина) выключил бы флаг между ними — токен из зеркала без
    // olm-аккаунта, и Client.init создал бы новые ключи под старым device_id.
    final result = _clientQueue.then((_) => _getClientGated(mirror, name));
    _clientQueue = result.then((_) {}, onError: (_) {});
    return result;
  }

  Future<void> _clientQueue = Future.value();

  Future<Map<String, dynamic>?> _getClientGated(
    SecureSessionMirror mirror,
    String name,
  ) async {
    final readsWere = mirror.readsEnabled;
    mirror.readsEnabled = false;
    final live = await super.getClient(name);
    if (live?['token'] != null || !mirrorRestoreAllowed) {
      mirror.readsEnabled = readsWere;
      return live;
    }
    mirror.readsEnabled = true;
    final restored = await super.getClient(name);
    if (restored?['token'] == null) {
      mirror.readsEnabled = readsWere;
      return live;
    }
    if (!readsWere) {
      Logs().w('[secure-mirror] session restored');
      onMirrorRestored?.call();
    }
    return restored;
  }

  /// Выход из аккаунта: журнал непуст только после обрыва миграции, но
  /// хранит тексты сообщений — после логаута держать их незачем.
  @override
  Future<void> clear() async {
    await super.clear();
    final db = database;
    if (db != null) await db.execute('DROP TABLE IF EXISTS $_carry');
  }
}

// Имена таблиц и формат ключа — sqflite_box.dart / TupleKey (сверено с SDK 16.0.4).
const _fragments = 'box_timeline_fragments';
const _events = 'box_events';
const _sendingSuffix = '|SENDING';
const _client = 'box_client';
const _carry = 'liza_unsent_carry';

/// Сырые строки `(таблица, k, v)` неотправленных событий.
typedef UnsentRow = ({String table, String k, Object? v});

Future<List<UnsentRow>> readUnsentRows(DatabaseExecutor db) async {
  final rows = <UnsentRow>[];
  final fragments = await db.query(
    _fragments,
    where: 'k LIKE ?',
    whereArgs: ['%$_sendingSuffix'],
  );
  for (final f in fragments) {
    final k = f['k'] as String;
    rows.add((table: _fragments, k: k, v: f['v']));
    final roomId = k.substring(0, k.length - _sendingSuffix.length);
    final ids = _fragmentIds(f['v']);
    for (final id in ids) {
      final ev = await db.query(
        _events,
        where: 'k = ?',
        whereArgs: ['$roomId|$id'],
      );
      if (ev.isNotEmpty) {
        rows.add((
          table: _events,
          k: ev.single['k'] as String,
          v: ev.single['v'],
        ));
      }
    }
  }
  return rows;
}

/// Неотправленные строки — в журнал, одной транзакцией. Возвращает всё, что
/// в журнале: свои строки плюс оставшиеся от оборванной миграции.
Future<List<UnsentRow>> carryUnsentRows(Database db) =>
    db.transaction((txn) async {
      await txn.execute(
        'CREATE TABLE IF NOT EXISTS $_carry '
        '(tbl TEXT NOT NULL, k TEXT NOT NULL, v TEXT, PRIMARY KEY (tbl, k))',
      );
      final fresh = await readUnsentRows(txn);
      final batch = txn.batch();
      for (final r in fresh) {
        batch.insert(_carry, {
          'tbl': r.table,
          'k': r.k,
          'v': r.v,
        }, conflictAlgorithm: ConflictAlgorithm.replace);
      }
      await batch.commit(noResult: true);
      return [
        for (final row in await txn.query(_carry))
          (table: row['tbl'] as String, k: row['k'] as String, v: row['v']),
      ];
    });

/// Вернуть строки на место и снять их из журнала — одной транзакцией.
Future<void> restoreCarriedRows(Database db, List<UnsentRow> rows) async {
  if (rows.isEmpty) return;
  await db.transaction((txn) async {
    final batch = txn.batch();
    for (final r in rows) {
      batch.insert(r.table, {
        'k': r.k,
        'v': r.v,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
      batch.delete(
        _carry,
        where: 'tbl = ? AND k = ?',
        whereArgs: [r.table, r.k],
      );
    }
    await batch.commit(noResult: true);
  });
}

/// Журнал непуст только после оборванной миграции: вернуть строки на место.
/// Зовётся после `open()` — боксы SDK к этому моменту событий не читали,
/// их кэш в памяти пуст и вставку в обход SDK увидит.
Future<void> restoreLeftoverCarry(Database db) async {
  final table = await db.rawQuery(
    "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?",
    [_carry],
  );
  if (table.isEmpty) return;
  final rows = [
    for (final row in await db.query(_carry))
      (table: row['tbl'] as String, k: row['k'] as String, v: row['v']),
  ];
  if (rows.isEmpty) return;
  await restoreCarriedRows(db, rows);
  Logs().i('Interrupted schema migration: restored ${rows.length} unsent rows');
}

/// Открыть базу и сверить маркер схемы с версией, записанной в ней самой.
/// Маркер устарел ([schemaMarkerIsStale]) — закрыть, снять копию до миграции
/// (путь — в [onSchemaBackup]) и открыть заново; миграцию делает уже `open()`
/// [LizaSdkDatabase]. Обычный старт — одно открытие: ключ SQLCipher (KDF)
/// второй раз считается только в редком случае устаревшего маркера.
Future<Database> openCheckingSchemaMarker(
  String path, {
  required Future<Database> Function() openDatabase,
  required int sdkSchema,
  required void Function(String backup) onSchemaBackup,
}) async {
  final database = await openDatabase();
  final stored = await readStoredSchemaVersion(database);
  final marker = await readSchemaMarker(path);
  if (!schemaMarkerIsStale(
    marker: marker,
    storedSchema: stored,
    sdkSchema: sdkSchema,
  )) {
    return database;
  }
  Logs().w('DB schema marker $marker is stale, database has $stored');
  await database.close();
  final backup = await backupBeforeSchemaChange(
    path,
    sdkSchema: sdkSchema,
    storedSchema: stored,
  );
  if (backup != null) onSchemaBackup(backup);
  return openDatabase();
}

/// Схема, записанная SDK в самой базе (`box_client.version`), или null:
/// база новая / таблиц ещё нет. Никогда не бросает.
Future<int?> readStoredSchemaVersion(DatabaseExecutor db) async {
  try {
    final rows = await db.query(
      _client,
      columns: ['v'],
      where: 'k = ?',
      whereArgs: ['version'],
    );
    if (rows.isEmpty) return null;
    final v = rows.single['v'];
    return v is String ? int.tryParse(v.replaceAll('"', '').trim()) : null;
  } catch (_) {
    return null;
  }
}

List<String> _fragmentIds(Object? raw) {
  if (raw is! String) return const [];
  final decoded = jsonDecode(raw);
  if (decoded is! List) return const [];
  return [
    for (final id in decoded)
      if (id is String) id,
  ];
}

import 'dart:io';

import 'package:flutter/services.dart';

import 'package:matrix/matrix.dart';
import 'package:path/path.dart';
import 'package:path_provider/path_provider.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:liza/utils/keychain_locked.dart';
import 'package:liza/utils/monitoring.dart';
import 'package:liza/utils/platform_infos.dart';
import 'package:liza/utils/secure_storage.dart';
import 'cipher.dart';
import 'db_file_guard.dart';
import 'liza_sdk_database.dart';
import 'safe_database_api.dart';
import 'secure_mirror.dart';

/// В фоновых изолятах мониторинг не поднят — там событие остаётся только в логе.
void _onDbStorageEvent(DbStorageEvent event) {
  Logs().w('DB storage event: ${event.wire}');
  Monitoring.reportDbStorage(event.wire);
}

/// [allowQuarantine] = false в фоновых изолятах (пуш, тап по уведомлению):
/// основной изолят может держать БД открытой, и разбирать файлы из-под него
/// нельзя. Сбойную БД уберёт следующий запуск основного изолята.
Future<DatabaseApi> flutterMatrixSdkDatabaseBuilder(
  String clientName, {
  bool allowQuarantine = true,
}) async {
  String? schemaBackup;
  try {
    // Копия до open(): миграция схемы SDK необратима (10 → 11 — clearCache),
    // а при смене схемы старую базу никто из новой сборки не держит открытой.
    schemaBackup = await backupBeforeSchemaChange(
      await _getDatabasePath(clientName),
      sdkSchema: MatrixSdkDatabase.version,
    );
    final database = await _constructDatabase(
      clientName,
      allowQuarantine: allowQuarantine,
      onSchemaBackup: (backup) => schemaBackup = backup,
    );
    try {
      await database.open();
    } catch (_) {
      await database.close().catchError((_) {});
      rethrow;
    }
    final path = await _getDatabasePath(clientName);
    await writeSchemaMarker(path, MatrixSdkDatabase.version);
    await markSchemaRestoreTried(path, tried: false);
    await resetNotADatabaseStreak(path);
    if (allowQuarantine) {
      await pruneQuarantinedDatabases(path);
      await pruneSchemaBackups(path);
    }
    return SafeDatabaseApi(
      database,
      onWiped: () async {
        await deleteQuarantinedDatabases(path);
        await deleteSchemaBackups(path);
      },
      onFirstSync: () => deleteSchemaBackups(path),
    );
  } catch (e, s) {
    Logs().wtf('Unable to construct database!', e, s);
    // Счёт ведёт только основной изолят: фоновый файл не трогает в любом случае.
    final notADatabaseStreak = allowQuarantine && isNotADatabaseError(e)
        ? await bumpNotADatabaseStreak(await _getDatabasePath(clientName))
        : 0;
    switch (decideOpenFailure(
      e,
      allowQuarantine: allowQuarantine,
      notADatabaseStreak: notADatabaseStreak,
    )) {
      case OpenFailureAction.keepPlatform:
        // Временная блокировка связки ключей (-25308 / KeychainLocked) —
        // штатный сценарий сна/блокировки экрана Mac/iOS, а не общая ошибка
        // хранилища GT-2326. Реальные PlatformException (напр. -34018) по-
        // прежнему уходят в Monitoring.reportDbStorage.
        final kcKind = classifyKeychainError(e);
        final osStatus = extractKeychainOsStatus(e) ?? 'none';
        Logs().w(
          '[startup-recovery] phase=db_open reason=${kcKind.name} '
          'osStatus=$osStatus outcome=retrying',
        );
        if (kcKind != KeychainErrorKind.locked &&
            kcKind != KeychainErrorKind.missingKey) {
          _onDbStorageEvent(DbStorageEvent.platformException);
        }
      case OpenFailureAction.keepBusy:
        _onDbStorageEvent(DbStorageEvent.databaseBusy);
      case OpenFailureAction.keepCipherUnavailable:
        _onDbStorageEvent(DbStorageEvent.cipherUnavailable);
      case OpenFailureAction.keepCipherIncompatible:
        Logs().w(
          '[startup-recovery] phase=db_open reason=cipher_incompatible '
          'streak=$notADatabaseStreak/$maxNotADatabaseStreak outcome=failed',
        );
        _onDbStorageEvent(DbStorageEvent.cipherIncompatible);
      case OpenFailureAction.keep:
        break;
      case OpenFailureAction.quarantine:
        final path = await _getDatabasePath(clientName);
        await resetNotADatabaseStreak(path);
        // Никогда не удаляем исходник БД/WAL при отказе rename (LABA-3371 P0-1).
        await _quarantineOrThrow(
          path,
          DbStorageEvent.quarantineOpen,
          e,
          allowDeleteFallback: false,
        );
        await _restoreSchemaBackup(path, schemaBackup);
    }
    rethrow;
  }
}

/// Путь уже освобождён карантином. Копию возвращаем один раз: маркер схемы
/// остаётся старым, следующий запуск (или откат на прежнюю сборку) откроет
/// исходную базу; повторный сбой — свежая база, как до С1.
Future<void> _restoreSchemaBackup(String path, String? backup) async {
  if (backup == null) return;
  if (await schemaRestoreAlreadyTried(path)) {
    await markSchemaRestoreTried(path, tried: false);
    return;
  }
  if (await restoreSchemaBackup(path, backup)) {
    await markSchemaRestoreTried(path, tried: true);
    _onDbStorageEvent(DbStorageEvent.backupRestored);
  }
}

Future<void> _quarantineOrThrow(
  String path,
  DbStorageEvent reason,
  Object cause, {
  bool allowDeleteFallback = false,
}) async {
  _onDbStorageEvent(reason);
  final freed = await quarantineDatabaseFiles(
    path,
    onEvent: _onDbStorageEvent,
    allowDeleteFallback: allowDeleteFallback,
  );
  if (!freed) throw DatabasePathNotFreedException(cause);
}

Future<MatrixSdkDatabase> _constructDatabase(
  String clientName, {
  required bool allowQuarantine,
  required void Function(String backup) onSchemaBackup,
}) async {
  final path = await _getDatabasePath(clientName);
  String? cipher;

  try {
    cipher = await getDatabaseCipher(
      allowCreate: allowQuarantine,
      onEvent: _onDbStorageEvent,
    );
  } on MissingPluginException catch (e, s) {
    Logs().e('Platform has no secure storage, quarantining database', e, s);
    if (!allowQuarantine) rethrow;
    await _quarantineOrThrow(path, DbStorageEvent.quarantineNoKeystore, e);
    flutterSecureStorage.delete(key: 'database_password').catchError((_) {});
    cipher = await getDatabaseCipher(
      allowCreate: allowQuarantine,
      onEvent: _onDbStorageEvent,
    );
  } on PlatformException {
    rethrow;
  }

  if (allowQuarantine && cipher != null) {
    await quarantineOrphanedDatabase(
      path,
      onEvent: _onDbStorageEvent,
      allowDeleteFallback: false,
    );
  }

  Directory? fileStorageLocation;
  try {
    final tmp = await getTemporaryDirectory();
    // ⚠️ SDK `deleteOldFiles` листает ВЕСЬ `fileStorageLocation` и удаляет
    // всё старше 30 дней БЕЗ фильтра имён (database_file_storage_io.dart).
    // Если отдать корень `getTemporaryDirectory()` (на Windows — общий
    // `%TEMP%`), клиент листает и пытается удалять ЧУЖИЕ файлы (Windows Fax,
    // чужие `.tmp`) → шторм `PathAccessException` + удаление чужого + SDK
    // съедает наши `liza_video_posters`/`liza_video_prefetch`. Изолируем
    // кэш SDK в собственный подкаталог — тогда `deleteOldFiles` трогает
    // только свои файлы. Миграция старого кэша не нужна: temp самочистится ОС.
    try {
      final sub = Directory('${tmp.path}/liza_media_cache');
      await sub.create(recursive: true);
      fileStorageLocation = sub;
    } on PathAccessException catch (e) {
      // Каталог залочен/readonly (iOS background-purge, Windows lock) —
      // деградируем к базовому temp, но НЕ падаем в database-clear диалог.
      Logs().w(
        'Cannot create media cache subdir, falling back to temp root',
        e,
      );
      fileStorageLocation = tmp;
    }
  } on MissingPlatformDirectoryException catch (_) {
    Logs().w(
      'No temporary directory for file cache available on this platform.',
    );
  }

  // sqlite3 3.x грузит свою библиотеку (SQLCipher из build hook, pubspec
  // `hooks.user_defines.sqlite3.source`) — без dlopen-обходов и подмен.
  final factory = createDatabaseFactoryFfi();

  // required for [getDatabasesPath]
  databaseFactory = factory;

  // migrate from potential previous SQLite database path to current one
  await _migrateLegacyLocation(path, clientName);

  // in case we got a cipher, we use the encryption helper
  // to manage SQLite encryption
  final helper = cipher == null
      ? null
      : SQfLiteEncryptionHelper(factory: factory, path: path, cipher: cipher);

  // check whether the DB is already encrypted and otherwise do so
  try {
    await helper?.ensureDatabaseFileEncrypted();
  } catch (e, s) {
    Logs().w(
      'Database file appears corrupted, quarantining and recreating',
      e,
      s,
    );
    // Без SQLCipher / при залоченном Keychain файл исправен: решение и
    // событие — во внешнем catch, как для ошибки open().
    if (decideOpenFailure(e, allowQuarantine: allowQuarantine) !=
        OpenFailureAction.quarantine) {
      rethrow;
    }
    await _quarantineOrThrow(path, DbStorageEvent.quarantineEncrypt, e);
    await helper?.ensureDatabaseFileEncrypted();
  }

  // Маркер схемы сверяется с версией в самой базе: после отката на сборку без
  // маркера он врёт, и копия до миграции иначе не снималась бы.
  final database = await openCheckingSchemaMarker(
    path,
    sdkSchema: MatrixSdkDatabase.version,
    onSchemaBackup: onSchemaBackup,
    openDatabase: () => factory.openDatabase(
      path,
      options: OpenDatabaseOptions(
        version: 1,
        onConfigure: (db) async {
          if (helper != null) await applyLizaPragmaKey(helper, db);
          await db.execute('PRAGMA journal_mode=WAL');
          await db.execute('PRAGMA busy_timeout=5000');
        },
      ),
    ),
  );

  // Зеркало сессии — на тех же платформах, что SessionBackup (мобильные и
  // Linux), и только при шифрованной базе: без шифра токен и так лежит в
  // открытом файле, а сбой хранилища ключей обычно и есть причина `cipher ==
  // null`.
  final mirror =
      cipher != null && (PlatformInfos.isMobile || PlatformInfos.isLinux)
      ? SecureSessionMirror.platform()
      : null;

  try {
    return await LizaSdkDatabase.init(
      clientName,
      database: database,
      maxFileSize: 1000 * 1000 * 10,
      fileStorageLocation: fileStorageLocation?.uri,
      deleteFilesAfterDuration: const Duration(days: 30),
      restoreLeftover: allowQuarantine,
      mirror: mirror,
      mirrorRestoreAllowed:
          mirror != null && await hasQuarantinedDatabase(path),
      onMirrorRestored: () => _onDbStorageEvent(DbStorageEvent.mirrorRestored),
    );
  } catch (_) {
    // init() сам зовёт open(); при его падении соединение остаётся открытым,
    // и на Windows файл нельзя ни переименовать, ни удалить.
    await database.close().catchError((_) {});
    rethrow;
  }
}

Future<String> _getDatabasePath(String clientName) async {
  final databaseDirectory = PlatformInfos.isIOS || PlatformInfos.isMacOS
      ? await getLibraryDirectory()
      : await getApplicationSupportDirectory();

  return join(databaseDirectory.path, '$clientName.sqlite');
}

Future<void> _migrateLegacyLocation(
  String sqlFilePath,
  String clientName,
) async {
  final oldPath = PlatformInfos.isDesktop
      ? (await getApplicationSupportDirectory()).path
      : await getDatabasesPath();

  final oldFilePath = join(oldPath, clientName);
  if (oldFilePath == sqlFilePath) return;

  final maybeOldFile = File(oldFilePath);
  if (await maybeOldFile.exists()) {
    Logs().i(
      'Migrate legacy location for database from "$oldFilePath" to "$sqlFilePath"',
    );
    await maybeOldFile.copy(sqlFilePath);
    await maybeOldFile.delete();
  }
}

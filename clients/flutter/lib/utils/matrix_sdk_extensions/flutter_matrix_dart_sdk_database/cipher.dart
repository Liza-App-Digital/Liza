import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:matrix/matrix.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:liza/config/setting_keys.dart';
import 'package:liza/l10n/l10n.dart';
import 'package:liza/utils/client_manager.dart';
import 'package:liza/utils/keychain_locked.dart';
import 'package:liza/utils/platform_infos.dart';
import 'package:liza/utils/secure_storage.dart';
import 'db_file_guard.dart';
import 'password_witness.dart';

const _passwordStorageKey = 'database_password';

/// На macOS пароль БД переносится в отдельный ключ с `first_unlock`
/// (`kSecAttrAccessibleAfterFirstUnlock`): старый `database_password` записан с
/// `unlocked` и на каждом сне/блокировке экрана давал `-25308`
/// (`errSecInteractionNotAllowed`). Новый ключ читается после первой
/// разблокировки ОС без ошибок; старый не удаляется ради безопасного отката.
const _macOsFirstUnlockPasswordKey = 'database_password_after_first_unlock';
const _maxRetries = 5;
const _maxLockedRetries = 2;

/// Включена ли на текущей платформе бесшовная миграция пароля БД macOS в
/// `first_unlock`. Вынесено флагом ради детерминированных host-тестов.
@visibleForTesting
bool useMacOsFirstUnlockMigration = PlatformInfos.isMacOS;

/// How many consecutive launches may fail with a null Keychain read (while a
/// database file exists) before we stop preserving the unreadable DB and
/// regenerate the password instead.
///
/// A genuine transient Keychain lock (e.g. iOS launched by push before the
/// device's first unlock) resolves within a launch or two, and the counter is
/// cleared on the next successful read. A *permanently* inaccessible item —
/// the app was re-signed with a different identity, so macOS denies the new
/// binary access to the item written by the previous build — never resolves.
/// Without this bound the app bricks itself in an infinite restart loop after
/// such an update (see the boot-loop regression: null read -> KeychainLocked
/// -> uncaught -> AppRestart -> repeat).
const _maxKeychainLockedBoots = 3;
const _keychainLockedBootCountKey = 'keychain_locked_boot_count';
const _keychainLockedLastBootKey = 'keychain_locked_last_boot_ms';

/// Состояние проверки наличия `.sqlite`-файлов БД на диске (LABA-3371).
/// При [unknown] (ошибка чтения каталога) генерация нового пароля ЗАПРЕЩЕНА:
/// иначе временная недоступность ФС была бы принята за первый запуск.
enum DatabasePresence { exists, absent, unknown }

/// What to do after attempting to read the database password.
enum KeychainReadOutcome {
  /// A password was read — open the DB with it.
  useExisting,

  /// Null read but a DB exists and we are still within the transient-lock
  /// budget — throw [PlatformException] to preserve the DB and retry next
  /// launch.
  retryLater,

  /// Either a genuine first run, or the Keychain item is permanently
  /// inaccessible — generate a fresh password (the stale, undecryptable DB is
  /// recreated downstream).
  regenerate,
}

/// Pure boot-loop policy, extracted so it can be unit-tested without platform
/// channels. [consecutiveNullBoots] is the failure count *including* the
/// current boot.
@visibleForTesting
KeychainReadOutcome decideKeychainOutcome({
  required bool passwordPresent,
  required bool databaseExists,
  required int consecutiveNullBoots,
  int maxLockedBoots = _maxKeychainLockedBoots,
}) {
  if (passwordPresent) return KeychainReadOutcome.useExisting;
  if (databaseExists && consecutiveNullBoots < maxLockedBoots) {
    return KeychainReadOutcome.retryLater;
  }
  return KeychainReadOutcome.regenerate;
}

/// [allowCreate] = false в фоновых изолятах (пуш, тап по уведомлению): пароль
/// создаёт и регенерирует только основной изолят. Иначе два движка при первом
/// запуске после апгрейда плагина могли бы записать разные пароли, а фоновый
/// null-чтение приближало бы регенерацию, на которую у него нет права.
Future<String?> getDatabaseCipher({
  bool allowCreate = true,
  void Function(DbStorageEvent event)? onEvent,
}) async {
  String? password;

  try {
    password = await _readDatabasePassword();

    if (password != null) {
      // Successful read — clear any prior transient-lock streak.
      await _resetKeychainLockedBootCount();
      await _recordWitness(password);
      return password;
    }

    if (!allowCreate) {
      throw PlatformException(
        code: 'KeychainLocked',
        message:
            'Keychain returned null for the database password in a background '
            'isolate; only the main isolate may create or regenerate it.',
      );
    }

    // Null read. Decide whether to preserve the existing DB (transient lock)
    // or regenerate the password (first run / permanently inaccessible item).
    final presence = kIsWeb
        ? DatabasePresence.absent
        : await _databasePresence();
    if (presence == DatabasePresence.unknown) {
      Logs().w(
        '[startup-recovery] phase=keychain reason=storage_check_failed '
        'outcome=failed (cannot verify existing DB; refusing password regen)',
      );
      throw PlatformException(
        code: 'KeychainStorageCheckFailed',
        message:
            'Unable to inspect database directory; preserving existing '
            'storage instead of regenerating password.',
      );
    }
    final databaseExists = presence == DatabasePresence.exists;
    final consecutiveNullBoots = databaseExists
        ? await _incrementKeychainLockedBootCount()
        : 0;

    final outcome = decideKeychainOutcome(
      passwordPresent: false,
      databaseExists: databaseExists,
      consecutiveNullBoots: consecutiveNullBoots,
    );

    if (outcome == KeychainReadOutcome.retryLater) {
      // Before generating a new password, check if a database file already
      // exists on disk. If it does, a null read likely means the Keychain is
      // temporarily locked (iOS returns null instead of throwing) or the item
      // is missing while still within the safety budget. Preserve the DB and
      // retry on the next attempt.
      Logs().w(
        '[startup-recovery] phase=keychain reason=key_missing '
        'boot=$consecutiveNullBoots/$_maxKeychainLockedBoots outcome=retrying',
      );
      throw PlatformException(
        code: 'KeychainLocked',
        message:
            'Keychain returned null for existing database password. '
            'Device may not be fully unlocked yet.',
        details: 'key_missing_null',
      );
    }

    if (databaseExists) {
      // outcome == regenerate while a DB exists: the item has been null for
      // [_maxKeychainLockedBoots] consecutive launches. This is no longer a
      // plausible transient lock — treat it as permanently inaccessible (e.g.
      // the app was re-signed) and stop the restart loop by regenerating.
      Logs().e(
        'Keychain still null after $consecutiveNullBoots boots — treating the '
        'item as permanently inaccessible; regenerating password and letting '
        'the undecryptable DB be recreated from a fresh sync.',
      );
    }

    String? rekeyDirPath;
    if (databaseExists) {
      // LABA-3371 P0-2: ДО записи нового пароля снимаем проверенную резервную
      // копию БД+WAL и фиксируем долговечное состояние миграции. Если копия не
      // создана — регенерация запрещена.
      rekeyDirPath = await _databaseDirectoryPath();
      final backedUp = await backupDatabasesBeforeRekey(rekeyDirPath);
      if (!backedUp) {
        Logs().e(
          '[startup-recovery] phase=keychain reason=rekey_backup_failed '
          'outcome=failed (refusing password regeneration without verified backup)',
        );
        throw PlatformException(
          code: 'KeychainStorageCheckFailed',
          message:
              'Unable to back up existing database before password regeneration.',
        );
      }
      // Регенерация пароля при существующей БД необратима для локальных
      // E2EE-ключей: сообщаем в телеметрию до записи, а свидетель говорит,
      // был ли пароль на самом деле (сбой хранилища) или нет (первый запуск
      // после переноса данных).
      final witnessed = await _hasWitness();
      onEvent?.call(
        witnessed
            ? DbStorageEvent.passwordRegeneratedWitnessed
            : DbStorageEvent.passwordRegenerated,
      );
      final marked = await markDatabasesOrphaned(rekeyDirPath);
      if (!marked) {
        Logs().e(
          '[startup-recovery] phase=keychain reason=rekey_marker_failed '
          'outcome=failed (refusing password regeneration without durable marker)',
        );
        throw PlatformException(
          code: 'KeychainStorageCheckFailed',
          message:
              'Unable to persist database migration marker before password regeneration.',
        );
      }
    }

    // Truly first run, or permanently inaccessible Keychain — generate and
    // store a new password.
    final rng = Random.secure();
    final list = Uint8List(32);
    list.setAll(0, Iterable.generate(list.length, (i) => rng.nextInt(256)));
    final newPassword = base64UrlEncode(list);
    var writeSucceeded = false;
    var oldPasswordConfirmed = false;
    try {
      await _writeWithRetry(newPassword);
      writeSucceeded = true;

      // Verify the write succeeded.
      password = await flutterSecureStorage.read(key: _passwordStorageKey);
      if (password == null) throw MissingPluginException();
      // Запись молча не прошла и читается прежний пароль: базы живые, метить
      // их нельзя. Откатываем маркеры и повторяем на следующем запуске.
      if (password != newPassword) {
        oldPasswordConfirmed = true;
        throw PlatformException(code: 'KeychainWriteMismatch');
      }
    } catch (_) {
      // LABA-3371 NEW-P1-3: откатываем orphaned-маркеры ТОЛЬКО если запись
      // нового пароля точно не прошла или контрольное чтение подтвердило,
      // что в Keychain остался прежний пароль. При транзиентном сбое
      // контрольного чтения ПОСЛЕ успешной записи маркеры сохраняем!
      if (rekeyDirPath != null && (!writeSucceeded || oldPasswordConfirmed)) {
        await clearDatabasesOrphaned(rekeyDirPath);
      }
      rethrow;
    }

    if (useMacOsFirstUnlockMigration) {
      // Дублируем свежий пароль в `first_unlock`, чтобы последующие сны Мака
      // не упирались в `-25308`. Сбой записи в зеркало не срывает старт.
      try {
        await _writeWithRetry(
          newPassword,
          key: _macOsFirstUnlockPasswordKey,
          mOptions: macOsFirstUnlockOptions,
        );
      } catch (e, s) {
        Logs().w(
          'Unable to persist macOS first_unlock database password mirror',
          e,
          s,
        );
      }
    }

    // New password persisted — clear the streak so the next launch starts fresh.
    await _resetKeychainLockedBootCount();
    await _recordWitness(password);
  } on MissingPluginException catch (e) {
    // Platform doesn't support secure storage — preserve password if a DB
    // already exists or presence cannot be confirmed (LABA-3371 P1-2).
    final presence = kIsWeb
        ? DatabasePresence.absent
        : await _databasePresence();
    if (presence == DatabasePresence.absent) {
      flutterSecureStorage.delete(key: _passwordStorageKey).catchError((_) {});
    }
    Logs().w(
      'Database encryption is not supported on this platform '
      '(dbPresence=${presence.name})',
      e,
    );
    _sendNoEncryptionWarning(e);
  } on PlatformException catch (e, s) {
    // Temporary error (e.g. Keychain locked on iOS) — do NOT delete the DB or
    // password; rethrow so the caller can surface the error and let
    // initWithRestore recover the session on the next launch.
    Logs().w(
      'Temporary secure storage error, preserving DB and password',
      e,
      s,
    );
    rethrow;
  } catch (e, s) {
    // Unexpected error — rethrow so the caller can handle it.
    Logs().e('Unable to read database encryption key', e, s);
    rethrow;
  }

  return password;
}

/// Читает пароль БД с учётом macOS-миграции `unlocked` → `first_unlock`.
Future<String?> _readDatabasePassword() async {
  if (!useMacOsFirstUnlockMigration) {
    return _readWithRetry();
  }
  String? migrated;
  PlatformException? migratedError;
  try {
    migrated = await _readWithRetry(
      key: _macOsFirstUnlockPasswordKey,
      mOptions: macOsFirstUnlockOptions,
    );
  } on PlatformException catch (e) {
    if (isExplicitKeychainLockedOsError(e)) rethrow;
    migratedError = e;
    Logs().w(
      '[startup-recovery] phase=keychain stage=first_unlock '
      'osStatus=${extractKeychainOsStatus(e) ?? 'none'} '
      'fallback=legacy',
    );
  }
  if (migrated != null) return migrated;

  final legacy = await _readWithRetry(key: _passwordStorageKey);
  if (legacy != null) {
    // Бесшовно переносим существующий пароль в `first_unlock` при первом
    // удачном чтении на разблокированном Маке. Старый ключ сохраняем для
    // совместимости с откатом на старую сборку.
    try {
      await _writeWithRetry(
        legacy,
        key: _macOsFirstUnlockPasswordKey,
        mOptions: macOsFirstUnlockOptions,
      );
      final verified = await flutterSecureStorage.read(
        key: _macOsFirstUnlockPasswordKey,
        mOptions: macOsFirstUnlockOptions,
      );
      if (verified == legacy) {
        Logs().i('Migrated macOS database password to first_unlock keychain');
      } else if (verified != null) {
        Logs().w(
          '[startup-recovery] phase=keychain stage=first_unlock '
          'reason=mirror_mismatch (keeping verified legacy key)',
        );
      }
    } catch (e, s) {
      Logs().w('macOS database password first_unlock migration failed', e, s);
    }
    return legacy;
  }
  if (migratedError != null) throw migratedError;
  return null;
}

/// Read the database password with retries on [PlatformException].
Future<String?> _readWithRetry({
  String key = _passwordStorageKey,
  MacOsOptions? mOptions,
}) async {
  final stage = key == _macOsFirstUnlockPasswordKey ? 'first_unlock' : 'legacy';
  for (var attempt = 1; attempt <= _maxRetries; attempt++) {
    try {
      return await flutterSecureStorage.read(key: key, mOptions: mOptions);
    } on PlatformException catch (e) {
      final limit = isKeychainLockedError(e) ? _maxLockedRetries : _maxRetries;
      final osStatus = extractKeychainOsStatus(e);
      final kind = classifyKeychainError(e);
      Logs().w(
        'Secure storage read failed (stage=$stage attempt=$attempt/$limit '
        'kind=${kind.name} code=${e.code} osStatus=${osStatus ?? 'none'} '
        'locked=${isKeychainLockedError(e)})',
      );
      if (attempt < limit) {
        // Exponential backoff: 500ms, 1s, 2s, 4s, 8s (при -25308 — короткий
        // цикл ~500ms, чтобы повтор на разблокировке Мака не подвисал на 15с).
        await Future.delayed(
          Duration(milliseconds: 500 * (1 << (attempt - 1))),
        );
      } else {
        rethrow;
      }
    }
  }
  return null;
}

/// Write the database password with retries on [PlatformException].
Future<void> _writeWithRetry(
  String value, {
  String key = _passwordStorageKey,
  MacOsOptions? mOptions,
}) async {
  for (var attempt = 1; attempt <= _maxRetries; attempt++) {
    try {
      await flutterSecureStorage.write(
        key: key,
        value: value,
        mOptions: mOptions,
      );
      return;
    } on PlatformException catch (e, s) {
      Logs().w(
        'Secure storage write attempt $attempt/$_maxRetries failed',
        e,
        s,
      );
      if (attempt < _maxRetries) {
        await Future.delayed(
          Duration(milliseconds: 500 * (1 << (attempt - 1))),
        );
      } else {
        rethrow;
      }
    }
  }
}

/// Засчитывается не больше одного «запуска с null» за процесс: экран повтора
/// (LABA-3005) перезапускает старт внутри процесса, и без этого за полчаса
/// повторов пароль базы был бы пересоздан, а E2EE-ключи потеряны.
bool _lockedBootCounted = false;

@visibleForTesting
void resetLockedBootCountedForTest() => _lockedBootCounted = false;

/// На macOS null-чтение — это `errSecItemNotFound`: элемент пропал или
/// недоступен новой подписи. Настоящая блокировка Мака приходит ошибкой
/// `-25308` и до счётчика не доходит. Лизу на Маке не перезапускают сутками,
/// поэтому там повторы внутри процесса засчитываются (с тем же разносом
/// ≥10 минут). Иначе экран сбоя держался 3 дня до неизбежного пересоздания
/// (GlitchTip #2416/#2425, 18–21.12, сборка 3835).
@visibleForTesting
bool countInProcessLockedRetries = PlatformInfos.isMacOS;

/// Persist and return the consecutive count of launches where the Keychain
/// returned null while a DB existed. Stored in SharedPreferences (a plist,
/// not the Keychain) so it stays readable even when the Keychain does not.
Future<int> _incrementKeychainLockedBootCount() async {
  try {
    final prefs = await SharedPreferences.getInstance();
    final current = prefs.getInt(_keychainLockedBootCountKey) ?? 0;
    if (_lockedBootCounted && !countInProcessLockedRetries) {
      return current < 1 ? 1 : current;
    }
    _lockedBootCounted = true;
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final next = nextLaunchCount(
      current: current,
      lastMs: prefs.getInt(_keychainLockedLastBootKey),
      nowMs: nowMs,
    );
    if (next != current) {
      await prefs.setInt(_keychainLockedBootCountKey, next);
      await prefs.setInt(_keychainLockedLastBootKey, nowMs);
    }
    return next < 1 ? 1 : next;
  } catch (_) {
    // Cannot persist the counter — fail safe toward preserving the DB.
    return 1;
  }
}

Future<void> _resetKeychainLockedBootCount() async {
  try {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_keychainLockedBootCountKey);
    await prefs.remove(_keychainLockedLastBootKey);
  } catch (_) {}
}

/// Куда пишется свидетель — тот же каталог, что и у файлов БД.
Future<String> _databaseDirectoryPath() async =>
    (PlatformInfos.isIOS || PlatformInfos.isMacOS
            ? await getLibraryDirectory()
            : await getApplicationSupportDirectory())
        .path;

Future<void> _recordWitness(String password) async {
  if (kIsWeb) return;
  try {
    await recordPasswordWitness(await _databaseDirectoryPath(), password);
  } catch (_) {}
}

Future<bool> _hasWitness() async {
  if (kIsWeb) return false;
  try {
    return await passwordWitnessExists(await _databaseDirectoryPath());
  } catch (_) {
    return false;
  }
}

/// Переопределение проверки наличия БД для детерминированных host-тестов.
@visibleForTesting
Future<DatabasePresence> Function()? databasePresenceOverride;

/// Check if any .sqlite database file exists on disk (returning user),
/// distinguishing an empty directory ([DatabasePresence.absent]) from a
/// directory read failure ([DatabasePresence.unknown]).
Future<DatabasePresence> _databasePresence() async {
  final override = databasePresenceOverride;
  if (override != null) return override();
  try {
    final databaseDirectory = await _databaseDirectoryPath();
    final dir = Directory(databaseDirectory);
    if (!await dir.exists()) return DatabasePresence.absent;
    final hasSqlite = await dir.list().any(
      (entity) => entity.path.endsWith('.sqlite'),
    );
    return hasSqlite ? DatabasePresence.exists : DatabasePresence.absent;
  } catch (e) {
    Logs().w('Unable to inspect database directory: ${e.runtimeType}');
    return DatabasePresence.unknown;
  }
}

/// Формат страниц SQLCipher, которым записаны базы всех сборок Liza.
const sqlCipherCompatibility = 4;

/// Ключ SQLCipher со страховками (С2: SQLCipher собирает sqlite3 3.x).
///
/// Формат закреплён на 4.x: будущий SQLCipher с другими умолчаниями не должен
/// молча открывать базу иначе. По документации SQLCipher `cipher_compatibility`
/// ставится после ключа и до первого чтения; `cipher_default_compatibility`
/// до ключа — то же умолчание для соединения, которое создаёт ключ (и для
/// `ATTACH … KEY` при шифровании старой открытой базы). `cipher_version`
/// пуст — загружен обычный sqlite: SDK бросает до ключа, мы перепроверяем
/// после — база не открывается (fail-closed, файл не трогается).
Future<void> applyLizaPragmaKey(
  SQfLiteEncryptionHelper helper,
  Database db,
) async {
  await db.rawQuery(
    'PRAGMA cipher_default_compatibility = $sqlCipherCompatibility',
  );
  await helper.applyPragmaKey(db);
  await db.rawQuery('PRAGMA cipher_compatibility = $sqlCipherCompatibility');
  final version = await db.rawQuery('PRAGMA cipher_version');
  final value = version.isEmpty ? null : version.first.values.first;
  if (value == null || '$value'.isEmpty) {
    throw StateError(
      'SQLCipher library is not available after PRAGMA key, '
      'refusing to open the database',
    );
  }
}

void _sendNoEncryptionWarning(Object exception) async {
  final isStored = AppSettings.noEncryptionWarningShown.value;

  if (isStored == true) return;

  final l10n = await lookupL10n(PlatformDispatcher.instance.locale);
  ClientManager.sendInitNotification(
    l10n.noDatabaseEncryption,
    l10n.noDatabaseEncryption,
  );

  await AppSettings.noEncryptionWarningShown.setItem(true);
}

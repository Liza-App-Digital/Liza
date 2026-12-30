// Регрессионные тесты для LABA-3371:
// Mac. Восстановление запуска после сна и различение блокировки связки ключей
// (-25308) от отсутствия пароля / ошибки проверки БД.

import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/utils/keychain_locked.dart';
import 'package:liza/utils/matrix_sdk_extensions/flutter_matrix_dart_sdk_database/cipher.dart';
import 'package:liza/utils/matrix_sdk_extensions/flutter_matrix_dart_sdk_database/db_file_guard.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('LABA-3371: классификация ошибок Keychain', () {
    test('находит OSStatus -25308 в code, message и details', () {
      final inCode = PlatformException(code: '-25308', message: 'err');
      final inMessage = PlatformException(
        code: 'Unexpected security result code',
        message: 'Code: -25308, Message: User interaction is not allowed.',
      );
      final inDetailsString = PlatformException(
        code: 'SecurityError',
        message: 'failed',
        details: 'OSStatus=-25308 errSecInteractionNotAllowed',
      );
      final inDetailsMap = PlatformException(
        code: 'SecurityError',
        message: 'failed',
        details: {'osStatus': -25308},
      );

      for (final err in [inCode, inMessage, inDetailsString, inDetailsMap]) {
        expect(extractKeychainOsStatus(err), '-25308');
        expect(isExplicitKeychainLockedOsError(err), isTrue);
        expect(classifyKeychainError(err), KeychainErrorKind.locked);
        expect(isKeychainLockedError(err), isTrue);
      }
    });

    test('отличает missingKey (key_missing_null) от блокировки и storageCheckFailed', () {
      final missing = PlatformException(
        code: 'KeychainLocked',
        message: 'Key absent while DB exists',
        details: 'key_missing_null',
      );
      expect(classifyKeychainError(missing), KeychainErrorKind.missingKey);
      // Обратная совместимость: isKeychainLockedError остаётся true для безопасного retry.
      expect(isKeychainLockedError(missing), isTrue);
      expect(isExplicitKeychainLockedOsError(missing), isFalse);

      final checkFailed = PlatformException(
        code: 'KeychainStorageCheckFailed',
        message: 'Cannot stat DB directory',
      );
      expect(
        classifyKeychainError(checkFailed),
        KeychainErrorKind.storageCheckFailed,
      );
      expect(isKeychainLockedError(checkFailed), isFalse);

      final other = PlatformException(
        code: 'Unexpected security result code',
        message: 'Code: -34018, Missing entitlement',
      );
      expect(extractKeychainOsStatus(other), '-34018');
      expect(classifyKeychainError(other), KeychainErrorKind.storageError);
      expect(isExplicitKeychainLockedOsError(other), isFalse);
      expect(isKeychainLockedError(other), isFalse);
    });
  });

  group('LABA-3371: fail-closed защита пароля БД', () {
    setUp(() {
      FlutterSecureStorage.setMockInitialValues({});
      SharedPreferences.setMockInitialValues({});
      resetLockedBootCountedForTest();
      databasePresenceOverride = null;
    });

    tearDown(() {
      databasePresenceOverride = null;
    });

    test('DatabasePresence.unknown запрещает регенерацию пароля', () async {
      databasePresenceOverride = () async => DatabasePresence.unknown;

      await expectLater(
        getDatabaseCipher(),
        throwsA(
          isA<PlatformException>().having(
            (e) => e.code,
            'code',
            'KeychainStorageCheckFailed',
          ),
        ),
      );
      // В хранилище ничего не должно было записаться.
      const storage = FlutterSecureStorage();
      expect(await storage.read(key: 'database_password'), isNull);
    });

    test('DatabasePresence.exists + null в Keychain кидает missingKey без перезаписи', () async {
      databasePresenceOverride = () async => DatabasePresence.exists;

      await expectLater(
        getDatabaseCipher(),
        throwsA(
          isA<PlatformException>()
              .having((e) => e.code, 'code', 'KeychainLocked')
              .having((e) => e.details, 'details', 'key_missing_null'),
        ),
      );
      const storage = FlutterSecureStorage();
      expect(await storage.read(key: 'database_password'), isNull);
    });
  });

  group('LABA-3371: SQLite error 26 и защита БД при отказе rename', () {
    test('isNotADatabaseError распознаёт числовой SQLITE_NOTADB (26)', () {
      expect(
        isNotADatabaseError(
          Exception('SqliteException(26): file is not a database'),
        ),
        isTrue,
      );
      expect(isNotADatabaseError(Exception('sqlite_error: 26')), isTrue);
      expect(isNotADatabaseError(Exception('result code: 26')), isTrue);
      expect(
        isNotADatabaseError(Exception('SqliteException(5): database is locked')),
        isFalse,
      );
    });

    test('quarantineDatabaseFiles(allowDeleteFallback: false) сохраняет БД и WAL при отказе rename', () async {
      final tmp = await Directory.systemTemp.createTemp('laba3371_guard');
      try {
        final dbPath = p.join(tmp.path, 'liza.sqlite');
        final walPath = '$dbPath-wal';
        await File(dbPath).writeAsBytes([1, 2, 3, 4]);
        await File(walPath).writeAsBytes([5, 6, 7, 8]);

        final events = <DbStorageEvent>[];
        final freed = await quarantineDatabaseFiles(
          dbPath,
          now: () => DateTime.utc(2026, 12, 29, 10, 0, 0),
          rename: (_, _) async =>
              throw const FileSystemException('simulated rename failure'),
          onEvent: events.add,
          allowDeleteFallback: false,
        );

        expect(freed, isFalse);
        expect(events, isNot(contains(DbStorageEvent.renameFallbackDelete)));
        expect(await File(dbPath).exists(), isTrue);
        expect(await File(walPath).exists(), isTrue);
        expect(await File(dbPath).readAsBytes(), [1, 2, 3, 4]);
        expect(await File(walPath).readAsBytes(), [5, 6, 7, 8]);
      } finally {
        await tmp.delete(recursive: true);
      }
    });

    test('P0-1: при частичном переносе WAL и отказе rename основного .sqlite выполняется откат WAL обратно', () async {
      final tmp = await Directory.systemTemp.createTemp('laba3371_rollback');
      try {
        final dbPath = p.join(tmp.path, 'liza.sqlite');
        final walPath = '$dbPath-wal';
        await File(dbPath).writeAsBytes([10, 20, 30]);
        await File(walPath).writeAsBytes([40, 50, 60]);

        final freed = await quarantineDatabaseFiles(
          dbPath,
          now: () => DateTime.utc(2026, 12, 29, 10, 0, 0),
          rename: (from, to) async {
            if (from == dbPath) {
              throw const FileSystemException('main db locked');
            }
            await File(from).rename(to);
          },
          allowDeleteFallback: false,
        );

        expect(freed, isFalse);
        // Оба файла обязаны остаться на исходных путях в едином комплекте.
        expect(await File(dbPath).exists(), isTrue);
        expect(await File(walPath).exists(), isTrue);
        expect(await File(walPath).readAsBytes(), [40, 50, 60]);
      } finally {
        await tmp.delete(recursive: true);
      }
    });

    test('P0-2: backupDatabasesBeforeRekey сохраняет проверенную копию БД+WAL до регенерации', () async {
      final tmp = await Directory.systemTemp.createTemp('laba3371_backup');
      try {
        final dbPath = p.join(tmp.path, 'Liza-1.sqlite');
        final walPath = '$dbPath-wal';
        await File(dbPath).writeAsBytes([1, 2, 3, 4, 5]);
        await File(walPath).writeAsBytes([6, 7, 8]);

        final ok = await backupDatabasesBeforeRekey(
          tmp.path,
          now: () => DateTime.utc(2026, 12, 29, 11, 22, 33),
        );
        expect(ok, isTrue);
        final backupMain = File('$dbPath${rekeyBackupMarker}20261229T112233');
        final backupWal = File('$dbPath${rekeyBackupMarker}20261229T112233-wal');
        expect(await backupMain.readAsBytes(), [1, 2, 3, 4, 5]);
        expect(await backupWal.readAsBytes(), [6, 7, 8]);
        // NEW-P0-2: deleteSchemaBackups НЕ должна удалять резервную копию регенерации!
        await deleteSchemaBackups(dbPath);
        expect(await backupMain.exists(), isTrue);
        expect(await backupWal.exists(), isTrue);
        // Несуществующий каталог → false (регенерация запрещена).
        expect(
          await backupDatabasesBeforeRekey(p.join(tmp.path, 'missing')),
          isFalse,
        );
      } finally {
        await tmp.delete(recursive: true);
      }
    });
  });
}

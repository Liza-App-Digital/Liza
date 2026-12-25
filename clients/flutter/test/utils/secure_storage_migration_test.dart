// Страж реестра регрессии: ledger:RL-secure-storage-migration (см. tests/registry/).
//
// flutter_secure_storage 9.2.4 → 10.3.4: пароль БД не должен теряться. Тест идёт
// через НАСТОЯЩИЙ getDatabaseCipher и настоящий FlutterSecureStorage; подменён
// только платформенный канал (как у плагина на любой ОС) и каталог данных.

import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/utils/matrix_sdk_extensions/flutter_matrix_dart_sdk_database/cipher.dart';
import 'package:liza/utils/matrix_sdk_extensions/flutter_matrix_dart_sdk_database/db_file_guard.dart';
import 'package:liza/utils/matrix_sdk_extensions/flutter_matrix_dart_sdk_database/password_witness.dart';

const _storageChannel = MethodChannel(
  'plugins.it_nomads.com/flutter_secure_storage',
);
const _pathChannel = MethodChannel('plugins.flutter.io/path_provider');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory dir;
  late Map<String, String> keychain;
  late List<MethodCall> calls;
  late List<DbStorageEvent> events;

  setUp(() async {
    resetLockedBootCountedForTest();
    dir = await Directory.systemTemp.createTemp('secure-storage-migration');
    keychain = {};
    calls = [];
    events = [];
    SharedPreferences.setMockInitialValues({});
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_storageChannel, (call) async {
          calls.add(call);
          final key = (call.arguments as Map)['key'] as String?;
          switch (call.method) {
            case 'read':
              return keychain[key];
            case 'write':
              keychain[key!] = (call.arguments as Map)['value'] as String;
              return null;
            case 'delete':
              keychain.remove(key);
              return null;
          }
          return null;
        });
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_pathChannel, (call) async => dir.path);
  });

  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      ..setMockMethodCallHandler(_storageChannel, null)
      ..setMockMethodCallHandler(_pathChannel, null);
    await dir.delete(recursive: true);
  });

  Future<void> createDatabaseFile() =>
      File('${dir.path}/liza.sqlite').writeAsString('x');

  /// Следующий запуск приложения, позже разноса: новый процесс и старая отметка.
  Future<void> aged() async {
    resetLockedBootCountedForTest();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(
      'keychain_locked_last_boot_ms',
      DateTime.now()
          .subtract(launchCountMinGap + const Duration(minutes: 1))
          .millisecondsSinceEpoch,
    );
  }

  group('опции хранилища [ledger:RL-secure-storage-migration]', () {
    // AC:RL-secure-storage-migration/4
    // AC:RL-secure-storage-migration/6
    test(
      'AC-4/6: Android — resetOnError выключен, шифры формата 9.x',
      () async {
        keychain['database_password'] = 'pw';
        await getDatabaseCipher();
        final read = calls.firstWhere((c) => c.method == 'read');
        final options = Map<String, String>.from(
          (read.arguments as Map)['options'] as Map,
        );
        expect(options['resetOnError'], 'false');
        expect(options['migrateOnAlgorithmChange'], 'true');
        expect(options['encryptedSharedPreferences'], 'false');
        expect(options['keyCipherAlgorithm'], 'RSA_ECB_PKCS1Padding');
        expect(options['storageCipherAlgorithm'], 'AES_CBC_PKCS7Padding');
      },
    );

    // AC:RL-secure-storage-migration/6
    test('AC-6: в lib ровно одно создание FlutterSecureStorage(', () {
      final hits = <String>[];
      for (final f in Directory('lib').listSync(recursive: true)) {
        if (f is! File || !f.path.endsWith('.dart')) continue;
        if (RegExp(r'FlutterSecureStorage\(').hasMatch(f.readAsStringSync())) {
          hits.add(f.path);
        }
      }
      expect(hits, ['lib/utils/secure_storage.dart']);
    });
  });

  group('счётчик запусков с разносом [AC-5, AC-8]', () {
    // AC:RL-secure-storage-migration/5
    test('внутри разноса счёт стоит, за разносом растёт', () {
      const gap = launchCountMinGap;
      expect(nextLaunchCount(current: 0, lastMs: null, nowMs: 0), 1);
      expect(nextLaunchCount(current: 1, lastMs: null, nowMs: 5), 2);
      expect(nextLaunchCount(current: 1, lastMs: 0, nowMs: 1000), 1);
      expect(
        nextLaunchCount(current: 1, lastMs: 0, nowMs: gap.inMilliseconds - 1),
        1,
      );
      expect(
        nextLaunchCount(current: 1, lastMs: 0, nowMs: gap.inMilliseconds),
        2,
      );
    });
  });

  group('свидетель пароля', () {
    test(
      'не содержит пароль, не перезаписывается, видит смену пароля',
      () async {
        expect(await passwordWitnessExists(dir.path), isFalse);
        await recordPasswordWitness(dir.path, 's3cret-password');
        expect(await passwordWitnessExists(dir.path), isTrue);
        final file = File('${dir.path}/$passwordWitnessFileName');
        final first = await file.readAsString();
        expect(first, isNot(contains('s3cret')));
        final parts = first.split(':');
        expect(parts[1], passwordWitnessHash('s3cret-password', parts[0]));

        await recordPasswordWitness(dir.path, 's3cret-password');
        expect(await file.readAsString(), first);

        await recordPasswordWitness(dir.path, 'other');
        expect(await file.readAsString(), isNot(first));
        expect(File('${file.path}.tmp').existsSync(), isFalse);
      },
    );

    test('не бросает на недоступном каталоге', () async {
      await recordPasswordWitness('/nonexistent-dir/x/y', 'pw');
      expect(await passwordWitnessExists('/nonexistent-dir/x/y'), isFalse);
    });
  });

  group('политика пароля БД после апгрейда плагина', () {
    test(
      'прочитанный пароль записывает свидетеля и не пишет в хранилище',
      () async {
        // На macOS при наличии только старого ключа `database_password`
        // выполняется разовая бесшовная миграция в `first_unlock`; если же
        // целевой ключ уже присутствует (или на других платформах), повторной
        // записи в хранилище нет.
        keychain['database_password'] = 'pw';
        if (useMacOsFirstUnlockMigration) {
          keychain['database_password_after_first_unlock'] = 'pw';
        }
        expect(await getDatabaseCipher(), 'pw');
        expect(await passwordWitnessExists(dir.path), isTrue);
        expect(calls.where((c) => c.method == 'write'), isEmpty);
      },
    );

    // AC:RL-secure-storage-migration/5
    test(
      'AC-5: фоновый изолят при null не создаёт пароль и не наращивает счётчик',
      () async {
        await createDatabaseFile();
        for (var i = 0; i < 6; i++) {
          await expectLater(
            getDatabaseCipher(allowCreate: false, onEvent: events.add),
            throwsA(isA<PlatformException>()),
          );
          await aged();
        }
        expect(calls.where((c) => c.method == 'write'), isEmpty);
        expect(keychain, isEmpty);
        expect(events, isEmpty);
        final prefs = await SharedPreferences.getInstance();
        expect(prefs.getInt('keychain_locked_boot_count'), isNull);
      },
    );

    test(
      'AC-5: быстрые запуски внутри разноса не доводят до регенерации',
      () async {
        await createDatabaseFile();
        for (var i = 0; i < 8; i++) {
          resetLockedBootCountedForTest();
          await expectLater(
            getDatabaseCipher(onEvent: events.add),
            throwsA(isA<PlatformException>()),
          );
        }
        expect(calls.where((c) => c.method == 'write'), isEmpty);
        expect(keychain, isEmpty);
        expect(events, isEmpty);
      },
    );

    test(
      'AC-5: три разнесённых null-чтения — регенерация и событие без свидетеля',
      () async {
        await createDatabaseFile();
        for (var i = 0; i < 2; i++) {
          await expectLater(
            getDatabaseCipher(onEvent: events.add),
            throwsA(isA<PlatformException>()),
          );
          await aged();
        }
        expect(events, isEmpty, reason: 'до порога события нет');
        final fresh = await getDatabaseCipher(onEvent: events.add);
        expect(fresh, isNotNull);
        expect(keychain['database_password'], fresh);
        expect(events, [DbStorageEvent.passwordRegenerated]);
      },
    );

    // AC:RL-secure-storage-migration/5
    test('AC-5: при свидетеле событие громче — пароль БЫЛ', () async {
      await createDatabaseFile();
      await recordPasswordWitness(dir.path, 'old-password');
      for (var i = 0; i < 2; i++) {
        await expectLater(
          getDatabaseCipher(onEvent: events.add),
          throwsA(isA<PlatformException>()),
        );
        await aged();
      }
      await getDatabaseCipher(onEvent: events.add);
      expect(events, [DbStorageEvent.passwordRegeneratedWitnessed]);
    });

    test('первый запуск без БД — пароль создаётся без тревоги', () async {
      final pw = await getDatabaseCipher(onEvent: events.add);
      expect(pw, isNotNull);
      expect(keychain['database_password'], pw);
      expect(events, isEmpty);
    });
  });
}

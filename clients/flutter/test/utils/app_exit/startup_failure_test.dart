// ledger:RL-startup-never-silent-exit — сбой старта не закрывает приложение
// (LABA-3005).
// ignore_for_file: depend_on_referenced_packages
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/pages/init_error/startup_failure_app.dart';
import 'package:liza/utils/client_manager.dart';
import 'package:liza/utils/keychain_locked.dart';
import 'package:liza/utils/matrix_sdk_extensions/flutter_matrix_dart_sdk_database/cipher.dart';
import 'package:liza/utils/matrix_sdk_extensions/flutter_matrix_dart_sdk_database/db_file_guard.dart';
import 'package:liza/utils/screen_lock_state.dart';
import 'package:liza/utils/startup_gate.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.path);
  final String path;
  @override
  Future<String?> getLibraryPath() async => path;
  @override
  Future<String?> getApplicationSupportPath() async => path;
}

final isKeychainLocked = predicate<Object>(
  isKeychainLockedError,
  'KeychainLocked',
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // AC:RL-startup-never-silent-exit/1
  test('повторы внутри процесса не приближают пересоздание пароля', () async {
    final dir = Directory.systemTemp.createTempSync('keychain');
    addTearDown(() => dir.deleteSync(recursive: true));
    File('${dir.path}/liza.sqlite').writeAsStringSync('x');
    PathProviderPlatform.instance = _Paths(dir.path);
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues({});
    resetLockedBootCountedForTest();
    // iOS: null до первой разблокировки — транзиентно, повторы не считаем.
    countInProcessLockedRetries = false;
    addTearDown(() => countInProcessLockedRetries = false);
    final prefs = await SharedPreferences.getInstance();

    for (var i = 0; i < 6; i++) {
      // «Прошло больше 10 минут» с прошлого засчитанного раза.
      await prefs.setInt('keychain_locked_last_boot_ms', 0);
      await expectLater(getDatabaseCipher(), throwsA(anything));
    }
    expect(prefs.getInt('keychain_locked_boot_count'), 1);
    expect(
      await const FlutterSecureStorage().read(key: 'database_password'),
      isNull,
    );
  });

  // AC:RL-startup-never-silent-exit/10
  test(
    'macOS: null-чтение при открытой Лизе пересоздаёт пароль за 3 повтора '
    'с разносом ≥10 мин, без перезапуска; чаще 10 мин — не считается',
    () async {
      final dir = Directory.systemTemp.createTempSync('keychain');
      addTearDown(() => dir.deleteSync(recursive: true));
      File('${dir.path}/liza.sqlite').writeAsStringSync('x');
      PathProviderPlatform.instance = _Paths(dir.path);
      FlutterSecureStorage.setMockInitialValues({});
      SharedPreferences.setMockInitialValues({});
      resetLockedBootCountedForTest();
      countInProcessLockedRetries = true;
      addTearDown(() => countInProcessLockedRetries = false);
      final prefs = await SharedPreferences.getInstance();
      const storage = FlutterSecureStorage();

      // Первый сбой и пять быстрых повторов (каждые 10 с) — счёт 1.
      for (var i = 0; i < 6; i++) {
        await expectLater(getDatabaseCipher(), throwsA(isKeychainLocked));
      }
      expect(prefs.getInt('keychain_locked_boot_count'), 1);
      expect(await storage.read(key: 'database_password'), isNull);

      // Прошло >10 минут — второй засчитанный, пароль всё ещё не трогаем.
      await prefs.setInt('keychain_locked_last_boot_ms', 0);
      await expectLater(getDatabaseCipher(), throwsA(isKeychainLocked));
      expect(prefs.getInt('keychain_locked_boot_count'), 2);
      expect(await storage.read(key: 'database_password'), isNull);

      // Ещё >10 минут — третий: петля разорвана в том же процессе.
      await prefs.setInt('keychain_locked_last_boot_ms', 0);
      final events = <DbStorageEvent>[];
      final password = await getDatabaseCipher(onEvent: events.add);
      expect(password, isNotNull);
      expect(await storage.read(key: 'database_password'), password);
      expect(prefs.getInt('keychain_locked_boot_count'), isNull);
      expect(events, [DbStorageEvent.passwordRegenerated]);
    },
  );

  // AC:RL-startup-never-silent-exit/2
  test(
    'пока старт идёт, повтор не запускает второй; после успеха — никогда',
    () async {
      var boots = 0;
      var fail = true;
      final gate = Completer<void>();
      final runner = StartupRunner(() async {
        boots++;
        await gate.future;
        if (fail) throw StateError('db');
      });
      final first = runner.run();
      final second = runner.run();
      expect(boots, 1);
      gate.complete();
      await expectLater(first, throwsStateError);
      await expectLater(second, throwsStateError);
      fail = false;
      await runner.run();
      await runner.run();
      expect(boots, 2);
    },
  );

  // AC:RL-startup-never-silent-exit/3
  testWidgets('экран с «Повторить»: по кнопке и при возврате, без таймера', (
    tester,
  ) async {
    var retries = 0;
    await tester.pumpWidget(
      StartupFailureApp(
        locale: const Locale('ru'),
        onRetry: () async {
          retries++;
          throw StateError('still broken');
        },
      ),
    );
    await tester.pumpAndSettle();
    await tester.pump(const Duration(minutes: 30));
    expect(retries, 0);

    await tester.tap(find.text('Повторить'));
    await tester.pumpAndSettle();
    expect(retries, 1);

    for (final state in [
      AppLifecycleState.inactive,
      AppLifecycleState.resumed,
    ]) {
      tester.binding.handleAppLifecycleStateChanged(state);
    }
    await tester.pumpAndSettle();
    expect(retries, 2);
    expect(find.text('Повторить'), findsOneWidget);
    // Неудавшийся повтор — подсказка про перезапуск.
    expect(find.textContaining('через 10 минут'), findsOneWidget);
  });

  // AC:RL-startup-never-silent-exit/5
  test('посторонняя ошибка не поднимает экран и не метит запуск', () async {
    final log = <String>[];
    final gate = StartupGate(
      markFailed: () => log.add('failed'),
      markRunning: () async => log.add('running'),
      showFailure: () => log.add('screen'),
      showSlow: () => log.add('slow'),
      report: (e, s, {required fatal}) => log.add('report:$fatal'),
    );
    gate.strayError(StateError('preview'), null);
    expect(log, ['report:false']);

    log.clear();
    gate.bootFailure(StateError('db'), null);
    expect(log, ['report:true', 'failed', 'screen']);

    // AC:RL-startup-never-silent-exit/6 — после открытия интерфейса экран
    // сбоя не поднимается (в том числе после фонового старта Android).
    await gate.guiShown();
    log.clear();
    gate
      ..bootFailure(StateError('late'), null)
      ..slowBoot(waitingForActivity: false);
    expect(log, ['report:false']);
  });

  // AC:RL-startup-never-silent-exit/7
  test('долгий старт: ожидание только когда интерфейса ждут', () {
    var slow = 0;
    final gate = StartupGate(
      markFailed: () {},
      markRunning: () async {},
      showFailure: () {},
      showSlow: () => slow++,
      report: (e, s, {required fatal}) {},
    );
    gate.slowBoot(waitingForActivity: true);
    expect(slow, 0);
    gate.slowBoot(waitingForActivity: false);
    expect(slow, 1);
  });

  testWidgets('экран долгого старта без кнопки', (tester) async {
    // AC:RL-startup-never-silent-exit/8
    await tester.pumpWidget(
      const StartupFailureApp.waiting(locale: Locale('ru')),
    );
    await tester.pump(const Duration(seconds: 1));
    expect(find.byType(FilledButton), findsNothing);
    expect(find.textContaining('больше времени'), findsOneWidget);
  });

  testWidgets('зависший повтор: подсказка через 30 с', (tester) async {
    // AC:RL-startup-never-silent-exit/8
    final never = Completer<void>();
    await tester.pumpWidget(
      StartupFailureApp(
        locale: const Locale('ru'),
        onRetry: () => never.future,
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Повторить'));
    await tester.pump(const Duration(seconds: 29));
    expect(find.textContaining('через 10 минут'), findsNothing);
    await tester.pump(const Duration(seconds: 2));
    expect(find.textContaining('через 10 минут'), findsOneWidget);
  });

  // AC:RL-startup-never-silent-exit/9
  group('заблокированный Keychain (Мак после сна)', () {
    final locked = PlatformException(
      code: 'Unexpected security result code',
      message: 'Code: -25308, Message: User interaction is not allowed.',
    );

    tearDown(() => ClientManager.initializationError = null);

    test('распознаётся -25308 и KeychainLocked, чужие ошибки — нет', () {
      expect(isKeychainLockedError(locked), isTrue);
      expect(
        isKeychainLockedError(PlatformException(code: 'KeychainLocked')),
        isTrue,
      );
      expect(isKeychainLockedError(StateError('db')), isFalse);
      expect(
        isKeychainLockedError(PlatformException(code: 'other', message: 'x')),
        isFalse,
      );
    });

    testWidgets('после разблокировки старт идёт сам, без нажатия', (
      tester,
    ) async {
      ClientManager.initializationError = locked;
      var retries = 0;
      await tester.pumpWidget(
        StartupFailureApp(
          locale: const Locale('ru'),
          onRetry: () async {
            retries++;
            if (retries < 3) throw locked;
          },
        ),
      );
      await tester.pump(const Duration(seconds: 9));
      expect(retries, 0);
      await tester.pump(const Duration(seconds: 2));
      await tester.pump();
      expect(retries, 1);
      await tester.pump(const Duration(seconds: 11));
      await tester.pump();
      expect(retries, 2);
      await tester.pump(const Duration(seconds: 11));
      await tester.pump();
      expect(retries, 3);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('другая ошибка — по-прежнему без таймера', (tester) async {
      ClientManager.initializationError = StateError('db');
      var retries = 0;
      await tester.pumpWidget(
        StartupFailureApp(
          locale: const Locale('ru'),
          onRetry: () async => retries++,
        ),
      );
      await tester.pump(const Duration(minutes: 5));
      expect(retries, 0);
    });

    // AC:RL-startup-never-silent-exit/11
    test('macOS: существующий пароль мигрируется в first_unlock и сохраняет старый ключ', () async {
      final dir = Directory.systemTemp.createTempSync('keychain-migrate');
      addTearDown(() => dir.deleteSync(recursive: true));
      PathProviderPlatform.instance = _Paths(dir.path);
      FlutterSecureStorage.setMockInitialValues({
        'database_password': 'legacy-secret-pw',
      });
      SharedPreferences.setMockInitialValues({});
      resetLockedBootCountedForTest();
      final prev = useMacOsFirstUnlockMigration;
      useMacOsFirstUnlockMigration = true;
      addTearDown(() => useMacOsFirstUnlockMigration = prev);

      final pw1 = await getDatabaseCipher();
      expect(pw1, 'legacy-secret-pw');
      const storage = FlutterSecureStorage();
      expect(
        await storage.read(key: 'database_password_after_first_unlock'),
        'legacy-secret-pw',
      );
      expect(await storage.read(key: 'database_password'), 'legacy-secret-pw');
    });

    // AC:RL-startup-never-silent-exit/12
    testWidgets(
      'macOS -25308: не сдаётся после 30 минут сна, мгновенно повторяет на '
      'разблокировке/пробуждении и не показывает ложную подсказку во сне',
      (tester) async {
        ScreenLockState.reset();
        ScreenLockState.update(true);
        ClientManager.initializationError = locked;
        var retries = 0;
        await tester.pumpWidget(
          StartupFailureApp(
            locale: const Locale('ru'),
            onRetry: () async {
              retries++;
              if (ScreenLockState.isLocked) throw locked;
            },
          ),
        );
        // Спустя 35 минут (дольше старого 30-минутного потолка) автоповтор жив,
        // а пугающая подсказка «через 10 минут» во сне не закрепляется.
        await tester.pump(const Duration(minutes: 35));
        await tester.pump();
        final beforeWake = retries;
        expect(beforeWake, greaterThan(18));
        expect(find.textContaining('через 10 минут'), findsNothing);

        // Пробуждение/разблокировка экрана сразу триггерит повтор.
        ScreenLockState.update(false);
        await tester.pump();
        expect(retries, beforeWake + 1);

        // Повторный wake тоже триггерит.
        ScreenLockState.notifyWake();
        await tester.pump();
        expect(retries, beforeWake + 2);
        await tester.pumpWidget(const SizedBox());
        ScreenLockState.reset();
      },
    );
  });
}

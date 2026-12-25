// ledger:RL-ios-orphan-keyboard
import 'dart:io';

import 'package:flutter/material.dart';

import 'package:flutter_test/flutter_test.dart';

import 'package:liza/utils/journey.dart';
import 'package:liza/utils/media_qoe_session.dart';
import 'package:liza/utils/orphan_keyboard_guard.dart';

class _Sink implements MediaQoeSink {
  final events = <Map<String, Object?>>[];
  @override
  void finished(Map<String, Object?> event) => events.add(event);
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

final _ios = TargetPlatformVariant.only(TargetPlatform.iOS);

void main() {
  late _Sink sink;
  late FocusNode focus;
  late TextEditingController text;

  setUp(() {
    sink = _Sink();
    Journey.sink = sink;
    Journey.resetForTest();
    focus = FocusNode();
    text = TextEditingController();
  });

  tearDown(() {
    OrphanKeyboardGuard.uninstallForTest();
    Journey.sink = null;
    focus.dispose();
    text.dispose();
  });

  List<Object?> outcomes() => [
    for (final e in sink.events)
      if (e['kind'] == 'keyboard_orphan') e['outcome'],
  ];

  void keyboard(WidgetTester tester, {required bool up}) =>
      tester.view.viewInsets = up
      ? const FakeViewPadding(bottom: 900)
      : FakeViewPadding.zero;

  List<String> commands(WidgetTester tester) => [
    for (final c in tester.testTextInput.log)
      if (c.method == 'TextInput.clearClient' || c.method == 'TextInput.hide')
        c.method,
  ];

  /// Экран с полем; [cover] — слой поверх приложения, как замок и окно mini App.
  Future<void> pumpApp(
    WidgetTester tester, {
    ValueNotifier<bool>? cover,
    bool readOnly = false,
    bool focused = true,
  }) async {
    addTearDown(tester.view.reset);
    OrphanKeyboardGuard.install();
    await tester.pumpWidget(
      MaterialApp(
        builder: (_, child) => Stack(
          fit: StackFit.expand,
          children: [
            child!,
            if (cover != null)
              ValueListenableBuilder(
                valueListenable: cover,
                builder: (_, on, _) => on
                    ? const ColoredBox(color: Colors.black)
                    : const SizedBox.shrink(),
              ),
          ],
        ),
        home: Scaffold(
          body: TextField(
            controller: text,
            focusNode: focus,
            maxLines: null,
            readOnly: readOnly,
          ),
        ),
      ),
    );
    if (!focused) return;
    focus.requestFocus();
    await tester.pump();
    keyboard(tester, up: true);
    await tester.pump();
  }

  Future<void> leave(WidgetTester tester) async {
    for (final s in [
      AppLifecycleState.inactive,
      AppLifecycleState.hidden,
      AppLifecycleState.paused,
    ]) {
      tester.binding.handleAppLifecycleStateChanged(s);
      await tester.pump(const Duration(milliseconds: 20));
    }
  }

  Future<void> comeBack(WidgetTester tester) async {
    for (final s in [
      AppLifecycleState.hidden,
      AppLifecycleState.inactive,
      AppLifecycleState.resumed,
    ]) {
      tester.binding.handleAppLifecycleStateChanged(s);
      await tester.pump(const Duration(milliseconds: 20));
    }
  }

  /// iOS отобрала ввод у поля: движок сообщил о закрытии соединения.
  Future<void> connectionLost(WidgetTester tester) async {
    tester.testTextInput.closeConnection();
    await tester.pump();
  }

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 24; i++) {
      await tester.pump(const Duration(milliseconds: 250));
    }
  }

  group('AC:RL-ios-orphan-keyboard/1 — набор продолжается после возврата', () {
    for (final order in ['до ухода', 'в фоне', 'после возврата']) {
      testWidgets('соединение потеряно $order', (tester) async {
        await pumpApp(tester);
        await tester.enterText(find.byType(TextField), 'черновик');
        if (order == 'до ухода') await connectionLost(tester);
        await leave(tester);
        if (order == 'в фоне') await connectionLost(tester);
        await comeBack(tester);
        if (order == 'после возврата') await connectionLost(tester);
        expect(focus.hasFocus, isFalse);
        tester.testTextInput.log.clear();
        await settle(tester);

        expect(focus.hasFocus, isTrue);
        expect(commands(tester), isEmpty);
        tester.testTextInput.enterText('черновик дальше');
        await tester.pump();
        expect(text.text, 'черновик дальше');
        expect(outcomes(), ['restored']);
      }, variant: _ios);
    }
  });

  testWidgets('AC:RL-ios-orphan-keyboard/1 — длинный прокрученный черновик', (
    tester,
  ) async {
    await pumpApp(tester);
    await tester.enterText(find.byType(TextField), 'строка\n' * 200);
    await tester.pump();
    await leave(tester);
    await connectionLost(tester);
    await comeBack(tester);
    await settle(tester);
    expect(focus.hasFocus, isTrue);
    expect(outcomes(), ['restored']);
  }, variant: _ios);

  group(
    'AC:RL-ios-orphan-keyboard/2 — вернуть некуда: клавиатура убирается',
    () {
      Future<void> expectHidden(WidgetTester tester) async {
        tester.testTextInput.log.clear();
        for (var i = 0; i < 12 && commands(tester).isEmpty; i++) {
          await tester.pump(const Duration(milliseconds: 250));
        }
        expect(commands(tester), ['TextInput.clearClient', 'TextInput.hide']);
        expect(focus.hasFocus, isFalse);
        keyboard(tester, up: false);
        await settle(tester);
        expect(commands(tester), hasLength(2));
        expect(outcomes(), ['hidden']);
      }

      testWidgets('экран с полем закрыт', (tester) async {
        await pumpApp(tester);
        await leave(tester);
        await connectionLost(tester);
        await tester.pumpWidget(const MaterialApp(home: Scaffold()));
        await comeBack(tester);
        await expectHidden(tester);
      }, variant: _ios);

      testWidgets('поверх поля открыт диалог', (tester) async {
        await pumpApp(tester);
        await leave(tester);
        await connectionLost(tester);
        showDialog<void>(
          context: focus.context!,
          useRootNavigator: true,
          builder: (_) => const AlertDialog(content: Text('диалог')),
        );
        await tester.pump();
        await comeBack(tester);
        await expectHidden(tester);
      }, variant: _ios);

      testWidgets('поверх поля слой без маршрута (замок, mini App)', (
        tester,
      ) async {
        final cover = ValueNotifier(false);
        addTearDown(cover.dispose);
        await pumpApp(tester, cover: cover);
        await leave(tester);
        await connectionLost(tester);
        cover.value = true;
        await tester.pump();
        await comeBack(tester);
        await expectHidden(tester);
      }, variant: _ios);

      testWidgets('поле больше не принимает фокус', (tester) async {
        await pumpApp(tester);
        await leave(tester);
        await connectionLost(tester);
        focus.canRequestFocus = false;
        await comeBack(tester);
        await expectHidden(tester);
      }, variant: _ios);
    },
  );

  testWidgets(
    'AC:RL-ios-orphan-keyboard/3 — закрытая до ухода клавиатура не появляется',
    (tester) async {
      await pumpApp(tester);
      focus.unfocus();
      keyboard(tester, up: false);
      await tester.pump();
      await leave(tester);
      await comeBack(tester);
      tester.testTextInput.log.clear();
      await settle(tester);
      expect(focus.hasFocus, isFalse);
      expect(outcomes(), ['clean']);
    },
    variant: _ios,
  );

  group('AC:RL-ios-orphan-keyboard/4 — чужой ввод не трогаем', () {
    testWidgets('клавиатура веб-страницы mini App', (tester) async {
      await pumpApp(tester, focused: false);
      keyboard(tester, up: true);
      await leave(tester);
      await comeBack(tester);
      tester.testTextInput.log.clear();
      await settle(tester);
      expect(commands(tester), isEmpty);
      expect(outcomes(), isEmpty);
    }, variant: _ios);

    testWidgets('поле осталось в фокусе', (tester) async {
      await pumpApp(tester);
      await leave(tester);
      await comeBack(tester);
      tester.testTextInput.log.clear();
      await settle(tester);
      expect(focus.hasFocus, isTrue);
      expect(commands(tester), isEmpty);
      expect(outcomes(), ['clean']);
    }, variant: _ios);

    testWidgets(
      'клавиатура закрылась сама: фокус не навязываем, iOS отвязана',
      (tester) async {
        await pumpApp(tester);
        await leave(tester);
        await connectionLost(tester);
        await comeBack(tester);
        tester.testTextInput.log.clear();
        await tester.pump(const Duration(milliseconds: 300));
        keyboard(tester, up: false);
        await settle(tester);
        expect(focus.hasFocus, isFalse);
        expect(commands(tester), ['TextInput.clearClient', 'TextInput.hide']);
        expect(outcomes(), ['clean']);
      },
      variant: _ios,
    );
  });

  testWidgets('AC:RL-ios-orphan-keyboard/5 — новый уход прерывает проверку', (
    tester,
  ) async {
    await pumpApp(tester);
    await leave(tester);
    await connectionLost(tester);
    await comeBack(tester);
    await leave(tester);
    tester.testTextInput.log.clear();
    await settle(tester);
    expect(focus.hasFocus, isFalse);
    expect(commands(tester), isEmpty);
    await comeBack(tester);
    await settle(tester);
    expect(focus.hasFocus, isTrue);
    expect(outcomes(), ['restored']);
  }, variant: _ios);

  testWidgets('AC:RL-ios-orphan-keyboard/6 — кроме iOS страж не ставится', (
    tester,
  ) async {
    await pumpApp(tester);
    await leave(tester);
    await connectionLost(tester);
    await comeBack(tester);
    tester.testTextInput.log.clear();
    await settle(tester);
    expect(commands(tester), isEmpty);
    expect(outcomes(), isEmpty);
  }, variant: TargetPlatformVariant.all(excluding: {TargetPlatform.iOS}));

  testWidgets(
    'AC:RL-ios-orphan-keyboard/7 — клавиатура осталась после команды: stuck',
    (tester) async {
      await pumpApp(tester);
      await leave(tester);
      await connectionLost(tester);
      focus.canRequestFocus = false;
      await comeBack(tester);
      tester.testTextInput.log.clear();
      await settle(tester);
      expect(commands(tester), ['TextInput.clearClient', 'TextInput.hide']);
      expect(outcomes(), ['stuck']);
      final event = sink.events.single;
      expect(event.keys.toSet(), {
        'attempt_id',
        'kind',
        'outcome',
        'ts_ms',
        'net',
        'duration_ms',
      });
    },
    variant: _ios,
  );

  testWidgets(
    'AC:RL-ios-orphan-keyboard/7 — пункт управления без сворачивания не пишет '
    'clean и не выбирает лимит событий',
    (tester) async {
      await pumpApp(tester);
      for (final state in [
        AppLifecycleState.inactive,
        AppLifecycleState.resumed,
      ]) {
        tester.binding.handleAppLifecycleStateChanged(state);
        await tester.pump(const Duration(milliseconds: 20));
      }
      await settle(tester);
      expect(outcomes(), isEmpty);
      await leave(tester);
      await comeBack(tester);
      await settle(tester);
      expect(outcomes(), ['clean']);
    },
    variant: _ios,
  );

  test('AC:RL-ios-orphan-keyboard/11 — страж подключён до runApp', () {
    final main = File('lib/main.dart').readAsStringSync();
    final install = main.indexOf('\n  OrphanKeyboardGuard.install();');
    expect(install, isPositive);
    expect(install, lessThan(main.indexOf('runApp(', install)));
  });

  testWidgets(
    'AC:RL-ios-orphan-keyboard/12 — без сворачивания: осиротевший '
    'FlutterTextInputView убирается по смене фокуса/метрик',
    (tester) async {
      var nativeDismissCalls = 0;
      OrphanKeyboardGuard.nativeIsFlutterTextInputFirstResponder = () async =>
          true;
      OrphanKeyboardGuard.nativeDismissFlutterKeyboard = () async {
        nativeDismissCalls++;
        keyboard(tester, up: false);
        return true;
      };
      await pumpApp(tester);
      // Симулируем потерю фокуса БЕЗ ухода в фон (например, выход в список
      // чатов или системный оверлей), при том что клавиатура осталась поднята.
      focus.unfocus();
      await tester.pump();
      tester.testTextInput.log.clear();
      keyboard(tester, up: true);
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump(const Duration(seconds: 1));

      expect(commands(tester), ['TextInput.clearClient', 'TextInput.hide']);
      expect(nativeDismissCalls, 1);
      expect(outcomes(), ['hidden']);
    },
    variant: _ios,
  );

  testWidgets(
    'AC:RL-ios-orphan-keyboard/13 — клавиатура WKWebView (mini App) вне '
    'сворачивания не трогается',
    (tester) async {
      var nativeDismissCalls = 0;
      OrphanKeyboardGuard.nativeIsFlutterTextInputFirstResponder = () async =>
          false;
      OrphanKeyboardGuard.nativeDismissFlutterKeyboard = () async {
        nativeDismissCalls++;
        return true;
      };
      await pumpApp(tester, focused: false);
      tester.testTextInput.log.clear();
      keyboard(tester, up: true);
      await tester.pump(const Duration(seconds: 2));

      expect(commands(tester), isEmpty);
      expect(nativeDismissCalls, 0);
      expect(outcomes(), isEmpty);
    },
    variant: _ios,
  );

  test(
    'AC:RL-ios-orphan-keyboard/14 — меню «+» снимает фокус до открытия, а '
    'LizaKeyboardGuardPlugin зарегистрирован в AppDelegate',
    () {
      final row = File('lib/pages/chat/chat_input_row.dart').readAsStringSync();
      expect(row, contains('FocusManager.instance.primaryFocus?.unfocus()'));
      final swift = File('ios/Runner/AppDelegate.swift').readAsStringSync();
      expect(swift, contains('LizaKeyboardGuardPlugin.register(with: registrar)'));
      expect(swift, contains('isFlutterTextInputFirstResponder'));
      expect(swift, contains('dismissFlutterKeyboard'));
    },
  );
}

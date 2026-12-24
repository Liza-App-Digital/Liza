// ledger:RL-ios-orphan-keyboard
// guard.render:real-widget — настоящий ChatInputRow, подменены только зависимости.
import 'package:flutter/material.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';
import 'package:provider/provider.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat/chat.dart';
import 'package:liza/pages/chat/chat_input_row.dart';
import 'package:liza/utils/orphan_keyboard_guard.dart';
import 'package:liza/widgets/matrix.dart';
import '../../utils/test_client.dart';

class _Matrix extends MatrixState {
  _Matrix(this._client);
  final Client _client;
  @override
  Client get client => _client;
  @override
  bool get isMultiAccount => false;
}

class _Controller extends ChatController {
  _Controller(this._room) {
    inputFocus = FocusNode();
    sendingClient = _room.client;
  }
  final Room _room;
  @override
  Room get room => _room;
  @override
  void onInputBarChanged(String text) {}
}

void main() {
  late _Controller controller;

  Future<void> openChat(WidgetTester tester) async {
    late Client client;
    await tester.runAsync(() async {
      client = await prepareTestClient(loggedIn: true);
    });
    client.backgroundSync = false;
    addTearDown(
      () => tester.runAsync(() => client.dispose(closeDatabase: true)),
    );
    addTearDown(tester.view.reset);
    addTearDown(OrphanKeyboardGuard.uninstallForTest);
    controller = _Controller(Room(id: '!room:liza.test', client: client));
    addTearDown(controller.sendController.dispose);
    addTearDown(controller.inputFocus.dispose);
    addTearDown(controller.scrollController.dispose);

    OrphanKeyboardGuard.install();
    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('ru'),
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        home: Provider<MatrixState>.value(
          value: _Matrix(client),
          child: Scaffold(
            body: Align(
              alignment: Alignment.bottomCenter,
              child: ValueListenableBuilder(
                valueListenable: controller.sendController,
                builder: (_, _, _) => ChatInputRow(controller),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump(const Duration(seconds: 1));
    controller.inputFocus.requestFocus();
    await tester.pump();
    tester.view.viewInsets = const FakeViewPadding(bottom: 900);
    await tester.pump();
  }

  Future<void> states(WidgetTester tester, List<AppLifecycleState> list) async {
    for (final s in list) {
      tester.binding.handleAppLifecycleStateChanged(s);
      await tester.pump(const Duration(milliseconds: 20));
    }
  }

  testWidgets(
    'AC:RL-ios-orphan-keyboard/1 — поле чата: черновик на месте, набор '
    'продолжается',
    (tester) async {
      await openChat(tester);
      await tester.enterText(find.byType(EditableText), 'черновик');
      await states(tester, const [
        AppLifecycleState.inactive,
        AppLifecycleState.hidden,
        AppLifecycleState.paused,
      ]);
      tester.testTextInput.closeConnection();
      await tester.pump();
      expect(controller.inputFocus.hasFocus, isFalse);
      await states(tester, const [
        AppLifecycleState.hidden,
        AppLifecycleState.inactive,
        AppLifecycleState.resumed,
      ]);
      for (var i = 0; i < 8; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(controller.inputFocus.hasFocus, isTrue);
      expect(controller.sendController.text, 'черновик');
      tester.testTextInput.enterText('черновик дальше');
      await tester.pump();
      expect(controller.sendController.text, 'черновик дальше');
    },
    variant: TargetPlatformVariant.only(TargetPlatform.iOS),
  );

  testWidgets(
    'AC:RL-ios-orphan-keyboard/8 — без ухода из Лизы страж молчит: очистка '
    'поля после отправки не закрывает клавиатуру',
    (tester) async {
      await openChat(tester);
      tester.testTextInput.log.clear();
      for (final message in ['раз', 'два', 'три']) {
        await tester.enterText(find.byType(EditableText), message);
        controller.sendController.clear(); // так поле очищает send()
        await tester.pump(const Duration(milliseconds: 500));
        expect(controller.inputFocus.hasFocus, isTrue, reason: message);
      }
      expect(
        tester.testTextInput.log.where((c) => c.method == 'TextInput.hide'),
        isEmpty,
      );
    },
    variant: TargetPlatformVariant.only(TargetPlatform.iOS),
  );
}

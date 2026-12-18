// ledger:RL-scheduled-messages
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:matrix/matrix.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/main.dart' as app;
import 'package:liza/pages/chat/input_bar.dart';
import 'package:liza/pages/chat/scheduled_messages.dart';
import 'package:liza/pages/chat/scheduled_messages_page.dart';
import 'package:liza/utils/client_manager.dart';

import 'e2e_actor.dart';
import 'e2e_config.dart';
import 'liza_flows.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('Удержание → срок → личная очередь → отправка получателю', (
    tester,
  ) async {
    final author = await E2eActor.login(E2eConfig.homeserver, E2eConfig.userA);
    final peer = await E2eActor.login(E2eConfig.homeserver, E2eConfig.userB);
    final room = await peer.createDirectChat(author.userId);
    await author.joinRoom(room);
    addTearDown(() async {
      await author.leaveAndForget(room);
      await peer.leaveAndForget(room);
      await author.logout();
      await peer.logout();
    });
    final stamp = DateTime.now().microsecondsSinceEpoch;
    final beacon = 'scheduled-room-$stamp';
    final body = 'scheduled-text-$stamp';
    await peer.sendText(room, beacon);
    // У debug-сборки могут быть сохранённые рабочие аккаунты.
    SharedPreferences.setMockInitialValues({
      ClientManager.clientNamespace: ['Liza Scheduled E2E $stamp'],
      'chat.fluffy.show_no_google': false,
    });
    final onError = FlutterError.onError;
    app.main();
    try {
      await tester.ensureLizaHome();
    } finally {
      FlutterError.onError = onError;
    }
    final chat = find.textContaining(beacon).hitTestable();
    await tester.waitUntil(chat);
    await tester.tap(chat.first);
    final input = find.descendant(
      of: find.byType(InputBar),
      matching: find.byType(TextField),
    );
    await tester.waitUntil(input);
    await tester.enterText(input.first, body);
    await tester.pump();
    final send = find.byType(ScheduledSendButton).hitTestable();
    await tester.waitUntil(send);
    await tester.longPress(send);
    final menu = find.byKey(const ValueKey('schedule-menu-item')).hitTestable();
    await tester.waitUntil(menu);
    await tester.tap(menu);
    final confirm = find
        .byKey(const ValueKey('confirm-schedule'))
        .hitTestable();
    await tester.waitUntil(confirm);
    await tester.tap(confirm);
    await tester.waitUntil(find.byType(ScheduledMessagesPage));
    final pending = find.widgetWithText(ListTile, body);
    await tester.waitUntil(pending);
    Future<int> received() async {
      final events = await peer.api.getRoomEvents(room, Direction.b, limit: 30);
      return events.chunk
          .where(
            (event) =>
                event.senderId == author.userId &&
                event.content['body'] == body,
          )
          .length;
    }

    expect(await received(), 0);
    // Значок очереди в композере появляется только при непустой очереди.
    await tester.tap(find.byType(BackButton).hitTestable());
    await tester.pump(const Duration(milliseconds: 500));
    final queueButton = find
        .byKey(const ValueKey('scheduled-queue-button'))
        .hitTestable();
    await tester.waitUntil(queueButton);
    await tester.tap(queueButton);
    await tester.waitUntil(find.byType(ScheduledMessagesPage));
    await tester.waitUntil(pending);
    final actions = find
        .descendant(of: pending, matching: find.byType(PopupMenuButton<String>))
        .hitTestable();
    await tester.waitUntil(actions);
    await tester.tap(actions);
    final sendNow = find.byWidgetPredicate(
      (widget) => widget is PopupMenuItem<String> && widget.value == 'send',
    );
    await tester.waitUntil(sendNow.hitTestable());
    await tester.tap(sendNow.hitTestable());
    final deadline = DateTime.now().add(const Duration(seconds: 30));
    while ((pending.evaluate().isNotEmpty || await received() == 0) &&
        DateTime.now().isBefore(deadline)) {
      await tester.pump(const Duration(milliseconds: 250));
    }
    expect(pending, findsNothing);
    expect(await received(), 1);
    await tester.tap(find.byType(BackButton).hitTestable());
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump(const Duration(seconds: 1));
    final gone = DateTime.now().add(const Duration(seconds: 20));
    while (queueButton.evaluate().isNotEmpty && DateTime.now().isBefore(gone)) {
      await tester.pump(const Duration(milliseconds: 250));
    }
    expect(queueButton, findsNothing, reason: 'пустая очередь — значка нет');
  });
}

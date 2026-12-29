// Локальный стек. Проверяет переход от обработчика ОС, без реального APNs/FCM.
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/main.dart' as app;
import 'package:liza/pages/chat/chat_view.dart';
import 'package:liza/pages/chat_list/chat_list_body.dart';
import 'package:liza/utils/client_manager.dart';
import 'package:liza/utils/push_helper.dart';
import 'package:liza/widgets/matrix.dart';

import 'e2e_actor.dart';
import 'e2e_config.dart';
import 'liza_flows.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('Отказ от битого MXC и переход по callback в другой чат', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({
      'chat.fluffy.show_no_google': false,
      ClientManager.clientNamespace: ['Liza Alerts E2E'],
    });
    final a = await E2eActor.login(E2eConfig.homeserver, E2eConfig.userA);
    final b = await E2eActor.login(E2eConfig.homeserver, E2eConfig.userB);
    final rooms = <String>[];
    try {
      final stamp = DateTime.now().microsecondsSinceEpoch;
      for (var n = 0; n < 2; n++) {
        final room = await b.createGroupChat([
          a.userId,
        ], name: 'Alert-$stamp-$n');
        rooms.add(room);
        await a.joinRoom(room);
      }
      final first = 'Start-$stamp';
      final target = 'Target-$stamp';
      await b.sendText(rooms.first, first);
      final event = await b.sendText(rooms.last, target);
      final onError = FlutterError.onError;
      app.main();
      await tester.ensureLizaHome();
      FlutterError.onError = onError;
      await tester.waitUntil(find.textContaining(target));
      await tester.waitUntil(find.textContaining(first));
      final matrix = Matrix.of(
        tester.element(find.byType(ChatListViewBody).first),
      );
      final client = matrix.client;
      expect(client.userID, a.userId);
      await tester.tap(find.textContaining(first).first);
      Finder inChat(String text) => find.descendant(
        of: find.byType(ChatView),
        matching: find.textContaining(text, findRichText: true),
      );
      await tester.waitUntil(inChat(first));
      expect(inChat(target), findsNothing);
      final push = matrix.backgroundPush!;
      for (final mxc in [
        'mxc://example.invalid/%FF',
        'mxc://example.invalid',
      ]) {
        expect(await loadNotificationAvatar(client, Uri.parse(mxc)), isNull);
      }
      await push.nativeNotificationTap(
        roomId: rooms.last,
        eventId: event,
        clientName: client.clientName,
      );
      await tester.waitUntil(inChat(target));
      expect(inChat(first), findsNothing);
      // Обычный пуш адресует комнату, eventId для прокрутки нужен сторис.
      expect(
        tester.widget<ChatView>(find.byType(ChatView)).controller.room.id,
        rooms.last,
      );
      expect(
        Matrix.of(tester.element(find.byType(ChatView).first)).client.userID,
        a.userId,
      );
      final next = 'Next-$stamp';
      await b.sendText(rooms.last, next);
      await tester.waitUntil(inChat(next));
      expect(tester.takeException(), isNull);
    } finally {
      for (final room in rooms) {
        await a.leaveAndForget(room);
        await b.leaveAndForget(room);
      }
      await b.logout();
      await a.logout();
    }
  });
}

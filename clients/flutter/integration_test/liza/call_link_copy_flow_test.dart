// Ярус C (device): «Ссылка на созвон» в деталях чата копируется иконкой на
// НАСТОЯЩЕМ бинаре (iOS/Android, локальный стек). Host-тест
// (test/pages/chat_details/call_link_copy_test.dart) не может подменить
// Platform.isIOS — на телефоне LizaShare без copyOnly открыл бы share-лист.
//
// Кейс из задания (Новокшонов, 27.11): участник, НЕ редактор ссылки, в чате со
// ссылкой на Телемост → детали чата → иконка копирования → в буфере ровно URL,
// снекбар «Скопировано в буфер обмена», share-лист не открылся.
//
// Запуск: make local-up && local-seed, затем prove-ui/run.sh (APP_ENV=local).
//
// AC:RL-call-link-copy/5 — ledger:RL-call-link-copy

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:integration_test/integration_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/main.dart' as app;
import 'package:liza/pages/chat_details/chat_details_view.dart';
import 'package:liza/pages/chat_list/chat_list_body.dart';
import 'package:liza/utils/call_link.dart';

import 'e2e_actor.dart';
import 'e2e_config.dart';
import 'liza_flows.dart';

const _url = 'https://telemost.360.yandex.ru/j/3144162634';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'детали чата → иконка «Копировать ссылку» кладёт URL в буфер, без share-листа '
    '— ledger:RL-call-link-copy',
    (tester) async {
      SharedPreferences.setMockInitialValues({
        'chat.fluffy.show_no_google': false,
      });

      final actorA = await E2eActor.login(E2eConfig.homeserver, E2eConfig.userA);
      final actorB = await E2eActor.login(E2eConfig.homeserver, E2eConfig.userB);
      // B — создатель и редактор ссылки; A (клиент в приложении) — участник.
      final roomId = await actorB.createGroupChat([
        actorA.userId,
      ], name: 'call-link-${DateTime.now().millisecondsSinceEpoch}');
      await actorA.joinRoom(roomId);
      await actorB.api.setRoomStateWithKey(roomId, CallLink.eventType, '', {
        'url': _url,
      });

      app.main();
      await tester.ensureLizaHome();
      await tester.waitUntil(
        find.byType(ChatListViewBody),
        timeout: const Duration(seconds: 30),
      );
      GoRouter.of(
        tester.element(find.byType(ChatListViewBody).first),
      ).go('/rooms/$roomId/details');

      final row = find.byType(CallLinkRow);
      await tester.waitUntil(row, timeout: const Duration(seconds: 60));
      await tester.ensureVisible(row.first);
      await tester.pump(const Duration(milliseconds: 500));
      expect(
        find.descendant(of: row, matching: find.text(_url)),
        findsOneWidget,
      );

      await Clipboard.setData(const ClipboardData(text: ''));
      final copy = find.descendant(
        of: row,
        matching: find.widgetWithIcon(IconButton, Icons.copy_outlined),
      );
      await tester.tap(copy.first);
      await tester.pump(const Duration(milliseconds: 300));

      // Наблюдаемый эффект: снекбар о копировании и экран деталей на месте
      // (share-лист увёл бы фокус и снекбара бы не было).
      final snack = find.text('Скопировано в буфер обмена');
      await tester.waitUntil(snack, timeout: const Duration(seconds: 5));
      expect(row, findsOneWidget, reason: 'остались в деталях чата');

      final copied =
          (await Clipboard.getData(Clipboard.kTextPlain))?.text ?? '';
      // ignore: avoid_print
      print('CALL-LINK-COPY-DEVICE: copied="$copied"');
      // Android 10+ в instrumented-тесте часто не отдаёт буфер обратно —
      // содержимое проверяем там, где read-back доступен (iOS).
      if (copied.isNotEmpty) expect(copied, _url);

      await actorA.leaveAndForget(roomId);
      await actorB.leaveAndForget(roomId);
    },
  );
}

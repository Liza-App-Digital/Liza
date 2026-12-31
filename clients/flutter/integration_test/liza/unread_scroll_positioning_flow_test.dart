// ledger:RL-read-receipt-viewport-based
// AC:RL-read-receipt-viewport-based/31
// AC:RL-read-receipt-viewport-based/32
// AC:RL-read-receipt-viewport-based/33
// AC:RL-read-receipt-viewport-based/34
// AC:RL-read-receipt-viewport-based/35
//
// LABA-3364 — живой device/emulator-прогон на реальном app.main() + ChatView +
// локальном Synapse. Проверяет все 6 обязательных сценариев приёмки:
//   1) Вход в чат с 1 длинным непрочитанным сообщением → открывается с его
//      начала (отсечка «Непрочитанное» и шапка сообщения вверху viewport, не в
//      конце; серверный m.fully_read не уходит вперёд до докрута/кнопки «Вниз»).
//   2) Вход в чат с несколькими (25) непрочитанными → открывается сразу на
//      последнем ранее прочитанном сообщении (отсечка видна, последнее сообщение
//      не показано, pixels > 0, без автоскролла с конца).
//   3) Кнопка «Вниз» в чате с непрочитанными → с 1-го раза доходит до конца,
//      кнопка «Вниз» исчезает, серверный m.fully_read == last, notification_count == 0,
//      и в списке чатов видимый UnreadBubble (точка/бейдж) схлопнут до 0x0.
//   4) Повторные входы (×3) после прочтения → сразу на последнем сообщении,
//      отсечки и кнопки «Вниз» нет, точка непрочитанного не возвращается.
//   5) Быстрый выход после кнопки «Вниз» (гонка ACK/dispose) → точка гаснет
//      с 1-го раза и не откатывается при повторном входе.
//   6) Неожиданное смещение после позиционирования отсутствует (геометрия
//      стабильна при повторных обновлениях состояния).

import 'dart:convert';

import 'package:flutter/material.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/main.dart' as app;
import 'package:liza/pages/chat/chat.dart';
import 'package:liza/pages/chat/chat_event_list.dart';
import 'package:liza/pages/chat/chat_view.dart';
import 'package:liza/pages/chat_list/chat_list_body.dart';
import 'package:liza/pages/chat_list/unread_bubble.dart';
import 'package:liza/widgets/liza_app.dart';

import 'e2e_actor.dart';
import 'e2e_config.dart';
import 'liza_flows.dart';

Future<String?> _fullyRead(E2eActor actor, String roomId) async {
  try {
    final data = await actor.api.getAccountDataPerRoom(
      actor.userId,
      roomId,
      'm.fully_read',
    );
    return data['event_id'] as String?;
  } catch (_) {
    return null;
  }
}

Future<int?> _notificationCount(E2eActor actor, String roomId) async {
  final sync = await actor.api.sync(
    timeout: 0,
    filter: jsonEncode({
      'room': {
        'rooms': [roomId, '!nocache${DateTime.now().microsecondsSinceEpoch}:x'],
      },
    }),
  );
  return sync.rooms?.join?[roomId]?.unreadNotifications?.notificationCount;
}

class _SeededRoom {
  final String name;
  final String roomId;
  final String anchorId;
  final List<String> unreadIds;
  final String stamp;
  _SeededRoom(
    this.name,
    this.roomId,
    this.anchorId,
    this.unreadIds,
    this.stamp,
  );
}

Future<_SeededRoom> _seedSingleLongUnread(
  E2eActor reader,
  E2eActor writer,
) async {
  final stamp = 'L1-${DateTime.now().millisecondsSinceEpoch}';
  final name = 'LABA-3364 1-long $stamp';
  final roomId = await writer.createGroupChat([reader.userId], name: name);
  await reader.joinRoom(roomId);
  // Несколько ранних сообщений выше якоря, чтобы лента была длиннее viewport.
  for (var i = 1; i <= 10; i++) {
    await writer.sendText(roomId, 'history $i · $stamp\nline2\nline3');
  }
  final anchorId = await writer.sendText(roomId, 'ANCHOR-1LONG · $stamp');
  await reader.api.setReadMarker(roomId, mFullyRead: anchorId, mRead: anchorId);

  final bodyLines = List<String>.generate(
    42,
    (i) => 'ALERT-LINE-${i + 1}: подробный отчёт по видео и голосовым · $stamp',
  );
  final longMsg =
      'LONG-TOP · $stamp\n${bodyLines.join('\n')}\nLONG-BOTTOM · $stamp';
  final longId = await writer.sendText(roomId, longMsg);
  return _SeededRoom(name, roomId, anchorId, [longId], stamp);
}

Future<_SeededRoom> _seedManyUnread(
  E2eActor reader,
  E2eActor writer, {
  required String tag,
  required int count,
}) async {
  final stamp = '$tag-${DateTime.now().millisecondsSinceEpoch}';
  final name = 'LABA-3364 $tag $stamp';
  final roomId = await writer.createGroupChat([reader.userId], name: name);
  await reader.joinRoom(roomId);
  for (var i = 1; i <= 6; i++) {
    await writer.sendText(roomId, 'old $i · $stamp\ncontext line');
  }
  final anchorId = await writer.sendText(roomId, 'ANCHOR-$tag · $stamp');
  await reader.api.setReadMarker(roomId, mFullyRead: anchorId, mRead: anchorId);

  final ids = <String>[];
  for (var i = 1; i <= count; i++) {
    ids.add(
      await writer.sendText(
        roomId,
        'MSG-$i/$count · $stamp\nстрока 2 сообщения $i\nстрока 3 сообщения $i',
      ),
    );
  }
  return _SeededRoom(name, roomId, anchorId, ids, stamp);
}

extension on WidgetTester {
  Future<void> pumpFor(Duration duration) async {
    final end = DateTime.now().add(duration);
    while (DateTime.now().isBefore(end)) {
      await pump(const Duration(milliseconds: 100));
    }
  }

  Future<Finder> findRoomTile(_SeededRoom room) async {
    final tileText = find.text(room.name);
    await pumpFor(const Duration(seconds: 2));
    final list = find
        .descendant(
          of: find.byType(ChatListViewBody),
          matching: find.byType(Scrollable),
        )
        .first;
    for (final dy in const [-350.0, 350.0]) {
      for (var i = 0; i < 12 && tileText.evaluate().isEmpty; i++) {
        await drag(list, Offset(0, dy));
        await pumpFor(const Duration(milliseconds: 300));
      }
    }
    await waitUntil(tileText, timeout: const Duration(seconds: 60));
    return tileText;
  }

  Finder unreadBubbleForRoom(String roomId) => find.byWidgetPredicate(
    (w) => w is UnreadBubble && w.room.id == roomId,
    description: 'UnreadBubble(room=$roomId)',
  );

  Future<void> waitForUnreadBubbleState(
    String roomId, {
    required bool visible,
    Duration timeout = const Duration(seconds: 15),
  }) async {
    final end = DateTime.now().add(timeout);
    while (DateTime.now().isBefore(end)) {
      final f = unreadBubbleForRoom(roomId);
      if (f.evaluate().isNotEmpty) {
        final sz = getSize(f.first);
        final isShown = sz.width >= 10.0 && sz.height >= 10.0;
        if (isShown == visible) return;
      }
      await pump(const Duration(milliseconds: 150));
    }
    final f = unreadBubbleForRoom(roomId);
    final actual = f.evaluate().isEmpty ? Size.zero : getSize(f.first);
    fail(
      'UnreadBubble($roomId): ожидалось visible=$visible, фактически size=$actual',
    );
  }

  Future<void> openSeededRoom(_SeededRoom room) async {
    final tile = await findRoomTile(room);
    await tap(tile.first);
    await waitUntil(find.byType(ChatView), timeout: const Duration(seconds: 20));
    // Дожидаемся снятия hideListDuringOpenPositioning и завершения позиционирования.
    final end = DateTime.now().add(const Duration(seconds: 12));
    while (DateTime.now().isBefore(end)) {
      final listFinder = find.byType(ChatEventList);
      if (listFinder.evaluate().isNotEmpty) {
        final ctrl = widget<ChatEventList>(listFinder).controller;
        if (!ctrl.hideListDuringOpenPositioning) break;
      }
      await pump(const Duration(milliseconds: 100));
    }
    await pumpFor(const Duration(seconds: 3));
  }

  Future<void> leaveToRoomList() async {
    LizaApp.router.go('/rooms');
    await waitUntil(
      find.byType(ChatListViewBody),
      timeout: const Duration(seconds: 20),
    );
    await pumpFor(const Duration(milliseconds: 800));
  }

  ChatController get chat =>
      widget<ChatEventList>(find.byType(ChatEventList)).controller;

  Rect expectDividerInsideList() {
    final divider = find.text('Непрочитанное');
    expect(
      divider,
      findsOneWidget,
      reason: 'Отсечка «Непрочитанное» должна быть видна на экране при входе',
    );
    final listRect = getRect(find.byType(ChatEventList));
    final divRect = getRect(divider);
    expect(
      listRect.contains(divRect.center),
      isTrue,
      reason: 'Отсечка ($divRect) вне видимой области списка ($listRect)',
    );
    return divRect;
  }
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'LABA-3364: 1 длинное непрочитанное, вход сразу на прочитанном, кнопка «Вниз» и исчезновение точки с 1-го раза',
    (tester) async {
      SharedPreferences.setMockInitialValues({
        'chat.fluffy.show_no_google': false,
      });

      final actorA = await E2eActor.login(E2eConfig.homeserver, E2eConfig.userA);
      final actorB = await E2eActor.login(E2eConfig.homeserver, E2eConfig.userB);

      final seeded = <_SeededRoom>[];
      try {
        final singleLong = await _seedSingleLongUnread(actorA, actorB);
        final many = await _seedManyUnread(
          actorA,
          actorB,
          tag: 'M25',
          count: 25,
        );
        final quickExit = await _seedManyUnread(
          actorA,
          actorB,
          tag: 'Q18',
          count: 18,
        );
        seeded.addAll([singleLong, many, quickExit]);

        app.main();
        await tester.ensureLizaHome();
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await tester.pump();

        // ── Сценарий 1: 1 длинное непрочитанное сообщение (AC-34) ──────────
        await tester.findRoomTile(singleLong);
        await tester.waitForUnreadBubbleState(singleLong.roomId, visible: true);
        await tester.openSeededRoom(singleLong);

        expect(
          tester.chat.hideListDuringOpenPositioning,
          isFalse,
          reason: 'Список должен стать видимым после позиционирования',
        );
        final div1 = tester.expectDividerInsideList();
        final pixels1 = tester.chat.scrollController.position.pixels;
        debugPrint(
          'LABA-3364 S1 (1 long): pixels=$pixels1 divider=$div1',
        );
        expect(
          pixels1,
          greaterThan(10.0),
          reason: 'При 1 длинном непрочитанном лента не должна оставаться на самом дне (pixels=0)',
        );
        // Проверяем стабильность позиции (нет неожиданного смещения при обновлении состояния).
        await tester.pumpFor(const Duration(seconds: 2));
        expect(
          (tester.chat.scrollController.position.pixels - pixels1).abs(),
          lessThan(40.0),
          reason: 'Позиция ленты не должна неожиданно смещаться после открытия',
        );
        expect(
          await _fullyRead(actorA, singleLong.roomId),
          isNot(singleLong.unreadIds.last),
          reason: '1 длинное сообщение не должно помечаться прочитанным до докрута к его концу',
        );

        // Нажимаем «Вниз» → доходим до конца длинного сообщения → прочитано с 1-го раза.
        final downBtn1 = find.byIcon(Icons.arrow_downward_outlined);
        expect(downBtn1, findsWidgets);
        await tester.tap(downBtn1.last);
        await tester.pumpFor(const Duration(seconds: 4));
        expect(tester.chat.scrollController.position.pixels, lessThanOrEqualTo(2.0));
        expect(
          find.byIcon(Icons.arrow_downward_outlined),
          findsNothing,
          reason: 'Кнопка «Вниз» должна исчезнуть после перехода в конец чата',
        );
        expect(
          await _fullyRead(actorA, singleLong.roomId),
          singleLong.unreadIds.last,
        );
        expect(await _notificationCount(actorA, singleLong.roomId), 0);

        await tester.leaveToRoomList();
        await tester.findRoomTile(singleLong);
        await tester.waitForUnreadBubbleState(singleLong.roomId, visible: false);

        // ── Сценарий 2 и 3: 25 непрочитанных, вход на прочитанном, «Вниз» + 3 повторных входа (AC-31..33, AC-35) ──
        await tester.findRoomTile(many);
        await tester.waitForUnreadBubbleState(many.roomId, visible: true);
        await tester.openSeededRoom(many);

        final divMany = tester.expectDividerInsideList();
        final pixelsMany = tester.chat.scrollController.position.pixels;
        debugPrint(
          'LABA-3364 S2 (25 unread): pixels=$pixelsMany divider=$divMany',
        );
        expect(
          pixelsMany,
          greaterThan(50.0),
          reason: 'Чат с 25 непрочитанными обязан открыться на последнем прочитанном, не на конце',
        );
        expect(
          find.textContaining('MSG-25/25 · ${many.stamp}'),
          findsNothing,
          reason: 'Последнее сообщение не должно быть в видимой области при входе с 25 непрочитанными',
        );
        expect(
          await _fullyRead(actorA, many.roomId),
          isNot(many.unreadIds.last),
        );
        expect(await _notificationCount(actorA, many.roomId), greaterThan(0));

        // Нажимаем кнопку «Вниз» → с 1-го раза снимается кнопка, квитанция уходит, точка в списке исчезает!
        final downBtn2 = find.byIcon(Icons.arrow_downward_outlined);
        expect(downBtn2, findsWidgets);
        await tester.tap(downBtn2.last);
        await tester.pumpFor(const Duration(seconds: 4));

        expect(
          find.textContaining('MSG-25/25 · ${many.stamp}'),
          findsOneWidget,
          reason: 'После кнопки «Вниз» последнее сообщение обязано быть на экране',
        );
        expect(tester.chat.scrollController.position.pixels, lessThanOrEqualTo(2.0));
        expect(
          find.byIcon(Icons.arrow_downward_outlined),
          findsNothing,
          reason: 'Кнопка «Вниз» обязана исчезнуть с 1-го нажатия (жалоба Александра)',
        );
        expect(await _fullyRead(actorA, many.roomId), many.unreadIds.last);
        expect(await _notificationCount(actorA, many.roomId), 0);

        await tester.leaveToRoomList();
        await tester.findRoomTile(many);
        await tester.waitForUnreadBubbleState(many.roomId, visible: false);

        // Повторные входы ×3: точка НЕ возвращается, чат открывается на конце без отсечки и без кнопки «Вниз».
        for (var iter = 1; iter <= 3; iter++) {
          await tester.openSeededRoom(many);
          expect(
            tester.chat.scrollController.position.pixels,
            lessThanOrEqualTo(2.0),
            reason: 'Повторный вход #$iter: прочитанный чат обязан быть внизу',
          );
          expect(
            find.text('Непрочитанное'),
            findsNothing,
            reason: 'Повторный вход #$iter: отсечка «Непрочитанное» не должна возвращаться',
          );
          expect(
            find.byIcon(Icons.arrow_downward_outlined),
            findsNothing,
            reason: 'Повторный вход #$iter: кнопка «Вниз» не должна возвращаться',
          );
          await tester.leaveToRoomList();
          await tester.findRoomTile(many);
          await tester.waitForUnreadBubbleState(many.roomId, visible: false);
          expect(await _notificationCount(actorA, many.roomId), 0);
        }

        // ── Сценарий 4: Кнопка «Вниз» + быстрый выход (гонка ACK/dispose, AC-31/AC-32) ──
        await tester.findRoomTile(quickExit);
        await tester.waitForUnreadBubbleState(quickExit.roomId, visible: true);
        await tester.openSeededRoom(quickExit);
        tester.expectDividerInsideList();

        final downBtn3 = find.byIcon(Icons.arrow_downward_outlined);
        expect(downBtn3, findsWidgets);
        await tester.tap(downBtn3.last);
        // Быстрый выход (1.5с — воспроизводит быстрый уход назад в список)
        await tester.pumpFor(const Duration(milliseconds: 1500));
        await tester.leaveToRoomList();

        await tester.findRoomTile(quickExit);
        await tester.waitForUnreadBubbleState(
          quickExit.roomId,
          visible: false,
          timeout: const Duration(seconds: 15),
        );
        expect(await _fullyRead(actorA, quickExit.roomId), quickExit.unreadIds.last);
        expect(await _notificationCount(actorA, quickExit.roomId), 0);
      } finally {
        for (final c in seeded) {
          await actorA.leaveAndForget(c.roomId);
          await actorB.leaveAndForget(c.roomId);
        }
        await actorB.logout();
        await actorA.logout();
      }
    },
  );
}

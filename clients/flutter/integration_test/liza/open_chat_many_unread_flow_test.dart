// ledger:RL-read-receipt-viewport-based
// AC:RL-read-receipt-viewport-based/13
// AC:RL-read-receipt-viewport-based/23
// AC:RL-read-receipt-viewport-based/24
// AC:RL-read-receipt-viewport-based/25
// AC:RL-read-receipt-viewport-based/26
//
// LABA-2632 (AC-13): «чат с 50 непрочитанными, открыть и не листать — все 50
// отмечаются прочитанными». Корень: при открытии лента грузит из БД 30
// событий, `m.fully_read` в них нет → `requestHistory` → onUpdate → updateView
// → setReadMarker() ДО прокрутки к сепаратору (`_scrolledUp == false`) →
// ПОЛНАЯ квитанция на последнее событие. При 12 непрочитанных догрузка не
// нужна — поэтому LABA-2604 проверку прошла.
//
// Оракул — СЕРВЕР, не виджет: `m.fully_read` пользователя A и его
// `notification_count` по /sync отдельного устройства. Пользователь видит
// ровно это: вернулся в чат — «Непрочитанное» на месте, плитка не обнулилась.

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

/// Synapse две минуты отдаёт `/sync` без `since` из кэша: одинаковый запрос
/// вернул бы счётчик ДО прочтения. Уникальный фильтр — свой ключ кэша.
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

/// ∀N: 12 — сепаратор в первых 30 событиях (без догрузки), 31 и 50 — за
/// границей 30 (`requestHistory`, детерминированное окно бага), 300 — дальше
/// всего, что открытие догружает (кусок вокруг места чтения, 17.12.2026).
const _unreadCases = [12, 31, 50, 300];

Future<_Seeded> _seed(E2eActor reader, E2eActor writer, int n) async {
  // Группа, а не DM: у пары A–B один DM, повторный переиспользуется.
  final roomId = await writer.createGroupChat([
    reader.userId,
  ], name: 'LABA-2632 N=$n');
  await reader.joinRoom(roomId);
  final stamp = '${DateTime.now().millisecondsSinceEpoch}-$n';
  // Якорь: до него A всё прочитал (m.fully_read + m.read).
  final anchor = await writer.sendText(roomId, 'anchor $stamp');
  await reader.api.setReadMarker(roomId, mFullyRead: anchor, mRead: anchor);
  final sent = <String>[];
  for (var i = 1; i <= n; i++) {
    sent.add(await writer.sendText(roomId, 'unread $i · $stamp'));
  }
  return _Seeded(n, roomId, sent, stamp);
}

extension on WidgetTester {
  Future<void> pumpFor(Duration duration) async {
    final end = DateTime.now().add(duration);
    while (DateTime.now().isBefore(end)) {
      await pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> openRoom(_Seeded room) async {
    final tile = find.textContaining('unread ${room.n} · ${room.stamp}');
    await pumpFor(const Duration(seconds: 3));
    // Список ленивый: на низком экране (Android) нужный чат ниже сгиба и не
    // построен — листаем вниз, пока он не появится.
    final list = find
        .descendant(
          of: find.byType(ChatListViewBody),
          matching: find.byType(Scrollable),
        )
        .first;
    for (final dy in const [-300.0, 300.0]) {
      for (var i = 0; i < 12 && tile.evaluate().isEmpty; i++) {
        await drag(list, Offset(0, dy));
        await pumpFor(const Duration(milliseconds: 400));
      }
    }
    await waitUntil(tile, timeout: const Duration(seconds: 60));
    await tap(tile.first);
    await waitUntil(find.byType(ChatView));
    // Открытию, догрузке, позиционированию и дебаунсу квитанции — с запасом.
    await pumpFor(const Duration(seconds: 8));
  }

  Future<void> leaveRoom() async {
    LizaApp.router.go('/rooms');
    await waitUntil(find.byType(ChatListViewBody));
    await pump(const Duration(milliseconds: 500));
  }

  ChatController get chat =>
      widget<ChatEventList>(find.byType(ChatEventList)).controller;

  void expectDividerOnScreen() {
    final divider = find.text('Непрочитанное');
    expect(divider, findsOneWidget);
    final list = getRect(find.byType(ChatEventList));
    expect(list.contains(getCenter(divider)), isTrue);
  }
}

class _Seeded {
  final int n;
  final String roomId;
  final List<String> sent;
  final String stamp;
  _Seeded(this.n, this.roomId, this.sent, this.stamp);
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('LABA-2632: ∀N∈$_unreadCases непрочитанных → открыл, не листал → '
      'квитанция на видимое, НЕ на последнее; счётчик не обнулён', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({
      'chat.fluffy.show_no_google': false,
    });

    final actorA = await E2eActor.login(E2eConfig.homeserver, E2eConfig.userA);
    final actorB = await E2eActor.login(E2eConfig.homeserver, E2eConfig.userB);

    final seeded = <_Seeded>[];
    try {
      for (final n in _unreadCases) {
        seeded.add(await _seed(actorA, actorB, n));
      }

      app.main();
      await tester.ensureLizaHome();
      // Под integration_test движок не присылает lifecycle-сообщение, и
      // `lifecycleState` остаётся `inactive` → readableForeground=none глушит
      // ВСЕ квитанции (тест ложно-зелёный, баг маскируется). У пользователя
      // открытый чат — всегда `resumed`.
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();

      for (final c in seeded) {
        // Не листаем.
        await tester.openRoom(c);
        tester.expectDividerOnScreen();

        final fullyRead = await _fullyRead(actorA, c.roomId);
        final count = await _notificationCount(actorA, c.roomId);
        final index = c.sent.indexOf(fullyRead ?? '');
        debugPrint(
          'LABA-2632 oracle N=${c.n}: fully_read index=$index '
          '(last=${c.n - 1}) notification_count=$count',
        );

        expect(
          fullyRead,
          isNot(c.sent.last),
          reason: 'N=${c.n}: открыл и не листал — все помечены прочитанными',
        );
        // Точное число не сверяем: Synapse при квитанции во время открытого
        // /sync иногда держит прежний счётчик (до следующей полной квитанции).
        expect(
          count,
          greaterThan(0),
          reason: 'N=${c.n}: сервер обнулил счётчик — квитанция на последнее',
        );
        // LABA-1894: квитанция при открытии ОБЯЗАНА уйти — на видимое
        // (строго после якоря), иначе бейдж залипает до докрута.
        expect(
          index,
          greaterThanOrEqualTo(0),
          reason:
              'N=${c.n}: квитанция на видимое после позиционирования '
              'не ушла',
        );

        await tester.leaveRoom();
      }

      final far = seeded.last;
      Future<int> readIndex() async =>
          far.sent.indexOf(await _fullyRead(actorA, far.roomId) ?? '');

      // AC-26: пролистал часть, вышел, вернулся — отсечка на новом месте.
      final opened = await readIndex();
      await tester.openRoom(far);
      for (var i = 0; i < 4; i++) {
        await tester.drag(find.byType(ChatEventList), const Offset(0, -350));
        await tester.pumpFor(const Duration(seconds: 1));
      }
      await tester.leaveRoom();
      final stopped = await readIndex();
      debugPrint('oracle N=300 partial: $opened → $stopped');
      expect(stopped, inExclusiveRange(opened + 5, far.n - 1));
      await tester.openRoom(far);
      tester.expectDividerOnScreen();
      expect(
        find.textContaining('unread ${stopped + 1} · ${far.stamp}'),
        findsOneWidget,
        reason: 'последнее прочитанное — над отсечкой',
      );

      // AC-24: пролистал до низа живой ленты.
      final deadline = DateTime.now().add(const Duration(minutes: 4));
      while (!(tester.chat.timeline!.allowNewEvent &&
          tester.chat.scrollController.position.pixels <= 0)) {
        if (DateTime.now().isAfter(deadline)) fail('низ ленты не достигнут');
        await tester.drag(find.byType(ChatEventList), const Offset(0, -450));
        await tester.pumpFor(const Duration(milliseconds: 400));
      }
      await tester.pumpFor(const Duration(seconds: 4));
      expect(await _fullyRead(actorA, far.roomId), far.sent.last);
      expect(await _notificationCount(actorA, far.roomId), 0);
      await tester.leaveRoom();

      // AC-25: новый чат с 300 непрочитанными, сразу кнопка «вниз».
      final jump = await _seed(actorA, actorB, 300);
      seeded.add(jump);
      await tester.openRoom(jump);
      tester.expectDividerOnScreen();
      await tester.tap(find.byIcon(Icons.arrow_downward_outlined).last);
      await tester.pumpFor(const Duration(seconds: 5));
      expect(find.textContaining('unread 300 · ${jump.stamp}'), findsOneWidget);
      expect(await _fullyRead(actorA, jump.roomId), jump.sent.last);
      expect(await _notificationCount(actorA, jump.roomId), 0);
    } finally {
      for (final c in seeded) {
        await actorA.leaveAndForget(c.roomId);
        await actorB.leaveAndForget(c.roomId);
      }
      await actorB.logout();
      await actorA.logout();
    }
  });
}

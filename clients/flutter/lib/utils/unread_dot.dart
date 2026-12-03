import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:matrix/matrix.dart';

import 'package:liza/utils/journey.dart';
import 'package:liza/utils/media_qoe_reporter.dart';
import 'package:liza/utils/media_qoe_session.dart';
import 'package:liza/utils/news_audience.dart';
import 'package:liza/utils/unseen_messages.dart';

/// Что рисует точка/пузырь комнаты в списке чатов. Единый предикат для
/// `UnreadBubble` и датчика `unread_dot`: второй формулы нет.
class UnreadDotState {
  const UnreadDotState({
    required this.unread,
    required this.hasNotifications,
    required this.hasNewMessages,
    required this.branch,
  });

  factory UnreadDotState.of(Room room) {
    final newsHiddenTail = room.hasNewsAudienceHiddenTail;
    final hasNew = room.hasUnseenMessages && !newsHiddenTail;
    return UnreadDotState(
      unread: room.isUnread && !newsHiddenTail,
      hasNotifications: room.notificationCount > 0 && !newsHiddenTail,
      hasNewMessages: hasNew,
      branch: hasNew ? room.unseenBranch : 'none',
    );
  }

  final bool unread;
  final bool hasNotifications;
  final bool hasNewMessages;

  /// Ветка `unseenWithOverlay`, давшая `hasNewMessages` (иначе `none`).
  final String branch;

  bool get shown => unread || hasNewMessages;

  /// Точка без серверного основания: счётчик /sync нулевой, ручной метки нет.
  bool isCandidate(Room room) =>
      shown &&
      !hasNotifications &&
      !room.markedUnread &&
      room.highlightCount == 0;
}

/// Датчик `unread_dot`: точка у комнаты держится, хотя серверный счётчик
/// нулевой. Только читает — рендер и модели прочтения не меняет.
abstract final class JourneyUnreadDot {
  static const holdMs = 30 * 1000;

  static final _since = <String, _Dot>{};
  static final _reported = <String>{};
  static final _subs = <String, StreamSubscription>{};

  /// Комната, открытая на экране прямо сейчас (точку в ней не меряем).
  static String? Function() activeRoomId = () => null;
  static bool Function() inForeground = () =>
      WidgetsBinding.instance.lifecycleState == null ||
      WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;
  static bool Function(Client client) reportsFor =
      MediaQoeReporter.journey.reportsFor;

  static void attach(Client client) {
    final name = client.clientName;
    if (_subs.containsKey(name)) return;
    _subs[name] = client.onSync.stream.listen(
      (_) => _guard(() => scan(client)),
    );
    _clients[name] = client;
  }

  static final _clients = <String, Client>{};

  static void detach(String clientName) {
    _since.removeWhere((k, _) => k.startsWith('$clientName|'));
    _clients.remove(clientName);
    unawaited(_subs.remove(clientName)?.cancel());
  }

  @visibleForTesting
  static void resetForTest() {
    for (final n in _clients.keys.toList()) {
      detach(n);
    }
    _since.clear();
    _reported.clear();
  }

  static void _guard(void Function() f) {
    try {
      f();
    } catch (_) {}
  }

  @visibleForTesting
  static void scan(Client client) {
    if (!reportsFor(client)) return;
    final now = Journey.clock();
    if (!inForeground()) {
      // Скан идёт по sync (long-poll ≤30 с), без таймера: отсчёт по wall-clock
      // и сбрасывается в фоне. Таймер в фоне замерзает: отсчёт «30 с» начинаем заново после возврата.
      _since.removeWhere((k, _) => k.startsWith('${client.clientName}|'));
      return;
    }
    final active = activeRoomId();
    final live = <String>{};
    for (final room in client.rooms) {
      if (room.id == active || room.membership != Membership.join) continue;
      final state = UnreadDotState.of(room);
      final key = '${client.clientName}|${room.id}';
      if (!state.isCandidate(room)) {
        final was = _since.remove(key);
        if (was != null && was.reported == null) {
          _report(room, 'cleared', state.branch, now - was.at, was);
        }
        continue;
      }
      live.add(key);
      final dot = _since.putIfAbsent(key, () => _Dot(now, state.branch));
      if (now - dot.at < holdMs || dot.reported != null) continue;
      final ambiguous = room.encrypted;
      dot.reported = ambiguous ? 'ambiguous' : 'stale';
      _report(room, dot.reported!, state.branch, now - dot.at, dot);
    }
  }

  static void _report(
    Room room,
    String outcome,
    String branch,
    int waitMs,
    _Dot dot,
  ) {
    final dedupe = '${room.client.clientName}|${room.id}|$outcome|$branch';
    if (!_reported.add(dedupe)) return;
    if (_reported.length > 500) _reported.clear();
    Journey.record('unread_dot', outcome, {
      'cause':
          const {
            'unknown_coverage',
            'own_empty',
            'sdk_fallback',
            'ordinal',
          }.contains(branch)
          ? branch
          : 'other',
      'wait_ms': waitMs.clamp(0, 86400000),
      'e2ee': room.encrypted,
      ...MediaQoe.tags(roomId: room.id),
    });
  }
}

class _Dot {
  _Dot(this.at, this.branch);
  final int at;
  final String branch;
  String? reported;
}

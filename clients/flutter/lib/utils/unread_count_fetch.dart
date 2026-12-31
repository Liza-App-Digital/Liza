import 'dart:async';
import 'dart:convert';

import 'package:flutter/widgets.dart';
import 'package:matrix/matrix.dart';

import 'package:liza/utils/chat_topology.dart';
import 'package:liza/utils/confirmed_read_state.dart';
import 'package:liza/utils/matrix_sdk_extensions/filtered_timeline_extension.dart';
import 'package:liza/utils/read_marker_logic.dart';
import 'package:liza/utils/unseen_messages.dart';

/// Дочёт числа непрочитанных с сервера, когда своей квитанции в локальной
/// ленте нет (чат давно не открывали, `limited`-sync стёр ленту). Только для
/// построенных строк списка — не скан всех комнат: `/context` на квитанцию,
/// затем `/messages` вперёд, та же формула [countUnreadAfter], что у пилюли
/// и датчика. 100 и больше — «99+», дальше не листаем.
abstract final class UnreadCountFetch {
  static const maxParallel = 2;
  static const pageLimit = 100;
  static const maxPages = 5;
  static const timeout = Duration(seconds: 10);

  /// Повтор временной сетевой ошибки дочёта: ошибка не кэшируется вечно.
  static const retryCooldown = Duration(seconds: 30);

  /// Хватит для «99+»: точнее не нужно.
  static const enough = 100;

  static var _clients = Expando<_ClientFetch>();
  static var _running = 0;
  // Слоты общие для всех аккаунтов. Держим только клиентов с очередью.
  static final _pending = Set<Client>.identity();

  static DateTime Function() clock = DateTime.now;

  static bool Function() inForeground = () {
    final state = WidgetsBinding.instance.lifecycleState;
    return state == null || state == AppLifecycleState.resumed;
  };

  /// Подменяется в тестах: сетевая часть без сервера.
  @visibleForTesting
  static Future<int?> Function(Room room, String anchor) fetcher = _fetch;

  static List<String> _normalizeAnchors(Iterable<String> anchors) {
    final unique = <String>{
      for (final a in anchors)
        if (a.isNotEmpty) a,
    }.toList()
      ..sort();
    return unique;
  }

  static String _key(List<String> anchors, String lastId) =>
      '${anchors.join(',')}|$lastId';

  static _ClientFetch _scope(Client client) {
    final existing = _clients[client];
    if (existing != null && existing.user == client.userID) return existing;
    return _clients[client] = _ClientFetch(client.userID);
  }

  /// Готовое число для текущей квитанции и последнего события, иначе `null`.
  static int? lookup(Room room, String anchor, String lastId) =>
      lookupAnchors(room, [anchor], lastId);

  /// Готовое число для всех кандидатных квитанций комнаты и [lastId].
  static int? lookupAnchors(
    Room room,
    Iterable<String> anchors,
    String lastId,
  ) {
    final normalized = _normalizeAnchors(anchors);
    if (normalized.isEmpty) return null;
    final scope = _clients[room.client];
    if (scope == null || scope.user != room.client.userID) return null;
    final entry = scope.results[room.id];
    if (entry == null || entry.key != _key(normalized, lastId)) return null;
    return entry.count;
  }

  /// Попросить число для построенной строки. Повторный вызов с тем же ключом
  /// ничего не делает, пока результат свеж; временная ошибка истекает через
  /// [retryCooldown] и допускает повторную попытку для актуальной строки.
  static void want(Room room, String anchor, String lastId) =>
      wantAnchors(room, [anchor], lastId);

  /// Попросить точный дочёт для всех кандидатных квитанций комнаты до единой
  /// верхней границы [lastId] (LABA-3366).
  static void wantAnchors(
    Room room,
    Iterable<String> anchors,
    String lastId,
  ) {
    final normalized = _normalizeAnchors(anchors);
    if (normalized.isEmpty) return;
    final scope = _scope(room.client);
    final key = _key(normalized, lastId);
    final entry = scope.results[room.id];
    if (entry != null && entry.key == key) {
      final retryAt = entry.retryAfterMs;
      if (retryAt == null || clock().millisecondsSinceEpoch < retryAt) {
        return;
      }
      scope.results.remove(room.id);
    }
    if (scope.queue.any((r) => r.room.id == room.id && r.key == key)) return;
    if (scope.inflight[room.id]?.key == key) return;
    scope.queue.removeWhere((r) => r.room.id == room.id);
    scope.queue.add(
      _Want(
        room,
        normalized,
        lastId,
        key,
        hadAnchors: room.unreadCountAnchors.isNotEmpty,
        hadLast: room.lastEvent?.eventId != null,
      ),
    );
    _pending.add(room.client);
    scheduleMicrotask(_pump);
  }

  static void _pump() {
    if (!inForeground()) {
      for (final client in _pending) {
        _clients[client]?.queue.clear();
      }
      _pending.clear();
      return;
    }
    while (_running < maxParallel && _pending.isNotEmpty) {
      final client = _pending.first;
      _pending.remove(client);
      final scope = _clients[client];
      if (scope == null || scope.user != client.userID || scope.queue.isEmpty) {
        continue;
      }
      final want = scope.queue.removeAt(0);
      if (scope.queue.isNotEmpty) _pending.add(client);
      // Пока запрос ждал свободного места, чат могли заглушить или прочитать.
      if (want.room.badgeRowCount == null) continue;
      final token = ++scope.generation;
      scope.inflight[want.room.id] = (key: want.key, token: token);
      _running++;
      unawaited(_run(client, scope, want, token));
    }
  }

  static Future<void> _run(
    Client client,
    _ClientFetch scope,
    _Want want,
    int token,
  ) async {
    int? count;
    var failed = false;
    try {
      final future = identical(fetcher, _fetch)
          ? _fetchAllAnchors(want.room, want.anchors, want.lastId)
          : _fetchAllWithCustom(want.room, want.anchors);
      count = await future.timeout(timeout);
    } catch (error) {
      failed = true;
      Logs().v('UnreadCountFetch: не досчитали', error);
    } finally {
      _running--;
    }
    if (identical(_clients[client], scope) && scope.user == client.userID) {
      final currentInflight = scope.inflight[want.room.id];
      // Поздний ответ старого поколения не имеет права перезаписать более
      // свежий запрос или результат той же комнаты.
      if (currentInflight != null && currentInflight.token == token) {
        scope.inflight.remove(want.room.id);
        final currentRoom = client.getRoomById(want.room.id);
        final currentAnchors = _normalizeAnchors(want.room.unreadCountAnchors);
        final currentPrimary = want.room.unreadCountAnchor;
        final currentLast = want.room.lastEvent?.eventId;
        final singleMatchesPrimary =
            want.anchors.length == 1 && currentPrimary == want.anchors.single;
        final anchorsMatch = want.hadAnchors
            ? (_listEquals(currentAnchors, want.anchors) ||
                singleMatchesPrimary)
            : (currentAnchors.isEmpty ||
                _listEquals(currentAnchors, want.anchors) ||
                singleMatchesPrimary);
        final lastMatches = want.hadLast
            ? currentLast == want.lastId
            : (currentLast == null || currentLast == want.lastId);
        final stillMatchesRoom =
            (currentRoom == null || identical(currentRoom, want.room)) &&
            anchorsMatch &&
            lastMatches;
        if (stillMatchesRoom) {
          scope.results[want.room.id] = (
            key: want.key,
            count: count,
            retryAfterMs: failed
                ? clock().millisecondsSinceEpoch + retryCooldown.inMilliseconds
                : null,
          );
          ConfirmedReadState.forClient(client).invalidateProjection();
        }
      }
    }
    // Даже после выхода из аккаунта освободившийся слот нужен остальным.
    _pump();
  }

  static bool _listEquals(List<String> a, List<String> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  static Future<int?> _fetchAllWithCustom(
    Room room,
    List<String> anchors,
  ) async {
    int? best;
    for (final anchor in anchors) {
      final n = await fetcher(room, anchor);
      if (n == null) return null;
      if (best == null || n < best) best = n;
    }
    return best;
  }

  /// Разрешаем ВСЕ кандидатные якоря до ЕДИНОЙ верхней границы [lastId].
  /// Берём минимум (новейший по серверной ленте якорь). Если один якорь уже
  /// точно разрешился в `best`, а при обходе другого вперёд счётчик строго
  /// превысил `best`, второй якорь гарантированно старее и отсекается без
  /// срыва результата (например, устаревший `fullyRead` при свежей квитанции).
  static Future<int?> _fetchAllAnchors(
    Room room,
    List<String> anchors,
    String lastId,
  ) async {
    final primary = room.unreadCountAnchor;
    final ordered = [
      if (primary != null && anchors.contains(primary)) primary,
      for (final a in anchors)
        if (a != primary) a,
    ];
    int? best;
    for (final anchor in ordered) {
      final n = await _fetchUntil(
        room,
        anchor,
        lastId,
        stopAfterCount: best,
      );
      if (n == null) {
        // Если более актуальный якорь уже дал достоверный счётчик, недоступность
        // вспомогательного устаревшего курсора не должна обнулять результат.
        if (best != null) continue;
        return null;
      }
      if (best == null || n < best) best = n;
      if (best == 0) return 0;
    }
    return best;
  }

  static const _filter = {
    'not_types': [EventTypes.Reaction, EventTypes.Redaction],
    'lazy_load_members': true,
  };

  static Future<int?> _fetch(Room room, String anchor) =>
      _fetchUntil(room, anchor, null);

  static Future<int?> _fetchUntil(
    Room room,
    String anchor,
    String? lastId, {
    int? stopAfterCount,
  }) async {
    if (lastId != null && anchor == lastId) return 0;
    final client = room.client;
    final me = client.userID;
    final context = await client.getEventContext(room.id, anchor, limit: 0);
    var from = context.end;
    if (from == null) return null;
    final filter = jsonEncode(_filter);
    final lastFilteredOut =
        lastId != null &&
        room.lastEvent?.eventId == lastId &&
        (room.lastEvent!.type == EventTypes.Reaction ||
            room.lastEvent!.type == EventTypes.Redaction);
    var count = 0;
    for (var page = 0; page < maxPages; page++) {
      final response = await client.getRoomEvents(
        room.id,
        Direction.f,
        from: from,
        limit: pageLimit,
        filter: filter,
      );
      for (final raw in response.chunk) {
        var event = Event.fromMatrixEvent(raw, room);
        if (event.type == EventTypes.Encrypted && client.encryption != null) {
          try {
            event = await client.encryption!.decryptRoomEvent(event);
          } catch (_) {}
        }
        if (event.isVisibleInGui && countsAsUnread(event, me)) count++;
        if (count >= enough) return enough;
        if (stopAfterCount != null && count > stopAfterCount) {
          return count;
        }
        // Ограничиваем подсчёт захваченным хвостом снимка: пришедшие позже
        // сообщения относятся уже к следующему ключу (anchors|newLastId).
        if (lastId != null && event.eventId == lastId) return count;
      }
      final end = response.end;
      // По спецификации Matrix (/messages) пустой chunk с непустым новым
      // токеном end — не конец истории (события могли быть отфильтрованы
      // сервером); идём дальше до отсутствия/повтора end в пределах maxPages.
      if (end == null || end.isEmpty || end == from) {
        // Если задана верхняя граница lastId и она не попала в отфильтрованные
        // типы, но при этом не встретилась на пути вперёд до конца ленты —
        // граница не подтверждена (возможен разрыв или якорь новее lastId).
        if (lastId != null && !lastFilteredOut) return null;
        return count;
      }
      from = end;
    }
    // Страницы кончились раньше ленты и до сотни не дошли: числа не знаем.
    return null;
  }

  static void detach(Client client) {
    _pending.remove(client);
    final scope = _clients[client];
    if (scope == null) return;
    scope.queue.clear();
    scope.inflight.clear();
    scope.results.clear();
    _clients[client] = null;
  }

  @visibleForTesting
  static void reset() {
    _clients = Expando<_ClientFetch>();
    _pending.clear();
    _running = 0;
    fetcher = _fetch;
    clock = DateTime.now;
  }

  @visibleForTesting
  static int get running => _running;
}

class _ClientFetch {
  _ClientFetch(this.user);
  final String? user;
  var generation = 0;
  final queue = <_Want>[];
  final inflight = <String, ({String key, int token})>{};
  final results = <String, ({String key, int? count, int? retryAfterMs})>{};
}

class _Want {
  _Want(
    this.room,
    this.anchors,
    this.lastId,
    this.key, {
    required this.hadAnchors,
    required this.hadLast,
  });
  final Room room;
  final List<String> anchors;
  final String lastId;
  final String key;
  final bool hadAnchors;
  final bool hadLast;
}

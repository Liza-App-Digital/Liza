import 'dart:async';
import 'dart:convert';

import 'package:flutter/widgets.dart';
import 'package:matrix/matrix.dart';

import 'package:liza/utils/chat_topology.dart';
import 'package:liza/utils/confirmed_read_state.dart';
import 'package:liza/utils/matrix_sdk_extensions/filtered_timeline_extension.dart';
import 'package:liza/utils/read_marker_logic.dart';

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

  /// Хватит для «99+»: точнее не нужно.
  static const enough = 100;

  static var _clients = Expando<_ClientFetch>();
  static var _running = 0;
  // Слоты общие для всех аккаунтов. Держим только клиентов с очередью.
  static final _pending = Set<Client>.identity();

  static bool Function() inForeground = () {
    final state = WidgetsBinding.instance.lifecycleState;
    return state == null || state == AppLifecycleState.resumed;
  };

  /// Подменяется в тестах: сетевая часть без сервера.
  @visibleForTesting
  static Future<int?> Function(Room room, String anchor) fetcher = _fetch;

  static String _key(String anchor, String lastId) => '$anchor|$lastId';

  static _ClientFetch _scope(Client client) {
    final existing = _clients[client];
    if (existing != null && existing.user == client.userID) return existing;
    return _clients[client] = _ClientFetch(client.userID);
  }

  /// Готовое число для текущей квитанции и последнего события, иначе `null`.
  static int? lookup(Room room, String anchor, String lastId) {
    final scope = _clients[room.client];
    if (scope == null || scope.user != room.client.userID) return null;
    final entry = scope.results[room.id];
    if (entry == null || entry.key != _key(anchor, lastId)) return null;
    return entry.count;
  }

  /// Попросить число для построенной строки. Повторный вызов с тем же ключом
  /// ничего не делает, ошибка кэшируется до смены квитанции или события.
  static void want(Room room, String anchor, String lastId) {
    final scope = _scope(room.client);
    final key = _key(anchor, lastId);
    final entry = scope.results[room.id];
    if (entry != null && entry.key == key) return;
    if (scope.queue.any((r) => r.room.id == room.id && r.key == key)) return;
    if (scope.inflight[room.id] == key) return;
    scope.queue.removeWhere((r) => r.room.id == room.id);
    scope.queue.add(_Want(room, anchor, key));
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
      scope.inflight[want.room.id] = want.key;
      _running++;
      unawaited(_run(client, scope, want));
    }
  }

  static Future<void> _run(
    Client client,
    _ClientFetch scope,
    _Want want,
  ) async {
    int? count;
    try {
      count = await fetcher(want.room, want.anchor).timeout(timeout);
    } catch (error) {
      Logs().v('UnreadCountFetch: не досчитали', error);
    } finally {
      _running--;
    }
    if (identical(_clients[client], scope) && scope.user == client.userID) {
      if (scope.inflight[want.room.id] == want.key) {
        scope.inflight.remove(want.room.id);
      }
      scope.results[want.room.id] = (key: want.key, count: count);
      ConfirmedReadState.forClient(client).invalidateProjection();
    }
    // Даже после выхода из аккаунта освободившийся слот нужен остальным.
    _pump();
  }

  static const _filter = {
    'not_types': [EventTypes.Reaction, EventTypes.Redaction],
    'lazy_load_members': true,
  };

  static Future<int?> _fetch(Room room, String anchor) async {
    final client = room.client;
    final me = client.userID;
    final context = await client.getEventContext(room.id, anchor, limit: 0);
    var from = context.end;
    if (from == null) return null;
    final filter = jsonEncode(_filter);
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
      }
      final end = response.end;
      // Конец ленты: следующего токена нет или страница пуста.
      if (end == null || response.chunk.isEmpty) return count;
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
  }

  @visibleForTesting
  static int get running => _running;
}

class _ClientFetch {
  _ClientFetch(this.user);
  final String? user;
  final queue = <_Want>[];
  final inflight = <String, String>{};
  final results = <String, ({String key, int? count})>{};
}

class _Want {
  _Want(this.room, this.anchor, this.key);
  final Room room;
  final String anchor;
  final String key;
}

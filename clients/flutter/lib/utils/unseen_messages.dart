import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:matrix/matrix.dart';

import 'package:liza/utils/news_audience.dart';
import 'package:liza/utils/confirmed_read_state.dart';
import 'package:liza/utils/read_marker_logic.dart';
import 'package:liza/utils/unread_count_fetch.dart';

/// Проекция покрытия preview. UNKNOWN сохраняет прежний SDK fallback, но не
/// становится доказательством прочтения для ACK или мониторинга.
extension UnseenMessages on Room {
  /// Собственные курсоры, уже дошедшие до SDK через `/sync`.
  List<String> get _sdkOwnReadEventIds {
    final receipts = receiptState.global;
    final ids = <String>{
      if (receipts.ownPrivate != null) receipts.ownPrivate!.eventId,
      if (receipts.ownPublic != null) receipts.ownPublic!.eventId,
    }..remove('');
    // Совместимость с сохранённым старым receipt-state без private/public.
    if (ids.isEmpty) {
      final legacy = receipts.latestOwnReceipt?.eventId;
      if (legacy != null && legacy.isNotEmpty) ids.add(legacy);
    }
    if (ids.isEmpty && fullyRead.isNotEmpty) ids.add(fullyRead);
    return ids.toList();
  }

  /// Единый набор собственных доказанных курсоров чтения (SDK + HTTP 200 ACK).
  /// Позволяет не проваливаться в `own_empty` при `sync_stall`, при этом
  /// полное обнуление на `lastEvent` остаётся строго под `ConfirmedReadState.covers`.
  List<String> get _ownReadEventIds {
    final ids = _sdkOwnReadEventIds;
    final acked = ConfirmedReadState.existing(client)?.acknowledgedCursorFor(
      this,
    );
    if (acked != null && acked.isNotEmpty && !ids.contains(acked)) {
      ids.add(acked);
    }
    return ids;
  }

  /// Какая ветка [unseenWithOverlay] держит «непрочитано» — для датчика точки
  /// Эталона (`unread_dot`). Зеркалит порядок проверок; на результат не влияет.
  String get unseenBranch {
    final localRead = ConfirmedReadState.forClient(client);
    if (localRead.covers(this) == true) return 'none';
    final last = lastEvent;
    if (last?.isHiddenByNewsAudience == true) return 'none';
    if (localRead.hasUnknownCoverage(this) == true && notificationCount > 0) {
      return 'unknown_coverage';
    }
    if (last == null || !client.roomPreviewLastEvents.contains(last.type)) {
      return 'none';
    }
    if (last.senderId == client.userID) return 'none';
    final sdkOwn = _sdkOwnReadEventIds;
    final own = _ownReadEventIds;
    if (own.isEmpty) return 'own_empty';
    if (sdkOwn.contains(last.eventId) || fullyRead == last.eventId) {
      return 'none';
    }
    if (localRead.acknowledgedCoversCurrentTail(this)) {
      return 'none';
    }
    final acked = localRead.acknowledgedCursorFor(this);
    if (acked == last.eventId &&
        notificationCount == 0 &&
        highlightCount == 0 &&
        !localRead.hasUnknownCoverage(this)) {
      return 'none';
    }
    return UnseenOrderCache.lookup(this) == null ? 'sdk_fallback' : 'ordinal';
  }

  bool get hasUnseenMessages =>
      unseenWithOverlay(ConfirmedReadState.forClient(client));

  /// Все уникальные собственные якоря-квитанции комнаты для серверного дочёта
  /// (LABA-3366): единый набор доказанных курсоров (`ownPrivate`, `ownPublic`,
  /// локальный HTTP 200 ACK и `fullyRead`) для локального расчёта, серверного
  /// дочёта и ключа кэша.
  List<String> get unreadCountAnchors {
    final receipts = receiptState.global;
    final acked = ConfirmedReadState.existing(client)?.acknowledgedCursorFor(
      this,
    );
    final ids = <String>{
      if (receipts.ownPrivate != null && receipts.ownPrivate!.eventId.isNotEmpty)
        receipts.ownPrivate!.eventId,
      if (receipts.ownPublic != null && receipts.ownPublic!.eventId.isNotEmpty)
        receipts.ownPublic!.eventId,
      if (receipts.ownPrivate == null &&
          receipts.ownPublic == null &&
          receipts.latestOwnReceipt != null &&
          receipts.latestOwnReceipt!.eventId.isNotEmpty)
        receipts.latestOwnReceipt!.eventId,
      if (acked != null && acked.isNotEmpty) acked,
      if (fullyRead.isNotEmpty) fullyRead,
    };
    final list = ids.toList()..sort();
    return list;
  }

  /// Своя квитанция, от которой сервер досчитывает число в строке списка.
  ///
  /// Если локальный HTTP 200 ACK новее застрявшего SDK-снимка (например,
  /// пользователь прочитал `m1`, получил HTTP 200, а за время `sync_stall`
  /// пришли `m2..m4` без эха квитанции), выбираем ACK `m1` — иначе серверный
  /// дочёт стартовал бы от старого `m0` и завышал счётчик (4 вместо 3).
  String? get unreadCountAnchor {
    final local = ConfirmedReadState.existing(client);
    final acked = local?.acknowledgedCursorFor(this);
    if (acked != null &&
        acked.isNotEmpty &&
        local!.isAcknowledgedNewerThanSdk(this)) {
      return acked;
    }
    final id = receiptState.global.latestOwnReceipt?.eventId;
    if (id != null && id.isNotEmpty) return id;
    if (fullyRead.isNotEmpty) return fullyRead;
    if (acked != null && acked.isNotEmpty) return acked;
    return null;
  }

  bool unseenWithOverlay(ConfirmedReadState? localRead) {
    if (localRead?.covers(this) == true) return false;
    final last = lastEvent;
    if (last?.isHiddenByNewsAudience == true) return false;
    if (localRead?.hasUnknownCoverage(this) == true && notificationCount > 0) {
      return true;
    }
    if (last == null || !client.roomPreviewLastEvents.contains(last.type)) {
      return false;
    }
    if (last.senderId == client.userID) return false;
    final sdkOwn = _sdkOwnReadEventIds;
    final own = _ownReadEventIds;
    if (own.isEmpty) return true;
    if (sdkOwn.contains(last.eventId) || fullyRead == last.eventId) {
      return false;
    }
    if (localRead?.acknowledgedCoversCurrentTail(this) == true) {
      return false;
    }
    final acked = localRead?.acknowledgedCursorFor(this);
    if (acked == last.eventId &&
        notificationCount == 0 &&
        highlightCount == 0 &&
        localRead?.hasUnknownCoverage(this) != true) {
      return false;
    }
    return UnseenOrderCache.lookup(this) ?? hasNewMessages;
  }

  _OrderInput? get _orderInput {
    final localRead = ConfirmedReadState.existing(client);
    if (localRead?.covers(this) == true ||
        localRead?.acknowledgedCoversCurrentTail(this) == true) {
      return null;
    }
    final last = lastEvent;
    if (last == null ||
        !client.roomPreviewLastEvents.contains(last.type) ||
        last.senderId == client.userID ||
        last.isHiddenByNewsAudience) {
      return null;
    }
    final sdkOwn = _sdkOwnReadEventIds;
    final acked = localRead?.acknowledgedCursorFor(this);
    final ackedCoversZeroCount =
        acked == last.eventId &&
        notificationCount == 0 &&
        highlightCount == 0 &&
        localRead?.hasUnknownCoverage(this) != true;
    if ((sdkOwn.isEmpty && (acked == null || acked.isEmpty)) ||
        sdkOwn.contains(last.eventId) ||
        fullyRead == last.eventId ||
        ackedCoversZeroCount) {
      return null;
    }
    final receipts = receiptState.global;
    return (
      private: receipts.ownPrivate?.eventId,
      public: receipts.ownPublic?.eventId,
      privateTs: receipts.ownPrivate?.ts,
      publicTs: receipts.ownPublic?.ts,
      latestTs: receipts.latestOwnReceipt?.ts,
      legacy: receipts.ownPrivate == null && receipts.ownPublic == null
          ? receipts.latestOwnReceipt?.eventId
          : null,
      fully: fullyRead,
      acked: acked,
      preview: last.eventId,
      sender: last.senderId,
      type: last.type,
      timestamp: last.originServerTs.millisecondsSinceEpoch,
    );
  }
}

typedef _OrderInput = ({
  String? private,
  String? public,
  int? privateTs,
  int? publicTs,
  int? latestTs,
  String? legacy,
  String fully,
  String? acked,
  String preview,
  String sender,
  String type,
  int timestamp,
});

/// Кэш не разделяется между Client/user/Room. UNKNOWN тоже кэшируется до
/// изменения tuple или завершённого изменения данных именно этой комнаты.
abstract final class UnseenOrderCache {
  /// Максимальный срок показа временного (provisional) подтверждённого числа
  /// при пересчёте после смены хвоста с неизменными якорями (LABA-3366).
  /// Отсчитывается от ПЕРВОЙ потери актуальности и не продлевается.
  static const provisionalTtl = Duration(seconds: 5);

  @visibleForTesting
  static DateTime Function() clock = DateTime.now;

  static var _clients = Expando<_ClientOrder>();
  static final _queue = <_OrderRequest>[];
  static final _busyClients = <Client>{};
  static var _physicalReads = 0;
  static var _startsThisTurn = 0;
  static Timer? _nextTurn;
  static Completer<void>? _turnEnded;

  static _ClientOrder _scope(Client client) {
    final existing = _clients[client];
    if (existing != null && existing.user == client.userID && existing.active) {
      return existing;
    }
    if (existing != null) _retire(existing);
    return _clients[client] = _ClientOrder(client);
  }

  static _RoomOrder _room(Room room) {
    final scope = _scope(room.client);
    final existing = scope.rooms[room.id];
    if (existing != null && identical(existing.room, room)) return existing;
    return scope.rooms[room.id] = _RoomOrder(room);
  }

  static bool? lookup(Room room) {
    final scope = _clients[room.client];
    if (scope == null || !scope.active || scope.user != room.client.userID) {
      return null;
    }
    final state = scope.rooms[room.id];
    if (state == null || !identical(state.room, room)) return null;
    final entry = state.request;
    if (entry == null || !entry.current || !entry.settled) return null;
    return entry.unseen;
  }

  static bool _sameReceiptAnchors(_OrderInput a, _OrderInput b) =>
      a.private == b.private &&
      a.public == b.public &&
      a.legacy == b.legacy &&
      a.fully == b.fully &&
      a.acked == b.acked;

  /// Совместимая обёртка над [countStateFor] без поля `provisional`.
  static ({bool known, int? count}) countFor(Room room) {
    final s = countStateFor(room);
    return (known: s.known, count: s.count);
  }

  /// Число непрочитанных по локальной ленте (5-состоятельный контракт LABA-3366):
  /// 1. Актуальный снимок (`known: true`) → точное число.
  /// 2. Первый расчёт → `count: null` (показывается `badgeRowCount`).
  /// 3. Те же якоря, пересчёт в полёте до [provisionalTtl] от первой потери
  ///    актуальности → прошлое подтверждённое число (`provisional: true`).
  /// 4. Истёк [provisionalTtl] или ошибка/таймаут расчёта → `count: null`.
  /// 5. Сменились аккаунт, комната или якоря квитанций → немедленная
  ///    инвалидация старого `exact`.
  static ({bool known, int? count, bool provisional}) countStateFor(Room room) {
    final scope = _clients[room.client];
    if (scope == null || !scope.active || scope.user != room.client.userID) {
      return (known: false, count: null, provisional: false);
    }
    final state = scope.rooms[room.id];
    if (state == null || !identical(state.room, room)) {
      return (known: false, count: null, provisional: false);
    }
    final entry = state.request;
    final known =
        entry != null &&
        entry.current &&
        entry.settled &&
        !entry.expired &&
        !entry.failed;
    if (known) {
      return (known: true, count: state.count, provisional: false);
    }
    final currentInput = room._orderInput;
    if (currentInput == null ||
        state.confirmedInput == null ||
        !_sameReceiptAnchors(state.confirmedInput!, currentInput)) {
      state.clearConfirmed();
      return (known: false, count: null, provisional: false);
    }
    if (state.lastFailed) {
      state.clearConfirmed();
      return (known: false, count: null, provisional: false);
    }
    final now = clock();
    final staleSince = state.staleSince ??= now;
    final elapsed = now.difference(staleSince);
    if (elapsed > provisionalTtl) {
      state.clearConfirmed();
      return (known: false, count: null, provisional: false);
    }
    state.armProvisionalExpiry(provisionalTtl - elapsed);
    final confirmed = state.confirmedCount;
    if (confirmed == null) {
      return (known: false, count: null, provisional: false);
    }
    return (known: false, count: confirmed, provisional: true);
  }

  /// Самая новая своя квитанция, лежащая в локальной ленте (единый набор
  /// доказанных курсоров с `resolveReadPositionEventId`: private/public/legacy/
  /// acked/fullyRead — P0.4).
  static String? _anchor(List<String> ids, _OrderInput input) {
    final receipts = <String>{
      ?input.private,
      ?input.public,
      ?input.legacy,
      ?input.acked,
      if (input.fully.isNotEmpty) input.fully,
    };
    String? best;
    var bestIdx = -1;
    for (final receipt in receipts) {
      final i = ids.indexOf(receipt);
      if (i >= 0 && (bestIdx < 0 || i < bestIdx)) {
        best = receipt;
        bestIdx = i;
      }
    }
    return best;
  }

  /// `limited`-sync стирает ленту комнаты целиком (SDK `deleteTimelineForRoom`),
  /// поэтому квитанция в локальной ленте означает непрерывную ленту от неё до
  /// конца — счёт точный. Нет квитанции — `null`, не догадка.
  ///
  /// `torn` — в списке ленты есть событие, которого нет среди прочитанных
  /// строк: чтение вне транзакции попало в середину записи sync (SDK отдаёт
  /// список из кэша, а события — из базы, где их до commit ещё нет). Такой
  /// счёт занижен вплоть до нуля.
  static Future<({List<String> ids, int? count, bool torn})> _load(
    Room room,
    _OrderInput input,
  ) async {
    final database = room.client.database;
    final ids = await database.getEventIdList(room);
    int? count;
    var torn = false;
    final anchor = _anchor(ids, input);
    if (anchor != null && _coverage(ids, input) == true) {
      final span = ids.indexOf(anchor) + 1;
      final events = await database.getEventList(room, limit: span);
      final read = {for (final e in events) e.eventId};
      torn = ids.take(span).any((id) => !read.contains(id));
      final n = countUnreadAfter(events, anchor, room.client.userID);
      if (n >= 0) count = n;
    }
    return (ids: ids, count: count, torn: torn);
  }

  @visibleForTesting
  static bool? decide({
    required List<String> eventIdsNewestFirst,
    required String receiptEventId,
    required String lastEventId,
  }) {
    final receiptIdx = eventIdsNewestFirst.indexOf(receiptEventId);
    final lastIdx = eventIdsNewestFirst.indexOf(lastEventId);
    if (receiptIdx < 0 || lastIdx < 0) return null;
    return receiptIdx > lastIdx;
  }

  static bool? _coverage(List<String> ids, _OrderInput input) {
    final receipts = <String>{
      ?input.private,
      ?input.public,
      ?input.legacy,
      ?input.acked,
      if (input.fully.isNotEmpty) input.fully,
    };
    var unknown = false;
    for (final receipt in receipts) {
      final unseen = decide(
        eventIdsNewestFirst: ids,
        receiptEventId: receipt,
        lastEventId: input.preview,
      );
      if (unseen == false) return false;
      if (unseen == null) unknown = true;
    }
    return unknown || receipts.isEmpty ? null : true;
  }

  static Future<void> reconcileRoom(Room room) {
    final scope = _scope(room.client);
    final state = _room(room);
    final input = room._orderInput;
    if (input == null) {
      // Прочитано: прошлое число не должно всплыть при следующем сообщении.
      state.count = null;
      state.lastFailed = false;
      state.clearConfirmed();
      _publish(state);
      return Future.value();
    }
    final previous = state.request;
    if (previous != null && !_sameReceiptAnchors(previous.input, input)) {
      // Сдвинулась собственная квитанция — старое завышенное число больше невалидно.
      state.count = null;
      state.lastFailed = false;
      state.clearConfirmed();
    } else if (state.confirmedInput != null &&
        state.confirmedInput != input &&
        _sameReceiptAnchors(state.confirmedInput!, input)) {
      // Сменился хвост при прежних якорях: фиксируем первую потерю актуальности
      // (повторные сообщения не продлевают TTL).
      state.staleSince ??= clock();
      final remaining = provisionalTtl - clock().difference(state.staleSince!);
      if (remaining <= Duration.zero) {
        state.clearConfirmed();
      } else {
        state.armProvisionalExpiry(remaining);
      }
    }
    if (previous != null && previous.current) {
      if (room.notificationCount > 0 &&
          previous.countZero &&
          !previous.settled) {
        _pump();
        return Future.value();
      }
      return previous.waiting;
    }
    // Замена queued tuple не накапливает старые задания.
    _queue.removeWhere((r) {
      if (!identical(r.state, state)) return false;
      r.finish();
      return true;
    });
    final request = _OrderRequest(scope, state, input);
    state.request = request;
    if (room.notificationCount > 0 && state.physical == null) {
      // Критический badge path не ждёт дополнительной count0 очереди.
      unawaited(_read(request));
    } else {
      _queue.add(request);
      if (room.notificationCount > 0) request.finish();
      _pump();
    }
    return request.waiting;
  }

  /// Числовой badge ожидает только свои положительные комнаты. Нулевые
  /// гидратируются независимо и после результата обновляют смонтированные UI.
  static Future<void> reconcile(Client client) async {
    final positive = <Future<void>>[];
    for (final room in client.rooms.toList()) {
      final future = reconcileRoom(room);
      if (room.notificationCount > 0) positive.add(future);
    }
    await Future.wait(positive);
  }

  static void _pump() {
    // Новое поколение положительной комнаты не ждёт старый count0 read в
    // badge await, но физически повторяется только после завершения старого.
    for (final request in _queue.toList()) {
      if (request.countZero ||
          request.state.room.notificationCount <= 0 ||
          request.state.physical != null) {
        continue;
      }
      _queue.remove(request);
      if (request.current) {
        unawaited(_read(request));
      } else {
        request.finish();
      }
    }
    while (_physicalReads < 2 && _startsThisTurn < 8) {
      final index = _queue.indexWhere(
        (r) =>
            !_busyClients.contains(r.scope.client) && r.state.physical == null,
      );
      if (index < 0) return;
      final request = _queue.removeAt(index);
      if (!request.current) {
        request.finish();
        continue;
      }
      // Round-robin: оставшиеся комнаты этого клиента уступают другим.
      final sameClient = _queue
          .where((r) => identical(r.scope.client, request.scope.client))
          .toList();
      _queue.removeWhere(
        (r) => identical(r.scope.client, request.scope.client),
      );
      _queue.addAll(sameClient);
      // Режим можно только ужесточить до запуска: queued positive к этому
      // моменту могла стать count0. Её снимок тоже требует transaction/budget.
      request.countZero = true;
      _physicalReads++;
      _busyClients.add(request.scope.client);
      unawaited(
        _read(request).whenComplete(() {
          _physicalReads--;
          _busyClients.remove(request.scope.client);
          _pump();
        }),
      );
    }
  }

  static Future<void> _reserveReadStart() async {
    while (_startsThisTurn >= 8) {
      await _turnEnded!.future;
    }
    _startsThisTurn++;
    if (_nextTurn != null) return;
    _turnEnded = Completer<void>();
    // Квант считается у фактического DB read, после ожидания transaction.
    _nextTurn = Timer(Duration.zero, () {
      _nextTurn = null;
      _startsThisTurn = 0;
      final turn = _turnEnded;
      _turnEnded = null;
      turn?.complete();
      _pump();
    });
  }

  static Future<void> _read(_OrderRequest request) async {
    request.state.physical = request;
    // timeout завершает ожидание вызывающего, но НЕ этот physical Future.
    final timer = Timer(const Duration(seconds: 2), () {
      request.expired = true;
      request.failed = true;
      request.settled = true;
      if (request.current) {
        request.state.lastFailed = true;
        request.state.clearConfirmed();
        _publish(request.state);
      }
      request.finish();
    });
    try {
      final database = request.scope.client.database;
      ({List<String> ids, int? count, bool torn})? loaded;
      Future<void> locked() => database.transaction(() async {
        if (!request.current || request.expired) return;
        loaded = await _load(request.state.room, request.input);
      });
      if (request.countZero) {
        // Внешние callers (AppBadge/onSync/openChat) тоже могут оказаться до
        // commit. Сам снимок читается под внешним SDK transaction lock, чтобы
        // следующая history transaction не успела подменить quick cache.
        await database.transaction(() async {
          if (!request.current || request.expired) return;
          await _reserveReadStart();
          if (!request.current || request.expired) return;
          loaded = await _load(request.state.room, request.input);
        });
      } else {
        loaded = await _load(request.state.room, request.input);
        // Порядок (ярко/не ярко) верен и по рваному чтению — он из списка
        // ленты; перечитываем под блокировкой только ради числа.
        if (loaded!.torn) {
          // Истечёт ожидание блокировки — порядок из первого чтения останется.
          request.unseen = _coverage(loaded!.ids, request.input);
          await locked();
        }
      }
      if (loaded == null) return;
      if (request.current && !request.expired) {
        request.unseen = _coverage(loaded!.ids, request.input);
        // Разрыв/рваное чтение даже после транзакции нельзя объявлять точным.
        final exactCount = loaded!.torn ? null : loaded!.count;
        request.state.count = exactCount;
        request.state.lastFailed = false;
        if (exactCount != null) {
          request.state.setConfirmed(exactCount, request.input);
        } else {
          request.state.clearConfirmed();
        }
        request.settled = true;
        _publish(request.state);
      }
    } catch (error) {
      // Ошибка — negative cache, без самоповторения и без доказательства read.
      if (request.current) {
        request.failed = true;
        request.settled = true;
        request.state.lastFailed = true;
        request.state.clearConfirmed();
        _publish(request.state);
      }
      Logs().w('UnseenOrderCache: ошибка чтения порядка', error);
    } finally {
      timer.cancel();
      request.state.physical = null;
      request.finish();
      scheduleMicrotask(_pump);
    }
  }

  /// Только после реального изменения/commit данных, не из build/таймера.
  static void committedRooms(Client client, Iterable<String> roomIds) {
    final scope = _scope(client);
    for (final id in roomIds.toSet()) {
      final room = client.getRoomById(id);
      if (room == null) {
        scope.rooms.remove(id);
        continue;
      }
      final state = _room(room);
      state.generation++;
      state.notifications = room.notificationCount;
      state.highlights = room.highlightCount;
      unawaited(reconcileRoom(room));
    }
    _queue.removeWhere((r) {
      if (r.current) return false;
      r.finish();
      return true;
    });
  }

  static void _publish(_RoomOrder state) {
    final unseen = state.room.hasUnseenMessages;
    if (state.published != unseen || state.publishedCount != state.count) {
      state.published = unseen;
      state.publishedCount = state.count;
      ConfirmedReadState.forClient(state.room.client).invalidateProjection();
    }
  }

  static void _retire(_ClientOrder scope) {
    scope.active = false;
    _queue.removeWhere((r) {
      if (!identical(r.scope, scope)) return false;
      r.finish();
      return true;
    });
    for (final state in scope.rooms.values) {
      state.clearConfirmed();
      state.request?.finish();
    }
    scope.rooms.clear();
  }

  static void detach(Client client) {
    final scope = _clients[client];
    if (scope != null) _retire(scope);
    UnreadCountFetch.detach(client);
  }

  @visibleForTesting
  static void reset() {
    clock = DateTime.now;
    _nextTurn?.cancel();
    _nextTurn = null;
    _startsThisTurn = 0;
    _turnEnded?.complete();
    _turnEnded = null;
    for (final request in _queue) {
      request.scope.active = false;
      request.finish();
    }
    _queue.clear();
    _clients = Expando<_ClientOrder>();
    // Физические reads не отменяем и не освобождаем их слоты даже в reset.
  }
}

class _ClientOrder {
  final Client client;
  final String? user;
  final rooms = <String, _RoomOrder>{};
  bool active = true;
  _ClientOrder(this.client) : user = client.userID;
}

class _RoomOrder {
  final Room room;
  int generation = 0;
  _OrderRequest? request;
  _OrderRequest? physical;
  bool published;
  int notifications;
  int highlights;

  /// Последнее посчитанное по локальной ленте число непрочитанных.
  int? count;
  int? publishedCount;

  /// Подтверждённый локальный снимок для временного (provisional) показа при
  /// смене хвоста с неизменными якорями (LABA-3366).
  int? confirmedCount;
  _OrderInput? confirmedInput;
  DateTime? staleSince;
  Timer? _provisionalTimer;
  bool lastFailed = false;

  void setConfirmed(int value, _OrderInput input) {
    confirmedCount = value;
    confirmedInput = input;
    staleSince = null;
    _provisionalTimer?.cancel();
    _provisionalTimer = null;
  }

  void clearConfirmed() {
    confirmedCount = null;
    confirmedInput = null;
    staleSince = null;
    _provisionalTimer?.cancel();
    _provisionalTimer = null;
  }

  void armProvisionalExpiry(Duration delay) {
    if (_provisionalTimer != null) return;
    final safeDelay = delay <= Duration.zero ? Duration.zero : delay;
    _provisionalTimer = Timer(safeDelay, () {
      _provisionalTimer = null;
      final since = staleSince;
      if (since == null) return;
      if (UnseenOrderCache.clock().difference(since) >=
          UnseenOrderCache.provisionalTtl) {
        clearConfirmed();
        ConfirmedReadState.forClient(room.client).invalidateProjection();
      }
    });
  }

  _RoomOrder(this.room)
    : published = room.hasUnseenMessages,
      notifications = room.notificationCount,
      highlights = room.highlightCount;
}

class _OrderRequest {
  final _ClientOrder scope;
  final _RoomOrder state;
  final _OrderInput input;
  final int generation;
  final bool registered;
  bool countZero;
  final done = Completer<void>();
  late final Future<void> waiting;
  bool settled = false;
  bool expired = false;
  bool failed = false;
  bool? unseen;
  _OrderRequest(this.scope, this.state, this.input)
    : generation = state.generation,
      countZero = state.room.notificationCount <= 0,
      registered = identical(
        scope.client.getRoomById(state.room.id),
        state.room,
      ) {
    // Ожидание очереди тоже ограничено; физические слоты не освобождаются.
    waiting = done.future.timeout(const Duration(seconds: 2), onTimeout: () {});
  }

  bool get current =>
      scope.active &&
      scope.user == scope.client.userID &&
      (!registered ||
          identical(scope.client.getRoomById(state.room.id), state.room)) &&
      identical(UnseenOrderCache._clients[scope.client], scope) &&
      identical(scope.rooms[state.room.id], state) &&
      identical(state.request, this) &&
      state.generation == generation &&
      state.room._orderInput == input;

  void finish() {
    if (!done.isCompleted) done.complete();
  }
}

/// Владелец — Matrix per-client lifecycle, независимо от платформы/мониторинга.
/// Live refresh требует реального finished; history/decryption ждут DB barrier.
class UnseenProjectionSubscription {
  static final _bound = Expando<UnseenProjectionSubscription>();

  /// Timeline.onUpdate также сигнализирует расшифровку по session key, которую
  /// SDK сохраняет напрямую, без onSync/onEvent. Callback не является commit.
  static void timelineUpdated(Room room) {
    final owner = _bound[room.client];
    if (owner == null || owner._disposed) return;
    unawaited(owner._afterLocalUpdate([room.id]));
  }

  final Client client;
  final _subscriptions = <StreamSubscription>[];
  final _dirty = <String>{};
  final _localDirty = <String>{};
  bool _disposed = false;
  bool _waiting = false;
  bool _lateProcessing = false;
  bool _processing = false;
  bool _clean = false;
  bool _localBarrier = false;
  String? _token;

  UnseenProjectionSubscription(this.client) {
    _bound[client]?.dispose();
    _bound[client] = this;
    _subscriptions.add(client.onSync.stream.listen(_wire));
    _subscriptions.add(client.onSyncStatus.stream.listen(_status));
    // SDK не имеет отдельного публичного after-decryption stream.
    _subscriptions.add(
      // ignore: deprecated_member_use
      client.onEvent.stream.listen((event) {
        if (event.type == EventUpdateType.decryptedTimelineQueue) {
          _afterLocalUpdate([event.roomID]);
        }
      }),
    );
    _subscriptions.add(
      client.onLoginStateChanged.stream.listen((_) {
        UnseenOrderCache.detach(client);
        if (client.isLogged()) _initial();
      }),
    );
    _initial();
  }

  /// Начальная гидратация стартует DB-транзакции сразу после login. В
  /// виджет-тестах они идут в FakeAsync-зоне и не завершаются к моменту
  /// `client.dispose(closeDatabase: true)`, закрытие БД ждёт их вечно.
  /// `test/flutter_test_config.dart` выключает её; тесты самой проекции
  /// включают обратно.
  @visibleForTesting
  static bool initialHydration = true;

  Future<void> _initial() async {
    if (!initialHydration) return;
    await client.roomsLoading;
    if (_disposed) return;
    // Подписка может подключиться посреди начального sync.
    await _afterLocalUpdate(client.rooms.map((r) => r.id));
  }

  void _wire(SyncUpdate update) {
    final ids = <String>{
      ...?update.rooms?.join?.keys,
      ...?update.rooms?.leave?.keys,
    };
    if (update.nextBatch.isEmpty) {
      unawaited(_afterLocalUpdate(ids));
      return;
    }
    if (_lateProcessing) {
      _lateProcessing = false;
      _processing = true;
    }
    if (!_processing) return;
    if (_token != null) {
      _processing = false;
      _dirty.clear();
      return;
    }
    _token = update.nextBatch;
    _dirty.addAll(update.rooms?.leave?.keys ?? const <String>[]);
    for (final entry
        in (update.rooms?.join ?? <String, JoinedRoomUpdate>{}).entries) {
      final room = client.getRoomById(entry.key);
      if (room == null) continue;
      final state = UnseenOrderCache._scope(client).rooms[room.id];
      final update = entry.value;
      if (state == null ||
          !identical(state.room, room) ||
          state.request?.input != room._orderInput ||
          state.notifications != room.notificationCount ||
          state.highlights != room.highlightCount ||
          update.timeline?.limited == true ||
          update.timeline?.events?.isNotEmpty == true ||
          update.state?.isNotEmpty == true) {
        _dirty.add(room.id);
      }
    }
  }

  void _status(SyncStatusUpdate update) {
    switch (update.status) {
      case SyncStatus.waitingForResponse:
        _waiting = true;
        _lateProcessing = _processing = _clean = false;
        _token = null;
        _dirty.clear();
      case SyncStatus.processing:
        // При запуске подписка может пропустить waitingForResponse.
        // SDK посылает processing и для отменённого запроса без finished.
        // В этом случае не блокируем начальное чтение БД до реального onSync.
        if (update.progress == null) {
          _processing = _waiting;
          _lateProcessing = !_waiting;
        }
      case SyncStatus.cleaningUp:
        _clean = _processing && _token != null && _token == client.prevBatch;
        _lateProcessing = _processing = false;
      case SyncStatus.finished:
        final committed = _clean && _token == client.prevBatch
            ? _dirty.toSet()
            : <String>{};
        _waiting = _lateProcessing = _processing = _clean = false;
        _token = null;
        _dirty.clear();
        // Между live commit и finished могла начаться отдельная transaction
        // истории той же комнаты. Её quick cache ещё не является commit.
        if (committed.isNotEmpty || _localDirty.isNotEmpty) {
          unawaited(_afterLocalUpdate(committed));
        }
      case SyncStatus.error:
        _waiting = _lateProcessing = _processing = _clean = false;
        _token = null;
        _dirty.clear();
        if (_localDirty.isNotEmpty) unawaited(_afterLocalUpdate(const []));
    }
  }

  Future<void> _afterLocalUpdate(Iterable<String> ids) async {
    _localDirty.addAll(ids);
    if (_localBarrier || _disposed || _processing || _clean) return;
    _localBarrier = true;
    try {
      // Listener исполняется в зоне регистрации Matrix, вне SDK transaction.
      // ZoneTransactionMixin сериализует её ПОСЛЕ текущего physical commit
      // как для SQLite, так и IndexedDB. Microtask/yield такого не гарантирует.
      await client.database.transaction(() async {});
      if (!_disposed && !_processing && !_clean) {
        final rooms = _localDirty.toList();
        _localDirty.clear();
        UnseenOrderCache.committedRooms(client, rooms);
      }
    } catch (error) {
      Logs().w('UnseenOrderCache: ошибка барьера БД', error);
    } finally {
      _localBarrier = false;
    }
  }

  void dispose() {
    if (identical(_bound[client], this)) _bound[client] = null;
    _disposed = true;
    for (final subscription in _subscriptions) {
      unawaited(subscription.cancel());
    }
    _subscriptions.clear();
    _localDirty.clear();
    _dirty.clear();
    UnseenOrderCache.detach(client);
  }
}

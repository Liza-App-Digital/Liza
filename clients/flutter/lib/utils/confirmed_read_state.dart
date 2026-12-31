import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:matrix/matrix.dart';

/// Локальное подтверждение относится к снимку комнаты, а не навсегда к preview.
/// SDK Room.setReadMarker не обновляет receipt-state и не сообщает UI об ACK.
class ConfirmedReadState {
  static final _clients = Expando<ConfirmedReadState>();

  /// Для диагностики: не создаёт слушатель и не модифицирует модель комнаты.
  static ConfirmedReadState? existing(Client client) {
    final state = _clients[client];
    return state?._userId == client.userID ? state : null;
  }

  static ConfirmedReadState forClient(Client client) {
    final state = _clients[client] ??= ConfirmedReadState._(client);
    state._checkAccount(client);
    return state;
  }

  final revision = ValueNotifier<int>(0);
  int _syncRevision = 0;
  bool _projectionNotificationPending = false;

  /// Монотонный счётчик реальных `onSync`-изменений (в отличие от [revision],
  /// который также уведомляет UI при ACK-якоре и проекции). Нужен экрану чата,
  /// чтобы не переотправлять `setReadMarker` в ответ на собственный ACK.
  int get syncRevision => _syncRevision;

  /// Сигнал пересчёта UI без изменения строгого ACK/счётчиков/receipt-state.
  /// Один event-loop пакет гидратации даёт одно уведомление строкам и nav.
  void invalidateProjection() {
    if (_projectionNotificationPending) return;
    _projectionNotificationPending = true;
    Timer.run(() {
      _projectionNotificationPending = false;
      revision.value++;
    });
  }

  final Map<String, _RoomReadState> _rooms = {};
  String? _userId;

  void _checkAccount(Client client) {
    if (_userId == client.userID) return;
    _userId = client.userID;
    _rooms.clear();
  }

  ConfirmedReadState._(Client client) {
    _userId = client.userID;
    client.onTimelineEvent.stream.listen((event) {
      _checkAccount(client);
      if (!event.status.isSynced) return;
      _rooms.putIfAbsent(event.room.id, _RoomReadState.new).pendingLiveTail =
          event.eventId;
    });
    client.onSync.stream.listen((sync) {
      _checkAccount(client);
      // SDK использует handleSync(nextBatch: '') также для history/context.
      // Последнее событие такой страницы — не живой хвост комнаты.
      if (sync.nextBatch.isEmpty) {
        for (final id in sync.rooms?.join?.keys ?? <String>[]) {
          _rooms[id]?.pendingLiveTail = null;
          _rooms[id]?.anticipatedTail = null;
        }
        return;
      }
      var changed = false;
      for (final entry
          in (sync.rooms?.join ?? <String, JoinedRoomUpdate>{}).entries) {
        final state = _rooms.putIfAbsent(entry.key, _RoomReadState.new);
        final update = entry.value;
        final events = update.timeline?.events;
        final raw = events?.isNotEmpty == true ? events!.last.eventId : null;
        final positive =
            (update.unreadNotifications?.notificationCount ?? 0) > 0 ||
            (update.unreadNotifications?.highlightCount ?? 0) > 0;
        final gap = update.timeline?.limited == true;
        final anticipated =
            raw != null &&
            raw == state.anticipatedTail &&
            raw == state.pendingLiveTail;
        state.anticipatedTail = null;
        state.pendingLiveTail = null;
        if (gap ||
            (raw != null && raw != state.rawTail) ||
            (positive && !anticipated)) {
          state.generation++;
          state.confirmed = null;
          state.provenAck = null;
          // Счётчик без событий не доказывает, что известный хвост полный.
          // Даже успешная повторная отправка прежнего ID этого не исправит.
          if (gap) state.gap = true;
          if (gap || (positive && (raw == null || raw == state.rawTail))) {
            state.unknown = true;
          }
          if (raw != null &&
              raw != client.getRoomById(entry.key)?.lastEvent?.eventId) {
            state.unknown = true;
          }
          if (raw != null) state.rawTail = raw;
          // HTTP ACK мог успеть обнулить Room, пока SDK ещё писал sync в БД.
          // Если новое поколение не покрыто, возвращаем authoritative counts
          // этого sync; иначе неизвестное unread уже потеряно до onSync.
          if (positive) {
            final room = client.getRoomById(entry.key);
            if (room != null) {
              final counts = update.unreadNotifications!;
              if (counts.notificationCount != null) {
                room.notificationCount = counts.notificationCount!;
              }
              if (counts.highlightCount != null) {
                room.highlightCount = counts.highlightCount!;
              }
            }
          }
          changed = true;
        }
        if (update.unreadNotifications?.notificationCount == 0 &&
            (update.unreadNotifications?.highlightCount ?? 0) == 0) {
          state.unknown = false;
          state.gap = false;
        }
      }
      for (final id in sync.rooms?.leave?.keys ?? <String>[]) {
        changed = _rooms.remove(id) != null || changed;
      }
      if (changed) {
        _syncRevision++;
        revision.value++;
      }
    });
  }

  /// Монотонный порядковый номер отправки квитанции по комнате — защищает
  /// `recordAcknowledgedCursor` от отката курсора запоздавшим HTTP 200 от
  /// предыдущего экрана (P0.3, AC-11).
  int nextAckSequence(Room room) {
    _checkAccount(room.client);
    final state = _rooms.putIfAbsent(room.id, _RoomReadState.new);
    return ++state.ackSeqCounter;
  }

  /// Зафиксировать подтверждённый HTTP 200 курсор чтения для комнаты.
  ///
  /// Принципиально отделён от [confirmed] (полное покрытие комнаты): при новом
  /// сообщении [confirmed] сбрасывается, а [acknowledgedCursorId] остаётся
  /// валидным якорем для точного счёта непрочитанных и защиты от `own_empty`,
  /// пока `/sync` не принесёт эхо `m.receipt` / `m.fully_read` от сервера.
  /// Если передан доказанный [provenSnapshot] полного прочтения (например, при
  /// быстром выходе из чата до прилёта HTTP 200), он фиксируется без мутации
  /// `room.notificationCount` (сохраняя AC-11), чтобы список чатов погасил
  /// точку при неизменном поколении хвоста. Монотонный [ackSequence] не даёт
  /// запоздавшему HTTP 200 A откатить уже подтверждённый более новый курсор B.
  /// Никогда не мутирует `room.receiptState` и `room.fullyRead`.
  void recordAcknowledgedCursor(
    Room room,
    String eventId, {
    bool notify = false,
    ReadCoverageSnapshot? provenSnapshot,
    int? ackSequence,
  }) {
    if (eventId.isEmpty ||
        !eventId.startsWith(r'$') ||
        room.membership != Membership.join) {
      return;
    }
    _checkAccount(room.client);
    final state = _rooms.putIfAbsent(room.id, _RoomReadState.new);
    if (ackSequence != null && ackSequence < state.lastAppliedAckSeq) {
      return;
    }
    final sdkReceipt = room.receiptState.global.latestOwnReceipt?.eventId;
    final sdkFully = room.fullyRead;
    final validProven =
        provenSnapshot != null &&
        provenSnapshot.known &&
        provenSnapshot.scope == null &&
        identical(provenSnapshot.room, room) &&
        provenSnapshot.userId == room.client.userID &&
        (!state.unknown || state.provenGeneration == state.generation) &&
        state.generation == provenSnapshot.generation &&
        state.rawTail == provenSnapshot.rawTailEventId &&
        provenSnapshot.targetEventId == provenSnapshot.rawTailEventId &&
        room.lastEvent?.eventId == provenSnapshot.previewEventId &&
        room.notificationCount == provenSnapshot.notificationCount &&
        room.highlightCount == provenSnapshot.highlightCount;
    final nextProven = validProven ? provenSnapshot : state.provenAck;
    if (ackSequence != null && ackSequence > state.lastAppliedAckSeq) {
      state.lastAppliedAckSeq = ackSequence;
    }
    if (state.acknowledgedCursorId == eventId &&
        identical(state.acknowledgedRoom, room) &&
        state.sdkReceiptAtAck == sdkReceipt &&
        state.sdkFullyReadAtAck == sdkFully &&
        identical(state.provenAck, nextProven)) {
      return;
    }
    state.acknowledgedRoom = room;
    state.acknowledgedCursorId = eventId;
    state.acknowledgedAtMs = DateTime.now().millisecondsSinceEpoch;
    state.sdkReceiptAtAck = sdkReceipt;
    state.sdkFullyReadAtAck = sdkFully;
    if (validProven) state.provenAck = provenSnapshot;
    if (notify) revision.value++;
  }

  /// Доказывает, что HTTP 200 ACK покрыл текущий неизменный хвост комнаты
  /// (даже если экран чата закрыли до ответа сервера и `room.notificationCount`
  /// ещё не обнулён `/sync`). Любое новое событие / `unknown` / смена комнаты
  /// немедленно инвалидируют это доказательство.
  bool acknowledgedCoversCurrentTail(Room room) {
    if (_userId != room.client.userID || room.membership != Membership.join) {
      return false;
    }
    final state = _rooms[room.id];
    final proven = state?.provenAck;
    if (state == null || proven == null) return false;
    return identical(proven.room, room) &&
        proven.userId == room.client.userID &&
        (!state.unknown || state.provenGeneration == state.generation) &&
        state.generation == proven.generation &&
        state.rawTail == proven.rawTailEventId &&
        proven.targetEventId == proven.rawTailEventId &&
        room.lastEvent?.eventId == proven.previewEventId;
  }

  /// Подтверждённый сервером (HTTP 200) курсор чтения для этой комнаты и
  /// текущего аккаунта, если клиент ещё состоит в комнате.
  String? acknowledgedCursorFor(Room room) {
    if (_userId != room.client.userID || room.membership != Membership.join) {
      return null;
    }
    final state = _rooms[room.id];
    if (state == null ||
        state.acknowledgedCursorId == null ||
        !identical(state.acknowledgedRoom, room)) {
      return null;
    }
    return state.acknowledgedCursorId;
  }

  /// Доказывает, что локально подтверждённый HTTP 200 курсор новее текущего
  /// снимка SDK (`latestOwnReceipt` / `fullyRead`): `/sync` ещё не доставил
  /// более свежую квитанцию после нашего HTTP 200 ACK.
  bool isAcknowledgedNewerThanSdk(Room room) {
    final acked = acknowledgedCursorFor(room);
    if (acked == null) return false;
    final state = _rooms[room.id];
    if (state == null) return false;
    final sdkReceipt = room.receiptState.global.latestOwnReceipt?.eventId;
    final sdkFully = room.fullyRead;
    // Если latestOwnReceipt уже догнал ACK — расхождения нет.
    if (sdkReceipt == acked) return false;
    if ((sdkReceipt == null || sdkReceipt.isEmpty) && sdkFully.isEmpty) {
      return true;
    }
    // Если m.receipt сдвинулся на новую квитанцию (отличную от снимка на момент
    // ACK и отличную от самого ACK) — пришло более свежее прочтение с другого
    // устройства, приоритет у SDK.
    final sdkReceiptMoved =
        sdkReceipt != null &&
        sdkReceipt.isNotEmpty &&
        sdkReceipt != state.sdkReceiptAtAck;
    if (sdkReceiptMoved) return false;
    // Иначе m.receipt всё ещё на прежнем m0 (или пуст): если m.fully_read уже
    // догнал ACK или тоже не сдвинулся, ACK доказательно новее устаревшего m0.
    return sdkFully == acked || sdkFully == state.sdkFullyReadAtAck;
  }

  /// Меню списка знает превью, но не видит весь таймлайн. Оно не должно
  /// подменить более свежий хвост или подтвердить состояние с разрывом.
  ReadCoverageSnapshot? capturePreview(Room room) {
    final id = room.lastEvent?.eventId;
    final state = _rooms[room.id];
    if (id == null ||
        !id.startsWith(r'$') ||
        (state?.rawTail != null && state?.rawTail != id)) {
      return null;
    }
    return capture(
      room,
      targetEventId: id,
      rawTailEventId: id,
      scope: null,
      hasGap: state?.unknown ?? false,
    );
  }

  ReadCoverageSnapshot capture(
    Room room, {
    required String targetEventId,
    required String? rawTailEventId,
    required String? scope,
    required bool hasGap,
  }) {
    final state = _rooms.putIfAbsent(room.id, _RoomReadState.new);
    if (!hasGap && state.rawTail != rawTailEventId) {
      // SDK сначала сообщает Timeline.onUpdate и лишь после записи БД шлёт
      // onSync. Уже наблюдаемый новый хвост начинает то же поколение здесь;
      // onSync с этим exact raw завершит его. Count-only/limited всё равно
      // создают новое поколение и не могут воспользоваться этим совпадением.
      // Важно (LABA-3364): при `hasGap == true` (исторический фрагмент
      // `!allowNewEvent`) `rawTailEventId` — это край фрагмента, а НЕ живой
      // хвост комнаты; он не должен перезаписывать `state.rawTail` и выставлять
      // `state.unknown = true`, иначе последующее `scrollDown()` на живой конец
      // не сможет подтвердить полное прочтение без сбойного `reconcile`.
      state.generation++;
      state.confirmed = null;
      state.provenAck = null;
      state.anticipatedTail = state.pendingLiveTail == rawTailEventId
          ? rawTailEventId
          : null;
      state.rawTail = rawTailEventId;
      if (rawTailEventId != room.lastEvent?.eventId) state.unknown = true;
    }
    return ReadCoverageSnapshot._(
      room: room,
      userId: room.client.userID,
      generation: state.generation,
      targetEventId: targetEventId,
      rawTailEventId: rawTailEventId,
      previewEventId: room.lastEvent?.eventId,
      scope: scope,
      notificationCount: room.notificationCount,
      highlightCount: room.highlightCount,
      known:
          !hasGap &&
          (!state.unknown || state.provenGeneration == state.generation) &&
          state.rawTail == rawTailEventId &&
          rawTailEventId == room.lastEvent?.eventId,
    );
  }

  int? generationOf(Room room) => _rooms[room.id]?.generation;

  bool hasUnknownCoverage(Room room) => _rooms[room.id]?.unknown ?? false;

  /// Один read-only запрос даёт доказательство хвоста для count-only sync.
  /// Результат не обновляет SDK timeline и не является synthetic sync.
  Future<bool> reconcile(Room room, ReadCoverageSnapshot snapshot) async {
    if (_rooms[room.id]?.gap == true ||
        snapshot.scope != null ||
        snapshot.targetEventId != snapshot.rawTailEventId ||
        snapshot.rawTailEventId != snapshot.previewEventId) {
      return false;
    }
    final response = await room.client
        .getRoomEvents(room.id, Direction.b, limit: 1)
        .timeout(const Duration(seconds: 10));
    final state = _rooms[room.id];
    if (state == null ||
        room.client.userID != snapshot.userId ||
        state.generation != snapshot.generation ||
        state.rawTail != snapshot.rawTailEventId ||
        room.lastEvent?.eventId != snapshot.previewEventId ||
        response.chunk.firstOrNull?.eventId != snapshot.targetEventId) {
      return false;
    }
    // Доказательство ещё не ACK: UI сохраняет unknown до confirm.
    state.provenGeneration = state.generation;
    return true;
  }

  bool covers(Room room) {
    final state = _rooms[room.id];
    final confirmed = state?.confirmed;
    return confirmed != null &&
        identical(confirmed.room, room) &&
        confirmed.userId == room.client.userID &&
        state!.generation == confirmed.generation &&
        state.rawTail == confirmed.rawTailEventId &&
        room.lastEvent?.eventId == confirmed.previewEventId &&
        room.notificationCount == 0 &&
        room.highlightCount == 0 &&
        room.membership == Membership.join;
  }

  /// true только если ACK покрыл всё актуальное состояние основной ленты.
  bool confirm(Room room, ReadCoverageSnapshot snapshot) {
    final state = _rooms[room.id];
    if (!snapshot.known ||
        snapshot.scope != null ||
        !identical(snapshot.room, room) ||
        snapshot.userId != room.client.userID ||
        room.membership != Membership.join ||
        state == null ||
        (state.unknown && state.provenGeneration != state.generation) ||
        state.generation != snapshot.generation ||
        state.rawTail != snapshot.rawTailEventId ||
        snapshot.targetEventId != snapshot.rawTailEventId ||
        room.lastEvent?.eventId != snapshot.previewEventId ||
        room.notificationCount != snapshot.notificationCount ||
        room.highlightCount != snapshot.highlightCount) {
      return false;
    }
    room.notificationCount = 0;
    room.highlightCount = 0;
    state.unknown = false;
    state.confirmed = snapshot;
    state.acknowledgedRoom = room;
    state.acknowledgedCursorId = snapshot.targetEventId;
    state.acknowledgedAtMs = DateTime.now().millisecondsSinceEpoch;
    state.sdkReceiptAtAck = room.receiptState.global.latestOwnReceipt?.eventId;
    state.sdkFullyReadAtAck = room.fullyRead;
    revision.value++;
    return true;
  }
}

class ReadCoverageSnapshot {
  final Room room;
  final String? userId;
  final int generation;
  final String targetEventId;
  final String? rawTailEventId;
  final String? previewEventId;
  final String? scope;
  final int notificationCount;
  final int highlightCount;
  final bool known;

  ReadCoverageSnapshot._({
    required this.room,
    required this.userId,
    required this.generation,
    required this.targetEventId,
    required this.rawTailEventId,
    required this.previewEventId,
    required this.scope,
    required this.notificationCount,
    required this.highlightCount,
    required this.known,
  });
}

class _RoomReadState {
  int generation = 0;
  int ackSeqCounter = 0;
  int lastAppliedAckSeq = 0;
  String? rawTail;
  String? anticipatedTail;
  String? pendingLiveTail;
  bool unknown = false;
  bool gap = false;
  int? provenGeneration;
  ReadCoverageSnapshot? confirmed;
  ReadCoverageSnapshot? provenAck;
  Room? acknowledgedRoom;
  String? acknowledgedCursorId;
  int? acknowledgedAtMs;
  String? sdkReceiptAtAck;
  String? sdkFullyReadAtAck;
}

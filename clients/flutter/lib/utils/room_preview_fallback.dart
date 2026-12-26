import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import 'package:matrix/matrix.dart';

import 'package:liza/utils/matrix_sdk_extensions/filtered_timeline_extension.dart';

/// Результат подбора события для строки превью комнаты.
class RoomPreviewResult {
  final Event? event;
  final bool pending;

  const RoomPreviewResult({required this.event, required this.pending});
}

class _CachedPreview {
  final String skippedEventId;
  final String? targetEventId;
  final Event? event;
  final bool optimistic;

  const _CachedPreview({
    required this.skippedEventId,
    required this.event,
    this.targetEventId,
    this.optimistic = false,
  });

  bool matches(String eventId) =>
      skippedEventId == eventId ||
      (targetEventId != null && targetEventId == eventId);
}

/// Откат превью комнаты к предыдущему живому сообщению, когда `room.lastEvent`
/// не подходит для показа (удалён, скрытое служебное событие канала, скрытый
/// пост для другой аудитории и т.п.).
///
/// При удалении в открытом чате контроллер сразу записывает сюда предыдущее
/// видимое событие из уже загруженного таймлайна (`record`) — строка списка
/// чатов обновляется в тот же кадр. Если комната закрыта или клиент только
/// открылся, выполняется дедуплицированный запрос к локальной БД SDK, а при
/// пустой локальной истории — разовый дозапрос последних событий с сервера.
abstract final class RoomPreviewFallback {
  static final ValueNotifier<int> revision = ValueNotifier<int>(0);
  static final Map<String, _CachedPreview> _cache = {};
  static final Set<String> _inFlight = {};

  static String _roomKey(Room room) => '${room.client.clientName}|${room.id}';

  /// Зафиксировать известное предыдущее видимое событие для комнаты, у которой
  /// последнее событие [redactedEventId] удалено или скрыто.
  ///
  /// [targetEventId] задаётся при удалении отредактированного последнего
  /// сообщения (когда `room.lastEvent` — edit-событие, а после `/sync` SDK
  /// подменяет его на redacted-оригинал). [optimistic] позволяет показать откат
  /// немедленно, не дожидаясь ответа `/sync`.
  static void record(
    Room room, {
    required String redactedEventId,
    required Event? fallback,
    String? targetEventId,
    bool optimistic = false,
  }) {
    final key = _roomKey(room);
    final prev = _cache[key];
    if (prev != null &&
        prev.skippedEventId == redactedEventId &&
        prev.targetEventId == targetEventId &&
        prev.event?.eventId == fallback?.eventId &&
        prev.optimistic == optimistic) {
      return;
    }
    _cache[key] = _CachedPreview(
      skippedEventId: redactedEventId,
      targetEventId: targetEventId,
      event: fallback,
      optimistic: optimistic,
    );
    revision.value++;
  }

  /// Сбросить записанный фолбэк (например, при ошибке локального удаления).
  static void clear(Room room, {String? redactedEventId}) {
    final key = _roomKey(room);
    final prev = _cache[key];
    if (prev == null) return;
    if (redactedEventId != null && !prev.matches(redactedEventId)) {
      return;
    }
    _cache.remove(key);
    revision.value++;
  }

  /// Подобрать событие для превью [room].
  ///
  /// [pickPreview] отбирает первое допустимое событие из списка (от нового к
  /// старому), чтобы логика канала и обычного чата оставалась единой с
  /// `previewEventFrom`.
  static RoomPreviewResult resolve(
    Room room, {
    required Event? Function(List<Event>) pickPreview,
  }) {
    final rawLast = room.lastEvent;
    final key = _roomKey(room);
    if (rawLast == null) {
      _cache.remove(key);
      return const RoomPreviewResult(event: null, pending: false);
    }

    final cached = _cache[key];
    if (cached != null &&
        cached.optimistic &&
        cached.matches(rawLast.eventId)) {
      return RoomPreviewResult(event: cached.event, pending: false);
    }

    final direct = pickPreview([rawLast]);
    if (direct != null) {
      _cache.remove(key);
      return RoomPreviewResult(event: direct, pending: false);
    }

    if (cached != null && cached.matches(rawLast.eventId)) {
      return RoomPreviewResult(event: cached.event, pending: false);
    }

    final flightKey = '$key|${rawLast.eventId}';
    if (_inFlight.add(flightKey)) {
      unawaited(
        _loadFallback(
          room,
          key: key,
          flightKey: flightKey,
          skippedEventId: rawLast.eventId,
          pickPreview: pickPreview,
        ),
      );
    }
    return const RoomPreviewResult(event: null, pending: true);
  }

  /// Отбирает самое свежее живое событие из [rawEvents] (от нового к старому)
  /// и, если для него в том же списке есть не-redacted правка того же автора,
  /// возвращает её, чтобы превью показывало обновлённый текст.
  static Event? _pickWithLatestEdit(
    List<Event> rawEvents,
    Event? Function(List<Event>) pickPreview,
  ) {
    final visible = rawEvents.filterByVisibleInGui();
    final picked = pickPreview(visible);
    if (picked == null) return null;
    for (final event in rawEvents) {
      if (event.redacted) continue;
      if (event.relationshipType == RelationshipTypes.edit &&
          event.relationshipEventId == picked.eventId &&
          event.senderId == picked.senderId) {
        return event;
      }
    }
    return picked;
  }

  static Future<void> _loadFallback(
    Room room, {
    required String key,
    required String flightKey,
    required String skippedEventId,
    required Event? Function(List<Event>) pickPreview,
  }) async {
    Event? fallback;
    try {
      final localEvents = await room.client.database.getEventList(
        room,
        limit: 30,
      );
      fallback = _pickWithLatestEdit(localEvents, pickPreview);
    } catch (_) {
      // В тестах без открытой БД или при закрытии клиента не роняем превью.
    }

    if (fallback == null &&
        !room.isSpace &&
        room.membership == Membership.join &&
        room.client.isLogged()) {
      fallback = await _loadFromServer(room, pickPreview: pickPreview);
    }

    try {
      final currentLast = room.lastEvent;
      if (currentLast == null ||
          currentLast.eventId != skippedEventId ||
          pickPreview([currentLast]) != null) {
        return;
      }
      final existing = _cache[key];
      if (fallback == null &&
          existing != null &&
          existing.matches(skippedEventId) &&
          existing.event != null) {
        return;
      }
      _cache[key] = _CachedPreview(
        skippedEventId: skippedEventId,
        event: fallback,
      );
      revision.value++;
    } finally {
      _inFlight.remove(flightKey);
    }
  }

  static Future<Event?> _loadFromServer(
    Room room, {
    required Event? Function(List<Event>) pickPreview,
  }) async {
    try {
      final filter = StateFilter(
        types: room.client.roomPreviewLastEvents.toList(),
      );
      final response = await room.client.getRoomEvents(
        room.id,
        Direction.b,
        limit: 20,
        filter: jsonEncode(filter.toJson()),
      );
      if (response.chunk.isEmpty) return null;
      final encryption = room.client.encryption;
      final events = <Event>[];
      for (final matrixEvent in response.chunk) {
        var event = Event.fromMatrixEvent(
          matrixEvent,
          room,
          status: EventStatus.synced,
        );
        if (event.type == EventTypes.Encrypted && encryption != null) {
          event = await encryption.decryptRoomEvent(event);
        }
        events.add(event);
      }
      return _pickWithLatestEdit(events, pickPreview);
    } catch (_) {
      return null;
    }
  }

  @visibleForTesting
  static void resetForTesting() {
    _cache.clear();
    _inFlight.clear();
  }
}

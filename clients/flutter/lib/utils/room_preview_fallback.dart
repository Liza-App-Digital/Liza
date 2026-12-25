import 'dart:async';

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
  final String redactedEventId;
  final Event? event;

  const _CachedPreview({required this.redactedEventId, required this.event});
}

/// Откат превью комнаты к предыдущему живому сообщению, когда `room.lastEvent`
/// удалён (`redacted == true`).
///
/// При удалении в открытом чате контроллер сразу записывает сюда предыдущее
/// видимое событие из уже загруженного таймлайна (`record`) — строка списка
/// чатов обновляется в тот же кадр. Если комната закрыта или клиент только
/// открылся, выполняется один дедуплицированный запрос к локальной БД SDK.
abstract final class RoomPreviewFallback {
  static final ValueNotifier<int> revision = ValueNotifier<int>(0);
  static final Map<String, _CachedPreview> _cache = {};
  static final Set<String> _inFlight = {};

  static String _roomKey(Room room) => '${room.client.clientName}|${room.id}';

  /// Зафиксировать известное предыдущее видимое событие для комнаты, у которой
  /// последнее событие [redactedEventId] удалено.
  static void record(
    Room room, {
    required String redactedEventId,
    required Event? fallback,
  }) {
    final key = _roomKey(room);
    final prev = _cache[key];
    if (prev != null &&
        prev.redactedEventId == redactedEventId &&
        prev.event?.eventId == fallback?.eventId) {
      return;
    }
    _cache[key] = _CachedPreview(
      redactedEventId: redactedEventId,
      event: fallback,
    );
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
    if (!rawLast.redacted) {
      _cache.remove(key);
      return RoomPreviewResult(event: pickPreview([rawLast]), pending: false);
    }

    final cached = _cache[key];
    if (cached != null && cached.redactedEventId == rawLast.eventId) {
      return RoomPreviewResult(event: cached.event, pending: false);
    }

    final flightKey = '$key|${rawLast.eventId}';
    if (_inFlight.add(flightKey)) {
      unawaited(
        _loadFromDatabase(
          room,
          key: key,
          flightKey: flightKey,
          redactedEventId: rawLast.eventId,
          pickPreview: pickPreview,
        ),
      );
    }
    return const RoomPreviewResult(event: null, pending: true);
  }

  static Future<void> _loadFromDatabase(
    Room room, {
    required String key,
    required String flightKey,
    required String redactedEventId,
    required Event? Function(List<Event>) pickPreview,
  }) async {
    try {
      final events = await room.client.database.getEventList(room, limit: 30);
      final visible = events.filterByVisibleInGui();
      final fallback = pickPreview(visible);
      if (room.lastEvent?.eventId != redactedEventId ||
          room.lastEvent?.redacted != true) {
        return;
      }
      _cache[key] = _CachedPreview(
        redactedEventId: redactedEventId,
        event: fallback,
      );
      revision.value++;
    } catch (_) {
      // В тестах без открытой БД или при закрытии клиента не роняем превью.
      if (room.lastEvent?.eventId == redactedEventId) {
        _cache[key] = _CachedPreview(
          redactedEventId: redactedEventId,
          event: null,
        );
        revision.value++;
      }
    } finally {
      _inFlight.remove(flightKey);
    }
  }

  @visibleForTesting
  static void resetForTesting() {
    _cache.clear();
    _inFlight.clear();
  }
}

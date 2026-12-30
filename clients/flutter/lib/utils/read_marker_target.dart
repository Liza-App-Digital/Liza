import 'dart:convert';
import 'dart:typed_data';

import 'package:collection/collection.dart';
import 'package:matrix/matrix.dart';

/// Строка, показанная версия и сетевой cursor — разные сущности у правки.
class ReadMarkerTarget {
  final String visibleRowId;
  final String displayedVersionId;
  final String cursorId;
  final String? displayedFingerprint;

  /// Cursor — невидимый хвост над дочитанной строкой (реакция, правка,
  /// redaction, импорт). Показанная версия строки здесь не доказательство.
  final bool tail;

  const ReadMarkerTarget({
    required this.visibleRowId,
    required this.displayedVersionId,
    required this.cursorId,
    this.displayedFingerprint,
    this.tail = false,
  });

  bool get isEdit => !tail && cursorId != visibleRowId;
}

/// Новейшее synced-событие главной ленты, если всё новее строки [rowId]
/// невидимо в ней и не из треда. Иначе null: квитанция остаётся на строке.
///
/// Без этого квитанция стояла на строке, а `lastEvent` был правкой после
/// чужой реакции или импортом — точка в списке не гасла (Эталон UNREAD-DOT).
String? invisibleTailCursor({
  required List<Event> events,
  required String rowId,
  required Set<String> visibleIds,
}) {
  final rowIndex = events.indexWhere((e) => e.eventId == rowId);
  if (rowIndex <= 0) return null;
  String? cursor;
  for (final event in events.take(rowIndex)) {
    if (visibleIds.contains(event.eventId) ||
        event.relationshipType == RelationshipTypes.thread) {
      return null;
    }
    if (event.status.isSynced) cursor ??= event.eventId;
  }
  return cursor;
}

/// Хвост всё ещё чистый: cursor лежит над строкой и новее строки нет ни
/// видимых событий, ни событий треда. Пришедшее во время запроса сообщение
/// отменяет подтверждение прочтения.
bool invisibleTailClean({
  required List<Event> events,
  required ReadMarkerTarget target,
  required Set<String> visibleIds,
}) {
  final rowIndex = events.indexWhere((e) => e.eventId == target.visibleRowId);
  final cursorIndex = events.indexWhere((e) => e.eventId == target.cursorId);
  if (rowIndex <= 0 || cursorIndex < 0 || cursorIndex >= rowIndex) {
    return false;
  }
  return !events
      .take(rowIndex)
      .any(
        (e) =>
            visibleIds.contains(e.eventId) ||
            e.relationshipType == RelationshipTypes.thread,
      );
}

/// Снимок содержимого, а не ссылка на изменяемый SDK Event. Смена расшифровки
/// или redaction при прежнем ID отзывает доказательство прошлого кадра.
String readVersionFingerprint(Event event) => jsonEncode(event.toJson());

/// Timeline.onUpdate также вызывается при начале/неудаче history-запроса.
/// Только реальное изменение данных отзывает отрицательный order cache.
///
/// Вместо полной сериализации `jsonEncode(e.toJson())` по всему таймлайну
/// (мегабайты строковых аллокаций и блокировка UI-потока на длинных лентах,
/// LABA-3370) считаем переносимый (Dart VM + Web/JS) двойной 32-bit FNV-1a
/// (64-битный) структурный дайджест по всем полям `Event.toJson()`.
/// Каждая UTF-16 единица кодируется однозначно двумя байтами (без коллизий
/// смешанных ASCII/non-ASCII строк), а глубокие структуры (>16 уровней)
/// уходят в безопасный fallback `jsonEncode`.
class TimelineReadDataVersion {
  Uint32List? _digests;

  bool update(Timeline timeline) {
    final events = timeline.events;
    final digests = Uint32List(events.length * 2);
    final hasher = _DualFnv32();
    for (var i = 0; i < events.length; i++) {
      hasher.reset();
      _mixEvent(hasher, events[i], 0);
      digests[i * 2] = hasher.a;
      digests[i * 2 + 1] = hasher.b;
    }
    final previous = _digests;
    _digests = digests;
    if (previous == null) return false;
    if (previous.length != digests.length) return true;
    for (var i = 0; i < digests.length; i++) {
      if (previous[i] != digests[i]) return true;
    }
    return false;
  }

  /// Переносимый дайджест одного события (для модульных тестов коллизий).
  static (int, int) digestEventForTest(Event event) {
    final hasher = _DualFnv32();
    _mixEvent(hasher, event, 0);
    return (hasher.a, hasher.b);
  }

  static void _mixEvent(_DualFnv32 h, Event event, int depth) {
    if (depth > 4) {
      h.mixString(jsonEncode(event.toJson()));
      return;
    }
    h.mixByte(0x10);
    h.mixString(event.eventId);
    h.mixString(event.roomId);
    h.mixString(event.type);
    h.mixString(event.senderId);
    h.mixString(event.stateKey);
    h.mixInt64(event.originServerTs.millisecondsSinceEpoch);
    h.mixInt32(event.status.intValue);
    h.mixByte(event.redacted ? 1 : 0);
    h.mixString(event.redacts);
    final prev = event.prevContent;
    _mixValue(h, prev?.isNotEmpty == true ? prev : null, 0);
    _mixValue(h, event.content, 0);
    final unsigned = event.unsigned;
    _mixValue(h, unsigned?.isNotEmpty == true ? unsigned : null, 0);
    final originalSource = event.originalSource;
    if (originalSource == null) {
      h.mixByte(0x00);
    } else {
      h.mixByte(0x01);
      _mixValue(h, originalSource.toJson(), 0);
    }
  }

  static void _mixValue(_DualFnv32 h, Object? value, int depth) {
    if (depth > 16) {
      h.mixByte(0xee);
      h.mixString(jsonEncode(value));
      return;
    }
    if (value == null) {
      h.mixByte(0x01);
      return;
    }
    if (value is String) {
      h.mixByte(0x02);
      h.mixString(value);
      return;
    }
    if (value is int) {
      h.mixByte(0x03);
      h.mixInt64(value);
      return;
    }
    if (value is bool) {
      h.mixByte(value ? 0x04 : 0x05);
      return;
    }
    if (value is num) {
      h.mixByte(0x06);
      h.mixString(value.toString());
      return;
    }
    if (value is List) {
      h.mixByte(0x07);
      h.mixInt32(value.length);
      for (final item in value) {
        _mixValue(h, item, depth + 1);
      }
      return;
    }
    if (value is Map) {
      h.mixByte(0x08);
      h.mixInt32(value.length);
      for (final entry in value.entries) {
        h.mixString(entry.key?.toString());
        _mixValue(h, entry.value, depth + 1);
      }
      return;
    }
    h.mixByte(0x09);
    h.mixString(value.toString());
  }
}

class _DualFnv32 {
  static const int _prime = 0x01000193;
  static const int _offsetA = 0x811c9dc5;
  static const int _offsetB = 0x9e3779b9;

  int a = _offsetA;
  int b = _offsetB;

  void reset() {
    a = _offsetA;
    b = _offsetB;
  }

  /// Точное 32-битное умножение без потери точности в Dart Web (JS 53-bit).
  static int _imul32(int h, int p) =>
      (((h & 0xffff) * p) + ((((h >>> 16) * p) & 0xffff) << 16)) & 0xffffffff;

  void mixByte(int byte) {
    final v = byte & 0xff;
    a = _imul32(a ^ v, _prime);
    b = _imul32(b ^ (v ^ 0xa5), _prime);
  }

  void mixInt32(int value) {
    mixByte(value);
    mixByte(value >>> 8);
    mixByte(value >>> 16);
    mixByte(value >>> 24);
  }

  void mixInt64(int value) {
    mixInt32(value & 0xffffffff);
    // Деление вместо >> 32 для переносимости с Dart Web (JS bitwise = 32-bit).
    final hi = (value / 4294967296.0).floor();
    mixInt32(hi);
  }

  void mixString(String? value) {
    if (value == null) {
      mixByte(0xff);
      return;
    }
    mixByte(0xfe);
    mixInt32(value.length);
    for (var i = 0; i < value.length; i++) {
      final cu = value.codeUnitAt(i);
      mixByte(cu & 0xff);
      mixByte((cu >>> 8) & 0xff);
    }
  }
}

bool _validReplacement(Event original, Event edit) {
  final content = edit.content['m.new_content'];
  return identical(edit.room, original.room) &&
      identical(edit.room.client, original.room.client) &&
      edit.senderId == original.senderId &&
      edit.type == original.type &&
      edit.type == EventTypes.Message &&
      edit.stateKey == null &&
      edit.status.isSynced &&
      !edit.redacted &&
      edit.relationshipType == RelationshipTypes.edit &&
      edit.relationshipEventId == original.eventId &&
      edit.originServerTs.isAfter(original.originServerTs) &&
      content is Map<String, dynamic> &&
      content['body'] is String &&
      content['msgtype'] is String &&
      content['msgtype'] != MessageTypes.BadEncrypted &&
      content['msgtype'] != EventTypes.Encrypted &&
      // Replacement нового replacement или thread — другой вид доказательства.
      (content['m.relates_to'] is! Map ||
          !{
            RelationshipTypes.edit,
            RelationshipTypes.thread,
          }.contains((content['m.relates_to'] as Map)['rel_type']));
}

/// Узкое разрешение: между оригиналом и cursor только его валидные правки.
/// Для первого намерения cursor обязан быть raw/preview. Retry сохраняет
/// прежний cursor; новые события перед ним не превращаются в прочитанные.
ReadMarkerTarget? editedReadMarkerTarget({
  required Event original,
  required Timeline timeline,
  required String displayedVersionId,
  required String displayedFingerprint,
  String? retryCursorId,
}) {
  if (!timeline.allowNewEvent ||
      timeline.isRequestingFuture ||
      timeline.isRequestingHistory ||
      !identical(timeline.room, original.room) ||
      original.type != EventTypes.Message ||
      original.stateKey != null ||
      original.redacted ||
      !original.status.isSynced ||
      {
        RelationshipTypes.edit,
        RelationshipTypes.thread,
      }.contains(original.relationshipType)) {
    return null;
  }
  final cursorId = retryCursorId ?? displayedVersionId;
  if (cursorId == original.eventId || cursorId != displayedVersionId) {
    return null;
  }
  final raw = timeline.events.firstWhereOrNull((e) => e.status.isSynced);
  if (retryCursorId == null &&
      (raw?.eventId != cursorId ||
          original.room.lastEvent?.eventId != cursorId)) {
    return null;
  }
  final cursorIndex = timeline.events.indexWhere((e) => e.eventId == cursorId);
  final originalIndex = timeline.events.indexWhere(
    (e) => e.eventId == original.eventId,
  );
  if (cursorIndex < 0 || originalIndex <= cursorIndex) return null;
  final cursor = timeline.events[cursorIndex];
  for (var i = cursorIndex; i < originalIndex; i++) {
    if (!_validReplacement(original, timeline.events[i])) return null;
  }
  final edits = original.aggregatedEvents(timeline, RelationshipTypes.edit);
  // SDK 4.1 не имеет определённого tie-break для одинаковых timestamp.
  if (edits.where((e) => e.originServerTs == cursor.originServerTs).length !=
      1) {
    return null;
  }
  final display = original.getDisplayEvent(timeline);
  if (!_validReplacement(original, cursor) ||
      display.eventId != cursorId ||
      !const DeepCollectionEquality().equals(
        cursor.content['m.new_content'],
        display.content,
      ) ||
      readVersionFingerprint(display) != displayedFingerprint) {
    return null;
  }
  return ReadMarkerTarget(
    visibleRowId: original.eventId,
    displayedVersionId: display.eventId,
    cursorId: cursorId,
    displayedFingerprint: displayedFingerprint,
  );
}

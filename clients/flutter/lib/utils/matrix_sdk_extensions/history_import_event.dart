import 'package:matrix/matrix.dart';

import 'package:liza/utils/chat_topology.dart';

const historyImportEventKey = 'ru.liza.history_import';
const _historyImportAuthorKey = 'ru.liza.history_import.author';
const _legacyImportedVoiceRoomIds = {
  '!kOtmRlJufxfxAMFvoZ:synapse.liza.laba.prodamus.tech',
};
final _authorRequests = Expando<Future<void>>();
final _checkedEncryptedCopies = Expando<bool>();

bool isLegacyImportedVoiceRoom(String roomId) =>
    _legacyImportedVoiceRoomIds.contains(roomId);

class HistoryImportAuthor {
  const HistoryImportAuthor._(this.userId, this._joinedAtRead);

  final String userId;
  final bool _joinedAtRead;

  static HistoryImportAuthor? _fromUnsigned(Map<String, Object?>? unsigned) {
    final data = unsigned?.tryGetMap<String, Object?>(_historyImportAuthorKey);
    final id = data?.tryGet<String>('user_id');
    final joined = data?.tryGet<bool>('joined');
    if (id == null ||
        !id.isValidMatrixIdStrict() ||
        !id.startsWith('@') ||
        joined == null) {
      return null;
    }
    return HistoryImportAuthor._(id, joined);
  }

  bool isJoined(Room room) {
    if (userId == room.client.userID && room.membership == Membership.join) {
      return true;
    }
    final membership = room
        .getState(EventTypes.RoomMember, userId)
        ?.content
        .tryGet<String>('membership');
    return membership == null ? _joinedAtRead : membership == 'join';
  }
}

class HistoryImportMetadata {
  const HistoryImportMetadata({
    required this.operationId,
    required this.isMarker,
    this.sourceName,
    this.authorName,
    this.author,
    this.fallbackReply = false,
  });

  final String operationId;
  final bool isMarker;
  final String? sourceName;
  final String? authorName;
  final HistoryImportAuthor? author;
  final bool fallbackReply;
}

extension HistoryImportEvent on Event {
  HistoryImportMetadata? get historyImport {
    final encrypted = originalSource?.type == EventTypes.Encrypted;
    final envelope = encrypted ? originalSource!.content : content;
    final metadata = envelope.tryGetMap<String, Object?>(historyImportEventKey);
    final id = metadata?.tryGet<String>('operation_id');
    final kind = metadata?.tryGet<String>('kind');
    final mode = metadata?.tryGet<String>('mode');
    if (id == null ||
        id.isEmpty ||
        (kind != 'event' && kind != 'marker') ||
        (mode != 'timeline' && mode != 'archive')) {
      return null;
    }

    final author = encrypted
        ? content.tryGetMap<String, Object?>(historyImportEventKey)
        : metadata;
    return HistoryImportMetadata(
      operationId: id,
      isMarker: kind == 'marker',
      sourceName: metadata?.tryGet<String>('source_name'),
      authorName: author?.tryGet<String>('author_name'),
      author: kind == 'event' && !redacted
          ? HistoryImportAuthor._fromUnsigned(unsigned)
          : null,
      fallbackReply: metadata?.tryGet<bool>('fallback_reply') == true,
    );
  }

  String get displayAuthorId => historyImport?.author?.userId ?? senderId;

  bool get isVoiceAudioEvent =>
      messageType == MessageTypes.Audio &&
      (content.containsKey('org.matrix.msc3245.voice') ||
          (isLegacyImportedVoiceRoom(room.id) && historyImport != null));

  User get displayAuthorFromMemory {
    final original = historyImport?.author;
    if (original == null) return senderFromMemoryOrFallback;
    return room
            .getState(EventTypes.RoomMember, original.userId)
            ?.asUser(room) ??
        User(
          original.userId,
          room: room,
          displayName: historyImport?.authorName,
        );
  }

  Future<User?> fetchDisplayAuthor() {
    final id = displayAuthorId;
    return id == senderId
        ? fetchSenderUser()
        : room.requestUser(id, ignoreErrors: true, requestProfile: false);
  }

  String? get historyAuthorLabel {
    final history = historyImport;
    final author = history?.author;
    if (author == null) return history?.authorName;
    if (author.isJoined(room)) return null;
    return history?.authorName ?? displayAuthorFromMemory.calcDisplayname();
  }

  Future<void> loadHistoryImportAuthor() =>
      _authorRequests[this] ??= _requestHistoryImportAuthor();

  Future<void> _requestHistoryImportAuthor() async {
    try {
      final fresh = await room.client.getOneRoomEvent(room.id, eventId);
      if (fresh.eventId == eventId &&
          HistoryImportAuthor._fromUnsigned(fresh.unsigned) != null) {
        unsigned = {
          ...?unsigned,
          _historyImportAuthorKey: fresh.unsigned![_historyImportAuthorKey],
        };
      }
    } catch (_) {
      // Старая копия остаётся доступной из кеша при обрыве связи.
      _authorRequests[this] = null;
    }
  }
}

extension HistoryImportRoom on Room {
  bool get isHistoryImportGroupCandidate =>
      membership == Membership.join &&
      !isDirectChat &&
      !isSpace &&
      lizaChatType == null &&
      getState(EventTypes.RoomCreate)?.content['type'] == null;
}

extension HistoryImportTimeline on Timeline {
  Future<bool> decryptHistoryCopies() async {
    final encryption = room.client.encryption;
    if (room.encrypted || encryption?.enabled != true) return false;
    // SDK расшифровывает /sync по типу события, а при загрузке контекста
    // ориентируется на режим шифрования комнаты.
    final copies = [
      for (final event in events)
        if (event.type == EventTypes.Encrypted &&
            !event.redacted &&
            _checkedEncryptedCopies[event] != true &&
            event.historyImport != null)
          event,
    ];
    var changed = false;
    for (final event in copies) {
      if (_checkedEncryptedCopies[event] == true) continue;
      _checkedEncryptedCopies[event] = true;
      final decoded = await encryption!.decryptRoomEvent(event);
      if (identical(decoded, event) || event.redacted) continue;
      final index = events.indexWhere(
        (candidate) => identical(candidate, event),
      );
      if (index == -1) continue;
      _checkedEncryptedCopies[decoded] = true;
      events[index] = decoded;
      addAggregatedEvent(decoded);
      changed = true;
    }
    return changed;
  }
}

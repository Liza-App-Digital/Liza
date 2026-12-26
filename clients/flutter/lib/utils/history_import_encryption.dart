import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:matrix/matrix.dart';
import 'package:vodozemac/vodozemac.dart' as vodozemac;

import 'package:liza/utils/matrix_sdk_extensions/history_import_event.dart';

typedef _Json = Map<String, Object?>;

class HistoryImportEncryption {
  HistoryImportEncryption._(
    this._room,
    this._deviceId,
    this._senderKey,
    this._audience,
  );

  final Room _room;
  final String _deviceId;
  final String _senderKey;
  final Set<String> _audience;
  late vodozemac.GroupSession _session;
  late DateTime _createdAt;

  static Future<HistoryImportEncryption> create(
    Room room,
    Set<String> audience,
  ) async {
    final encryption = HistoryImportEncryption._(
      room,
      room.client.deviceID!,
      room.client.encryption!.identityKey!,
      audience,
    );
    await encryption._shareNewSession();
    return encryption;
  }

  Future<void> _shareNewSession() async {
    final client = _room.client;
    if (!_room.encrypted) {
      // SDK автоматически отслеживает изменения устройств в E2EE-комнатах.
      await client.updateUserDeviceKeys(additionalUsers: _audience);
    }
    final devices = (await _room.getUserDeviceKeys())
        .where(
          (device) =>
              _audience.contains(device.userId) &&
              device.encryptToDevice &&
              device.isValid &&
              device.curve25519Key != null,
        )
        .toList();
    // Эта сессия живёт отдельно от отправки новых сообщений в чат.
    final session = vodozemac.GroupSession();
    final roomKey = <String, Object?>{
      'algorithm': AlgorithmTypes.megolmV1AesSha2,
      'room_id': _room.id,
      'session_id': session.sessionId,
      'session_key': session.sessionKey,
    };
    final allowedAtIndex = <String, Map<String, int>>{};
    for (final device in devices) {
      (allowedAtIndex[device.userId] ??= {})[device.curve25519Key!] =
          session.messageIndex;
    }
    await client.encryption!.keyManager.setInboundGroupSession(
      _room.id,
      session.sessionId,
      _senderKey,
      roomKey,
      allowedAtIndex: allowedAtIndex,
    );
    const batchSize = 20;
    for (var start = 0; start < devices.length; start += batchSize) {
      await client.sendToDeviceEncrypted(
        devices.skip(start).take(batchSize).toList(),
        EventTypes.RoomKey,
        roomKey,
      );
    }
    _session = session;
    _createdAt = DateTime.now();
  }

  Future<Map<String, Object?>> encrypt(
    String type,
    Map<String, Object?> content,
  ) async {
    final settings = _room
        .getState(EventTypes.Encryption)
        ?.parsedRoomEncryptionContent;
    final maxMessages = settings?.rotationPeriodMsgs ?? 100;
    final maxAge = Duration(
      milliseconds: settings?.rotationPeriodMs ?? 604800000,
    );
    if (_session.messageIndex >= maxMessages ||
        _createdAt.add(maxAge).isBefore(DateTime.now())) {
      await _shareNewSession();
    }

    // Символ реакции остаётся в шифротексте. Внешние связи нужны для тредов.
    final relation = type == EventTypes.Reaction
        ? null
        : content.remove('m.relates_to');
    final payload = jsonEncode({
      'content': content,
      'type': type,
      'room_id': _room.id,
    });
    return {
      'algorithm': AlgorithmTypes.megolmV1AesSha2,
      'ciphertext': _session.encrypt(payload),
      'device_id': _deviceId,
      'sender_key': _senderKey,
      'session_id': _session.sessionId,
      if (relation != null) 'm.relates_to': relation,
    };
  }
}

class HistoryImportEncryptedFile {
  HistoryImportEncryptedFile._(this.bytes, this.digest, this._key, this._iv);

  final Uint8List bytes;
  final Digest digest;
  final List<int> _key;
  final Uint8List _iv;

  factory HistoryImportEncryptedFile.encrypt(
    Uint8List clear,
    List<int> operationSecret,
  ) {
    final contentHash = sha256.convert(clear).bytes;
    final hmac = Hmac(sha256, operationSecret);
    // Один зарезервированный файл использует тот же шифротекст при повторе.
    final key = hmac.convert([0, ...contentHash]).bytes;
    final nonce = hmac.convert([1, ...contentHash]).bytes;
    final iv = Uint8List(16)..setRange(0, 8, nonce);
    final bytes = vodozemac.CryptoUtils.aesCtr(input: clear, key: key, iv: iv);
    return HistoryImportEncryptedFile._(bytes, sha256.convert(bytes), key, iv);
  }

  Map<String, Object?> reference(String uri, String mimeType) => {
    'url': uri,
    'v': 'v2',
    'mimetype': mimeType,
    'key': {
      'kty': 'oct',
      'alg': 'A256CTR',
      'ext': true,
      'key_ops': ['encrypt', 'decrypt'],
      'k': base64Url.encode(_key).replaceAll('=', ''),
    },
    'iv': base64.encode(_iv).replaceAll('=', ''),
    'hashes': {'sha256': base64.encode(digest.bytes).replaceAll('=', '')},
  };
}

const _messageFields = ['body', 'msgtype', 'filename', 'geo_uri'];
const _voiceMarkerKey = 'org.matrix.msc3245.voice';
const _audioMetaKey = 'org.matrix.msc1767.audio';
const _maxWaveformSamples = 1024;
const _maxWaveformValue = 1024;
const _infoFields = [
  'size',
  'w',
  'h',
  'duration',
  'mimetype',
  'blurhash',
  'xyz.amorgan.blurhash',
];
final _htmlMedia = RegExp(
  r'<\s*(?:img|audio|video|source|object|embed|iframe)(?=[\s/>])',
  caseSensitive: false,
);
final _matrixLink = RegExp(
  r'''(\bhref\s*=\s*["'])https://matrix\.to/#/([^/"'?]+)/([^/"'?]+)(?:\?[^"']*)?(?=["'])''',
  caseSensitive: false,
);

_Json _fileInfo(_Json original) => {
  for (final key in _infoFields)
    if (original[key] is int || original[key] is String) key: original[key],
};

_Json _audioMeta(Map<Object?, Object?> original) {
  final result = <String, Object?>{};
  final duration = original['duration'];
  if (duration is int && duration >= 0) {
    result['duration'] = duration;
  }
  final waveform = original['waveform'];
  if (waveform is List &&
      waveform.isNotEmpty &&
      waveform.length <= _maxWaveformSamples &&
      waveform.every((sample) => sample is int && sample >= 0)) {
    result['waveform'] = [
      for (final sample in waveform)
        (sample as int) > _maxWaveformValue ? _maxWaveformValue : sample,
    ];
  }
  return result;
}

_Json _mappedRelation(_Json relation, Map<String, String> copies) {
  final inReplyTo = relation['m.in_reply_to'];
  return {
    if (relation['event_id'] case final String id) ...{
      'event_id': copies[id]!,
      'rel_type': relation['rel_type'],
    },
    if (relation['key'] case final String key) 'key': key,
    if (relation['is_falling_back'] == true) 'is_falling_back': true,
    if (inReplyTo is _Json)
      'm.in_reply_to': {'event_id': copies[inReplyTo['event_id']]!},
  };
}

Map<String, Object?> buildEncryptedHistoryContent({
  required Map<String, Object?> original,
  required String sourceRoomId,
  required String targetRoomId,
  required Map<String, String> copies,
  required Set<String> references,
  required Map<String, Map<String, Object?>> files,
  required String authorName,
  required bool fallbackReply,
}) {
  _Json message(_Json original, String prefix) {
    final originalInfo = original['info'];
    final info = originalInfo is _Json
        ? _fileInfo(originalInfo)
        : <String, Object?>{};
    final originalThumbnailInfo = originalInfo is _Json
        ? originalInfo['thumbnail_info']
        : null;
    if (originalThumbnailInfo is _Json) {
      info['thumbnail_info'] = _fileInfo(originalThumbnailInfo);
    }
    final thumbnail = files['${prefix}info.thumbnail_url'];
    if (thumbnail != null) info['thumbnail_file'] = thumbnail;
    final file = files['${prefix}url'];
    final formatted = original['formatted_body'];
    final relation = original['m.relates_to'];
    final isAudio = original['msgtype'] == MessageTypes.Audio;
    final hasVoiceMarker = isAudio && original[_voiceMarkerKey] is Map;
    final rawAudioMeta = isAudio ? original[_audioMetaKey] : null;
    final audioMeta = rawAudioMeta is Map
        ? _audioMeta(rawAudioMeta)
        : const <String, Object?>{};
    return {
      for (final key in _messageFields)
        if (original[key] is String) key: original[key],
      if (hasVoiceMarker) _voiceMarkerKey: <String, Object?>{},
      if (audioMeta.isNotEmpty) _audioMetaKey: audioMeta,
      if (original['format'] == 'org.matrix.custom.html' &&
          formatted is String &&
          !_htmlMedia.hasMatch(formatted)) ...{
        'format': 'org.matrix.custom.html',
        'formatted_body': formatted.replaceAllMapped(_matrixLink, (link) {
          final roomId = Uri.tryParse(
            'https://matrix.to/${link[2]}',
          )?.pathSegments.singleOrNull;
          final eventId = Uri.tryParse(
            'https://matrix.to/${link[3]}',
          )?.pathSegments.singleOrNull;
          if (roomId != sourceRoomId || !references.contains(eventId)) {
            return link[0]!;
          }
          return '${link[1]}https://matrix.to/#/'
              '${Uri.encodeComponent(targetRoomId)}/'
              '${Uri.encodeComponent(copies[eventId]!)}';
        }),
      },
      if (info.isNotEmpty) 'info': info,
      if (file != null) 'file': file,
      if (relation is _Json) 'm.relates_to': _mappedRelation(relation, copies),
    };
  }

  final author = {
    historyImportEventKey: {'author_name': authorName},
  };
  if (fallbackReply) {
    final body = original['body'] as String;
    final quoteEnd = body.startsWith('> ') ? body.indexOf('\n\n') : -1;
    return {
      ...author,
      'msgtype': 'm.text',
      'body': quoteEnd < 0 ? body : body.substring(quoteEnd + 2),
    };
  }
  final replacement = original['m.new_content'];
  return {
    ...message(original, ''),
    if (replacement is _Json)
      'm.new_content': message(replacement, 'm.new_content.'),
    ...author,
  };
}

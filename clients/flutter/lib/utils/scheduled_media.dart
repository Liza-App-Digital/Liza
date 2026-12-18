import 'package:matrix/matrix.dart';

import 'package:liza/utils/typed_mention_resolver.dart';
import 'package:liza/utils/scheduled_message_content.dart';

/// Подготовка вложения без sendEvent и без локального пузыря. Загруженные MXC
/// сохраняются на случай повтора после сбоя превью или подтверждения очереди.
class ScheduledMediaUpload {
  ScheduledMediaUpload(this.room, this.file, {this.thumbnail});

  final Room room;
  final MatrixFile file;
  final MatrixImageFile? thumbnail;
  Map<String, dynamic>? _fileLocation, _thumbnailLocation;
  bool? _encrypted;

  Future<Map<String, dynamic>> _upload(
    MatrixFile source,
    bool encrypted,
  ) async {
    final encryptedFile = encrypted ? await source.encrypt() : null;
    final upload = encryptedFile?.toMatrixFile() ?? source;
    final uri = await room.client.uploadContent(
      upload.bytes,
      filename: upload.name,
      contentType: upload.mimeType,
    );
    if (encryptedFile == null) return {'url': uri.toString()};
    return {
      'file': {
        'url': uri.toString(),
        'mimetype': source.mimeType,
        'v': 'v2',
        'key': {
          'alg': 'A256CTR',
          'ext': true,
          'k': encryptedFile.k,
          'key_ops': ['encrypt', 'decrypt'],
          'kty': 'oct',
        },
        'iv': encryptedFile.iv,
        'hashes': {'sha256': encryptedFile.sha256},
      },
    };
  }

  Future<Map<String, dynamic>> prepare({
    Map<String, dynamic>? extraContent,
    Event? inReplyTo,
    String? threadRootEventId,
    String? threadLastEventId,
  }) async {
    // Если комнату зашифровали между попытками, plaintext MXC переиспользовать
    // нельзя. В encrypted room шифруем медиа независимо от SDK opt-out.
    if (_encrypted != room.encrypted) {
      _encrypted = room.encrypted;
      _fileLocation = _thumbnailLocation = null;
    }
    _fileLocation ??= await _upload(file, _encrypted!);
    final preview = thumbnail;
    if (preview != null) {
      _thumbnailLocation ??= await _upload(preview, _encrypted!);
    }
    final content = <String, dynamic>{
      'msgtype': file.msgType,
      'body': file.name,
      'filename': file.name,
      ...?extraContent,
      ..._fileLocation!,
      'info': {
        ...file.info,
        if (extraContent?['info'] is Map)
          ...Map<String, dynamic>.from(extraContent!['info'] as Map),
        if (preview != null) ...{
          'thumbnail_info': preview.info,
          if (preview.blurhash != null)
            'xyz.amorgan.blurhash': preview.blurhash,
          if (_thumbnailLocation!['url'] != null)
            'thumbnail_url': _thumbnailLocation!['url'],
          if (_thumbnailLocation!['file'] != null)
            'thumbnail_file': _thumbnailLocation!['file'],
        },
      },
      ...scheduledMediaRelations(
        room,
        inReplyTo: inReplyTo,
        threadRootEventId: threadRootEventId,
        threadLastEventId: threadLastEventId,
      ),
    };
    // Общий fallback для клиентов без rich reply, отношение thread сохраняем.
    final withReply = scheduledReplyContent(content, inReplyTo: inReplyTo);
    if (content.containsKey('m.relates_to')) {
      withReply['m.relates_to'] = content['m.relates_to'];
    }
    return withReply;
  }
}

Map<String, dynamic> scheduledMediaRelations(
  Room room, {
  Event? inReplyTo,
  String? threadRootEventId,
  String? threadLastEventId,
}) => {
  ...TypedMentionResolver.replyMentionsExtra(inReplyTo, room.client.userID),
  if (inReplyTo != null || threadRootEventId != null)
    'm.relates_to': {
      if (threadRootEventId != null) ...{
        'event_id': threadRootEventId,
        'rel_type': RelationshipTypes.thread,
        'is_falling_back': inReplyTo == null,
      },
      if (inReplyTo != null)
        'm.in_reply_to': {'event_id': inReplyTo.eventId}
      else if (threadRootEventId != null && threadLastEventId != null)
        'm.in_reply_to': {'event_id': threadLastEventId},
    },
};

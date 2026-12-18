import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:matrix/matrix.dart';

/// Личная запись в очереди. Идентификатор события появится при публикации.
class ScheduledMessage {
  final String id;
  final int version;
  final String status;
  final String type;
  final Map<String, dynamic> content;
  final int? sendAt;
  final String? onlineUserId;
  final String? error;

  const ScheduledMessage({
    required this.id,
    required this.version,
    required this.status,
    required this.type,
    required this.content,
    this.sendAt,
    this.onlineUserId,
    this.error,
  });
}

class ScheduledMessages {
  final Room room;
  const ScheduledMessages(this.room);

  /// Растёт при любом изменении очереди — кнопка очереди в композере по нему
  /// пересчитывает счётчик, не дожидаясь опроса.
  static final changes = ValueNotifier<int>(0);

  /// Идентификатор не зависит от имени клиента, часов и счётчиков устройства.
  static String newId() {
    final random = Random.secure();
    return base64Url.encode(List.generate(18, (_) => random.nextInt(256)));
  }

  String get _path =>
      '/client/unstable/ru.liza.scheduled/rooms/${Uri.encodeComponent(room.id)}/messages';

  Future<int> count() async {
    final result = await room.client.request(RequestType.GET, _path);
    return (result['messages'] as List).length;
  }

  Future<List<ScheduledMessage>> list() async {
    final result = await room.client.request(RequestType.GET, _path);
    return Future.wait(
      (result['messages'] as List).cast<Map<String, dynamic>>().map(_read),
    );
  }

  Future<ScheduledMessage> _read(Map<String, dynamic> row) async {
    var content = row['content'] as Map<String, dynamic>;
    if (row['type'] == EventTypes.Encrypted) {
      content = await _preview(content);
    }
    return ScheduledMessage(
      id: row['id'] as String,
      version: row['version'] as int,
      status: row['status'] as String,
      type: row['type'] as String,
      content: content,
      sendAt: row['send_at'] as int?,
      onlineUserId: row['online_user_id'] as String?,
      error: row['error'] as String?,
    );
  }

  Future<Map<String, dynamic>> _preview(Map<String, dynamic> envelope) async {
    // У записи ещё нет event_id. Регистрация фиктивного события в replay
    // index SDK помешала бы расшифровать его при настоящем /sync.
    final sessionId = envelope['session_id'];
    final ciphertext = envelope['ciphertext'];
    if (sessionId is! String || ciphertext is! String) return {};
    try {
      final key = await room.client.encryption?.keyManager
          .loadInboundGroupSession(room.id, sessionId);
      final opened = key?.inboundGroupSession?.decrypt(ciphertext);
      if (opened == null) return {};
      final payload = jsonDecode(opened.plaintext) as Map<String, dynamic>;
      if (payload['room_id'] != room.id ||
          payload['type'] != EventTypes.Message) {
        return {};
      }
      return {
        ...payload['content'] as Map<String, dynamic>,
        if (envelope.containsKey('m.relates_to'))
          'm.relates_to': envelope['m.relates_to'],
      };
    } catch (_) {
      // У нового устройства может ещё отсутствовать ключ исходной сессии.
      return {};
    }
  }

  Future<Map<String, dynamic>> _payload(Map<String, dynamic> content) async {
    if (!room.encrypted) {
      return {'type': EventTypes.Message, 'content': content};
    }
    final snapshot = await room.client.request(
      RequestType.GET,
      '$_path/audience',
    );
    final token = snapshot['audience_token'];
    if (token is! String || token.isEmpty) {
      throw StateError('scheduled_message_audience_unavailable');
    }
    final encrypted = await room.client.encryption?.encryptGroupMessagePayload(
      room.id,
      content,
    );
    if (encrypted == null || encrypted['ciphertext'] is! String) {
      throw StateError('scheduled_message_encryption_unavailable');
    }
    return {
      'type': EventTypes.Encrypted,
      'content': encrypted,
      'audience_token': token,
    };
  }

  Future<void> create(
    String id,
    Map<String, dynamic> content, {
    int? sendAt,
    String? onlineUserId,
  }) async {
    await room.client.request(
      RequestType.PUT,
      '$_path/${Uri.encodeComponent(id)}',
      data: {
        ...await _payload(content),
        if (sendAt != null) 'send_at': sendAt,
        if (onlineUserId != null) 'online_user_id': onlineUserId,
      },
    );
    changes.value++;
  }

  Future<void> update(
    ScheduledMessage item, {
    Map<String, dynamic>? content,
    int? sendAt,
    String? onlineUserId,
  }) async {
    await _action(item, {
      'action': 'edit',
      if (content != null) ...await _payload(content),
      if (sendAt != null) 'send_at': sendAt,
      if (onlineUserId != null) 'online_user_id': onlineUserId,
    });
  }

  Future<void> act(ScheduledMessage item, String action) =>
      _action(item, {'action': action});

  Future<void> _action(ScheduledMessage item, Map<String, dynamic> body) async {
    await room.client.request(
      RequestType.POST,
      '$_path/${Uri.encodeComponent(item.id)}',
      data: {'version': item.version, ...body},
    );
    changes.value++;
  }
}

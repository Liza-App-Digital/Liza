// ledger:RL-scheduled-message-delivery
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';

import 'package:liza/utils/scheduled_messages.dart';
import 'test_client.dart';

void main() {
  test(
    'Клиент использует личную очередь и передаёт версию при изменении',
    () async {
      final api = FakeMatrixApi();
      final client = await prepareTestClient(loggedIn: true, httpClient: api);
      addTearDown(() => client.dispose(closeDatabase: true));
      final room = Room(id: '!chat:test', client: client);
      final queue = ScheduledMessages(room);
      final path =
          '/client/unstable/ru.liza.scheduled/rooms/'
          '${Uri.encodeComponent(room.id)}/messages';
      const content = {'body': 'Утром', 'msgtype': 'm.text'};
      final changes = <Map<String, dynamic>>[];
      api.api['PUT']!['$path/job'] = (data) {
        changes.add(jsonDecode(data as String) as Map<String, dynamic>);
        return <String, dynamic>{};
      };
      api.api['GET']![path] = (_) => {
        'messages': [
          {
            'id': 'job',
            'version': 2,
            'status': 'queued',
            'type': 'm.room.message',
            'content': content,
            'send_at': 100,
          },
        ],
      };
      api.api['POST']!['$path/job'] = (data) {
        changes.add(jsonDecode(data as String) as Map<String, dynamic>);
        return <String, dynamic>{};
      };

      await queue.create('job', content, sendAt: 100);
      final message = (await queue.list()).single;
      expect(message.content, content);
      expect(message.sendAt, 100);
      await queue.update(message, onlineUserId: '@peer:test');
      await queue.act(message, 'cancel');
      // AC:RL-scheduled-message-delivery/1
      expect(changes, [
        {'type': 'm.room.message', 'content': content, 'send_at': 100},
        {'version': 2, 'action': 'edit', 'online_user_id': '@peer:test'},
        {'version': 2, 'action': 'cancel'},
      ]);
    },
  );
}

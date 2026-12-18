// ledger:RL-scheduled-message-delivery
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';
import 'package:vodozemac/vodozemac.dart' as vod;

import 'package:liza/utils/scheduled_messages.dart';
import 'test_client.dart';

const _cryptoLibrary = String.fromEnvironment('LIZA_VODOZEMAC_TEST_LIBRARY');
const _roomId = '!scheduled:example.invalid';
const _content = {
  'msgtype': 'm.text',
  'body': 'Секретное сообщение утром',
  'm.relates_to': {
    'm.in_reply_to': {'event_id': r'$previous'},
  },
};

void main() {
  test('без шифрования create и edit не отправляют plaintext', () async {
    final api = FakeMatrixApi();
    final client = await prepareTestClient(httpClient: api);
    addTearDown(() => client.dispose(closeDatabase: true));
    final room = _encryptedRoom(client);
    final queue = ScheduledMessages(room);
    final writes = _queueApi(api);
    expect(client.encryption, isNull);

    await expectLater(
      queue.create('job', _content, sendAt: 100),
      throwsA(isA<StateError>()),
    );
    await expectLater(
      queue.update(_item, content: _content),
      throwsA(isA<StateError>()),
    );
    expect(writes, isEmpty);
  });

  group(
    'настоящий Megolm',
    () {
      setUpAll(() async {
        if (!vod.isInitialized()) {
          await vod.init(libraryPath: _cryptoLibrary, wasmPath: _cryptoLibrary);
        }
      });

      test(
        'create/list, повторное превью и публикация не портят replay index',
        () async {
          final api = FakeMatrixApi();
          final client = await prepareTestClient(
            loggedIn: true,
            httpClient: api,
          );
          addTearDown(() => client.dispose(closeDatabase: true));
          await client.firstSyncReceived;
          await client.abortSync();
          final room = _encryptedRoom(client);
          client.rooms.add(room);
          final queue = ScheduledMessages(room);
          final writes = _queueApi(api);
          expect(client.encryptionEnabled, isTrue);

          await queue.create('job', _content, sendAt: 100);
          final payload = writes.single;
          expect(payload['type'], EventTypes.Encrypted);
          expect(payload['send_at'], 100);
          expect(payload['audience_token'], 'snapshot');
          expect(jsonEncode(payload), isNot(contains(_content['body'])));
          final envelope = payload['content'] as Map<String, dynamic>;
          expect(envelope['algorithm'], AlgorithmTypes.megolmV1AesSha2);
          expect(envelope['ciphertext'], isA<String>());
          expect(envelope['m.relates_to'], _content['m.relates_to']);
          final sessionId = envelope['session_id'] as String;
          final key = await client.encryption!.keyManager
              .loadInboundGroupSession(room.id, sessionId);
          expect(key, isNotNull);
          expect(key!.indexes, isEmpty);

          for (var i = 0; i < 3; i++) {
            final preview = (await queue.list()).single;
            expect(preview.content, _content);
            expect(preview.type, EventTypes.Encrypted);
            expect(key.indexes, isEmpty);
          }

          // Перезагрузка ключа дополнительно проверяет сохранённое состояние.
          client.encryption!.keyManager.clearInboundGroupSessions();
          final published = _published(room, envelope, client.userID!);
          final opened = await client.encryption!.decryptRoomEvent(published);
          expect(opened.type, EventTypes.Message);
          // AC:RL-scheduled-message-delivery/5
          expect(opened.content, _content);

          final savedKey = await client.encryption!.keyManager
              .loadInboundGroupSession(room.id, sessionId);
          expect(savedKey!.indexes.values, [
            '${published.eventId}|${published.originServerTs.millisecondsSinceEpoch}',
          ]);
          expect((await queue.list()).single.content, _content);
          final reopened = await client.encryption!.decryptRoomEvent(published);
          expect(reopened.content, _content);

          // Контроль чувствительности: тот же ciphertext под другим event_id
          // обязан по-прежнему отклоняться настоящей replay-защитой SDK.
          final replay = await client.encryption!.decryptRoomEvent(
            _published(room, envelope, client.userID!, eventId: r'$replay'),
          );
          expect(replay.type, EventTypes.Encrypted);

          final receiverApi = FakeMatrixApi();
          receiverApi.api['POST']!['/client/v3/login'] = (_) => {
            'user_id': '@recipient:example.invalid',
            'device_id': 'RECIPIENT',
            'access_token': 'fixture-recipient-token',
          };
          final receiver = await prepareTestClient(
            loggedIn: true,
            httpClient: receiverApi,
            userId: '@recipient:example.invalid',
          );
          addTearDown(() => receiver.dispose(closeDatabase: true));
          await receiver.firstSyncReceived;
          await receiver.abortSync();
          expect(receiver.encryptionEnabled, isTrue);
          expect(receiver.identityKey, isNot(client.identityKey));
          expect(receiver.deviceID, isNot(client.deviceID));
          final receiverRoom = _encryptedRoom(receiver);
          receiver.rooms.add(receiverRoom);

          // Два независимых SDK/БД и настоящая расшифровка. Доставка ключа
          // через Olm/сервер здесь не моделируется: импортируем экспорт Megolm.
          await receiver.encryption!.keyManager
              .setInboundGroupSession(room.id, sessionId, client.identityKey, {
                'algorithm': AlgorithmTypes.megolmV1AesSha2,
                'room_id': room.id,
                'session_id': sessionId,
                'session_key': savedKey.inboundGroupSession!
                    .exportAtFirstKnownIndex(),
              }, forwarded: true);
          final received = await receiver.encryption!.decryptRoomEvent(
            _published(receiverRoom, envelope, client.userID!),
          );
          expect(received.type, EventTypes.Message);
          expect(received.content, _content);

          final editedContent = {..._content, 'body': 'Изменённое сообщение'};
          await queue.update(_item, content: editedContent);
          final edit = writes.last;
          expect(edit['action'], 'edit');
          expect(edit['version'], _item.version);
          expect(edit['audience_token'], 'snapshot');
          expect(edit['type'], EventTypes.Encrypted);
          expect(jsonEncode(edit), isNot(contains(editedContent['body'])));
          expect((await queue.list()).single.content, editedContent);
        },
      );

      test('plaintext fallback SDK не попадает в очередь', () async {
        final api = FakeMatrixApi();
        final client = await prepareTestClient(loggedIn: true, httpClient: api);
        addTearDown(() => client.dispose(closeDatabase: true));
        await client.firstSyncReceived;
        await client.abortSync();
        // Комната отсутствует в client.rooms: SDK возвращает исходный payload.
        final queue = ScheduledMessages(_encryptedRoom(client));
        final writes = _queueApi(api);
        expect(client.encryptionEnabled, isTrue);
        await expectLater(
          queue.create('job', _content, sendAt: 100),
          throwsA(isA<StateError>()),
        );
        await expectLater(
          queue.update(_item, content: _content),
          throwsA(isA<StateError>()),
        );
        expect(writes, isEmpty);
      });
    },
    skip: _cryptoLibrary.isEmpty
        ? 'Укажите путь к Vodozemac в LIZA_VODOZEMAC_TEST_LIBRARY'
        : false,
  );
}

const _item = ScheduledMessage(
  id: 'job',
  version: 1,
  status: 'queued',
  type: EventTypes.Encrypted,
  content: _content,
);

Room _encryptedRoom(Client client) {
  final room = Room(id: _roomId, client: client, membership: Membership.join);
  room.setState(
    Event(
      eventId: r'$encryption',
      type: EventTypes.Encryption,
      stateKey: '',
      senderId: client.userID ?? '@sender:example.invalid',
      originServerTs: DateTime.fromMillisecondsSinceEpoch(1),
      content: {'algorithm': AlgorithmTypes.megolmV1AesSha2},
      room: room,
    ),
  );
  return room;
}

Event _published(
  Room room,
  Map<String, dynamic> content,
  String senderId, {
  String eventId = r'$published',
}) => Event(
  eventId: eventId,
  type: EventTypes.Encrypted,
  senderId: senderId,
  room: room,
  originServerTs: DateTime.fromMillisecondsSinceEpoch(100),
  content: content,
);

List<Map<String, dynamic>> _queueApi(FakeMatrixApi api) {
  final writes = <Map<String, dynamic>>[];
  final path =
      '/client/unstable/ru.liza.scheduled/rooms/'
      '${Uri.encodeComponent(_roomId)}/messages';
  api.api['GET']!['$path/audience'] = (_) => {'audience_token': 'snapshot'};
  for (final method in ['PUT', 'POST']) {
    api.api[method]!['$path/job'] = (data) {
      writes.add(jsonDecode(data as String) as Map<String, dynamic>);
      return <String, dynamic>{};
    };
  }
  api.api['GET']![path] = (_) => {
    'messages': [
      {'id': 'job', 'version': 1, 'status': 'queued', ...writes.last},
    ],
  };
  return writes;
}

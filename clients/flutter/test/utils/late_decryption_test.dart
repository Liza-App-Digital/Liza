// Позже расшифрованное сообщение экран чата показывает сразу, без перезахода
// (С4 обновления matrix, спека 2026-11-27-matrix-18-vodozemac-010-design.md).
//
// ledger:RL-matrix-sdk-upgrade

import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';
// TimelineChunk не реэкспортируется из matrix.dart.
import 'package:matrix/src/models/timeline_chunk.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/utils/matrix_sdk_extensions/late_decryption.dart';

import 'test_client.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Client client;
  late Room room;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    client = await prepareTestClient(loggedIn: true);
    client.backgroundSync = false;
    room = Room(id: '!late:example.invalid', client: client);
    client.rooms.add(room);
  });

  tearDown(() async {
    await client.dispose(closeDatabase: true);
  });

  const quotedId = '\$quoted';

  Event undecryptable() => Event(
    eventId: quotedId,
    senderId: '@peer:example.invalid',
    originServerTs: DateTime.fromMillisecondsSinceEpoch(1000),
    type: EventTypes.Encrypted,
    content: {
      'msgtype': MessageTypes.BadEncrypted,
      'body': 'не удалось расшифровать',
      'algorithm': AlgorithmTypes.megolmV1AesSha2,
      'session_id': 'S1',
      'can_request_session': true,
    },
    room: room,
  );

  Event decrypted() => Event(
    eventId: quotedId,
    senderId: '@peer:example.invalid',
    originServerTs: DateTime.fromMillisecondsSinceEpoch(1000),
    type: EventTypes.Message,
    content: {'msgtype': MessageTypes.Text, 'body': 'исходный текст'},
    room: room,
  );

  Event reply() => Event(
    eventId: '\$reply',
    senderId: '@me:example.invalid',
    originServerTs: DateTime.fromMillisecondsSinceEpoch(2000),
    type: EventTypes.Message,
    content: {
      'msgtype': MessageTypes.Text,
      'body': 'ответ',
      'm.relates_to': {
        'm.in_reply_to': {'event_id': quotedId},
      },
    },
    room: room,
  );

  Future<void> store(Event event) => client.database.storeEventUpdate(
    room.id,
    event,
    EventUpdateType.timeline,
    client,
  );

  group('AC:RL-matrix-sdk-upgrade/20 цитата ответа оживает после ключа', () {
    test('событие вне окна таймлайна: кэш держит «не удалось», helper — '
        'нет', () async {
      // Цитируемое сообщение вне загруженного окна: Timeline достаёт его через
      // getEventById и запоминает в своём кэше.
      await store(undecryptable());
      final timeline = Timeline(
        room: room,
        chunk: TimelineChunk(events: []),
      );
      addTearDown(timeline.cancelSubscriptions);
      final first = await replyEventHealed(reply(), timeline);
      expect(first?.isUnableToDecrypt, isTrue);

      // Ключ пришёл: копия в БД читается (для теста — сразу расшифрованной).
      await store(decrypted());

      // Red-proof: штатный путь SDK так и отдаёт закэшированное «не удалось».
      final stale = await reply().getReplyEvent(timeline);
      expect(stale?.isUnableToDecrypt, isTrue);

      final healed = await replyEventHealed(reply(), timeline);
      expect(healed?.isUnableToDecrypt, isFalse);
      expect(healed?.body, 'исходный текст');
    });

    test('читаемая цитата отдаётся как есть, без повторного чтения', () async {
      await store(decrypted());
      final timeline = Timeline(
        room: room,
        chunk: TimelineChunk(events: []),
      );
      addTearDown(timeline.cancelSubscriptions);
      final first = await replyEventHealed(reply(), timeline);
      final second = await replyEventHealed(reply(), timeline);
      expect(identical(first, second), isTrue);
    });

    test('ключа так и нет — остаётся «не удалось», без исключений', () async {
      await store(undecryptable());
      final timeline = Timeline(
        room: room,
        chunk: TimelineChunk(events: []),
      );
      addTearDown(timeline.cancelSubscriptions);
      final result = await replyEventHealed(reply(), timeline);
      expect(result?.isUnableToDecrypt, isTrue);
    });
  });

  group('AC:RL-matrix-sdk-upgrade/21 экран чата перерисовывается по ключу', () {
    test('свой чат и чат обсуждения — да, чужой — нет, после dispose — '
        'нет', () async {
      final discussion = Room(
        id: '!discussion:example.invalid',
        client: client,
      );
      final foreign = Room(id: '!foreign:example.invalid', client: client);
      var redraws = 0;
      final redraw = SessionKeyRedraw(() => redraws++);
      redraw.listen(room);
      redraw.listen(discussion);
      // Повторная подписка той же комнаты не удваивает перерисовки.
      redraw.listen(room);

      room.onSessionKeyReceived.add('S1');
      await pumpEventQueue();
      expect(redraws, 1);

      discussion.onSessionKeyReceived.add('S2');
      await pumpEventQueue();
      expect(redraws, 2);

      foreign.onSessionKeyReceived.add('S3');
      await pumpEventQueue();
      expect(redraws, 2);

      redraw.cancel();
      room.onSessionKeyReceived.add('S4');
      discussion.onSessionKeyReceived.add('S5');
      await pumpEventQueue();
      expect(redraws, 2);
    });
  });
}

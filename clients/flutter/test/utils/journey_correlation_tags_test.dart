// ledger:RL-etalon-correlation-tags
import 'dart:convert';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/encryption.dart' show DecryptException;
import 'package:matrix/matrix.dart';

import 'package:liza/pages/chat/events/audio_play_journey.dart';
import 'package:liza/utils/journey.dart';
import 'package:liza/utils/journey_points.dart';
import 'package:liza/utils/journey_screens.dart';
import 'package:liza/utils/media_qoe_session.dart';
import 'package:liza/utils/push_journal.dart';

import 'media_qoe_test_support.dart';
import 'test_client.dart';

/// Общий вектор с консолью (`scripts/etalon-console/test_resolve.py`): тот же
/// sha256[:32], иначе консоль не узнает чат по метке.
const vectors = {
  '!points:fakeserver.notexisting': '39775a25119fbb0f60a3619647356c11',
  r'$sent_t1': '58b8b4f156329faeac1ce66a3eac0e0e',
  r'$a1': '3a58d8c483dcdaafe776b4cc1f4a7e9c',
  'кириллица': '7aff089a9181b4d886b5b03d956b8a6f',
  '!abc:liza.ru': '3cf20579624b5485ae0d6de5c1e90a81',
};

const roomId = '!points:fakeserver.notexisting';
final hex32 = RegExp(r'^[0-9a-f]{32}$');

Event _own(Room room, String txid, EventStatus status) => Event.fromMatrixEvent(
  MatrixEvent(
    content: {'msgtype': MessageTypes.Text, 'body': 'секрет-канарейка'},
    type: EventTypes.Message,
    eventId: status.isSent ? '\$sent_$txid' : txid,
    senderId: room.client.userID!,
    originServerTs: DateTime.now(),
    unsigned: {'transaction_id': txid},
  ),
  room,
  status: status,
);

/// Сериализованное событие без сырых идентификаторов (AC-2).
void expectNoRawIds(Map<String, Object> e, List<String> raw) {
  final wire = jsonEncode(e);
  for (final r in raw) {
    expect(wire, isNot(contains(r)), reason: 'сырой id $r в $wire');
  }
  expect(wire, isNot(contains('@')), reason: 'mxid в $wire');
}

void main() {
  late Client client;
  late Room room;
  late RecordingSink sink;

  setUpAll(() async {
    client = await prepareTestClient(loggedIn: true);
    room = Room(id: roomId, client: client);
  });

  setUp(() {
    sink = RecordingSink();
    Journey.sink = sink;
    MediaQoe.sink = sink;
    Journey.resetForTest();
    JourneyClientPoints.resetForTest();
    JourneyPending.resetSweeperForTest();
    JourneyClientPoints.reportsFor = (c) => identical(c, client);
  });

  tearDown(() {
    Journey.sink = null;
    MediaQoe.sink = null;
    Journey.clock = () => DateTime.now().millisecondsSinceEpoch;
  });

  void feed(Event e) => JourneyClientPoints.onTimelineEvent(client, e);

  test('AC:RL-etalon-correlation-tags/1 — вектор hash128 общий', () {
    for (final v in vectors.entries) {
      expect(MediaQoe.hash128(v.key), v.value, reason: v.key);
      expect(PushJournal.hash128(v.key), v.value, reason: v.key);
    }
    expect(MediaQoe.tags(roomId: '', eventId: null), isEmpty);
  });

  group('AC:RL-etalon-correlation-tags/2 — метки во всех точках', () {
    test('msg_send sent: room_tag + content_tag настоящего event_id', () {
      feed(_own(room, 't1', EventStatus.sending));
      feed(_own(room, 't1', EventStatus.sent));
      final e = sink.finishes.single;
      expect(e['room_tag'], vectors[roomId]);
      // AC:RL-etalon-correlation-tags/4
      expect(e['content_tag'], vectors[r'$sent_t1']);
      expectNoRawIds(e, [roomId, r'$sent_t1', 't1']);
      expect(sink.opens.single.containsKey('content_tag'), isFalse);
    });

    // AC:RL-etalon-correlation-tags/4
    test('msg_send failed: только room_tag, content_tag нет', () {
      fakeAsync((fa) {
        Journey.clock = () => fa.elapsed.inMilliseconds;
        feed(_own(room, 't9', EventStatus.sending));
        fa.elapse(const Duration(seconds: 100));
        final e = sink.finishes.single;
        expect(e['outcome'], 'failed');
        expect(e['room_tag'], vectors[roomId]);
        expect(e.containsKey('content_tag'), isFalse);
      });
    });

    test('utd: room_tag + content_tag нерасшифрованного события', () {
      fakeAsync((fa) {
        Journey.clock = () => fa.elapsed.inMilliseconds;
        feed(
          Event.fromMatrixEvent(
            MatrixEvent(
              content: {
                'algorithm': AlgorithmTypes.megolmV1AesSha2,
                'session_id': 'sessA',
                'ciphertext': 'x',
                'body': DecryptException.unknownSession,
              },
              type: EventTypes.Encrypted,
              eventId: r'$a1',
              senderId: '@other:fakeserver.notexisting',
              originServerTs: DateTime.now(),
            ),
            room,
          ),
        );
        fa.elapse(const Duration(seconds: 70));
        final e = sink.finishes.single;
        expect(e['room_tag'], vectors[roomId]);
        expect(e['content_tag'], vectors[r'$a1']);
        expectNoRawIds(e, [roomId, r'$a1', 'sessA']);
      });
    });

    test('audio_play: метки из события', () {
      final event = Event.fromMatrixEvent(
        MatrixEvent(
          content: {
            'msgtype': MessageTypes.Audio,
            'body': 'v.ogg',
            'info': {'duration': 3000},
          },
          type: EventTypes.Message,
          eventId: r'$a1',
          senderId: '@other:fakeserver.notexisting',
          originServerTs: DateTime.now(),
        ),
        room,
      );
      final f = audioPlayEventFields(event);
      expect(f['room_tag'], vectors[roomId]);
      expect(f['content_tag'], vectors[r'$a1']);
      expectNoRawIds(f, [roomId, r'$a1']);
    });

    test('room_open: room_tag в итоге shown и failed', () {
      RoomOpenJourney(
        fromPush: false,
        roomId: roomId,
      ).shown(eventsShown: 3, jumpToUnread: false);
      RoomOpenJourney(fromPush: false, roomId: roomId).failed();
      for (final e in sink.finishes) {
        expect(e['room_tag'], vectors[roomId]);
        expectNoRawIds(e, [roomId]);
      }
      expect(sink.finishes, hasLength(2));
    });

    test('видео: просмотр несёт обе метки с открытия до итога', () {
      MediaQoeViewSession(
        surface: 'viewer',
        mime: 'video/mp4',
        roomId: roomId,
        eventId: r'$a1',
        clock: FakeStopwatch(),
      ).finishExit();
      for (final e in [sink.opens.single, sink.finishes.single]) {
        expect(e['room_tag'], vectors[roomId]);
        expect(e['content_tag'], vectors[r'$a1']);
        expectNoRawIds(e, [roomId, r'$a1']);
      }
    });

    test('видео: отправка — метки только на sent', () {
      final tracker = MediaQoeSendTracker(wallClockMs: () => 1);
      tracker
        ..begin('tx1', mime: 'video/mp4')
        ..identified('tx1', roomId: roomId, eventId: r'$a1')
        ..sent('tx1')
        ..begin('tx2', mime: 'video/mp4')
        ..failed('tx2', errorKind: 'terminal');
      final sent = sink.finishes.first;
      final failed = sink.finishes.last;
      expect(sent['room_tag'], vectors[roomId]);
      expect(sent['content_tag'], vectors[r'$a1']);
      expectNoRawIds(sent, [roomId, r'$a1', 'tx1']);
      expect(failed.containsKey('room_tag'), isFalse);
      expect(failed.containsKey('content_tag'), isFalse);
      expect(sink.opens.every((e) => !e.containsKey('content_tag')), isTrue);
    });
  });

  test('метки всегда 32 hex — формат, который примет сервер', () {
    final tags = MediaQoe.tags(roomId: 'x', eventId: 'y');
    expect(tags.values.every((v) => hex32.hasMatch(v as String)), isTrue);
  });
}

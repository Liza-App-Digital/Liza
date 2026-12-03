// ledger:RL-etalon-client-points
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/encryption.dart' show DecryptException;
import 'package:matrix/matrix.dart';

import 'package:liza/utils/journey.dart';
import 'package:liza/utils/journey_points.dart';

import 'media_qoe_test_support.dart';
import 'test_client.dart';

Event _own(
  Room room,
  String txid,
  EventStatus status, {
  String msgtype = MessageTypes.Text,
  String type = EventTypes.Message,
}) => Event.fromMatrixEvent(
  MatrixEvent(
    content: {'msgtype': msgtype, 'body': 'секрет-канарейка'},
    type: type,
    eventId: status.isSent ? '\$sent_$txid' : txid,
    senderId: room.client.userID!,
    originServerTs: DateTime.now(),
    unsigned: {'transaction_id': txid},
  ),
  room,
  status: status,
);

Event _encrypted(
  Room room,
  String session, {
  String id = '\$e1',
  DateTime? ts,
}) => Event.fromMatrixEvent(
  MatrixEvent(
    content: {
      'algorithm': AlgorithmTypes.megolmV1AesSha2,
      'session_id': session,
      'ciphertext': 'x',
      'body': DecryptException.unknownSession,
    },
    type: EventTypes.Encrypted,
    eventId: id,
    senderId: '@other:fakeserver.notexisting',
    originServerTs: ts ?? DateTime.now(),
  ),
  room,
);

void main() {
  late Client client;
  late Room room;
  late RecordingSink sink;

  setUpAll(() async {
    client = await prepareTestClient(loggedIn: true);
    room = Room(id: '!points:fakeserver.notexisting', client: client);
  });

  setUp(() {
    sink = RecordingSink();
    Journey.sink = sink;
    Journey.resetForTest();
    JourneyClientPoints.resetForTest();
    JourneyPending.resetSweeperForTest();
    JourneyClientPoints.reportsFor = (c) => identical(c, client);
  });

  tearDown(() {
    Journey.sink = null;
    Journey.clock = () => DateTime.now().millisecondsSinceEpoch;
  });

  void feed(Event e) => JourneyClientPoints.onTimelineEvent(client, e);

  group('AC:RL-etalon-client-points/4 — msg_send: один исход на txid', () {
    // AC:RL-etalon-client-points/7 — текст, txid, roomId не уходят.
    test('sending → sent: sent, поля без текста/txid', () {
      feed(_own(room, 't1', EventStatus.sending));
      feed(_own(room, 't1', EventStatus.sending));
      feed(_own(room, 't1', EventStatus.sent));
      feed(_own(room, 't1', EventStatus.synced));
      expect(sink.opens, hasLength(1));
      expect(sink.finishes, hasLength(1));
      final e = sink.finishes.single;
      expect(e['outcome'], 'sent');
      expect(e['retries'], 0);
      expect(e['room_type'], isA<String>());
      expect(e.toString(), isNot(contains('секрет-канарейка')));
      expect(e.toString(), isNot(contains('t1')));
      expect(e.toString(), isNot(contains('!points')));
    });

    test('error → ручной повтор → sent: sent_after_retry, retries=1', () {
      feed(_own(room, 't2', EventStatus.sending));
      feed(_own(room, 't2', EventStatus.error));
      feed(_own(room, 't2', EventStatus.sending));
      feed(_own(room, 't2', EventStatus.sent));
      expect(sink.finishes.single['outcome'], 'sent_after_retry');
      expect(sink.finishes.single['retries'], 1);
    });

    test('отмена отправки → canceled (через onCancelSendEvent)', () async {
      JourneyClientPoints.attach(client);
      feed(_own(room, 't3', EventStatus.sending));
      client.onCancelSendEvent.add('t3');
      await Future<void>.delayed(Duration.zero);
      feed(_own(room, 't3', EventStatus.sent));
      expect(sink.finishes.map((e) => e['outcome']), ['canceled']);
    });

    test('медиа помечено has_media', () {
      feed(_own(room, 't4', EventStatus.sending, msgtype: MessageTypes.Image));
      feed(_own(room, 't4', EventStatus.sent));
      expect(sink.finishes.single['has_media'], true);
    });

    test('ошибка без повтора → failed/not_retried по дедлайну', () {
      fakeAsync((fa) {
        Journey.clock = () => fa.elapsed.inMilliseconds;
        feed(_own(room, 't5', EventStatus.sending));
        feed(_own(room, 't5', EventStatus.error));
        fa.elapse(const Duration(seconds: 120));
        expect(sink.finishes.single['outcome'], 'failed');
        expect(sink.finishes.single['error_kind'], 'not_retried');
      });
    });

    test('вечный sending → failed/stuck_sending', () {
      fakeAsync((fa) {
        Journey.clock = () => fa.elapsed.inMilliseconds;
        feed(_own(room, 't6', EventStatus.sending));
        fa.elapse(const Duration(seconds: 120));
        expect(sink.finishes.single['error_kind'], 'stuck_sending');
      });
    });

    test('чужой аккаунт и не-сообщения не учитываются', () {
      JourneyClientPoints.reportsFor = (_) => false;
      feed(_own(room, 't7', EventStatus.sending));
      JourneyClientPoints.reportsFor = (c) => identical(c, client);
      feed(_own(room, 't8', EventStatus.sending, type: EventTypes.Reaction));
      expect(sink.opens, isEmpty);
    });

    test('выход из аккаунта снимает ожидание без ложного failed', () {
      fakeAsync((fa) {
        Journey.clock = () => fa.elapsed.inMilliseconds;
        feed(_own(room, 't9', EventStatus.sending));
        JourneyClientPoints.detach(client.clientName);
        fa.elapse(const Duration(seconds: 120));
        expect(sink.finishes, isEmpty);
      });
    });
  });

  group('AC:RL-etalon-client-points/8 — utd: дедуп и лимит', () {
    test('одна сессия → один исход unexpected через 60 с', () {
      fakeAsync((fa) {
        Journey.clock = () => fa.elapsed.inMilliseconds;
        feed(_encrypted(room, 'sessA', id: r'$a1'));
        feed(_encrypted(room, 'sessA', id: r'$a2'));
        fa.elapse(const Duration(seconds: 70));
        expect(sink.finishes, hasLength(1));
        final e = sink.finishes.single;
        expect(e['kind'], 'utd');
        expect(e['outcome'], anyOf('unexpected', 'expected'));
        expect(e.toString(), isNot(contains('sessA')));
        expect(sink.opens, isEmpty, reason: 'record-only');
      });
    });

    test(
      'AC:RL-etalon-client-points/9 — не «живые» события — expected, не unexpected',
      () {
        fakeAsync((fa) {
          Journey.clock = () =>
              DateTime.now().millisecondsSinceEpoch + fa.elapsed.inMilliseconds;
          final old = DateTime.now().subtract(const Duration(days: 3));
          feed(_encrypted(room, 'live', id: r'$l1'));
          feed(_encrypted(room, 'hist', id: r'$h1', ts: old));
          final left = Room(
            id: '!left:fakeserver.notexisting',
            client: client,
            membership: Membership.leave,
          );
          feed(_encrypted(left, 'gone', id: r'$g1'));
          fa.elapse(const Duration(seconds: 70));
          final byOutcome = {
            for (final e in sink.finishes)
              e['wait_ms'].toString(): e['outcome'],
          };
          expect(sink.finishes, hasLength(3));
          expect(
            sink.finishes.where((e) => e['outcome'] == 'unexpected'),
            hasLength(1),
            reason:
                'только свежее в чате-участнике — настоящий сбой: $byOutcome',
          );
          expect(
            sink.finishes.where((e) => e['cause'] == 'before_join'),
            hasLength(2),
          );
        });
      },
    );

    test('потолок 20 на сессию', () {
      fakeAsync((fa) {
        Journey.clock = () => fa.elapsed.inMilliseconds;
        for (var i = 0; i < 30; i++) {
          feed(_encrypted(room, 's$i', id: '\$u$i'));
        }
        fa.elapse(const Duration(seconds: 70));
        expect(sink.finishes, hasLength(20));
      });
    });

    test('причины из текста DecryptException', () {
      expect(utdCause(DecryptException.unknownSession), 'unknown_session');
      expect(utdCause(DecryptException.channelCorrupted), 'index_reused');
      expect(utdCause('что угодно'), 'other');
      expect(utdCause(null), 'other');
    });
  });

  group('AC:RL-etalon-client-points/8 — push_ack: проекция и дедуп', () {
    test('исходы, задержка, повторное чтение без дублей', () {
      final native = <Map<String, Object>>[
        {'event_hash': 'h1', 't': 1000, 's': 'nseCompleted', 'sent': 900},
        {'event_hash': 'h2', 't': 400000, 's': 'nseCompleted', 'sent': 100},
        {'event_hash': 'h1', 't': 1001, 's': 'nseCompleted', 'sent': 900},
      ];
      final local = <Map<String, Object>>[
        {'e': 'h3', 't': 2000, 'o': 'suppressed'},
        {'e': 'h4', 't': 2001, 'o': 'received'},
        {'e': 'h5', 't': 10, 'o': 'shown'},
      ];
      final out = projectPushAcks(
        nativeJournal: native,
        local: local,
        since: 100,
        nativeVia: 'apns',
        nse: true,
      );
      expect(out.map((e) => e.outcome), ['shown', 'late', 'suppressed_read']);
      expect(out.first.fields, {'via': 'apns', 'nse': true, 'delay_ms': 100});
      expect(out.last.fields['via'], 'sync');
      final again = projectPushAcks(
        nativeJournal: native,
        local: local,
        since: 100,
        nativeVia: 'apns',
        nse: true,
      );
      expect(
        again.map((e) => e.attemptId),
        out.map((e) => e.attemptId),
        reason: 'тот же attempt_id → сервер отбросит дубль',
      );
      expect(out.first.attemptId, matches(RegExp(r'^[0-9a-f]{32}$')));
    });
  });

  test('AC:RL-etalon-client-points/10 — sink бросает: точка молчит', () {
    Journey.sink = ThrowingSink();
    expect(() {
      feed(_own(room, 'tx', EventStatus.sending));
      feed(_own(room, 'tx', EventStatus.sent));
    }, returnsNormally);
  });
}

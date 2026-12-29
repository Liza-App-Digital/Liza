// ledger:RL-etalon-client-points
import 'dart:async';
import 'dart:io';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/encryption.dart' show DecryptException;
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:matrix/matrix.dart';

import 'package:liza/utils/journey.dart';
import 'package:liza/utils/journey_points.dart';
import 'package:liza/utils/pending_send_echo.dart';
import 'package:liza/utils/failover_routing_http_client.dart';
import 'package:liza/utils/reach_probe.dart';
import 'package:liza/utils/upload_stall_guard.dart';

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

    // ledger:RL-laba3012-voice-send
    group(
      'AC:RL-laba3012-voice-send/10 — net_down: связь пропадала в попытке',
      () {
        SyncStatusUpdate netError() => SyncStatusUpdate(
          SyncStatus.error,
          error: SdkError(
            exception: SyncConnectionException('Connection refused'),
          ),
        );
        SyncStatusUpdate httpError() => SyncStatusUpdate(
          SyncStatus.error,
          error: SdkError(
            exception: MatrixException.fromJson({'errcode': 'M_UNKNOWN_TOKEN'}),
          ),
        );

        test('сетевая ошибка sync во время попытки → net_down=true', () {
          feed(_own(room, 'n1', EventStatus.sending));
          JourneyClientPoints.onSyncStatus(client, netError());
          feed(_own(room, 'n1', EventStatus.error));
          feed(_own(room, 'n1', EventStatus.sending));
          feed(_own(room, 'n1', EventStatus.sent));
          expect(sink.finishes.single['outcome'], 'sent_after_retry');
          expect(sink.finishes.single['net_down'], true);
        });

        test(
          'попытка начата при лежащем sync → net_down=true и на дедлайне',
          () {
            fakeAsync((fa) {
              Journey.clock = () => fa.elapsed.inMilliseconds;
              JourneyClientPoints.onSyncStatus(client, netError());
              feed(_own(room, 'n2', EventStatus.sending));
              fa.elapse(const Duration(seconds: 120));
              expect(sink.finishes.single['outcome'], 'failed');
              expect(sink.finishes.single['net_down'], true);
            });
          },
        );

        test('4xx sync (MatrixException) — не «нет сети»', () {
          feed(_own(room, 'n3', EventStatus.sending));
          JourneyClientPoints.onSyncStatus(client, httpError());
          feed(_own(room, 'n3', EventStatus.sent));
          expect(sink.finishes.single['net_down'], false);
        });

        test('после успешного sync новая попытка снова чистая', () {
          JourneyClientPoints.onSyncStatus(client, netError());
          JourneyClientPoints.onSyncStatus(
            client,
            SyncStatusUpdate(SyncStatus.finished),
          );
          feed(_own(room, 'n4', EventStatus.sending));
          feed(_own(room, 'n4', EventStatus.sent));
          expect(sink.finishes.single['outcome'], 'sent');
          expect(sink.finishes.single['net_down'], false);
        });
      },
    );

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

    test(
      'AC:RL-etalon-client-points/9 — сообщение раньше входа этого устройства без ключа — expected/backup_missing',
      () {
        fakeAsync((fa) {
          final now = DateTime.now().millisecondsSinceEpoch;
          Journey.clock = () => now + fa.elapsed.inMilliseconds;
          JourneyClientPoints.setDeviceSinceForTest(client.clientName, now);
          final before = DateTime.now().subtract(const Duration(hours: 5));
          feed(_encrypted(room, 'old', id: r'$d1', ts: before));
          feed(_encrypted(room, 'new', id: r'$d2'));
          fa.elapse(const Duration(seconds: 70));
          final byWait = {
            for (final e in sink.finishes) e['cause']: e['outcome'],
          };
          expect(byWait['backup_missing'], 'expected');
          expect(byWait['unknown_session'], 'unexpected');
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

    test(
      'AC:RL-etalon-client-points/13 — подробная причина и индексы Megolm',
      () {
        expect(utdDetail(DecryptException.unknownSession), 'no_session');
        expect(utdDetail(DecryptException.channelCorrupted), 'index_reused');
        expect(
          utdDetail(DecryptException.unknownAlgorithm),
          'unknown_algorithm',
        );
        const idx =
            'AnyhowException(The message was encrypted using an unknown message '
            'index, first known index 12, index of the message 7)';
        expect(utdDetail(idx), 'unknown_index');
        expect(
          utdDetail('Failed decrypting Megolm message, invalid MAC: x'),
          'invalid_mac',
        );
        expect(
          utdDetail('The signature on the message was invalid: x'),
          'invalid_signature',
        );
        expect(
          utdDetail('Failed decrypting Megolm message, invalid padding'),
          'bad_ciphertext',
        );
        expect(utdDetail('что угодно'), 'other');
        final ev = Event.fromMatrixEvent(
          MatrixEvent(
            content: {
              'algorithm': AlgorithmTypes.megolmV1AesSha2,
              'session_id': 'sX',
              'sender_key': 'nobody',
              'ciphertext': 'x',
              'body': idx,
            },
            type: EventTypes.Encrypted,
            eventId: r'$i1',
            senderId: '@other:fakeserver.notexisting',
            originServerTs: DateTime.now(),
          ),
          room,
        );
        final ctx = utdContext(client, ev);
        expect(ctx['detail'], 'unknown_index');
        expect(ctx['first_index'], 12);
        expect(ctx['msg_index'], 7);
        expect(ctx['has_session'], false);
        expect(ctx['sender_device_known'], false);
        expect(ctx['room_type'], isIn(['dm', 'group', 'channel']));
        expect(ctx['age_ms'], isA<int>());
        expect(ctx.toString(), isNot(contains('sX')));
      },
    );

    test(
      'AC:RL-etalon-client-points/14 — сбой несёт контекст, знаменатель считается',
      () {
        fakeAsync((fa) {
          Journey.clock = () => fa.elapsed.inMilliseconds;
          JourneyClientPoints.takeE2eeCounts();
          feed(_encrypted(room, 'sessZ', id: r'$z1'));
          feed(_encrypted(room, 'sessZ', id: r'$z1'));
          final ok = Event(
            content: {'msgtype': MessageTypes.Text, 'body': 'b'},
            type: EventTypes.Message,
            eventId: r'$ok1',
            senderId: '@other:fakeserver.notexisting',
            originServerTs: DateTime.now(),
            room: room,
            originalSource: MatrixEvent(
              content: const {},
              type: EventTypes.Encrypted,
              eventId: r'$ok1',
              senderId: '@other:fakeserver.notexisting',
              originServerTs: DateTime.now(),
            ),
          );
          feed(ok);
          fa.elapse(const Duration(seconds: 70));
          final e = sink.finishes.single;
          expect(e['detail'], 'no_session');
          expect(e.containsKey('room_type'), isTrue);
          expect(e.containsKey('sender_device_known'), isTrue);
          final counts = JourneyClientPoints.takeE2eeCounts();
          expect(
            counts.rx,
            2,
            reason: 'одно нерасшифрованное + одно расшифрованное',
          );
          expect(counts.utdSeen, 1);
          expect(JourneyClientPoints.takeE2eeCounts().rx, 0);
        });
      },
    );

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

  // ledger:RL-laba3012-voice-send
  group('LABA-3012 Пакет D/E — честный датчик msg_send', () {
    SyncStatusUpdate netError() => SyncStatusUpdate(
      SyncStatus.error,
      error: SdkError(exception: SyncConnectionException('refused')),
    );
    SyncStatusUpdate hung() => SyncStatusUpdate(
      SyncStatus.error,
      error: SdkError(exception: TimeoutException('sync long-poll')),
    );
    const finished = SyncStatusUpdate(SyncStatus.finished);

    Event voice(String txid, EventStatus status, {String? stage}) =>
        Event.fromMatrixEvent(
          MatrixEvent(
            content: {
              'msgtype': MessageTypes.Audio,
              'body': 'v.ogg',
              'org.matrix.msc3245.voice': <String, Object?>{},
            },
            type: EventTypes.Message,
            eventId: status.isSent ? '\$sent_$txid' : txid,
            senderId: room.client.userID!,
            originServerTs: DateTime.now(),
            unsigned: {
              'transaction_id': txid,
              if (stage != null) 'fileSendingStatus': stage,
            },
          ),
          room,
          status: status,
        );

    tearDown(() {
      UploadStallGuard.resetForTest();
      ReachProbe.resetForTest();
    });

    test('AC:RL-laba3012-voice-send/30 — sync упал и поднялся до провала → '
        'net_down=false, net_down_ms>0', () {
      fakeAsync((fa) {
        Journey.clock = () => fa.elapsed.inMilliseconds;
        feed(_own(room, 'd1', EventStatus.sending));
        JourneyClientPoints.onSyncStatus(client, netError());
        fa.elapse(const Duration(seconds: 5));
        JourneyClientPoints.onSyncStatus(client, finished);
        feed(_own(room, 'd1', EventStatus.error));
        fa.elapse(const Duration(seconds: 120));
        final e = sink.finishes.single;
        expect(e['outcome'], 'failed');
        expect(e['net_down'], false);
        expect(e['net_down_ms'], 5000);
        expect(e['fail_phase'], 'send_event');
      });
    });

    test(
      'AC:RL-laba3012-voice-send/31 — sync повис с TimeoutException в момент '
      'провала → net_down=true',
      () {
        feed(_own(room, 'd2', EventStatus.sending));
        JourneyClientPoints.onSyncStatus(client, hung());
        feed(_own(room, 'd2', EventStatus.error));
        feed(_own(room, 'd2', EventStatus.sending));
        feed(_own(room, 'd2', EventStatus.sent));
        expect(sink.finishes.single['net_down'], true);
        expect(UploadStallGuard.syncDown, isTrue, reason: '«Ждёт сети»');
        JourneyClientPoints.onSyncStatus(client, finished);
        expect(UploadStallGuard.syncDown, isFalse);
      },
    );

    test('AC:RL-laba3012-voice-send/32 — удерживаемая заливка 3 мин → sent со '
        'slow, а не failed/stuck_sending; поля заливки и last_stage', () {
      fakeAsync((fa) {
        Journey.clock = () => fa.elapsed.inMilliseconds;
        final token = holdSendingTxid(room, 'd3');
        feed(voice('d3', EventStatus.sending, stage: 'encrypting'));
        final stats = UploadStallGuard.statsOrCreate('d3')
          ..requests = 1
          ..sizeBytes = 90000
          ..sentBytesMax = 90000
          ..uploadMs = 170000
          ..uploadDone = true
          ..phase = 'send_event';
        feed(voice('d3', EventStatus.sending));
        fa.elapse(const Duration(minutes: 3));
        expect(sink.finishes, isEmpty, reason: 'TTL не убил живую заливку');
        expect(sink.opens.last['last_stage'], 'send_event');
        releaseSendingTxid(room, 'd3', token);
        feed(voice('d3', EventStatus.sent));
        final e = sink.finishes.single;
        expect(e['outcome'], 'sent');
        expect(e['slow'], true);
        expect(e['media_kind'], 'voice');
        expect(e['size_bytes'], 90000);
        expect(e['upload_ms'], 170000);
        expect(stats.uploadDone, isTrue);
        expect(_serverFields('msg_send'), containsAll(e.keys));
      });
    });

    test(
      'AC:RL-laba3012-voice-send/33 — провал заливки: fail_phase, err_class, '
      'stall_abort и проба reach=all_down',
      () {
        fakeAsync((fa) {
          Journey.clock = () => fa.elapsed.inMilliseconds;
          ReachProbe.webOverride = false;
          ReachProbe.clientFactory = () => MockClient(
            (_) async => throw http.ClientException('Connection refused'),
          );
          feed(voice('d4', EventStatus.sending));
          UploadStallGuard.statsOrCreate('d4')
            ..sizeBytes = 50000
            ..sentBytesMax = 16000
            ..stallAbort = true
            ..errClass = 'aborted'
            ..phase = 'upload_body';
          feed(voice('d4', EventStatus.error));
          fa.elapse(const Duration(seconds: 120));
          expect(
            sink.finishes.single['reach'],
            isNull,
            reason: 'aborted — не сетевой класс, пробы нет',
          );
          sink.finishes.clear();

          feed(voice('d5', EventStatus.sending));
          UploadStallGuard.statsOrCreate('d5')
            ..errClass = 'refused'
            ..phase = 'upload_body';
          feed(voice('d5', EventStatus.error));
          fa.elapse(const Duration(seconds: 120));
          final e = sink.finishes.single;
          expect(e['outcome'], 'failed');
          expect(e['fail_phase'], 'upload_body');
          expect(e['err_class'], 'refused');
          expect(e['reach'], 'all_down');
          expect(e['all_down'], true);
          expect(_serverFields('msg_send'), containsAll(e.keys));
        });
      },
    );

    test('AC:RL-etalon-client-points/12 — обрыв до сервера: msg_send несёт '
        'conn_phase/connect_ms/edge_ip/alias_probe/alias_ms и via_alias, '
        'значения — из перечислений сервера', () {
      fakeAsync((fa) {
        Journey.clock = () => fa.elapsed.inMilliseconds;
        final host = room.client.homeserver!.host;
        EndpointSource.override = {host: 'alias.example'};
        ReachProbe.webOverride = false;
        ConnProbe.webOverride = false;
        ReachProbe.clientFactory = () => MockClient(
          (_) async => throw http.ClientException('Connection refused'),
        );
        ConnProbe.probeOverride = (h, alias) async => const ConnDiagnosis(
          connPhase: 'tcp',
          connectMs: 15000,
          edgeIp: 'known',
          aliasProbe: 'ok',
          aliasMs: 320,
        );
        FailoverState.stick(host);
        feed(voice('d8', EventStatus.sending));
        UploadStallGuard.statsOrCreate('d8')
          ..errClass = 'timeout'
          ..phase = 'upload_body';
        feed(voice('d8', EventStatus.error));
        fa.elapse(const Duration(seconds: 120));
        // Выбор зеркала и отправка сообщения — две отдельные записи.
        expect(
          sink.finishes.map((row) => row['kind']),
          unorderedEquals(['contour_switch', 'msg_send']),
        );
        final e = sink.finishes.singleWhere((row) => row['kind'] == 'msg_send');
        expect(e['conn_phase'], 'tcp');
        expect(e['connect_ms'], 15000);
        expect(e['edge_ip'], 'known');
        expect(e['alias_probe'], 'ok');
        expect(e['alias_ms'], 320);
        expect(e['via_alias'], true);
        expect(_serverFields('msg_send'), containsAll(e.keys));
        final server = _serverFields('msg_send');
        for (final v in [e['edge_ip'], e['alias_probe']]) {
          expect(server, contains(v), reason: 'значение $v есть у сервера');
        }
        final protocol = File(
          '../../servers/liza-bot-api/adapter/etalon_protocol.py',
        ).readAsStringSync();
        final phases = RegExp(
          r'CONN_PHASE = frozenset\(\{([^}]*)\}',
        ).firstMatch(protocol)!.group(1)!;
        for (final phase in ['dns', 'tcp', 'tls', 'http', 'none']) {
          expect(phases, contains('"$phase"'));
        }
        EndpointSource.override = null;
        FailoverState.resetForTest();
        ConnProbe.resetForTest();
      });
    });

    test('ConnProbe.connPhaseOf: dns/tls/tcp по исключению', () {
      expect(
        ConnProbe.connPhaseOf(const SocketException('Failed host lookup: x')),
        'dns',
      );
      expect(
        ConnProbe.connPhaseOf(const HandshakeException('terminated')),
        'tls',
      );
      expect(
        ConnProbe.connPhaseOf(const HttpException('connection timed out')),
        'tcp',
      );
    });

    test(
      'медиа без единой заливки (провал до upload) → fail_phase=prepare',
      () {
        fakeAsync((fa) {
          Journey.clock = () => fa.elapsed.inMilliseconds;
          feed(
            _own(room, 'd6', EventStatus.sending, msgtype: MessageTypes.Image),
          );
          feed(_own(room, 'd6', EventStatus.error));
          fa.elapse(const Duration(seconds: 120));
          expect(sink.finishes.single['fail_phase'], 'prepare');
          expect(sink.finishes.single['media_kind'], 'image');
        });
      },
    );

    test('общие поля попытки: bg_ms, bg_during, net_start', () {
      feed(_own(room, 'd7', EventStatus.sending));
      feed(_own(room, 'd7', EventStatus.sent));
      final e = sink.finishes.single;
      expect(e['bg_during'], isA<bool>());
      expect(e['bg_ms'], isA<int>());
      expect(e['net_start'], isA<String>());
    });
  });
}

/// Поля, которые сервер принимает у [kind] (`etalon_protocol.py`).
Set<String> _serverFields(String kind) {
  final source = File(
    '../../servers/liza-bot-api/adapter/etalon_protocol.py',
  ).readAsStringSync();
  final start = source.indexOf('"$kind": (');
  final end = source.indexOf('}),', start);
  final body = source.substring(start + kind.length + 4, end);
  final afterOutcomes = body.substring(body.indexOf('}') + 1);
  return {
    for (final m in RegExp(r'"([a-z0-9_]+)"').allMatches(afterOutcomes))
      m.group(1)!,
    'attempt_id', 'kind', 'outcome', 'ts_ms', 'net', 'last_stage', //
    'error_kind', 'duration_ms', 'bg_ms', 'bg_during', 'net_start',
    'room_tag', 'content_tag',
  };
}

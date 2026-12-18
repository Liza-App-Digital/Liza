// ledger:RL-etalon-bot-wait
import 'package:fake_async/fake_async.dart';
import 'package:flutter/widgets.dart' show AppLifecycleState;
import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';

import 'package:liza/utils/app_foreground_clock.dart';
import 'package:liza/utils/fluid_page.dart';
import 'package:liza/utils/journey.dart';
import 'package:liza/utils/journey_bot_wait.dart';
import 'package:liza/utils/journey_points.dart';
import 'package:liza/utils/liza_request_room.dart';

import 'media_qoe_test_support.dart';
import 'test_client.dart';

const _liza = '@liza:bots.liza.ru';

void main() {
  late Client client;
  late Room request;
  late Room dm;
  late Room other;
  late RecordingSink sink;
  late int now;

  setUpAll(() async {
    client = await prepareTestClient(loggedIn: true);
    request = Room(id: '!req:fakeserver.notexisting', client: client);
    request.setState(
      StrippedStateEvent(
        type: lizaRequestStateType,
        content: {'placeholder': 'Новый запрос'},
        senderId: client.userID!,
        stateKey: '',
      ),
    );
    dm = Room(id: '!lizadm:fakeserver.notexisting', client: client);
    client.accountData['m.direct'] = BasicEvent(
      type: 'm.direct',
      content: {
        _liza: [dm.id],
      },
    );
    other = Room(id: '!group:fakeserver.notexisting', client: client);
  });

  setUp(() {
    sink = RecordingSink();
    Journey.sink = sink;
    Journey.resetForTest();
    JourneyClientPoints.resetForTest();
    JourneyPending.resetSweeperForTest();
    AppForegroundClock.resetForTest();
    JourneyClientPoints.reportsFor = (c) => identical(c, client);
    now = DateTime.now().millisecondsSinceEpoch;
    Journey.clock = () => now;
  });

  tearDown(() {
    Journey.sink = null;
    Journey.clock = () => DateTime.now().millisecondsSinceEpoch;
  });

  Event own(Room room, String txid, {EventStatus status = EventStatus.sent}) =>
      Event.fromMatrixEvent(
        MatrixEvent(
          content: {'msgtype': MessageTypes.Text, 'body': 'секрет-канарейка'},
          type: EventTypes.Message,
          eventId: '\$own_$txid',
          senderId: client.userID!,
          originServerTs: DateTime.fromMillisecondsSinceEpoch(now),
          unsigned: {'transaction_id': txid},
        ),
        room,
        status: status,
      );

  Event liza(Room room, String id, {Map<String, Object?>? extra}) =>
      Event.fromMatrixEvent(
        MatrixEvent(
          content: {'msgtype': MessageTypes.Text, 'body': 'Четыре.', ...?extra},
          type: EventTypes.Message,
          eventId: id,
          senderId: _liza,
          originServerTs: DateTime.fromMillisecondsSinceEpoch(now),
        ),
        room,
      );

  void feed(Event e) => JourneyClientPoints.onTimelineEvent(client, e);
  List<Map<String, Object>> waits() =>
      sink.finishes.where((e) => e['kind'] == 'bot_wait').toList();

  group('AC:RL-etalon-bot-wait/4 — исходы из реального потока событий', () {
    test('∀ личка Лизы и чат запроса: ответ ≤ 60 с → replied с задержкой', () {
      for (final room in [dm, request]) {
        sink.finishes.clear();
        final start = now;
        feed(own(room, 't-${room.id}', status: EventStatus.sending));
        feed(own(room, 't-${room.id}'));
        feed(own(room, 't-${room.id}', status: EventStatus.synced));
        now = start + 8200;
        feed(liza(room, '\$a-${room.id}'));
        final e = waits().single;
        expect(e['outcome'], 'replied');
        expect(e['wait_ms'], 8200);
        expect(e['surface'], room == dm ? 'liza_dm' : 'request');
      }
    });

    test('ответ позже 60 с → late; пачка подряд ждёт с первого', () {
      final start = now;
      feed(own(request, 'p1'));
      now = start + 30000;
      feed(own(request, 'p2'));
      now = start + 75000;
      feed(liza(request, '\$late'));
      expect(waits().single['outcome'], 'late');
      expect(waits().single['wait_ms'], 75000);
    });

    test('180 с тишины на экране → no_reply', () {
      fakeAsync((fa) {
        Journey.clock = () => now + fa.elapsed.inMilliseconds;
        feed(own(dm, 'n1'));
        fa.elapse(const Duration(seconds: 200));
        expect(waits().single['outcome'], 'no_reply');
      });
    });

    test('ушёл в фон во время ожидания → исхода нет', () {
      fakeAsync((fa) {
        Journey.clock = () => now + fa.elapsed.inMilliseconds;
        feed(own(dm, 'b1'));
        AppForegroundClock.onStateChange(AppLifecycleState.paused);
        AppForegroundClock.onStateChange(AppLifecycleState.resumed);
        fa.elapse(const Duration(seconds: 200));
        expect(waits(), isEmpty);
      });
    });

    test(
      'обещание страницы без закрытия 5 мин → page_stuck; закрытое — нет',
      () {
        fakeAsync((fa) {
          Journey.clock = () => now + fa.elapsed.inMilliseconds;
          Map<String, Object?> marker(String stage, [String? of]) => {
            kFluidPagePendingKey: {'stage': stage, 'started': now, 'of': ?of},
          };
          feed(liza(dm, '\$stuck', extra: marker('answer')));
          feed(liza(request, '\$ok', extra: marker('answer')));
          feed(
            liza(
              request,
              '\$ok-edit',
              extra: {
                'm.new_content': marker('done', '\$ok'),
                'm.relates_to': {'rel_type': 'm.replace', 'event_id': '\$ok'},
              },
            ),
          );
          fa.elapse(const Duration(minutes: 6));
          expect(waits().map((e) => e['outcome']), ['page_stuck']);
          expect(waits().single['surface'], 'liza_dm');
        });
      },
    );

    test('Лиза не вступила в чат запроса → request_no_join', () {
      JourneyBotWait.requestNoJoin(const Duration(seconds: 10));
      expect(waits().single['outcome'], 'request_no_join');
      expect(waits().single['surface'], 'request');
    });
  });

  group('AC:RL-etalon-bot-wait/2 — приватность и охват', () {
    test('в событии нет текста, id комнаты, события и mxid', () {
      feed(own(request, 'priv'));
      feed(liza(request, '\$priv'));
      final s = waits().single.toString();
      for (final leak in ['секрет', 'Четыре', '!req', '\$priv', '@', 'priv']) {
        expect(s, isNot(contains(leak)), reason: leak);
      }
      expect(waits().single.keys.toSet(), {
        'attempt_id',
        'kind',
        'outcome',
        'ts_ms',
        'net',
        'wait_ms',
        'surface',
      });
    });

    test('обычная группа и правка Лизы не дают исходов', () {
      feed(own(other, 'g1'));
      feed(liza(other, '\$g'));
      expect(waits(), isEmpty);
    });

    test('правка Лизы старого ответа не считается ответом', () {
      feed(own(dm, 'e1'));
      feed(
        liza(
          dm,
          '\$edit',
          extra: {
            'm.new_content': {'msgtype': MessageTypes.Text, 'body': 'x'},
            'm.relates_to': {
              'rel_type': 'm.replace',
              'event_id': '\$old-answer',
            },
          },
        ),
      );
      expect(waits(), isEmpty);
    });

    test('старое своё сообщение из истории не открывает ожидание', () {
      final old = Event.fromMatrixEvent(
        MatrixEvent(
          content: {'msgtype': MessageTypes.Text, 'body': 'x'},
          type: EventTypes.Message,
          eventId: '\$old',
          senderId: client.userID!,
          originServerTs: DateTime.fromMillisecondsSinceEpoch(now - 3600000),
          unsigned: {'transaction_id': 'old'},
        ),
        dm,
        status: EventStatus.synced,
      );
      feed(old);
      feed(liza(dm, '\$reply-old'));
      expect(waits(), isEmpty);
    });
  });

  test(
    'AC:RL-etalon-bot-wait/5 — msg_send в чат Лизы помечен room_type=bot',
    () {
      feed(own(request, 'm1', status: EventStatus.sending));
      feed(own(request, 'm1'));
      final send = sink.finishes.firstWhere((e) => e['kind'] == 'msg_send');
      expect(send['room_type'], 'bot');
    },
  );
}

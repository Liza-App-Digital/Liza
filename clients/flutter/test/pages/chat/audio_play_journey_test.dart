// ledger:RL-etalon-client-points
// Попытка «Эталона» audio_play: реальный AudioPlayJourney, позиция плеера —
// управляемый поток, время — fakeAsync + Journey.clock.
import 'dart:async';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';

import 'package:liza/pages/chat/events/audio_play_journey.dart';
import 'package:liza/utils/journey.dart';

import '../../utils/media_qoe_test_support.dart';
import '../../utils/test_client.dart';

void main() {
  late Client client;
  late Event event;
  late RecordingSink sink;
  var now = 1000;

  setUp(() async {
    client = await prepareTestClient(loggedIn: true);
    final room = Room(id: '!a:example.invalid', client: client);
    event = Event(
      eventId: r'$v1',
      senderId: '@a:example.invalid',
      originServerTs: DateTime.fromMillisecondsSinceEpoch(1),
      type: EventTypes.Message,
      content: {
        'msgtype': MessageTypes.Audio,
        'body': 'voice',
        'url': 'mxc://x/v1',
        'info': {'duration': 4200},
        'org.matrix.msc3245.voice': <String, dynamic>{},
      },
      room: room,
    );
    sink = RecordingSink();
    Journey.sink = sink;
    Journey.resetForTest();
    now = 1000;
    Journey.clock = () => now;
  });

  tearDown(() async {
    Journey.sink = null;
    Journey.clock = () => DateTime.now().millisecondsSinceEpoch;
    await client.dispose(closeDatabase: true);
  });

  List<String> outcomes() => [for (final f in sink.finishes) '${f['outcome']}'];

  test(
    'позиция > 0 → playing с tap_to_sound_ms, полями события, ровно один исход',
    () {
      fakeAsync((async) {
        final journey = AudioPlayJourney();
        final position = StreamController<Duration>.broadcast();
        final a = journey.begin(
          event,
          surface: 'bubble',
          autoplayNext: false,
          tapAtMs: 900,
        );
        now = 1300;
        a.prepared(300);
        a.watch(position.stream, player: Object());
        position.add(Duration.zero);
        async.flushMicrotasks();
        expect(sink.finishes, isEmpty, reason: 'нулевая позиция — ещё не звук');
        now = 1450;
        position.add(const Duration(milliseconds: 40));
        async.flushMicrotasks();
        async.elapse(const Duration(seconds: 15));
        expect(outcomes(), ['playing']);
        final f = sink.finishes.single;
        expect(f['tap_to_sound_ms'], 550);
        expect(f['download_ms'], 300);
        expect(f['audio_ms'], 4200);
        expect(f['surface'], 'bubble');
        expect(f['autoplay_next'], false);
        expect(f['e2ee'], false);
        expect(
          f.values.whereType<String>().any((v) => v.contains('v1')),
          isFalse,
        );
        position.close();
      });
    },
  );

  test('повторный тап → прежняя попытка canceled, новая живёт сама — '
      'AC:RL-etalon-client-points/5', () {
    fakeAsync((async) {
      final journey = AudioPlayJourney();
      final p1 = StreamController<Duration>.broadcast();
      final p2 = StreamController<Duration>.broadcast();
      final first = journey.begin(
        event,
        surface: 'bubble',
        autoplayNext: false,
      );
      first.watch(p1.stream, player: Object());
      final second = journey.begin(event, surface: 'chain', autoplayNext: true);
      second.watch(p2.stream, player: Object());
      // Позиция прежнего плеера уже не влияет на итог.
      p1.add(const Duration(seconds: 1));
      p2.add(const Duration(milliseconds: 10));
      async.flushMicrotasks();
      async.elapse(const Duration(seconds: 20));
      expect(outcomes(), [
        'canceled',
        'playing',
      ]); // AC:RL-etalon-client-points/5
      expect(first.done && second.done, isTrue);
      expect(sink.finishes.last['surface'], 'chain');
      expect(sink.finishes.last['autoplay_next'], true);
      p1.close();
      p2.close();
    });
  });

  test(
    'нет позиции 10 с → failed/no_progress, поздний звук второго исхода не даёт — '
    'AC:RL-etalon-client-points/5',
    () {
      fakeAsync((async) {
        final journey = AudioPlayJourney();
        final position = StreamController<Duration>.broadcast();
        final a = journey.begin(event, surface: 'bubble', autoplayNext: false);
        // Долгая подготовка в таймаут не входит: часы идут от play().
        async.elapse(const Duration(seconds: 30));
        a.watch(position.stream, player: Object());
        async.elapse(const Duration(milliseconds: 9999));
        expect(sink.finishes, isEmpty);
        async.elapse(const Duration(milliseconds: 1));
        expect(outcomes(), ['failed']); // AC:RL-etalon-client-points/5
        expect(sink.finishes.single['error_kind'], 'no_progress');
        expect(sink.finishes.single['last_stage'], 'play');
        position.add(const Duration(seconds: 1));
        a.cancel();
        async.flushMicrotasks();
        expect(sink.finishes, hasLength(1)); // AC:RL-etalon-client-points/5
        expect(position.hasListener, isFalse, reason: 'подписка снята');
        position.close();
      });
    },
  );

  test('ошибка чужого плеера не валит попытку; своего — failed', () {
    fakeAsync((async) {
      final journey = AudioPlayJourney();
      final mine = Object();
      final a = journey.begin(event, surface: 'chain', autoplayNext: true);
      a.watch(const Stream<Duration>.empty(), player: mine);
      journey.failFor(Object(), 'player_error');
      expect(sink.finishes, isEmpty);
      journey.failFor(mine, 'player_error');
      expect(outcomes(), ['failed']);
      expect(sink.finishes.single['error_kind'], 'player_error');
      async.elapse(const Duration(seconds: 20));
      expect(sink.finishes, hasLength(1));
    });
  });

  test('teardown до звука → canceled, таймер снят', () {
    fakeAsync((async) {
      final journey = AudioPlayJourney();
      final a = journey.begin(event, surface: 'bubble', autoplayNext: false);
      a.watch(const Stream<Duration>.empty(), player: Object());
      journey.cancel();
      async.elapse(const Duration(seconds: 20));
      expect(outcomes(), ['canceled']);
      expect(journey.current, isNull);
    });
  });

  test('audioPlayErrorKind — только [a-z0-9_]', () {
    final re = RegExp(r'^[a-z0-9_]{1,40}$');
    for (final e in <Object>[
      TimeoutException('t'),
      Exception('x'),
      StateError('s'),
    ]) {
      expect(re.hasMatch(audioPlayErrorKind(e)), isTrue);
    }
    expect(audioPlayErrorKind(TimeoutException('t')), 'timeout');
  });
}

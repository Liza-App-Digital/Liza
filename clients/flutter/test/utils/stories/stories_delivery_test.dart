// ignore_for_file: depend_on_referenced_packages
// ledger:RL-stories-bar-load-resilience
//
// Квитанция просмотра («👁» у автора) и приглашения в сторис: повторы, пауза и
// запись причины (LABA-3003).
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' show Request, Response;
import 'package:matrix/matrix.dart';

import 'package:liza/utils/journey.dart';
import 'package:liza/utils/journey_stories.dart';
import 'package:liza/utils/stories/stories_extension.dart';

import '../media_qoe_test_support.dart';
import '../test_client.dart';

class _Api extends FakeMatrixApi {
  Future<Response>? Function(Request request)? intercept;

  @override
  FutureOr<Response> mockIntercept(Request request) =>
      intercept?.call(request) ?? super.mockIntercept(request);
}

void main() {
  late Client client;
  late RecordingSink sink;
  late _Api api;
  late List<String> calls;
  var failures = 0;

  Room room(String id, {Membership membership = Membership.join}) {
    final r = Room(id: id, client: client)..membership = membership;
    r.setState(
      StrippedStateEvent(
        type: EventTypes.RoomCreate,
        senderId: '@author:example.invalid',
        stateKey: '',
        content: const {'com.liza.chat.type': 'stories'},
      ),
    );
    client.rooms.add(r);
    return r;
  }

  setUp(() async {
    api = _Api();
    client = await prepareTestClient(loggedIn: true, httpClient: api);
    await client.abortSync();
    client.rooms.clear();
    calls = [];
    failures = 0;
    api.intercept = (request) {
      final path = request.url.path;
      if (!path.endsWith('/read_markers') &&
          !path.contains('/join') &&
          !path.endsWith('/leave')) {
        return null;
      }
      calls.add(path);
      if (failures > 0) {
        failures--;
        return Future.value(Response('{"errcode":"M_UNKNOWN"}', 503));
      }
      return Future.value(Response('{}', 200));
    };
    sink = RecordingSink();
    Journey.sink = sink;
    Journey.resetForTest();
    JourneyStories.resetForTest();
  });

  tearDown(() async {
    Journey.sink = null;
    Journey.clock = () => DateTime.now().millisecondsSinceEpoch;
    await client.dispose(closeDatabase: true);
  });

  const noDelay = [Duration.zero, Duration.zero];

  for (final (broken, outcome, sent) in [
    (0, 'ok', 1),
    (2, 'retried', 3),
    (9, 'failed', 3),
  ]) {
    test(
      'AC:RL-stories-bar-load-resilience/14 — отказов $broken → $outcome',
      () async {
        failures = broken;
        await client.sendStoryReceipt(
          room('!st:example.invalid'),
          r'$s1',
          retryDelays: noDelay,
        );
        expect(calls, hasLength(sent));
        expect(sink.finishes.single['outcome'], outcome);
      },
    );
  }

  test('AC:RL-stories-bar-load-resilience/14 — повтор старой квитанции не идёт '
      'следом за новой', () async {
    final r = room('!st:example.invalid');
    failures = 1;
    final old = client.sendStoryReceipt(
      r,
      r'$s1',
      retryDelays: const [Duration(milliseconds: 50)],
    );
    await Future<void>.delayed(const Duration(milliseconds: 10));
    await client.sendStoryReceipt(r, r'$s2', retryDelays: noDelay);
    await old;
    expect(calls, hasLength(2));
  });

  test('AC:RL-stories-bar-load-resilience/15 — мёртвое приглашение не долбится '
      'на каждом sync, но пробуется после паузы', () async {
    var now = 1000000;
    Journey.clock = () => now;
    room('!dead:example.invalid', membership: Membership.invite);
    failures = 9;
    expect(await client.autoJoinStoryInvites(), 1);
    now += 10000;
    expect(await client.autoJoinStoryInvites(), 1);
    expect(calls, hasLength(1));
    now += 30000;
    expect(await client.autoJoinStoryInvites(), 1);
    expect(calls, hasLength(2));
    expect(sink.finishes.map((e) => (e['outcome'], e['http_status'])), [
      ('join', 503),
    ]);
    // Временный сбой не выбрасывает приглашение.
    expect(calls.where((path) => path.endsWith('/leave')), isEmpty);
  });

  test('AC:RL-stories-bar-load-resilience/15 — join после таймаута всё равно '
      'мьютит комнату', () async {
    final joined = Completer<Response>();
    final muted = <String>[];
    api.intercept = (request) {
      final path = request.url.path;
      if (path.contains('/join')) return joined.future;
      if (path.contains('/pushrules/')) {
        muted.add(path);
        return Future.value(Response('{}', 200));
      }
      return null;
    };
    room('!slow:example.invalid', membership: Membership.invite);
    expect(
      await client.autoJoinStoryInvites(
        joinTimeout: const Duration(milliseconds: 20),
      ),
      1,
    );
    expect(muted, isEmpty);
    joined.complete(Response('{"room_id":"!slow:example.invalid"}', 200));
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(muted, isNotEmpty);
  });
}

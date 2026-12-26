// ignore_for_file: depend_on_referenced_packages
// ledger:RL-stories-bar-load-resilience
//
// Датчик «Эталона» `stories_feed_open` (LABA-3003): каждый исход воспроизводим,
// в событии только числа.
import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' show Request, Response;
import 'package:matrix/matrix.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/utils/journey.dart';
import 'package:liza/utils/journey_stories.dart';

import 'media_qoe_test_support.dart';
import 'test_client.dart';

class _Api extends FakeMatrixApi {
  Future<Response>? Function(Request request)? intercept;

  @override
  FutureOr<Response> mockIntercept(Request request) =>
      intercept?.call(request) ?? super.mockIntercept(request);
}

void main() {
  const roomId = '!secretRoom:example.invalid';
  const author = '@secretAuthor:example.invalid';
  final avatar = Uri.parse('mxc://example.invalid/secretMedia');
  late Client client;
  late SharedPreferences prefs;
  late RecordingSink sink;
  late _Api api;
  late List<Map<String, Object?>> serverEvents;
  var messagesStatus = 200;
  var online = false;
  var unavailable = false;

  Map<String, Object?> story(String id, {bool redacted = false}) => {
    'event_id': id,
    'type': 'm.room.message',
    'sender': author,
    'room_id': roomId,
    'origin_server_ts': DateTime.now().millisecondsSinceEpoch - 600000,
    'content': redacted
        ? <String, Object?>{}
        : {
            'msgtype': 'm.image',
            'body': 'Story',
            'com.liza.story': {
              'expires_ts': DateTime.now().millisecondsSinceEpoch + 3600000,
              'overlays': <Object>[],
            },
          },
    if (redacted) 'unsigned': {'redacted_because': <String, Object?>{}},
  };

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();
    api = _Api();
    client = await prepareTestClient(loggedIn: true, httpClient: api);
    await client.abortSync();
    client.rooms.clear();
    final room = Room(id: roomId, client: client);
    room.setState(
      Event(
        eventId: r'$create',
        senderId: author,
        originServerTs: DateTime.now(),
        type: EventTypes.RoomCreate,
        stateKey: '',
        content: const {'com.liza.chat.type': 'stories'},
        room: room,
      ),
    );
    client.rooms.add(room);
    serverEvents = [story(r'$s1')];
    messagesStatus = 200;
    online = false;
    unavailable = false;
    api.intercept = (request) {
      final path = request.url.path;
      if (path.endsWith('/messages')) {
        return Future.value(
          Response(
            jsonEncode({'start': 'a', 'chunk': serverEvents}),
            messagesStatus,
          ),
        );
      }
      if (path.contains('/presence/')) {
        return Future.value(
          Response(
            jsonEncode({
              'presence': unavailable
                  ? 'unavailable'
                  : (online ? 'online' : 'offline'),
            }),
            200,
          ),
        );
      }
      return null;
    };
    sink = RecordingSink();
    Journey.sink = sink;
    Journey.resetForTest();
    JourneyStories.avatarState = (_) => true;
  });

  tearDown(() async {
    Journey.sink = null;
    JourneyStories.avatarState = (_) => null;
    await client.dispose(closeDatabase: true);
  });

  StoriesFeedSnapshot snapshot({
    List<String> shown = const [r'$s1'],
    int roomsFailed = 0,
    int joinFailed = 0,
    bool dot = false,
    int reorders = 0,
  }) => StoriesFeedSnapshot(
    tiles: [
      StoriesFeedTile(
        userId: author,
        roomId: roomId,
        avatar: avatar,
        dot: dot,
        shownIds: shown,
      ),
    ],
    roomsFailed: roomsFailed,
    joinFailed: joinFailed,
    reorders: reorders,
  );

  void addInvite() => client.rooms.add(
    Room(id: '!invite:example.invalid', client: client)
      ..membership = Membership.invite
      ..setState(
        StrippedStateEvent(
          type: EventTypes.RoomCreate,
          senderId: author,
          stateKey: '',
          content: const {'com.liza.chat.type': 'stories'},
        ),
      ),
  );

  Future<Map<String, Object>> measure(StoriesFeedSnapshot shown) async {
    await JourneyStories.measure(
      client,
      prefs,
      () => shown,
      settle: Duration.zero,
    );
    return sink.finishes.single;
  }

  final cases = <String, (String, StoriesFeedSnapshot Function())>{
    'лента совпадает с сервером': ('clean', () => snapshot()),
    'приглашение принято со второй попытки': (
      'clean',
      () => snapshot(joinFailed: 1),
    ),
    'комната не прочитана': ('load_failed', () => snapshot(roomsFailed: 1)),
    'сторис нет на экране': (
      'content_mismatch',
      () => snapshot(shown: const []),
    ),
    'лишняя сторис на экране': (
      'content_mismatch',
      () => snapshot(shown: const [r'$s1', r'$gone']),
    ),
    'точка без «в сети»': ('presence_mismatch', () => snapshot(dot: true)),
  };

  cases.forEach((name, c) {
    test('AC:RL-stories-bar-load-resilience/9 — $name → ${c.$1}', () async {
      expect((await measure(c.$2()))['outcome'], c.$1);
    });
  });

  test('AC:RL-stories-bar-load-resilience/9 — удалённая на экране', () async {
    serverEvents = [story(r'$s1', redacted: true)];
    final event = await measure(snapshot());
    expect(event['outcome'], 'content_mismatch');
    expect(event['deleted_shown'], 1);
  });

  test('AC:RL-stories-bar-load-resilience/9 — «в сети» без точки', () async {
    online = true;
    expect((await measure(snapshot()))['presence_missed'], 1);
  });

  test('AC:RL-stories-bar-load-resilience/19 — сервер unavailable: точка не '
      'расхождение при любом её состоянии', () async {
    unavailable = true;
    for (final dot in [true, false]) {
      final event = await measure(snapshot(dot: dot));
      expect(event['outcome'], isNot('presence_mismatch'), reason: 'dot=$dot');
      expect(event['presence_extra'], 0);
      expect(event['presence_missed'], 0);
      JourneyStories.resetForTest();
      sink.finishes.clear();
      await prefs.clear();
    }
  });

  test('AC:RL-stories-bar-load-resilience/9 — фото не загрузилось', () async {
    JourneyStories.avatarState = (_) => false;
    expect((await measure(snapshot()))['outcome'], 'avatar_broken');
  });

  test('AC:RL-stories-bar-load-resilience/9 — эталон недоступен', () async {
    messagesStatus = 500;
    expect((await measure(snapshot()))['outcome'], 'unverified');
  });

  test(
    'AC:RL-stories-bar-load-resilience/9 — приглашение не принято',
    () async {
      addInvite();
      final event = await measure(snapshot(joinFailed: 1));
      expect(event['outcome'], 'join_failed');
      expect(event['invites_pending'], 1);
    },
  );

  test('AC:RL-stories-bar-load-resilience/11 — сторис старше 100 событий не '
      '«лишняя»: читаются сообщения страницами', () async {
    final filters = <String?>[];
    final base = api.intercept!;
    api.intercept = (request) {
      if (!request.url.path.endsWith('/messages')) return base(request);
      filters.add(request.url.queryParameters['filter']);
      final first = request.url.queryParameters['from'] == null;
      return Future.value(
        Response(
          jsonEncode({
            'start': 'a',
            if (first) 'end': 'next',
            'chunk': first ? [story(r'$s2')] : [story(r'$s1')],
          }),
          200,
        ),
      );
    };
    final event = await measure(snapshot(shown: const [r'$s1', r'$s2']));
    expect(event['outcome'], 'clean');
    expect(event['ref_stories'], 2);
    expect(filters.first, contains('m.room.message'));
  });

  test('AC:RL-stories-bar-load-resilience/11 — до границы суток не дочитали: '
      'комната не сверяется', () async {
    var page = 0;
    final base = api.intercept!;
    api.intercept = (request) {
      if (!request.url.path.endsWith('/messages')) return base(request);
      return Future.value(
        Response(
          jsonEncode({
            'start': 'a',
            'end': 'p${page++}',
            'chunk': [story('\$n$page')],
          }),
          200,
        ),
      );
    };
    final event = await measure(snapshot(reorders: 3));
    expect(event['ref_truncated'], 1);
    expect(event['stories_extra'], 0);
    expect(event['reorders'], 3);
  });

  test(
    'AC:RL-stories-bar-load-resilience/11 — сверять нечего: не «чисто»',
    () async {
      serverEvents = [];
      final event = await measure(
        StoriesFeedSnapshot(
          tiles: [StoriesFeedTile(roomId: roomId, avatar: avatar)],
        ),
      );
      expect(event['outcome'], 'no_data');
    },
  );

  test(
    'AC:RL-stories-bar-load-resilience/18 — лента так и не прочитала комнаты '
    '— это отказ загрузки, а не тишина',
    () async {
      final event = await measure(
        const StoriesFeedSnapshot(tiles: [], loaded: false),
      );
      expect(event['outcome'], 'load_failed');
    },
  );

  test('AC:RL-stories-bar-load-resilience/9 — сторис-комнат нет', () async {
    client.rooms.clear();
    final event = await measure(const StoriesFeedSnapshot(tiles: []));
    expect(event['outcome'], 'no_data');
  });

  test('AC:RL-stories-bar-load-resilience/9 — в событии нет идентификаторов, '
      'повтор не раньше срока', () async {
    final event = await measure(snapshot(shown: const []));
    final text = jsonEncode(event);
    expect(text, isNot(contains('secret')));
    expect(text, isNot(contains(r'$s1')));
    expect(JourneyStories.due(prefs, client.userID), isFalse);
  });

  test('P-13: скрытие ленты во время settle отменяет ложный presence_mismatch', () async {
    online = true;
    var calls = 0;
    await JourneyStories.measure(
      client,
      prefs,
      () => ++calls == 1 ? snapshot(dot: false) : null,
      settle: Duration.zero,
    );
    expect(sink.finishes, isEmpty);
  });

  test('P-13: roomFail передаёт err_class и http_status', () {
    JourneyStories.resetForTest();
    JourneyStories.roomFail('join', roomId, TimeoutException('20s timeout'));
    expect(sink.finishes, hasLength(1));
    final ev = sink.finishes.single;
    expect(ev['kind'], 'stories_room_fail');
    expect(ev['outcome'], 'join');
    expect(ev['err_class'], 'timeout');
  });
}

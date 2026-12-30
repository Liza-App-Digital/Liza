// ignore_for_file: depend_on_referenced_packages
// ledger:RL-stories-bar-load-resilience
//
// РЕАЛЬНЫЙ StoriesBar: лента обновляется при сбойном приглашении, частом sync и
// ошибке чтения комнаты; «в сети» виден сразу после холодного старта (LABA-3003).
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:http/http.dart' show Request, Response;
import 'package:matrix/matrix.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/stories/stories_bar.dart';
import 'package:liza/utils/stories/deleted_stories_store.dart';
import 'package:liza/utils/journey.dart';
import 'package:liza/utils/journey_stories.dart';
import 'package:liza/utils/stories/frequent_contacts.dart';
import 'package:liza/widgets/matrix.dart';
import '../../utils/media_qoe_test_support.dart';
import '../../utils/test_client.dart';
import '../../utils/invite_test_data.dart';

class _MatrixWithClient extends MatrixState {
  _MatrixWithClient(this.testClient, this.prefs);

  final Client testClient;
  final SharedPreferences prefs;

  @override
  Client get client => testClient;

  @override
  SharedPreferences get store => prefs;
}

class _Api extends FakeMatrixApi {
  Future<Response>? Function(Request request)? intercept;

  @override
  FutureOr<Response> mockIntercept(Request request) =>
      intercept?.call(request) ?? super.mockIntercept(request);
}

class _FlakyRoom extends Room {
  _FlakyRoom({required super.id, required super.client});

  bool broken = false;
  Completer<void>? hang;
  int reads = 0;

  @override
  Future<Timeline> getTimeline({
    void Function(int index)? onChange,
    void Function(int index)? onRemove,
    void Function(int insertID)? onInsert,
    void Function()? onNewEvent,
    void Function()? onUpdate,
    String? eventContextId,
    int? limit = Room.defaultHistoryCount,
  }) {
    reads++;
    if (broken) throw StateError('timeline');
    final waiting = hang;
    if (waiting != null) {
      return waiting.future.then((_) => super.getTimeline(limit: limit));
    }
    return super.getTimeline(limit: limit);
  }
}

Finder _author(String roomId) => find.byKey(ValueKey('storyAuthor:$roomId'));
Finder _dot(String userId) => find.byKey(ValueKey('onlineDot:$userId'));

void main() {
  late Client client;
  late SharedPreferences prefs;
  late _Api api;

  late RecordingSink sink;

  setUp(() {
    FrequentContactsCache.instance.reset();
    sink = RecordingSink();
    Journey.sink = sink;
    Journey.resetForTest();
    JourneyStories.resetForTest();
  });
  tearDown(() => Journey.sink = null);

  Iterable<Object?> outcomes(String kind) => [
    for (final e in sink.finishes)
      if (e['kind'] == kind) e['outcome'],
  ];

  Room stories(String key, {Membership membership = Membership.join}) {
    final author = '@$key:example.invalid';
    final room = _FlakyRoom(id: '!st-$key:example.invalid', client: client)
      ..membership = membership;
    room.setState(
      Event(
        eventId: '\$create-$key',
        senderId: author,
        originServerTs: DateTime.now(),
        type: EventTypes.RoomCreate,
        stateKey: '',
        content: const {'com.liza.chat.type': 'stories'},
        room: room,
      ),
    );
    client.rooms.add(room);
    return room;
  }

  Future<String> publish(Room room, {int ttlMs = 3600000}) async {
    final id = '\$s-${room.id}';
    await client.database.storeEventUpdate(
      room.id,
      MatrixEvent(
        eventId: id,
        senderId: room.getState(EventTypes.RoomCreate)!.senderId,
        originServerTs: DateTime.now(),
        type: EventTypes.Message,
        content: {
          'msgtype': 'm.image',
          'body': 'Story',
          'com.liza.story': {
            'expires_ts': DateTime.now().millisecondsSinceEpoch + ttlMs,
            'overlays': <Object>[],
          },
        },
      ),
      EventUpdateType.timeline,
      client,
    );
    return id;
  }

  void addDm(String peer) {
    final roomId = '!dm-${peer.hashCode}:example.invalid';
    final room = Room(id: roomId, client: client);
    client.rooms.add(room);
    client.accountData['m.direct'] = BasicEvent(
      type: 'm.direct',
      content: {
        peer: [roomId],
      },
    );
    room.setState(
      Event(
        eventId: '\$m-$roomId',
        senderId: peer,
        originServerTs: DateTime.now(),
        type: EventTypes.RoomMember,
        stateKey: peer,
        content: const {'membership': 'join'},
        room: room,
      ),
    );
  }

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 12; i++) {
      await tester.pump(const Duration(milliseconds: 100));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
    }
    await tester.pump();
  }

  void sync([Room? touched]) => client.onSync.add(
    SyncUpdate(
      nextBatch: 'n',
      rooms: touched == null
          ? null
          : RoomsUpdate(join: {touched.id: JoinedRoomUpdate()}),
    ),
  );

  /// Дождаться отложенной (3 с) перезагрузки ленты после sync.
  Future<void> reload(WidgetTester tester, [Room? touched]) async {
    sync(touched);
    await tester.pump(const Duration(seconds: 4));
    await settle(tester);
  }

  Future<void> pumpBar(
    WidgetTester tester, {
    required Future<void> Function() seed,
  }) async {
    await tester.runAsync(() async {
      SharedPreferences.setMockInitialValues({});
      prefs = await SharedPreferences.getInstance();
      api = _Api();
      configureDirectoryLogin(api, 'example.invalid');
      client = await prepareTestClient(loggedIn: true, httpClient: api);
      await client.abortSync();
      client.rooms.clear();
      client.accountData.remove('m.direct');
      await seed();
    });
    final matrix = _MatrixWithClient(client, prefs);
    final router = GoRouter(
      routes: [
        GoRoute(
          path: '/',
          builder: (_, _) => const Scaffold(body: StoriesBar()),
        ),
      ],
    );
    await tester.pumpWidget(
      Provider<MatrixState>.value(
        value: matrix,
        child: MaterialApp.router(
          locale: const Locale('ru'),
          localizationsDelegates: L10n.localizationsDelegates,
          supportedLocales: L10n.supportedLocales,
          routerConfig: router,
        ),
      ),
    );
    await settle(tester);
  }

  Future<void> teardown(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 90));
    await tester.runAsync(() async {
      await Future<void>.delayed(const Duration(milliseconds: 50));
      await client.dispose(closeDatabase: true);
    });
  }

  testWidgets(
    'AC:RL-stories-bar-load-resilience/1 — одно приглашение падает, другое '
    'висит: оба запрошены, лента загружена и обновляется',
    (tester) async {
      final joins = <String>[];
      final hang = Completer<Response>();
      late Room alice;
      late Room late_;
      await pumpBar(
        tester,
        seed: () async {
          stories('dead', membership: Membership.invite);
          stories('hung', membership: Membership.invite);
          alice = stories('alice');
          await publish(alice);
          api.intercept = (request) {
            final path = request.url.path;
            if (!path.endsWith('/join')) return null;
            joins.add(path);
            return path.contains('dead')
                ? Future.value(Response('{"errcode":"M_UNKNOWN"}', 500))
                : hang.future;
          };
        },
      );
      expect(joins, hasLength(2));
      expect(_author(alice.id), findsOneWidget);

      await tester.runAsync(() async {
        late_ = stories('bob');
        await publish(late_);
      });
      await reload(tester, late_);
      expect(_author(late_.id), findsOneWidget);
      await teardown(tester);
    },
  );

  testWidgets(
    'AC:RL-stories-bar-load-resilience/2 — sync каждую секунду не откладывает '
    'обновление бесконечно',
    (tester) async {
      late Room alice;
      late Room bob;
      await pumpBar(
        tester,
        seed: () async {
          alice = stories('alice');
          await publish(alice);
        },
      );
      await tester.runAsync(() async {
        bob = stories('bob');
        await publish(bob);
      });
      var shownAt = -1;
      for (var second = 0; second < 30 && shownAt < 0; second++) {
        sync(bob);
        await tester.pump(const Duration(seconds: 1));
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 40)),
        );
        await tester.pump();
        if (_author(bob.id).evaluate().isNotEmpty) shownAt = second;
      }
      expect(shownAt, inInclusiveRange(0, 8));
      await teardown(tester);
    },
  );

  testWidgets(
    'AC:RL-stories-bar-load-resilience/3 — комнату не прочитали: автор остаётся, '
    'удалённая и истёкшая сторис — нет',
    (tester) async {
      late Room alice;
      late Room bob;
      late Room carol;
      late String deletedId;
      await pumpBar(
        tester,
        seed: () async {
          alice = stories('alice');
          await publish(alice);
          bob = stories('bob');
          deletedId = await publish(bob);
          carol = stories('carol');
          await publish(carol, ttlMs: 4000);
        },
      );
      for (final room in [alice, bob, carol]) {
        expect(_author(room.id), findsOneWidget);
        (room as _FlakyRoom).broken = true;
      }
      await tester.runAsync(() async {
        await DeletedStoriesStore(prefs, scope: client.userID).add(deletedId);
        await Future<void>.delayed(const Duration(seconds: 4));
      });
      sync(alice);
      sync(bob);
      await reload(tester, carol);

      expect(_author(alice.id), findsOneWidget);
      expect(_author(bob.id), findsNothing);
      expect(_author(carol.id), findsNothing);
      await teardown(tester);
    },
  );

  testWidgets(
    'AC:RL-stories-bar-load-resilience/23 — подсчёт собеседников завис: лента '
    'обновляется, упавшая комната перечитывается, поздний результат применяется',
    (tester) async {
      late Room alice;
      late Room bob;
      final stuck = Completer<List<DmActivity>>();
      await pumpBar(
        tester,
        seed: () async {
          FrequentContactsCache.instance.holdForTest(client.userID!, stuck);
          alice = stories('alice');
          await publish(alice);
          (alice as _FlakyRoom).broken = true;
          bob = stories('bob');
        },
      );
      expect(_author(alice.id), findsNothing);
      (alice as _FlakyRoom).broken = false;
      await tester.runAsync(() => publish(bob));
      sync(alice);
      for (var i = 0; i < 6; i++) {
        await reload(tester, bob);
      }
      expect(_author(bob.id), findsOneWidget);
      expect(_author(alice.id), findsOneWidget);
      const late = ValueKey('frequentContact:@carol:example.invalid');
      expect(find.byKey(late), findsNothing);
      stuck.complete([
        DmActivity(
          userId: '@carol:example.invalid',
          roomId: '!dm-carol:example.invalid',
          messageCount: 5,
          lastMessageTs: DateTime.now().millisecondsSinceEpoch,
        ),
      ]);
      await settle(tester);
      expect(find.byKey(late), findsOneWidget);
      await teardown(tester);
    },
  );

  testWidgets(
    'AC:RL-stories-bar-load-resilience/12 — после limited sync история не '
    'пришла: автор остаётся в ленте, причина записана',
    (tester) async {
      late Room alice;
      var historyCalls = 0;
      await pumpBar(
        tester,
        seed: () async {
          alice = stories('alice');
          await publish(alice);
        },
      );
      expect(_author(alice.id), findsOneWidget);
      await tester.runAsync(() async {
        await client.database.deleteTimelineForRoom(alice.id);
        alice.prev_batch = 'p';
        api.intercept = (request) {
          if (!request.url.path.endsWith('/messages')) return null;
          historyCalls++;
          return Future.value(Response('{"errcode":"M_UNKNOWN"}', 502));
        };
      });
      await reload(tester, alice);

      expect(historyCalls, greaterThan(0));
      expect(_author(alice.id), findsOneWidget);
      expect(outcomes('stories_room_fail'), ['history']);
      expect(sink.finishes.first['http_status'], 502);
      await teardown(tester);
    },
  );

  testWidgets(
    'AC:RL-stories-bar-load-resilience/13 — порядок авторов переставился пять '
    'раз за минуту: одна запись',
    (tester) async {
      late Room alice;
      late Room bob;
      await pumpBar(
        tester,
        seed: () async {
          alice = stories('alice');
          await publish(alice);
          bob = stories('bob');
          await publish(bob);
        },
      );
      for (var i = 0; i < 7; i++) {
        final room = i.isEven ? alice : bob;
        await tester.runAsync(() async {
          await Future<void>.delayed(const Duration(milliseconds: 5));
          await client.database.storeEventUpdate(
            room.id,
            MatrixEvent(
              eventId: '\$again-$i',
              senderId: room.getState(EventTypes.RoomCreate)!.senderId,
              originServerTs: DateTime.now(),
              type: EventTypes.Message,
              content: {
                'msgtype': 'm.image',
                'body': 'Story',
                'com.liza.story': {
                  'expires_ts': DateTime.now().millisecondsSinceEpoch + 3600000,
                  'overlays': <Object>[],
                },
              },
            ),
            EventUpdateType.timeline,
            client,
          );
        });
        await reload(tester, room);
      }
      expect(outcomes('stories_feed_ux'), ['reorder_burst']);
      await teardown(tester);
    },
  );

  testWidgets(
    'AC:RL-stories-bar-load-resilience/16 — зависшая комната не держит '
    'остальных, чтения по ней не копятся, поздний ответ показан',
    (tester) async {
      late _FlakyRoom hung;
      late Room alice;
      final release = Completer<void>();
      await pumpBar(
        tester,
        seed: () async {
          hung = stories('hung') as _FlakyRoom..hang = release;
          await publish(hung);
          alice = stories('alice');
          await publish(alice);
        },
      );
      // Таймаут комнаты ещё не вышел, а соседка уже видна.
      expect(_author(alice.id), findsOneWidget);
      for (var i = 0; i < 4; i++) {
        await tester.pump(const Duration(seconds: 65));
        await reload(tester, hung);
      }
      expect(hung.reads, 1);
      // Пока комната висит, новая сторис всё равно появляется.
      final bob = stories('bob');
      await tester.runAsync(() => publish(bob));
      await reload(tester, bob);
      expect(_author(bob.id), findsOneWidget);
      await tester.runAsync(() async => release.complete());
      await settle(tester);
      await tester.pump(const Duration(seconds: 4));
      await settle(tester);
      expect(_author(hung.id), findsOneWidget);
      await teardown(tester);
    },
  );

  testWidgets(
    'AC:RL-stories-bar-load-resilience/4 — «в сети» из БД виден после холодного '
    'старта, живое offline его не возвращает',
    (tester) async {
      const peer = '@carol:example.invalid';
      await pumpBar(
        tester,
        seed: () async {
          addDm(peer);
          await client.database.storePresence(
            peer,
            CachedPresence(PresenceType.online, 1000, null, true, peer),
          );
        },
      );
      expect(_dot(peer), findsOneWidget);

      client.onPresenceChanged.add(
        CachedPresence(PresenceType.offline, 0, null, false, peer),
      );
      await settle(tester);
      await reload(tester);
      expect(_dot(peer), findsNothing);
      await teardown(tester);
    },
  );

  testWidgets(
    'AC:RL-stories-bar-load-resilience/21 — таймаут комнаты не отказ: опоздавшее '
    'чтение удалось — записи load нет; не пришло за 15+45 с — одна запись',
    (tester) async {
      late _FlakyRoom hung;
      final release = Completer<void>();
      await pumpBar(
        tester,
        seed: () async {
          hung = stories('hung') as _FlakyRoom..hang = release;
          await publish(hung);
        },
      );
      await tester.pump(const Duration(seconds: 20));
      expect(outcomes('stories_room_fail'), isEmpty);
      await tester.runAsync(() async => release.complete());
      await settle(tester);
      await tester.pump(const Duration(seconds: 60));
      await settle(tester);
      expect(outcomes('stories_room_fail'), isEmpty);
      expect(_author(hung.id), findsOneWidget);
      await teardown(tester);
    },
  );

  testWidgets(
    'AC:RL-stories-bar-load-resilience/21 — чтение так и не пришло: отказ load '
    'записан один раз',
    (tester) async {
      final never = Completer<void>();
      await pumpBar(
        tester,
        seed: () async {
          final hung = stories('hung') as _FlakyRoom..hang = never;
          await publish(hung);
        },
      );
      await tester.pump(const Duration(seconds: 70));
      await tester.pump(const Duration(seconds: 70));
      expect(outcomes('stories_room_fail'), ['load']);
      await teardown(tester);
    },
  );

  testWidgets(
    'AC:RL-stories-bar-load-resilience/20 — «онлайн» из кэша 9-часовой давности '
    'проверяется сервером: сервер «не в сети» — точки нет; свежее — точка есть',
    (tester) async {
      const stale = '@old:example.invalid';
      const fresh = '@new:example.invalid';
      await pumpBar(
        tester,
        seed: () async {
          addDm(stale);
          addDm(fresh);
          await client.database.storePresence(
            stale,
            CachedPresence(
              PresenceType.online,
              9 * 3600 * 1000,
              null,
              true,
              stale,
            ),
          );
          await client.database.storePresence(
            fresh,
            CachedPresence(PresenceType.online, 1000, null, true, fresh),
          );
          api.intercept = (request) {
            if (!request.url.path.contains('/presence/')) return null;
            return Future.value(Response('{"presence":"offline"}', 200));
          };
        },
      );
      await settle(tester);
      await settle(tester);
      expect(_dot(stale), findsNothing);
      expect(_dot(fresh), findsOneWidget);
      await teardown(tester);
    },
  );
}

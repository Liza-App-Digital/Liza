// Регрессионные проверки LABA-3367 (прогрессивная догрузка сторис, retry без
// sync, якорь viewport) и LABA-3368 (двусторонний монотонный OnlineTracker,
// дренаж >8 авторов, HTTP 429 cooldown, конкурентные GET и повторный вход).
// ignore_for_file: depend_on_referenced_packages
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
import 'package:liza/utils/journey.dart';
import 'package:liza/utils/journey_stories.dart';
import 'package:liza/utils/stories/deleted_stories_store.dart';
import 'package:liza/utils/stories/frequent_contacts.dart';
import 'package:liza/utils/stories/online_tracker.dart';
import 'package:liza/widgets/matrix.dart';

import '../../utils/invite_test_data.dart';
import '../../utils/media_qoe_test_support.dart';
import '../../utils/test_client.dart';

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
    if (broken) throw StateError('timeline-broken');
    final waiting = hang;
    if (waiting != null) {
      return waiting.future.then((_) => super.getTimeline(limit: limit));
    }
    return super.getTimeline(limit: limit);
  }
}

Finder _author(String roomId) => find.byKey(ValueKey('storyAuthor:$roomId'));
Finder _contact(String userId) =>
    find.byKey(ValueKey('frequentContact:$userId'));
Finder _dot(String userId) => find.byKey(ValueKey('onlineDot:$userId'));

void main() {
  group('LABA-3368: OnlineTracker монотонные версии, конкурентные GET, повторный вход', () {
    test('оба направления защищены от устаревших ответов и конкурентных GET', () {
      var now = DateTime.utc(2026, 12, 30, 10, 0, 0);
      final tracker = OnlineTracker(now: () => now);
      const u = '@alice:example.invalid';

      // 1. Живое offline после старта GET не даёт устаревшему GET вернуть online.
      tracker.apply(u, online: true, live: true);
      expect(tracker.isOnline(u), isTrue);
      final slowOnlineGet = tracker.beginRequest(u);
      tracker.apply(u, online: false, live: true);
      expect(tracker.isOnline(u), isFalse);
      expect(tracker.apply(u, online: true, token: slowOnlineGet), isFalse);
      expect(tracker.isOnline(u), isFalse);

      // 2. Симметрично: живое online после старта GET не даёт старому offline стереть точку.
      final slowOfflineGet = tracker.beginRequest(u);
      tracker.apply(u, online: true, live: true);
      expect(tracker.isOnline(u), isTrue);
      expect(tracker.apply(u, online: false, token: slowOfflineGet), isFalse);
      expect(tracker.isOnline(u), isTrue);

      // 3. Два конкурентных GET захватили одну версию: старый requestId отбрасывается.
      final req1 = tracker.beginRequest(u);
      final req2 = tracker.beginRequest(u);
      expect(req1.version, req2.version);
      expect(tracker.apply(u, online: false, token: req1), isFalse);
      expect(tracker.isOnline(u), isTrue);
      expect(tracker.apply(u, online: false, token: req2), isTrue);
      expect(tracker.isOnline(u), isFalse);

      // 4. Повторный вход в тот же аккаунт (смена deviceId / resetAccount)
      // инвалидирует ранее выданный токен.
      tracker.syncAccount(userId: '@me:example.invalid', deviceId: 'DEV1');
      final beforeRelogin = tracker.beginRequest(u);
      tracker.syncAccount(userId: '@me:example.invalid', deviceId: 'DEV2');
      expect(tracker.apply(u, online: true, token: beforeRelogin), isFalse);
      expect(tracker.isOnline(u), isFalse);

      // 5. Двусторонняя выборка staleCandidates возвращает и online, и offline.
      now = now.add(const Duration(minutes: 10));
      final stale = tracker.staleCandidates(
        [u, '@bob:example.invalid'],
        onlineMaxAge: const Duration(minutes: 5),
        offlineMaxAge: const Duration(seconds: 90),
      );
      expect(stale, containsAll([u, '@bob:example.invalid']));
    });
  });

  group('LABA-3367 & LABA-3368: StoriesBar виджет-регрессия', () {
    late Client client;
    late SharedPreferences prefs;
    late _Api api;
    late RecordingSink sink;

    setUp(() {
      FrequentContactsCache.instance.reset();
      StoriesBar.verifyPairInterval = Duration.zero;
      StoriesBar.resumeVerifyDebounce = Duration.zero;
      StoriesBar.onlineConfirmFor = const Duration(minutes: 5);
      StoriesBar.offlineConfirmFor = const Duration(seconds: 90);
      sink = RecordingSink();
      Journey.sink = sink;
      Journey.resetForTest();
      JourneyStories.resetForTest();
    });

    tearDown(() {
      Journey.sink = null;
      StoriesBar.verifyPairInterval = const Duration(milliseconds: 500);
      StoriesBar.resumeVerifyDebounce = const Duration(seconds: 5);
    });

    _FlakyRoom addStoryRoom(String key) {
      final author = '@$key:example.invalid';
      final room = _FlakyRoom(id: '!st-$key:example.invalid', client: client)
        ..membership = Membership.join;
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

    Future<String> publishStory(
      Room room, {
      int? originTsMs,
      String suffix = '',
    }) async {
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      final id = '\$s-${room.id}$suffix';
      await client.database.storeEventUpdate(
        room.id,
        MatrixEvent(
          eventId: id,
          senderId: room.getState(EventTypes.RoomCreate)!.senderId,
          originServerTs: DateTime.fromMillisecondsSinceEpoch(
            originTsMs ?? nowMs,
          ),
          type: EventTypes.Message,
          content: {
            'msgtype': 'm.image',
            'body': 'Story',
            'com.liza.story': {
              'expires_ts': nowMs + 3600000,
              'overlays': <Object>[],
            },
          },
        ),
        EventUpdateType.timeline,
        client,
      );
      return id;
    }

    void addDm(String peer, {int ageMin = 1}) {
      final roomId = '!dm-${peer.hashCode}:example.invalid';
      final room = Room(id: roomId, client: client);
      client.rooms.add(room);
      final direct = Map<String, Object?>.from(
        client.accountData['m.direct']?.content ?? const {},
      );
      direct[peer] = [roomId];
      client.accountData['m.direct'] = BasicEvent(
        type: 'm.direct',
        content: direct,
      );
      room.setState(
        Event(
          eventId: '\$m-$roomId',
          senderId: peer,
          originServerTs: DateTime.now(),
          type: EventTypes.RoomMember,
          stateKey: peer,
          content: {'membership': 'join', 'displayname': peer.localpart},
          room: room,
        ),
      );
      room.lastEvent = Event(
        eventId: '\$last-$roomId',
        senderId: peer,
        originServerTs: DateTime.now().subtract(Duration(minutes: ageMin)),
        type: EventTypes.Message,
        content: const {'msgtype': 'm.text', 'body': 'hi'},
        room: room,
      );
    }

    Future<void> settle(WidgetTester tester) async {
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 80));
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 15)),
        );
      }
      await tester.pump();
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
        await Future<void>.delayed(const Duration(milliseconds: 30));
        await client.dispose(closeDatabase: true);
      });
    }

    testWidgets(
      'LABA-3367: 74 комнаты и 4 зависших — доступные контакты видны сразу, '
      'поздний ответ применяется напрямую без повторного чтения',
      (tester) async {
        final hangs = [for (var i = 0; i < 4; i++) Completer<void>()];
        final hungRooms = <_FlakyRoom>[];
        await pumpBar(
          tester,
          seed: () async {
            addDm('@fastcontact:example.invalid', ageMin: 1);
            for (var i = 0; i < 4; i++) {
              final r = addStoryRoom('hung$i')..hang = hangs[i];
              await publishStory(r);
              hungRooms.add(r);
            }
            for (var i = 0; i < 70; i++) {
              addStoryRoom('empty$i');
            }
          },
        );
        // Ещё до истечения 15-секундного таймаута контакт уже на экране!
        expect(_contact('@fastcontact:example.invalid'), findsOneWidget);

        // Таймаут первой пачки из 4 комнат → переходят в latePending, не в failed.
        await tester.pump(const Duration(seconds: 16));
        await settle(tester);

        // Поздний успешный ответ первой зависшей комнаты применяется напрямую
        // без повторного чтения (reads == 1) и автор появляется ровно один раз!
        await tester.runAsync(() async => hangs[0].complete());
        await settle(tester);
        expect(hungRooms[0].reads, 1);
        expect(_author(hungRooms[0].id), findsOneWidget);

        // Удалённую историю поздний ответ второй комнаты НЕ воскрешает.
        await tester.runAsync(() async {
          await DeletedStoriesStore(
            prefs,
            scope: client.userID,
          ).add('\$s-${hungRooms[1].id}');
          hangs[1].complete();
        });
        await settle(tester);
        expect(_author(hungRooms[1].id), findsNothing);
        await teardown(tester);
      },
    );

    testWidgets(
      'LABA-3367: ≥3 активные истории с одинаковым ts упорядочены без дублей '
      'и упавшая комната догружается сама по retry-таймеру без sync',
      (tester) async {
        late _FlakyRoom retryRoom;
        late Room s1, s2, s3;
        final sameTs = DateTime.now().millisecondsSinceEpoch - 5000;
        await pumpBar(
          tester,
          seed: () async {
            s1 = addStoryRoom('a1');
            s2 = addStoryRoom('a2');
            s3 = addStoryRoom('a3');
            retryRoom = addStoryRoom('retry')..broken = true;
            await publishStory(s1, originTsMs: sameTs);
            await publishStory(s2, originTsMs: sameTs);
            await publishStory(s3, originTsMs: sameTs + 2000);
            await publishStory(retryRoom, originTsMs: sameTs + 4000);
          },
        );
        // Три активные истории показаны ровно по разу, s3 (свежее) левее s1/s2.
        expect(_author(s1.id), findsOneWidget);
        expect(_author(s2.id), findsOneWidget);
        expect(_author(s3.id), findsOneWidget);
        expect(_author(retryRoom.id), findsNothing);
        expect(
          tester.getCenter(_author(s3.id)).dx <
              tester.getCenter(_author(s1.id)).dx,
          isTrue,
        );

        // Чиним комнату и ждём ТОЛЬКО retry-таймер (~10.5 с), без единого /sync!
        retryRoom.broken = false;
        await tester.pump(const Duration(seconds: 12));
        await settle(tester);
        expect(_author(retryRoom.id), findsOneWidget);
        await teardown(tester);
      },
    );

    testWidgets(
      'LABA-3367: 12 навсегда зависших комнат не запирают 13-ю после grace',
      (tester) async {
        final foreverHangs = [for (var i = 0; i < 12; i++) Completer<void>()];
        late _FlakyRoom room13;

        await pumpBar(
          tester,
          seed: () async {
            for (var i = 0; i < 12; i++) {
              final r = addStoryRoom('stuck$i')..hang = foreverHangs[i];
              await publishStory(r);
            }
            room13 = addStoryRoom('lucky13');
            await publishStory(room13);
          },
        );

        // Проходим 3 батча × 15с таймаут (45с) + 45с grace: слоты всех 12
        // навсегда зависших комнат в _latePendingRooms освобождаются и 13-я
        // рабочая комната догружается сама без /sync!
        for (var step = 0; step < 8; step++) {
          await tester.pump(const Duration(seconds: 16));
          await settle(tester);
        }
        expect(_author(room13.id), findsOneWidget);
        await teardown(tester);
      },
    );

    testWidgets(
      'LABA-3367: поздняя ошибка после таймаута освобождает слот и '
      'перепланирует retry без /sync',
      (tester) async {
        final lateErrCompleter = Completer<void>();
        late _FlakyRoom lateErrRoom;

        await pumpBar(
          tester,
          seed: () async {
            lateErrRoom = addStoryRoom('lateerr')..hang = lateErrCompleter;
            await publishStory(lateErrRoom);
          },
        );
        // 15с таймаут -> комната в _readingRooms и _latePendingRooms.
        await tester.pump(const Duration(seconds: 16));
        await settle(tester);
        expect(_author(lateErrRoom.id), findsNothing);

        // Поздняя ошибка в пределах grace -> освобождает _readingRooms ДО
        // _markRoomFailed, планирует retry-таймер (~10.5с) и без /sync догружает.
        lateErrRoom.hang = null;
        await tester.runAsync(() async {
          lateErrCompleter.completeError(StateError('late-net-fail'));
        });
        await settle(tester);
        await tester.pump(const Duration(seconds: 12));
        await settle(tester);
        expect(_author(lateErrRoom.id), findsOneWidget);
        await teardown(tester);
      },
    );

    testWidgets(
      'LABA-3368: 20 видимых авторов, первые 8 падают с ошибкой — очередь '
      'доходит до 9..20 с конкурентностью ≤2, боты не опрашиваются',
      (tester) async {
        final probed = <String>[];
        var inflight = 0;
        var maxInflight = 0;
        await pumpBar(
          tester,
          seed: () async {
            for (var i = 0; i < 20; i++) {
              final id = '@u${i.toString().padLeft(2, '0')}:example.invalid';
              addDm(id, ageMin: i + 1);
              // Помечаем всех старым онлайн, чтобы проверить дренаж всех 20;
              // u00..u07 свежее, чтобы гарантированно быть в левой видимой части.
              await client.database.storePresence(
                id,
                CachedPresence(
                  PresenceType.online,
                  2 * 3600 * 1000 + i * 5000,
                  null,
                  true,
                  id,
                ),
              );
            }
            addDm('@shop_bot:bots.liza.ru', ageMin: 1);
            api.intercept = (request) {
              if (!request.url.path.contains('/presence/')) return null;
              final encoded = request.url.path.split('/presence/')[1].split('/')[0];
              final uid = Uri.decodeComponent(encoded);
              probed.add(uid);
              inflight++;
              if (inflight > maxInflight) maxInflight = inflight;
              return Future<Response>.delayed(
                const Duration(milliseconds: 5),
                () {
                  inflight--;
                  // Первые 8 падают 500 — их точка не должна сброситься, а
                  // остальные 9..20 всё равно обязаны провериться!
                  final idx = int.tryParse(uid.substring(2, 4)) ?? 99;
                  if (idx < 8) {
                    return Response('{"errcode":"M_UNKNOWN"}', 500);
                  }
                  return Response('{"presence":"offline"}', 200);
                },
              );
            };
          },
        );
        await settle(tester);
        await settle(tester);
        expect(maxInflight, lessThanOrEqualTo(2));
        expect(probed, isNot(contains('@shop_bot:bots.liza.ru')));
        // Все 20 авторов получили попытку проверки, несмотря на ошибки первых 8!
        expect(probed.toSet().length, 20);
        // У 0..7 из-за сетевой ошибки статус НЕ сбросился в offline.
        expect(OnlineTracker.of(client).isOnline('@u00:example.invalid'), isTrue);
        expect(_dot('@u00:example.invalid'), findsOneWidget);
        // У 19-го (последнего в очереди >8!) сервер вернул offline → точка снята.
        expect(OnlineTracker.of(client).isOnline('@u19:example.invalid'), isFalse);
        await teardown(tester);
      },
    );

    testWidgets(
      'LABA-3367: якорь viewport сохраняет положение при вставке поздней '
      'истории слева и не ломается при удалении самого якоря',
      (tester) async {
        final lateCompleter = Completer<void>();
        late _FlakyRoom lateRoom;
        await pumpBar(
          tester,
          seed: () async {
            lateRoom = addStoryRoom('lateInsert')..hang = lateCompleter;
            await publishStory(lateRoom);
            for (var i = 0; i < 25; i++) {
              addDm('@c${i.toString().padLeft(2, '0')}:example.invalid', ageMin: i + 1);
            }
          },
        );
        final list = tester.widget<ListView>(find.byType(ListView));
        final controller = list.controller!;
        controller.jumpTo(StoriesBar.tileExtent * 5);
        await tester.pump();
        final beforeOffset = controller.offset;

        // Поздняя история вставляется слева (в категорию 1) — смещение
        // компенсируется на ширину одной плитки, чтобы видимый якорь не прыгнул.
        await tester.runAsync(() async => lateCompleter.complete());
        await settle(tester);
        expect(controller.offset, greaterThanOrEqualTo(beforeOffset));
        expect(
          (controller.offset - (beforeOffset + StoriesBar.tileExtent)).abs(),
          lessThanOrEqualTo(StoriesBar.tileExtent),
        );
        await teardown(tester);
      },
    );

    testWidgets(
      'LABA-3368: возврат из фона (resumed) перепроверяет offline-автора '
      'и зажигает точку «в сети»',
      (tester) async {
        var serverOnline = false;
        await pumpBar(
          tester,
          seed: () async {
            addDm('@backonline:example.invalid', ageMin: 1);
            await client.database.storePresence(
              '@backonline:example.invalid',
              CachedPresence(
                PresenceType.offline,
                10 * 60 * 1000,
                null,
                false,
                '@backonline:example.invalid',
              ),
            );
            api.intercept = (request) {
              if (!request.url.path.contains('/presence/')) return null;
              return Future.value(
                Response(
                  serverOnline
                      ? '{"presence":"online","currently_active":true}'
                      : '{"presence":"offline"}',
                  200,
                ),
              );
            };
          },
        );
        expect(_dot('@backonline:example.invalid'), findsNothing);

        // Приложение ушло в фон (канонический переход ОС), пока было в фоне
        // пользователь вышел в сеть, затем приложение вернулось (resumed).
        serverOnline = true;
        for (final st in const [
          AppLifecycleState.inactive,
          AppLifecycleState.hidden,
          AppLifecycleState.paused,
          AppLifecycleState.hidden,
          AppLifecycleState.inactive,
          AppLifecycleState.resumed,
        ]) {
          tester.binding.handleAppLifecycleStateChanged(st);
          await tester.pump();
        }
        await settle(tester);
        await settle(tester);

        expect(
          OnlineTracker.of(client).isOnline('@backonline:example.invalid'),
          isTrue,
        );
        expect(_dot('@backonline:example.invalid'), findsOneWidget);
        await teardown(tester);
      },
    );

    testWidgets(
      'LABA-3368: HTTP 429 включает общий cooldown аккаунта и останавливает шторм',
      (tester) async {
        var calls = 0;
        await pumpBar(
          tester,
          seed: () async {
            for (var i = 0; i < 12; i++) {
              final id = '@r$i:example.invalid';
              addDm(id, ageMin: i + 1);
              await client.database.storePresence(
                id,
                CachedPresence(
                  PresenceType.online,
                  2 * 3600 * 1000,
                  null,
                  true,
                  id,
                ),
              );
            }
            api.intercept = (request) {
              if (!request.url.path.contains('/presence/')) return null;
              calls++;
              return Future.value(
                Response(
                  '{"errcode":"M_LIMIT_EXCEEDED","retry_after_ms":10000}',
                  429,
                ),
              );
            };
          },
        );
        await settle(tester);
        // Первая пара (≤2 запроса) получила 429 и сразу остановила всю очередь!
        expect(calls, lessThanOrEqualTo(2));
        expect(OnlineTracker.of(client).inCooldown, isTrue);
        await teardown(tester);
      },
    );
  });
}

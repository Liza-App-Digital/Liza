// ledger:RL-chat-list-unread-count-exact
// guard.render:real-widget
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:matrix/matrix.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/config/setting_keys.dart';
import 'package:liza/utils/journey.dart';
import 'package:liza/utils/journey_screens.dart';
import 'package:liza/pages/chat_list/unread_bubble.dart';
import 'package:liza/utils/unread_count_fetch.dart';
import 'package:liza/utils/unread_dot.dart';
import 'package:liza/utils/unseen_messages.dart';

import 'media_qoe_test_support.dart';
import 'test_client.dart';

/// Отдаёт [nextSync] на `/sync`, когда откроют [gate]: запрос уже ушёл, а
/// приложение ещё подключает подписки — как при запуске.
class _GatedSyncApi extends FakeMatrixApi {
  Map<String, dynamic>? nextSync;
  Completer<void>? asked;
  Completer<void>? gate;

  @override
  FutureOr<http.Response> mockIntercept(http.Request request) async {
    if (request.url.path.endsWith('/filter') && request.method == 'POST') {
      return http.Response('{"filter_id":"count-filter"}', 200);
    }
    final next = nextSync;
    if (request.url.path.endsWith('/sync') && next != null) {
      if (asked?.isCompleted == false) asked!.complete();
      await gate?.future;
      return http.Response(jsonEncode(next), 200);
    }
    return super.mockIntercept(request);
  }
}

/// Пилюля в списке чатов показывает настоящее число непрочитанных: 1…99
/// цифрой, больше — «99+», «N+» ниже 99 нет, всё прочитано — пусто
/// (владелец 21.12, LABA-3258). Все проверки — на настоящем `UnreadBubble`.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Client client;
  late Room room;
  late _GatedSyncApi api;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await AppSettings.init(loadWebConfigFile: false);
    UnseenOrderCache.reset();
    UnreadCountFetch.reset();
    UnreadCountFetch.inForeground = () => true;
    api = _GatedSyncApi();
    client = await prepareTestClient(loggedIn: true, httpClient: api);
    client.backgroundSync = false;
    await client.abortSync();
    client.rooms.clear();
    room = Room(
      id: '!count:example.invalid',
      client: client,
      membership: Membership.join,
    );
    client.rooms.add(room);
  });
  tearDown(() async {
    UnreadCountFetch.reset();
    await client.dispose(closeDatabase: true);
  });

  var ts = 1000;
  Event message(
    String id, {
    String type = EventTypes.Message,
    String sender = '@bob:example.invalid',
    Map<String, Object?>? content,
  }) => Event(
    eventId: id,
    type: type,
    senderId: sender,
    originServerTs: DateTime.fromMillisecondsSinceEpoch(ts += 10),
    content: content ?? {'msgtype': 'm.text', 'body': id},
    room: room,
  );

  Future<void> store(List<Event> events) async {
    for (final e in events) {
      await client.database.storeEventUpdate(
        room.id,
        e,
        EventUpdateType.timeline,
        client,
      );
    }
  }

  Future<void> receipt(String id, {int? at}) => client.handleSync(
    SyncUpdate.fromJson({
      'next_batch': 'receipt-$id',
      'rooms': {
        'join': {
          room.id: {
            'unread_notifications': {
              'notification_count': 0,
              'highlight_count': 0,
            },
            'ephemeral': {
              'events': [
                {
                  'type': 'm.receipt',
                  'content': {
                    id: {
                      'm.read.private': {
                        client.userID!: {'ts': at ?? (ts += 10)},
                      },
                    },
                  },
                },
              ],
            },
          },
        },
      },
    }),
  );

  /// Своя квитанция на `$anchor`, после неё [after]; сервер говорит [nc].
  Future<void> seed(
    WidgetTester tester,
    List<Event> after, {
    int nc = 0,
    int hc = 0,
  }) async {
    await tester.runAsync(() async {
      final anchor = message(r'$anchor');
      await store([anchor, ...after]);
      await receipt(anchor.eventId);
      room.lastEvent = after.isEmpty ? anchor : after.last;
      room.notificationCount = nc;
      room.highlightCount = hc;
      await UnseenOrderCache.reconcileRoom(room);
      await Future<void>.delayed(const Duration(milliseconds: 20));
    });
  }

  Finder bubble() => find.descendant(
    of: find.byType(UnreadBubble),
    matching: find.byType(AnimatedContainer),
  );
  double height(WidgetTester tester) => tester.getSize(bubble()).height;
  String? label(WidgetTester tester) {
    final texts = find.descendant(of: bubble(), matching: find.byType(Text));
    if (texts.evaluate().isEmpty) return null;
    return tester.widget<Text>(texts.first).data;
  }

  Future<void> show(WidgetTester tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: UnreadBubble(room: room)),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
  }

  List<Event> messages(int n, [String prefix = 'm']) => [
    for (var i = 0; i < n; i++) message('\$$prefix$i'),
  ];

  // AC:RL-chat-list-unread-count-exact/1 — 1…99 цифрой, без «+».
  // AC:RL-chat-list-unread-count-exact/2 — больше 99 — «99+».
  for (final n in [1, 5, 30, 98, 99, 100, 150]) {
    testWidgets('$n непрочитанных, счётчик сервера 1', (tester) async {
      await seed(tester, messages(n), nc: 1);
      await show(tester);
      expect(height(tester), 20);
      expect(label(tester), n > 99 ? '99+' : '$n');
      expect(find.textContaining('+'), n > 99 ? findsOneWidget : findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  // AC:RL-chat-list-unread-count-exact/3 — всё прочитано: пусто.
  testWidgets('квитанция на последнем: ни цифры, ни точки', (tester) async {
    await seed(tester, const []);
    await show(tester);
    expect(height(tester), 0);
    expect(label(tester), isNull);
  });

  // AC:RL-chat-list-unread-count-exact/18 — прод 22–23.12 (3836): яркая строка
  // с 2/3/10/16 непрочитанными показывала точку. Пересчёт яркой комнаты читает
  // базу без блокировки; в середине записи sync новые события видны в списке
  // ленты, но ещё не в таблице событий — счёт давал 0.
  testWidgets('чтение во время записи sync: яркая строка держит число', (
    tester,
  ) async {
    await tester.runAsync(() async {
      final db = client.database as MatrixSdkDatabase;
      final anchor = message(r'$anchor');
      // Как после перезапуска: старое событие лежит в базе, но не в кэше SDK.
      await db.database!.insert('box_events', {
        'k': '${room.id}|${anchor.eventId}',
        'v': jsonEncode(anchor.toJson()),
      });
      await db.database!.insert('box_timeline_fragments', {
        'k': '${room.id}|',
        'v': jsonEncode([anchor.eventId]),
      });
      await receipt(anchor.eventId);
      final fresh = messages(2);
      final written = Completer<void>();
      final release = Completer<void>();
      final sync = db.transaction(() async {
        await store(fresh);
        written.complete();
        await release.future;
      });
      await written.future;
      room.lastEvent = fresh.last;
      // Не равно числу новых: иначе запасное серверное число скрыло бы сбой.
      room.notificationCount = 7;
      final recount = UnseenOrderCache.reconcileRoom(room);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      release.complete();
      await sync;
      await recount;
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    await show(tester);
    expect(height(tester), 20);
    expect(label(tester), '2');
  });

  /// Старое событие-квитанция лежит в базе, но не в кэше SDK — как после
  /// перезапуска.
  Future<void> storedBeforeRestart(Event anchor) async {
    final db = (client.database as MatrixSdkDatabase).database!;
    await db.insert('box_events', {
      'k': '${room.id}|${anchor.eventId}',
      'v': jsonEncode(anchor.toJson()),
    });
    await db.insert('box_timeline_fragments', {
      'k': '${room.id}|',
      'v': jsonEncode([anchor.eventId]),
    });
    await receipt(anchor.eventId);
  }

  // AC:RL-chat-list-unread-count-exact/21 — SDK отправляет первый /sync до
  // того, как `Matrix` подключит подписки. Пересчёт не ждёт нового сообщения.
  for (final (platform, badge) in [
    ('iOS, macOS, Android: иконка читает ленту на onSync', true),
    ('web: иконки нет', false),
  ]) {
    testWidgets('первый sync после запуска пересчитывает строку, $platform', (
      tester,
    ) async {
      late UnseenProjectionSubscription subscription;
      StreamSubscription<SyncUpdate>? badgeSub;
      UnseenProjectionSubscription.initialHydration = true;
      addTearDown(() => UnseenProjectionSubscription.initialHydration = false);
      await tester.runAsync(() async {
        await storedBeforeRestart(
          message(r'$anchor'),
        ).timeout(const Duration(seconds: 12));
        api
          ..asked = Completer()
          ..gate = Completer()
          ..nextSync = {
            'next_batch': 'after-start',
            'rooms': {
              'join': {
                room.id: {
                  'timeline': {
                    'limited': false,
                    'events': [for (final e in messages(3)) e.toJson()],
                  },
                  'unread_notifications': {
                    'notification_count': 76,
                    'highlight_count': 0,
                  },
                },
              },
            },
          };
        final sync = client.oneShotSync(timeout: Duration.zero);
        await api.asked!.future.timeout(const Duration(seconds: 12));
        subscription = UnseenProjectionSubscription(client);
        if (badge) {
          badgeSub = client.onSync.stream.listen(
            (_) => unawaited(UnseenOrderCache.reconcile(client)),
          );
        }
        await Future<void>.delayed(const Duration(milliseconds: 30));
        api.gate!.complete();
        await sync.timeout(const Duration(seconds: 12));
        await Future<void>.delayed(const Duration(milliseconds: 150));
      });
      await show(tester);
      expect(height(tester), 20);
      expect(label(tester), '3');
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(() async {
        await badgeSub?.cancel();
        subscription.dispose();
      });
    });
  }

  // AC:RL-chat-list-unread-count-exact/19 — точный счёт дал 0 при новых
  // сообщениях (после квитанции только правка), а сервер считает 3: яркая
  // строка показывает серверное число, как до 21.12, а не точку.
  testWidgets('счёт по ленте 0 при счётчике сервера 3: число сервера', (
    tester,
  ) async {
    await seed(tester, [
      message(
        r'$edit',
        content: {
          'msgtype': 'm.text',
          'body': '* правка',
          'm.new_content': {'msgtype': 'm.text', 'body': 'правка'},
          'm.relates_to': {'rel_type': 'm.replace', 'event_id': r'$anchor'},
        },
      ),
    ], nc: 3);
    await show(tester);
    expect(label(tester), '3');
  });

  // AC:RL-chat-list-unread-count-exact/20 — число прошлого непрочитанного не
  // переживает прочтение: после новых сообщений строка не показывает старое.
  testWidgets('после прочтения старое число не возвращается', (tester) async {
    await seed(tester, messages(5));
    await tester.runAsync(() async {
      await receipt(r'$m4');
      await UnseenOrderCache.reconcileRoom(room);
    });
    expect(UnseenOrderCache.countFor(room).count, isNull);
    await show(tester);
    expect(height(tester), 0);
    await tester.runAsync(() async {
      final fresh = message(r'$fresh');
      await store([fresh]);
      room.lastEvent = fresh;
      room.notificationCount = 1;
    });
    // Пока чтение БД ещё не началось, прошлые пять не должны всплыть.
    await show(tester);
    expect(label(tester), '1');
    await tester.runAsync(() => UnseenOrderCache.reconcileRoom(room));
    await show(tester);
    expect(label(tester), '1');
  });

  void muteRoom() {
    client.accountData[EventTypes.PushRules] = BasicEvent(
      type: EventTypes.PushRules,
      content: {
        'global': {
          'override': [
            {
              'rule_id': room.id,
              'default': false,
              'enabled': true,
              'conditions': [
                {'kind': 'event_match', 'key': 'room_id', 'pattern': room.id},
              ],
              'actions': <Object>[],
            },
          ],
        },
      },
    );
    expect(room.pushRuleState, PushRuleState.dontNotify);
  }

  // AC:RL-chat-list-unread-count-exact/4
  testWidgets('заглушённый чат показывает точку, не число', (tester) async {
    muteRoom();
    await seed(tester, messages(5));
    await show(tester);
    expect(height(tester), 14);
    expect(label(tester), isNull);
  });

  // AC:RL-chat-list-unread-count-exact/4 — сервер не уведомляет (m.notice
  // бота, счётчик 0): точка, запроса числа с сервера нет.
  testWidgets('новое без уведомления: точка и ни одного запроса', (
    tester,
  ) async {
    var asked = 0;
    UnreadCountFetch.fetcher = (room, anchor) async {
      asked++;
      return 5;
    };
    await tester.runAsync(() async {
      final last = message(r'$last');
      await store([last]);
      await receipt(r'$far-away', at: 1);
      room.lastEvent = last;
      await UnseenOrderCache.reconcileRoom(room);
      await Future<void>.delayed(const Duration(milliseconds: 20));
    });
    await show(tester);
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 30)),
    );
    await tester.pump();
    expect(height(tester), 14);
    expect(label(tester), isNull);
    expect(asked, 0);
  });

  // AC:RL-chat-list-unread-count-exact/5 — «только упоминания»: все
  // непрочитанные, а не число упоминаний.
  testWidgets('только упоминания показывает все непрочитанные', (tester) async {
    client.accountData[EventTypes.PushRules] = BasicEvent(
      type: EventTypes.PushRules,
      content: {
        'global': {
          'room': [
            {
              'rule_id': room.id,
              'default': false,
              'enabled': true,
              'actions': <Object>[],
            },
          ],
        },
      },
    );
    expect(room.pushRuleState, PushRuleState.mentionsOnly);
    await seed(tester, messages(7), nc: 7, hc: 1);
    await show(tester);
    expect(label(tester), '7');
  });

  // AC:RL-chat-list-unread-count-exact/6 — бот (m.notice) считается
  // сообщением; реакция, правка, смена состояния и свои сообщения — нет.
  testWidgets('реакция и правка не прибавляют, бот прибавляет', (tester) async {
    await seed(tester, [
      message(r'$a'),
      message(r'$bot', content: {'msgtype': 'm.notice', 'body': 'бот'}),
      message(
        r'$react',
        type: EventTypes.Reaction,
        content: {
          'm.relates_to': {
            'rel_type': 'm.annotation',
            'event_id': r'$a',
            'key': '👍',
          },
        },
      ),
      message(
        r'$edit',
        content: {
          'msgtype': 'm.text',
          'body': '* правка',
          'm.new_content': {'msgtype': 'm.text', 'body': 'правка'},
          'm.relates_to': {'rel_type': 'm.replace', 'event_id': r'$a'},
        },
      ),
      message(
        r'$name',
        type: EventTypes.RoomName,
        content: {'name': 'новое имя'},
      ),
      message(r'$mine', sender: client.userID!),
      message(r'$b'),
    ], nc: 1);
    await show(tester);
    expect(label(tester), '3');
  });

  // AC:RL-chat-list-unread-count-exact/7 — счётчик сервера врёт: верим ленте.
  testWidgets('сервер 76 при двух непрочитанных — показываем 2', (
    tester,
  ) async {
    await seed(tester, messages(2), nc: 76);
    await show(tester);
    expect(label(tester), '2');
  });

  group('дочёт с сервера', () {
    /// Квитанции в локальной ленте нет: только последнее событие.
    Future<void> seedRemote(WidgetTester tester, {int nc = 1}) async {
      await tester.runAsync(() async {
        final last = message(r'$last');
        await store([last]);
        // Квитанция старше последнего сообщения, но в локальной ленте её нет
        // (limited-sync стёр ленту).
        await receipt(r'$far-away', at: 1);
        room.lastEvent = last;
        room.notificationCount = nc;
        await UnseenOrderCache.reconcileRoom(room);
        await Future<void>.delayed(const Duration(milliseconds: 20));
      });
    }

    Future<void> settle(WidgetTester tester) async {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 30)),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
    }

    // AC:RL-chat-list-unread-count-exact/8
    for (final (fetched, shown) in [(12, '12'), (100, '99+')]) {
      testWidgets('сервер насчитал $fetched — строка «$shown»', (tester) async {
        final asked = <String>[];
        UnreadCountFetch.fetcher = (room, anchor) async {
          asked.add(anchor);
          return fetched;
        };
        await seedRemote(tester);
        await show(tester);
        await settle(tester);
        expect(asked, [r'$far-away']);
        expect(label(tester), shown);
        await tester.pumpWidget(const SizedBox.shrink());
      });
    }

    // AC:RL-chat-list-unread-count-exact/9 — пока не знаем числа: точка или
    // серверное число яркой строки, никогда не «1+».
    testWidgets('сбой дочёта — число сервера, не «1+»', (tester) async {
      UnreadCountFetch.fetcher = (room, anchor) async => null;
      await seedRemote(tester, nc: 3);
      await show(tester);
      await settle(tester);
      expect(height(tester), 20);
      expect(label(tester), '3');
      expect(find.text('1+'), findsNothing);
    });

    // AC:RL-chat-list-unread-count-exact/10 — не больше двух запросов сразу,
    // в фоне не ходим, detach чистит.
    test('не больше двух запросов одновременно', () async {
      final gate = Completer<int?>();
      var calls = 0;
      UnreadCountFetch.fetcher = (room, anchor) {
        calls++;
        return gate.future;
      };
      final rooms = [
        for (var i = 0; i < 5; i++)
          Room(
            id: '!r$i:example.invalid',
            client: client,
            membership: Membership.join,
          )..notificationCount = 1,
      ];
      for (final r in rooms) {
        UnreadCountFetch.want(r, r'$anchor', '\$last-${r.id}');
      }
      await Future<void>.delayed(Duration.zero);
      expect(UnreadCountFetch.running, 2);
      expect(calls, 2);
      gate.complete(4);
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(calls, 5);
      expect(
        UnreadCountFetch.lookup(
          rooms.last,
          r'$anchor',
          '\$last-${rooms.last.id}',
        ),
        4,
      );
      UnreadCountFetch.detach(client);
      expect(
        UnreadCountFetch.lookup(
          rooms.last,
          r'$anchor',
          '\$last-${rooms.last.id}',
        ),
        isNull,
      );
    });

    // AC:RL-chat-list-unread-count-exact/4
    test('чат заглушили в очереди — запрос не уходит', () async {
      final gate = Completer<int?>();
      final asked = <Room>[];
      UnreadCountFetch.fetcher = (target, anchor) {
        asked.add(target);
        return gate.future;
      };
      for (var i = 0; i < UnreadCountFetch.maxParallel; i++) {
        final busy = Room(
          id: '!busy$i:example.invalid',
          client: client,
          membership: Membership.join,
        )..notificationCount = 1;
        UnreadCountFetch.want(busy, r'$anchor', r'$last');
      }
      room.notificationCount = 1;
      UnreadCountFetch.want(room, r'$anchor', r'$last');
      await Future<void>.delayed(Duration.zero);
      expect(asked, hasLength(UnreadCountFetch.maxParallel));
      muteRoom();
      gate.complete(1);
      await Future<void>.delayed(Duration.zero);
      expect(asked, isNot(contains(room)));
      expect(UnreadCountFetch.running, 0);
    });

    // AC:RL-chat-list-unread-count-exact/10
    test(
      'очередь второго аккаунта продолжает работу после выхода первого',
      () async {
        final other = await prepareTestClient(
          loggedIn: true,
          userId: '@other:example.invalid',
        );
        addTearDown(() => other.dispose(closeDatabase: true));
        final gate = Completer<int?>();
        UnreadCountFetch.fetcher = (target, anchor) => gate.future;
        for (var i = 0; i < UnreadCountFetch.maxParallel; i++) {
          final busy = Room(
            id: '!busy$i:example.invalid',
            client: client,
            membership: Membership.join,
          )..notificationCount = 1;
          UnreadCountFetch.want(busy, r'$anchor', r'$last');
        }
        final pending = Room(
          id: room.id,
          client: other,
          membership: Membership.join,
        )..notificationCount = 1;
        UnreadCountFetch.want(pending, r'$anchor', r'$last');
        await Future<void>.delayed(Duration.zero);
        expect(UnreadCountFetch.running, 2);
        UnreadCountFetch.detach(client);
        gate.complete(7);
        await Future<void>.delayed(Duration.zero);
        expect(UnreadCountFetch.lookup(pending, r'$anchor', r'$last'), 7);
        expect(UnreadCountFetch.lookup(room, r'$anchor', r'$last'), isNull);
      },
    );

    test('в фоне сеть не трогаем', () async {
      var calls = 0;
      UnreadCountFetch.fetcher = (room, anchor) async {
        calls++;
        return 1;
      };
      UnreadCountFetch.inForeground = () => false;
      UnreadCountFetch.want(room, r'$anchor', r'$last');
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(calls, 0);
    });
  });

  // AC:RL-chat-list-unread-count-exact/11 — «N+» в коде клиента не собирается.
  test('в lib нет подписи «1+»', () {
    final hits = [
      for (final f in Directory('lib').listSync(recursive: true))
        if (f is File &&
            f.path.endsWith('.dart') &&
            RegExp(r"""['"]1\+['"]|'\$\w+\+'""").hasMatch(f.readAsStringSync()))
          f.path,
    ];
    expect(hits, isEmpty);
  });

  // AC:RL-chat-list-unread-count-exact/12 — иконка и пуш-контракт на прежнем
  // числе: точное число меняет только подпись.
  testWidgets('число на иконке не берёт точный счёт', (tester) async {
    await seed(tester, messages(5), nc: 2);
    await show(tester);
    final dot = UnreadDotState.of(room);
    expect(dot.exact, 5);
    expect(dot.count, 2);
    expect(label(tester), '5');
  });

  // AC:RL-chat-list-unread-count-exact/13 — датчик unread_count: строка
  // против ленты от той же квитанции.
  test('исход датчика unread_count', () {
    expect(unreadCountOutcome(shown: 5, actual: 5), 'match');
    expect(unreadCountOutcome(shown: 100, actual: 150), 'match');
    expect(unreadCountOutcome(shown: 2, actual: 76), 'mismatch_low');
    expect(unreadCountOutcome(shown: 0, actual: 3), 'mismatch_low');
    expect(unreadCountOutcome(shown: 9, actual: 1), 'mismatch_high');
    expect(unreadCountOutcome(shown: 3, actual: 0), 'mismatch_high');
    expect(unreadCountOutcome(shown: -1, actual: 4), 'dot_pending');
    expect(unreadCountOutcome(shown: 4, actual: -1), 'no_anchor');
    for (final kind in ['match', 'mismatch_low', 'mismatch_high']) {
      expect(Journey.outcomes['unread_count'], contains(kind));
    }
  });

  test('recordUnreadCount пишет числа и молчит, когда сверять нечего', () {
    final sink = RecordingSink();
    Journey.sink = sink;
    Journey.resetForTest();
    addTearDown(() => Journey.sink = null);
    recordUnreadCount(shown: 0, actual: 0);
    recordUnreadCount(shown: -1, actual: 0);
    expect(sink.finishes, isEmpty);
    recordUnreadCount(shown: 2, actual: 7);
    recordUnreadCount(shown: -1, actual: 3);
    final got = sink.finishes.where((e) => e['kind'] == 'unread_count');
    expect(got.map((e) => e['outcome']), ['mismatch_low', 'dot_pending']);
    final first = got.first['metrics'] as Map? ?? got.first;
    expect(first['shown'], 2);
    expect(first['unread_rcpt'], 7);
  });

  // Прод 22.12: чат открылся куском ленты вокруг места чтения, в строке верное
  // «99+» (на сервере 169), в куске 13 — датчик записал расхождение.
  test('AC:RL-chat-list-unread-count-exact/17 — лента без новейших сообщений: '
      'завышение не доказать, занижение видно', () {
    final sink = RecordingSink();
    Journey.sink = sink;
    Journey.resetForTest();
    addTearDown(() => Journey.sink = null);
    recordUnreadCount(shown: 100, actual: 13, reachesNewest: false);
    recordUnreadCount(shown: 100, actual: 13, reachesNewest: true);
    recordUnreadCount(shown: 2, actual: 13, reachesNewest: false);
    recordUnreadCount(shown: 0, actual: 13, reachesNewest: false);
    expect(sink.finishes.map((e) => e['outcome']), [
      'no_anchor',
      'mismatch_high',
      // В куске уже больше, чем в строке: занижение доказано и без хвоста.
      'mismatch_low',
      'mismatch_low',
    ]);
  });
}

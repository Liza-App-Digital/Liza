// ledger:RL-read-marker-stale-retry
// Квитанция, сорванная устаревшим контекстом после await GET-сверки хвоста,
// досылается сама (2026-11-26: «1» в «Жалобах на сообщения» 7 недель, аватарка
// стояла под хвостом, а квитанции на сервере не было). Харнесс — копия
// read_marker_ack_consistency_test.dart (реальные ChatController + ChatEventList).
// ignore_for_file: depend_on_referenced_packages

import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:matrix/matrix.dart';
// ignore: implementation_imports
import 'package:matrix/src/models/timeline_chunk.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/utils/app_badge.dart';
import 'package:liza/config/setting_keys.dart';
import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat/chat.dart';
import 'package:liza/pages/chat/chat_event_list.dart';
import 'package:liza/pages/chat_list/chat_list_item.dart';
import 'package:liza/pages/chat_list/compact_chat_list_column.dart';
import 'package:liza/utils/confirmed_read_state.dart';
import 'package:liza/utils/room_status_extension.dart';
import 'package:liza/utils/screen_lock_state.dart';
import 'package:liza/widgets/matrix.dart' as liza_matrix;
import 'package:liza/widgets/unread_rooms_badge.dart';

import '../../utils/test_client.dart';

class _ReceiptApi extends FakeMatrixApi {
  final requests = <Map<String, dynamic>>[];
  final pending = <Completer<http.Response>>[];
  final tailRequests = <Uri>[];
  List<Map<String, dynamic>> serverTail = [];
  int tailStatus = 200;
  bool immediateReceipt = false;
  Completer<void>? holdTail;
  void Function()? onReceipt;

  @override
  FutureOr<http.Response> mockIntercept(http.Request request) {
    if (request.url.path.endsWith('/messages')) {
      tailRequests.add(request.url);
      final hold = holdTail;
      if (hold != null) {
        return hold.future.then(
          (_) => http.Response(
            jsonEncode({
              'chunk': serverTail,
              'start': 'tail-start',
              'end': 'tail-end',
            }),
            200,
            headers: {'content-type': 'application/json'},
          ),
        );
      }
      return http.Response(
        jsonEncode({
          'chunk': serverTail,
          'start': 'tail-start',
          'end': 'tail-end',
        }),
        tailStatus,
        headers: {'content-type': 'application/json'},
      );
    }
    if (request.url.path.endsWith('/read_markers')) {
      requests.add(jsonDecode(request.body) as Map<String, dynamic>);
      onReceipt?.call();
      final response = Completer<http.Response>();
      pending.add(response);
      if (immediateReceipt) response.complete(http.Response('{}', 200));
      return response.future;
    }
    return super.mockIntercept(request);
  }

  void answer(int index, {int status = 200}) => pending[index].complete(
    http.Response(
      status == 200 ? '{}' : '{"errcode":"M_UNKNOWN","error":"transient"}',
      status,
      headers: {'content-type': 'application/json'},
    ),
  );
}

class _MatrixState extends liza_matrix.MatrixState {
  _MatrixState(this.testClient, this._store);
  final SharedPreferences _store;
  @override
  SharedPreferences get store => _store;
  Client testClient;
  @override
  Client get client => testClient;
}

/// Подменены только тяжёлый запуск и экран. setReadMarker и dispose — реальные.
class _Controller extends ChatController {
  _Controller(this.initialTimeline);
  final Timeline initialTimeline;
  @override
  // ignore: must_call_super
  void initState() {
    sendingClient = widget.room.client;
    inputFocus = FocusNode();
    timeline = initialTimeline;
    readMarkerEventId = r'$before';
    initializeReadMarkerTracking();
  }

  @override
  Widget build(BuildContext context) =>
      SizedBox(height: 300, child: ChatEventList(controller: this));

  // История не относится к read-marker контракту; все события fixture уже тут.
  @override
  void requestHistory([dynamic _]) {}
}

class _Host extends ChatPageWithRoom {
  const _Host({
    required super.key,
    required super.room,
    required this.timeline,
  });
  final Timeline timeline;
  @override
  // ignore: no_logic_in_create_state
  ChatController createState() => _Controller(timeline);
}

Event _message(Room room, String id, int ts) => Event(
  eventId: id,
  senderId: '@bob:example.invalid',
  originServerTs: DateTime.fromMillisecondsSinceEpoch(ts),
  type: EventTypes.Message,
  content: {'msgtype': 'm.text', 'body': id},
  room: room,
);

void main() {
  late Client client;
  late _ReceiptApi api;
  late Room room;
  late Timeline timeline;
  late GlobalKey<ChatController> key;
  late List<MethodCall> badgeCalls;
  late _MatrixState matrixState;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await AppSettings.init(loadWebConfigFile: false);
    api = _ReceiptApi();
    client = await prepareTestClient(loggedIn: true, httpClient: api);
    client.backgroundSync = false;
    await client.abortSync();
    client.rooms.clear();
    matrixState = _MatrixState(client, await SharedPreferences.getInstance());
    AppBadge.bindPrimary(matrixState, () => client);
    room = Room(
      id: '!ack:example.invalid',
      client: client,
      membership: Membership.join,
    );
    room.notificationCount = 2;
    room.highlightCount = 1;
    room.setState(
      Event(
        eventId: r'$name',
        senderId: '@bob:example.invalid',
        stateKey: '',
        originServerTs: DateTime.fromMillisecondsSinceEpoch(1),
        type: EventTypes.RoomName,
        content: {'name': 'ACK чат'},
        room: room,
      ),
    );
    room.setState(
      Event(
        eventId: r'$bob-member',
        senderId: '@bob:example.invalid',
        stateKey: '@bob:example.invalid',
        originServerTs: DateTime.fromMillisecondsSinceEpoch(1),
        type: EventTypes.RoomMember,
        content: {'membership': 'join', 'displayname': 'Боб'},
        room: room,
      ),
    );
    client.rooms.add(room);
    final a = _message(room, r'$a', 2000);
    final before = _message(room, r'$before', 1000);
    room.lastEvent = a;
    key = GlobalKey<ChatController>();
    timeline = Timeline(
      room: room,
      chunk: TimelineChunk(events: [a, before], nextBatch: ''),
      onUpdate: () => key.currentState?.updateView(),
    );
    badgeCalls = [];
    ScreenLockState.reset();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('flutter_new_badger'), (
          call,
        ) async {
          badgeCalls.add(call);
          return null;
        });
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('com.prodamus.laba.liza/apns'),
          (_) async => true,
        );
  });

  tearDown(() async {
    AppBadge.unbindPrimary(matrixState);
    for (final pending in api.pending) {
      if (!pending.isCompleted) pending.complete(http.Response('{}', 200));
    }
    await client.dispose(closeDatabase: true);
  });

  Future<void> mount(
    WidgetTester tester, {
    AppLifecycleState lifecycle = AppLifecycleState.resumed,
    bool offstage = false,
    bool zeroViewport = false,
  }) async {
    tester.binding.handleAppLifecycleStateChanged(lifecycle);
    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('ru'),
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        home: Provider<liza_matrix.MatrixState>.value(
          value: matrixState,
          child: Scaffold(
            body: Column(
              children: [
                Offstage(
                  offstage: offstage,
                  child: SizedBox(
                    height: zeroViewport ? 0 : null,
                    child: _Host(key: key, room: room, timeline: timeline),
                  ),
                ),
                UnreadRoomsBadge(filter: (_) => true),
                ChatListItem(room, onTap: () {}),
                SizedBox(
                  height: 140,
                  width: 72,
                  child: CompactChatListColumn(
                    rooms: [room],
                    activeChat: null,
                    filterActive: false,
                    onTap: (_) {},
                    onContextAction: (_, _) {},
                    onExpand: () {},
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> flush(WidgetTester tester) async {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 20)),
    );
    for (var i = 0; i < 10; i++) {
      await tester.pump();
    }
  }

  Future<void> finishRequests(WidgetTester tester) async {
    // Paused binding не строит даже teardown-кадр; чтение в cleanup запрещено.
    ScreenLockState.update(true);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpWidget(const SizedBox.shrink());
    for (var index = 0; index < api.pending.length; index++) {
      if (!api.pending[index].isCompleted) api.answer(index);
    }
    await flush(tester);
    await tester.pump(const Duration(milliseconds: 10));
    await flush(tester);
  }

  Future<void> sync(
    WidgetTester tester,
    Map<String, Object?> roomUpdate,
    String batch,
  ) async {
    await tester.runAsync(
      () => client.handleSync(
        SyncUpdate.fromJson({
          'next_batch': batch,
          'rooms': {
            'join': {room.id: roomUpdate},
          },
        }),
      ),
    );
    await flush(tester);
  }

  /// Счётчик после отката сервера приходит count-only sync → покрытие
  /// неизвестно → full-квитанция сначала идёт GET-сверкой хвоста; её держим.
  /// Счётчик после отката сервера приходит count-only sync в открытый чат →
  /// покрытие неизвестно → единственный триггер (_onReadRevision) шлёт full,
  /// которая сначала идёт GET-сверкой хвоста; её держим.
  Future<ChatController> stallOnTailCheck(WidgetTester tester) async {
    RoomStatusExtension.resetOptimisticOwnReads();
    room.notificationCount = 1;
    room.highlightCount = 0;
    await mount(tester);
    api.serverTail = [
      {
        'type': 'm.room.message',
        'sender': '@bob:example.invalid',
        'event_id': r'$a',
        'origin_server_ts': 2000,
        'room_id': room.id,
        'content': {'msgtype': 'm.text', 'body': r'$a'},
      },
    ];
    api.holdTail = Completer<void>();
    api.immediateReceipt = true;
    await sync(tester, {
      'unread_notifications': {'notification_count': 1, 'highlight_count': 0},
    }, 'c1');
    expect(
      ConfirmedReadState.forClient(client).hasUnknownCoverage(room),
      isTrue,
    );
    expect(api.tailRequests, hasLength(1));
    expect(api.requests, isEmpty);
    return key.currentState!;
  }

  Future<void> releaseTail(WidgetTester tester) async {
    api.holdTail!.complete();
    await flush(tester);
    await flush(tester);
  }

  List<String> skipLogs() => Logs().outputEvents
      .map((e) => e.title)
      .where((t) => t.startsWith('[read-marker] skip'))
      .toList();

  testWidgets('AC:RL-read-marker-stale-retry/1 AC:RL-read-marker-stale-retry/4 '
      'AC:RL-read-marker-stale-retry/5 контекст устарел за время GET-сверки → '
      'аватарка откатывается, через backoff квитанция уходит сама, GET один', (
    tester,
  ) async {
    final c = await stallOnTailCheck(tester);
    // Аватарка поднята оптимистично ещё до сети.
    expect(room.optimisticOwnReadTs, 2000);
    // Пока шёл GET, лента перезагрузилась (новый объект Timeline с тем же
    // содержимым) — снимок контекста попытки устарел.
    c.timeline = Timeline(
      room: room,
      chunk: TimelineChunk(events: [...timeline.events], nextBatch: ''),
      onUpdate: () => key.currentState?.updateView(),
    );
    await releaseTail(tester);
    expect(api.requests, isEmpty, reason: 'устаревший контекст не шлёт');
    expect(
      room.optimisticOwnReadTs,
      isNull,
      reason: 'квитанция не ушла — аватарка не должна стоять под хвостом',
    );
    // Без единого действия пользователя: ни прокрутки, ни новых событий.
    await tester.pump(const Duration(milliseconds: 1100));
    await flush(tester);
    expect(api.requests, hasLength(1), reason: 'повтор по backoff 1 с');
    expect(api.requests.single['m.read'], r'$a');
    expect(api.requests.single['m.fully_read'], r'$a');
    expect(api.tailRequests, hasLength(1), reason: 'GET-сверка не повторяется');
    expect(room.optimisticOwnReadTs, 2000);
    await tester.pump(const Duration(seconds: 12));
    await flush(tester);
    expect(api.requests, hasLength(1), reason: 'без шторма после ACK');
    await finishRequests(tester);
  });

  testWidgets(
    'AC:RL-read-marker-stale-retry/2 окно без фокуса за время GET → повтора '
    'нет, полная квитанция уходит только после resumed',
    (tester) async {
      final c = await stallOnTailCheck(tester);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await releaseTail(tester);
      await tester.pump(const Duration(seconds: 15));
      await flush(tester);
      expect(api.requests, isEmpty, reason: 'без фокуса full не шлём');
      expect(room.optimisticOwnReadTs, isNull);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      c.didChangeAppLifecycleState(AppLifecycleState.resumed);
      await flush(tester);
      expect(api.requests, hasLength(1));
      expect(api.requests.single['m.read'], r'$a');
      await finishRequests(tester);
    },
  );

  testWidgets(
    'AC:RL-read-marker-stale-retry/3 тихий выход пишет причину и комнату в '
    'liza.log, повтор той же причины подавлен',
    (tester) async {
      Logs().outputEvents.clear();
      final c = await stallOnTailCheck(tester);
      c.timeline = Timeline(
        room: room,
        chunk: TimelineChunk(events: [...timeline.events], nextBatch: ''),
        onUpdate: () => key.currentState?.updateView(),
      );
      await releaseTail(tester);
      final logs = skipLogs();
      expect(logs, hasLength(1));
      expect(logs.single, contains('reason=after-tail-check-stale'));
      expect(logs.single, contains('kind=full'));
      expect(logs.single, contains('room=${room.id}'));
      // Пока ждёт повтор, новые намерения выходят по одной причине —
      // в лог попадает одна строка, а не по строке на каждый вызов.
      c.setReadMarker();
      await flush(tester);
      c.setReadMarker();
      await flush(tester);
      expect(
        skipLogs().where((l) => l.contains('reason=retry-pending')),
        hasLength(1),
      );
      await tester.pump(const Duration(milliseconds: 1100));
      await flush(tester);
      await finishRequests(tester);
    },
  );
}

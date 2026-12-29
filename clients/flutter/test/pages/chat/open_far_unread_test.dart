// ledger:RL-read-receipt-viewport-based
// ledger:RL-read-receipt-invisible-tail
// ignore_for_file: depend_on_referenced_packages
//
// Лена, «Laba RILA», 17.12.2026: место чтения дальше загруженной ленты. Чат
// открывается на первом непрочитанном и читается по мере прокрутки. Здесь —
// настоящие `_tryLoadTimeline`, `Timeline` SDK и `ChatEventList`; сервер
// подменён хронологической лентой с токенами `/context` и `/messages`.

import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:matrix/matrix.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/config/setting_keys.dart';
import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat/chat.dart';
import 'package:liza/pages/chat/chat_event_list.dart';
import 'package:liza/utils/app_badge.dart';
import 'package:liza/utils/call_link.dart';
import 'package:liza/utils/chat_scroll_geometry.dart';
import 'package:liza/utils/journey.dart';
import 'package:liza/utils/read_receipt_outbox.dart';
import 'package:liza/utils/screen_lock_state.dart';
import 'package:liza/utils/unread_dot.dart';
import 'package:liza/widgets/matrix.dart' as liza_matrix;

import '../../utils/media_qoe_test_support.dart';
import '../../utils/test_client.dart';

const _bob = '@bob:example.invalid';
const _height = 600.0;

/// Что делает `/context` вокруг места чтения.
enum _Context { ok, notFound, serverError, offline, hangs }

class _ServerApi extends FakeMatrixApi {
  /// Лента комнаты от старых к новым. Токен `t5` стоит перед событием 5.
  List<Map<String, Object?>> log = [];
  _Context context = _Context.ok;
  bool futureFails = false;

  /// Пока не завершён, ответ о более новых событиях не приходит.
  Completer<void>? futureGate;
  // ledger:RL-call-link-server-source AC:RL-call-link-server-source/6
  Completer<void>? callGate;
  int callChecks = 0;
  int contextRequests = 0;
  int futureRequests = 0;
  final receipts = <String>[];

  /// Вызывается один раз, когда сервер ответил «будущего нет».
  void Function()? onExhausted;

  http.Response _json(Object body, [int status = 200]) => http.Response(
    jsonEncode(body),
    status,
    headers: {'content-type': 'application/json'},
  );

  @override
  FutureOr<http.Response> mockIntercept(http.Request request) {
    final gate = futureGate;
    return gate != null && request.url.queryParameters['dir'] == 'f'
        ? gate.future.then((_) => _answer(request))
        : _answer(request);
  }

  FutureOr<http.Response> _answer(http.Request request) {
    final path = Uri.decodeFull(request.url.path);
    if (path.endsWith('/state/io.element.call_link') ||
        path.endsWith('/state/io.element.call_link/')) {
      callChecks++;
      final response = _json({'url': 'https://meet.example'});
      return callGate?.future.then((_) => response) ?? response;
    }
    if (path.endsWith('/read_markers')) {
      final body = jsonDecode(request.body) as Map<String, dynamic>;
      receipts.add(body['m.fully_read'] as String);
      return _json({});
    }
    if (path.contains('/context/')) {
      contextRequests++;
      switch (context) {
        case _Context.notFound:
          return _json({'errcode': 'M_NOT_FOUND', 'error': 'no event'}, 404);
        case _Context.serverError:
          return _json({'errcode': 'M_UNKNOWN', 'error': 'boom'}, 500);
        case _Context.offline:
          throw http.ClientException('offline');
        case _Context.hangs:
          return Completer<http.Response>().future;
        case _Context.ok:
      }
      final at = log.indexWhere((e) => e['event_id'] == path.split('/').last);
      if (at == -1) return _json({'errcode': 'M_NOT_FOUND', 'error': ''}, 404);
      final from = (at - 15).clamp(0, at);
      final to = (at + 15).clamp(at, log.length - 1);
      return _json({
        'start': 't$from',
        'end': 't${to + 1}',
        'event': log[at],
        'events_before': log.sublist(from, at).reversed.toList(),
        'events_after': log.sublist(at + 1, to + 1),
        'state': <Object>[],
      });
    }
    if (path.endsWith('/messages')) {
      final query = request.url.queryParameters;
      final token = query['from']!;
      // Начало комнаты: в настоящей ленте дальше `m.room.create` не просят.
      if (token.isEmpty) return _json({'chunk': <Object>[], 'start': ''});
      final at = int.parse(token.substring(1));
      final limit = int.parse(query['limit']!);
      if (query['dir'] == 'f') {
        futureRequests++;
        if (futureFails) throw http.ClientException('offline');
        final to = (at + limit).clamp(at, log.length);
        // Synapse: будущего нет — пустой chunk без `end`.
        if (to == at) {
          onExhausted?.call();
          onExhausted = null;
          return _json({'chunk': <Object>[], 'start': token});
        }
        return _json({
          'chunk': log.sublist(at, to),
          'start': token,
          'end': 't$to',
        });
      }
      final from = (at - limit).clamp(0, at);
      return _json({
        'chunk': log.sublist(from, at).reversed.toList(),
        'start': token,
        if (from > 0) 'end': 't$from',
      });
    }
    return super.mockIntercept(request);
  }
}

class _MatrixState extends liza_matrix.MatrixState {
  _MatrixState(this.client, this.store);
  @override
  final Client client;
  @override
  final SharedPreferences store;
}

/// Подменён только тяжёлый запуск экрана.
class _Controller extends ChatController {
  @override
  // ignore: must_call_super
  void initState() {
    sendingClient = widget.room.client;
    inputFocus = FocusNode();
    initializeReadMarkerTracking();
    openTimelineForTest();
  }

  @override
  Widget build(BuildContext context) => SizedBox(
    height: _height,
    child: FutureBuilder(
      future: loadTimelineFuture,
      builder: (_, _) => ChatEventList(controller: this),
    ),
  );
}

class _Host extends ChatPageWithRoom {
  const _Host({required super.key, required super.room, super.eventId});
  @override
  ChatController createState() => _Controller();
}

void main() {
  late Client client;
  late RecordingSink sink;
  late _ServerApi api;
  late Room room;
  late GlobalKey<ChatController> key;
  late _MatrixState matrixState;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await AppSettings.init(loadWebConfigFile: false);
    sink = RecordingSink();
    Journey.sink = sink;
    Journey.resetForTest();
    api = _ServerApi();
    client = await prepareTestClient(loggedIn: true, httpClient: api);
    client.backgroundSync = false;
    await client.abortSync();
    client.rooms.clear();
    matrixState = _MatrixState(client, await SharedPreferences.getInstance());
    AppBadge.bindPrimary(matrixState, () => client);
    room = Room(
      id: '!far:example.invalid',
      client: client,
      membership: Membership.join,
    );
    room.setState(
      Event(
        eventId: r'$bob-member',
        senderId: _bob,
        stateKey: _bob,
        originServerTs: DateTime.fromMillisecondsSinceEpoch(1),
        type: EventTypes.RoomMember,
        content: {'membership': 'join', 'displayname': 'Боб'},
        room: room,
      ),
    );
    client.rooms.add(room);
    key = GlobalKey<ChatController>();
    ScreenLockState.reset();
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      const MethodChannel('flutter_new_badger'),
      (_) async => null,
    );
    messenger.setMockMethodCallHandler(
      const MethodChannel('com.prodamus.laba.liza/apns'),
      (_) async => true,
    );
  });

  tearDown(() async {
    JourneyUnreadDot.resetForTest();
    Journey.sink = null;
    Journey.clock = () => DateTime.now().millisecondsSinceEpoch;
    ReadReceiptOutbox.instance.reset();
    AppBadge.unbindPrimary(matrixState);
    // После проваленного теста лента ещё смонтирована, и закрытие базы ждёт её.
    await client
        .dispose(closeDatabase: true)
        .timeout(const Duration(seconds: 5), onTimeout: () {});
  });

  Map<String, Object?> message(
    String id,
    int ts, {
    bool imported = false,
    String sender = _bob,
    String? thread,
  }) => {
    'event_id': id,
    'type': 'm.room.message',
    'sender': sender,
    'room_id': room.id,
    'origin_server_ts': ts,
    'content': {
      'msgtype': 'm.text',
      'body': 'текст $id',
      if (thread != null)
        'm.relates_to': {'rel_type': 'm.thread', 'event_id': thread},
      if (imported)
        'ru.liza.history_import': {
          'operation_id': 'op-1',
          'kind': 'event',
          'mode': 'timeline',
        },
    },
  };

  /// Прочитано `$r20`, дальше [unread] непрочитанных `$u1…`.
  List<Map<String, Object?>> readThenUnread(int unread) => [
    for (var i = 1; i <= 20; i++) message('\$r$i', i * 1000),
    for (var i = 1; i <= unread; i++) message('\$u$i', (20 + i) * 1000),
  ];

  void readAt(String eventId) {
    room.roomAccountData['m.fully_read'] = BasicEvent(
      type: 'm.fully_read',
      content: {'event_id': eventId},
    );
  }

  /// База и запросы идут вне FakeAsync: чередуем их с кадрами, пока лента,
  /// прокрутка и квитанции не перестанут меняться [quiet] кадров подряд.
  Future<void> settle(WidgetTester tester, {int quiet = 25}) async {
    Object? before;
    for (var i = 0, still = 0; still < quiet; i++) {
      if (i > 5000) fail('экран не успокаивается');
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 1)),
      );
      await tester.pump(const Duration(milliseconds: 20));
      final state = key.currentState;
      final timeline = state?.timeline;
      final scroll = state?.scrollController;
      final now = (
        timeline,
        timeline?.events.length,
        timeline?.isRequestingFuture,
        timeline?.isRequestingHistory,
        scroll?.hasClients == true ? scroll!.position.pixels : null,
        api.receipts.length,
        api.contextRequests,
        api.futureRequests,
        room.prev_batch,
      );
      still = now == before ? still + 1 : 0;
      before = now;
    }
  }

  Future<void> show(WidgetTester tester, {String? eventId}) async {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('ru'),
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        home: Provider<liza_matrix.MatrixState>.value(
          value: matrixState,
          child: Scaffold(
            body: Align(
              alignment: Alignment.topCenter,
              child: _Host(key: key, room: room, eventId: eventId),
            ),
          ),
        ),
      ),
    );
  }

  /// Устройство знает последние 30 событий, остальное — на сервере.
  Future<void> open(
    WidgetTester tester,
    List<Map<String, Object?>> log, {
    required int unread,
    String? eventId,
    bool wait = true,
  }) async {
    api.log = log;
    final cached = log.length > 30 ? log.length - 30 : 0;
    room.prev_batch = 't$cached';
    room.notificationCount = unread;
    await tester.runAsync(() async {
      await client.database.storeRoomUpdate(
        room.id,
        JoinedRoomUpdate(timeline: TimelineUpdate(prevBatch: 't$cached')),
        null,
        client,
      );
      for (final raw in log.skip(cached)) {
        await client.database.storeEventUpdate(
          room.id,
          Event.fromJson(raw, room)..status = EventStatus.synced,
          EventUpdateType.timeline,
          client,
        );
      }
    });
    room.lastEvent = Event.fromJson(log.last, room)
      ..status = EventStatus.synced;
    await show(tester, eventId: eventId);
    if (wait) await settle(tester);
  }

  Future<void> close(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await settle(tester);
    await tester.pump(const Duration(seconds: 40));
  }

  ChatController controller() => key.currentState!;

  void expectDividerAbove(WidgetTester tester, String readRow, String next) {
    final divider = find.text('Непрочитанное');
    expect(divider, findsOneWidget);
    final y = tester.getCenter(divider).dy;
    expect(y, inInclusiveRange(0, _height));
    expect(tester.getTopLeft(find.text('текст $readRow')).dy, lessThan(y));
    expect(tester.getTopLeft(find.text('текст $next')).dy, greaterThan(y));
  }

  /// Листает вниз, как человек, пока лента не станет живой и не упрётся в низ.
  Future<void> scrollToLiveBottom(WidgetTester tester) async {
    for (var i = 0; i < 400; i++) {
      final position = controller().scrollController.position;
      if (controller().timeline!.allowNewEvent && position.pixels <= 0) return;
      await tester.drag(find.byType(ChatEventList), const Offset(0, -450));
      await settle(tester);
    }
    fail('низ живой ленты не достигнут');
  }

  Iterable<Map<String, Object>> records(String kind) =>
      sink.finishes.where((e) => e['kind'] == kind);

  int order(String id) => api.log.indexWhere((e) => e['event_id'] == id);

  for (final n in [130, 300]) {
    testWidgets('AC:RL-read-receipt-viewport-based/23 $n непрочитанных, открыл '
        'и не листал: отсечка на экране, прочитано только увиденное', (
      tester,
    ) async {
      readAt(r'$r20');
      final gate = api.callGate = Completer<void>();
      await open(tester, readThenUnread(n), unread: n);
      expect(api.callChecks, 1);
      expectDividerAbove(tester, r'$r20', r'$u1');
      expect(CallLink.urlOf(controller().room), isNull);
      gate.complete();
      await settle(tester);
      expect(CallLink.urlOf(controller().room), 'https://meet.example');

      expectDividerAbove(tester, r'$r20', r'$u1');
      // AC:RL-etalon-unread-dot/31
      expect(records('unread_jump').single['mode'], 'fragment');
      expect(controller().timeline!.allowNewEvent, isFalse);
      expect(controller().scrollUpBannerEventId, isNull);
      expect(api.receipts, isNotEmpty, reason: 'увиденное обязано читаться');
      expect(
        order(api.receipts.last),
        inInclusiveRange(order(r'$u1'), order(r'$u15')),
      );
      expect(room.notificationCount, n);
      await close(tester);
    });
  }

  testWidgets('AC:RL-read-receipt-viewport-based/24 долистал до низа — '
      'квитанция на последнем событии, и ни разу дальше увиденного', (
    tester,
  ) async {
    readAt(r'$r20');
    await open(tester, readThenUnread(300), unread: 300);
    // Каждая квитанция — не новее того, что было на экране в тот момент.
    var checked = 0;
    for (var i = 0; i < 400; i++) {
      final position = controller().scrollController.position;
      if (controller().timeline!.allowNewEvent && position.pixels <= 0) break;
      await tester.drag(find.byType(ChatEventList), const Offset(0, -450));
      await settle(tester);
      final geometry = collectTagGeometry(controller().scrollController)!;
      final newestOnScreen = geometry.tags
          .where((t) => t.rect.bottom > 0 && t.rect.top < _height)
          .map((t) => order(t.eventId))
          .reduce((a, b) => a > b ? a : b);
      for (final id in api.receipts.skip(checked)) {
        expect(order(id), lessThanOrEqualTo(newestOnScreen));
      }
      checked = api.receipts.length;
    }
    await settle(tester);

    expect(controller().timeline!.allowNewEvent, isTrue);
    expect(api.receipts.last, r'$u300');
    final positions = api.receipts.map(order).toList();
    expect(positions, orderedEquals([...positions]..sort()));
    // Догрузка не теряет и не повторяет сообщения.
    final ids = controller().timeline!.events.map((e) => e.eventId).toList();
    expect(ids.toSet(), hasLength(ids.length));
    expect(ids, containsAll([for (var i = 1; i <= 300; i++) '\$u$i']));
    await close(tester);
  });

  testWidgets('AC:RL-read-receipt-viewport-based/25 открыл и нажал «вниз» — '
      'квитанция на последнем событии', (tester) async {
    readAt(r'$r20');
    await open(tester, readThenUnread(300), unread: 300);
    expect(controller().showScrollDownButton, isTrue);

    controller().scrollDown();
    await settle(tester);

    expect(controller().timeline!.allowNewEvent, isTrue);
    expect(controller().scrollController.position.pixels, 0);
    expect(api.receipts.last, r'$u300');
    await close(tester);
  });

  testWidgets('AC:RL-read-receipt-viewport-based/26 пролистал часть и вышел — '
      'при возврате отсечка на новом месте', (tester) async {
    readAt(r'$r20');
    await open(tester, readThenUnread(300), unread: 300);
    final first = order(api.receipts.last);
    for (var i = 0; i < 3; i++) {
      await tester.drag(find.byType(ChatEventList), const Offset(0, -450));
      await settle(tester);
    }
    final stopped = api.receipts.last;
    expect(order(stopped), greaterThan(first + 10));
    expect(order(stopped), lessThan(order(r'$u300')));
    await close(tester);

    readAt(stopped);
    key = GlobalKey<ChatController>();
    await show(tester);
    await settle(tester);
    final next = api.log[order(stopped) + 1]['event_id'] as String;
    expectDividerAbove(tester, stopped, next);
    await close(tester);
  });

  for (final (where, root) in [
    ('вне загруженной ленты', r'$r3'),
    ('среди непрочитанного', r'$u290'),
  ]) {
    testWidgets(
      'AC:RL-read-receipt-viewport-based/23 последнее событие — ответ '
      'в треде, корень $where: открыт на первом непрочитанном',
      (tester) async {
        readAt(r'$r20');
        await open(tester, [
          ...readThenUnread(300),
          message(r'$reply', 900000, thread: root),
        ], unread: 301);
        expectDividerAbove(tester, r'$r20', r'$u1');
        expect(controller().scrollUpBannerEventId, isNull);
        expect(order(api.receipts.last), lessThan(order(r'$u20')));
        await close(tester);
      },
    );
  }

  testWidgets('непрочитан только ответ в треде: открыт на его корне', (
    tester,
  ) async {
    readAt(r'$u20');
    await open(tester, [
      ...readThenUnread(20),
      message(r'$reply', 900000, thread: r'$u5'),
    ], unread: 1);
    expect(controller().readMarkerEventId, r'$u5');
    expect(controller().scrollUpBannerEventId, isNull);
    await close(tester);
  });

  List<Map<String, Object?>> withImport({required int live}) => [
    for (var i = 1; i <= 20; i++) message('\$r$i', 100000000 + i * 1000),
    for (var i = 1; i <= 200; i++) message('\$i$i', i * 1000, imported: true),
    for (var i = 1; i <= live; i++) message('\$u$i', 200000000 + i * 1000),
  ];

  testWidgets('AC:RL-read-receipt-viewport-based/27 живое → импорт 200 → '
      'живое 20: отсечка над первым живым, низ прочитан целиком', (
    tester,
  ) async {
    readAt(r'$r20');
    await open(tester, withImport(live: 20), unread: 20);

    expectDividerAbove(tester, r'$i200', r'$u1');
    // AC:RL-etalon-unread-dot/31
    expect(records('unread_jump').single['mode'], 'import');
    expect(api.contextRequests, 0, reason: 'кусок не нужен');
    expect(order(api.receipts.last), lessThan(order(r'$u20')));
    await scrollToLiveBottom(tester);
    await settle(tester);
    expect(api.receipts.last, r'$u20');
    await close(tester);
  });

  testWidgets('AC:RL-read-receipt-viewport-based/27 живое → импорт 200 → '
      'живое 5: всё на экране — прочитано целиком, без полосы', (tester) async {
    readAt(r'$r20');
    await open(tester, withImport(live: 5), unread: 5);

    expect(api.contextRequests, 0, reason: 'кусок не нужен');
    expect(controller().scrollUpBannerEventId, isNull);
    expect(api.receipts.last, r'$u5');
    await close(tester);
  });

  for (final failure in _Context.values.where((c) => c != _Context.ok)) {
    testWidgets('AC:RL-read-receipt-viewport-based/28 '
        'AC:RL-read-receipt-viewport-based/30 кусок не загрузился '
        '(${failure.name}): полоса, лента внизу, чтение не заблокировано', (
      tester,
    ) async {
      api.context = failure;
      readAt(r'$r20');
      await open(tester, readThenUnread(300), unread: 300);
      await settle(tester);
      await tester.pump(const Duration(seconds: 9));
      await settle(tester);

      expect(controller().scrollUpBannerEventId, r'$r20');
      expect(controller().timeline!.allowNewEvent, isTrue);
      expect(api.contextRequests, 1, reason: 'без серии повторов');
      // AC:RL-etalon-unread-dot/31
      expect(records('unread_jump').single['mode'], 'fallback');
      expect(api.receipts.last, r'$u300');
      await close(tester);
    });
  }

  testWidgets('нажал «вниз», пока кусок грузится: остаётся внизу и читает', (
    tester,
  ) async {
    api.context = _Context.hangs;
    readAt(r'$r20');
    await open(tester, readThenUnread(300), unread: 300, wait: false);
    while (api.contextRequests == 0) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 5)),
      );
      await tester.pump(const Duration(milliseconds: 1));
    }
    expect(api.receipts, isEmpty);
    controller().scrollDown();
    await settle(tester);

    expect(api.receipts.last, r'$u300');
    expect(controller().scrollUpBannerEventId, isNull);
    expect(controller().timeline!.allowNewEvent, isTrue);
    await close(tester);
  });

  testWidgets('вышел из чата, пока кусок грузится: без ошибок и квитанций', (
    tester,
  ) async {
    api.context = _Context.hangs;
    readAt(r'$r20');
    await open(tester, readThenUnread(300), unread: 300, wait: false);
    while (api.contextRequests == 0) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 5)),
      );
      await tester.pump(const Duration(milliseconds: 1));
    }
    await close(tester);
    expect(tester.takeException(), isNull);
    expect(api.receipts, isEmpty);
  });

  for (final (how, leave) in <(String, Future<void> Function())>[
    ('«вниз»', () async => controller().scrollDown()),
    ('переход к сообщению', () => controller().scrollToEventId(r'$u200')),
  ]) {
    testWidgets('ушёл из куска ($how): старая лента отписана от sync', (
      tester,
    ) async {
      readAt(r'$r20');
      await open(tester, readThenUnread(300), unread: 300);
      final old = controller().timeline!;
      unawaited(leave());
      await settle(tester);
      expect(controller().timeline, isNot(same(old)));

      old.allowNewEvent = true;
      final before = old.events.length;
      await tester.runAsync(() async {
        client.onTimelineEvent.add(
          Event.fromJson(message(r'$fresh', 999000), room)
            ..status = EventStatus.synced,
        );
      });
      await settle(tester);
      expect(old.events, hasLength(before));
      await close(tester);
    });
  }

  testWidgets('в куске пролистал вверх, к прочитанному: место чтения назад '
      'не уходит', (tester) async {
    readAt(r'$r20');
    await open(tester, readThenUnread(300), unread: 300);
    for (var i = 0; i < 3; i++) {
      await tester.drag(find.byType(ChatEventList), const Offset(0, 450));
      await settle(tester);
    }
    final sent = api.receipts.map(order).toList();
    expect(sent, [...sent]..sort());
    expect(sent.first, greaterThanOrEqualTo(order(r'$r20')));
    await close(tester);
  });

  testWidgets('AC:RL-read-receipt-viewport-based/29 открыт по ссылке на старое '
      'сообщение: ни прокрутка, ни «Загрузить ещё» ничего не читают', (
    tester,
  ) async {
    readAt(r'$r20');
    final gate = api.callGate = Completer<void>();
    await open(tester, readThenUnread(300), unread: 300, eventId: r'$u100');
    expect(api.callChecks, 1);
    expect(controller().timeline!.allowNewEvent, isFalse);
    expect(CallLink.urlOf(controller().room), isNull);
    gate.complete();
    await settle(tester);
    expect(CallLink.urlOf(controller().room), 'https://meet.example');
    expect(controller().timeline!.allowNewEvent, isFalse);
    await tester.drag(find.byType(ChatEventList), const Offset(0, -300));
    await settle(tester);
    expect(api.futureRequests, 0, reason: 'по ссылке догружает только кнопка');
    controller().requestFuture();
    await settle(tester);
    expect(api.futureRequests, 1);
    expect(api.receipts, isEmpty);

    controller().scrollDown();
    await settle(tester);
    expect(api.receipts.last, r'$u300');
    await close(tester);
  });

  testWidgets(
    'AC:RL-etalon-unread-dot/30 долистал до низа, а полоса от ссылки держит '
    'квитанцию: на выходе read_blocked с gate=banner',
    (tester) async {
      var now = 1000000;
      Journey.clock = () => now;
      JourneyUnreadDot.reportsFor = (_) => true;
      readAt(r'$r20');
      await open(tester, readThenUnread(130), unread: 130);
      controller().showScrollUpBanner(r'$r1', fromLink: true);
      await scrollToLiveBottom(tester);
      now += 5000;
      expect(api.receipts.last, isNot(r'$u130'));
      await close(tester);
      final blocked = records('unread_dot').single;
      expect(blocked['outcome'], 'read_blocked');
      expect(blocked['gate'], 'banner');
    },
  );

  testWidgets('обрыв сети у края куска: без шквала запросов, чтение '
      'увиденного продолжается', (tester) async {
    readAt(r'$r20');
    await open(tester, readThenUnread(300), unread: 300);
    api.futureFails = true;
    for (var i = 0; i < 6; i++) {
      await tester.drag(find.byType(ChatEventList), const Offset(0, -450));
      await settle(tester);
    }
    expect(api.futureRequests, inInclusiveRange(1, 3));
    expect(controller().timeline!.isRequestingFuture, isFalse);
    expect(api.receipts.last, r'$u15');

    api.futureFails = false;
    await tester.pump(const Duration(seconds: 10));
    await scrollToLiveBottom(tester);
    await settle(tester);
    expect(api.receipts.last, r'$u300');
    await close(tester);
  });

  testWidgets('догрузка снизу не уводит экран: строка под глазами остаётся на '
      'месте', (tester) async {
    readAt(r'$r20');
    await open(tester, readThenUnread(300), unread: 300);
    final gate = api.futureGate = Completer<void>();
    while (api.futureRequests == 0 &&
        !controller().timeline!.isRequestingFuture) {
      await tester.drag(find.byType(ChatEventList), const Offset(0, -450));
      await settle(tester);
    }
    RowAnchor anchor() => newestRowAnchor(controller().scrollController)!;
    final before = anchor();
    expect(controller().timeline!.events.first.eventId, before.rowId);
    gate.complete();
    await settle(tester);

    final row = collectTagGeometry(
      controller().scrollController,
    )!.tags.firstWhere((t) => t.eventId == before.rowId);
    expect(row.rect.bottom, closeTo(before.bottom, 1));
    expect(controller().timeline!.events.length, greaterThan(100));
    await close(tester);
  });

  testWidgets('после места чтения 140 своих сообщений: отсечка встаёт над '
      'первым чужим', (tester) async {
    readAt(r'$r20');
    await open(tester, [
      for (var i = 1; i <= 20; i++) message('\$r$i', i * 1000),
      for (var i = 1; i <= 140; i++)
        message('\$me$i', (20 + i) * 1000, sender: client.userID!),
      for (var i = 1; i <= 20; i++) message('\$u$i', (160 + i) * 1000),
    ], unread: 20);
    expectDividerAbove(tester, r'$me140', r'$u1');
    expect(controller().scrollUpBannerEventId, isNull);
    await close(tester);
  });

  testWidgets('limited-sync не вычищает открытый кусок', (tester) async {
    readAt(r'$r20');
    await open(tester, readThenUnread(300), unread: 300);
    final before = controller().timeline!.events.length;
    await tester.runAsync(
      () async => client.onSync.add(
        SyncUpdate(
          nextBatch: 'n',
          rooms: RoomsUpdate(
            join: {
              room.id: JoinedRoomUpdate(
                timeline: TimelineUpdate(limited: true, events: []),
              ),
            },
          ),
        ),
      ),
    );
    await settle(tester);
    expect(controller().timeline!.events, hasLength(before));
    await close(tester);
  });

  testWidgets('сообщение пришло, пока докачивался край: лента не теряет его', (
    tester,
  ) async {
    readAt(r'$r20');
    await open(tester, readThenUnread(130), unread: 130);
    // Сервер уже отдал его в /sync, но не вошёл в ответ /messages.
    final late_ = message(r'$late', 999000);
    room.lastEvent = Event.fromJson(late_, room)..status = EventStatus.synced;
    api.onExhausted = () => api.log.add(late_);
    await scrollToLiveBottom(tester);
    await settle(tester);
    expect(
      controller().timeline!.events.map((e) => e.eventId),
      contains(r'$late'),
    );
    await close(tester);
  });

  group('импорт записан последним, живые сообщения под ним не на экране', () {
    // Показ — по исходным датам: у низа ленты стоит именно импорт.
    List<Map<String, Object?>> importLast() => [
      for (var i = 1; i <= 20; i++) message('\$r$i', i * 1000),
      for (var i = 1; i <= 20; i++)
        message('\$i$i', 900000 + i * 1000, imported: true),
    ];

    testWidgets('AC:RL-read-receipt-invisible-tail/9 внизу ленты — квитанция '
        'на последнем событии комнаты', (tester) async {
      readAt(r'$r19');
      await open(tester, importLast(), unread: 1);
      await scrollToLiveBottom(tester);
      await settle(tester);
      expect(find.text(r'текст $r20'), findsNothing);
      expect(api.receipts.last, r'$i20');
      await close(tester);
    });

    testWidgets('AC:RL-read-receipt-invisible-tail/9 живое сообщение новее '
        'импорта — цель оно, а не импорт', (tester) async {
      readAt(r'$r19');
      await open(tester, [...importLast(), message(r'$m', 2000000)], unread: 2);
      await scrollToLiveBottom(tester);
      await settle(tester);
      expect(api.receipts.last, r'$m');
      await close(tester);
    });
  });
}

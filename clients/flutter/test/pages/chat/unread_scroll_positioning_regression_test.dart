// ledger:RL-read-receipt-viewport-based
// ledger:RL-read-marker-ack-consistency
// ignore_for_file: depend_on_referenced_packages
//
// LABA-3364: системные регрессионные стражи (R01-R22 из аудита Neon <-> Astra):
// - 1 длинное/короткое непрочитанное сообщение;
// - согласованность курсора отсечки (ACK / latestOwnReceipt / fullyRead);
// - мгновенное позиционирование при входе без показа конца чата и автоскролла;
// - устойчивое нажатие «Вниз» (геометрия после layout, edit/reaction хвост,
//   отмена открытия и restoreRowAnchor);
// - подтверждение полного чтения при быстром выходе до HTTP 200 (и защита
//   от затирания нового сообщения);
// - согласованность ACK в unseenWithOverlay при отстающем SDK.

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
import 'package:liza/utils/chat_scroll_geometry.dart';
import 'package:liza/utils/chat_topology.dart';
import 'package:liza/utils/confirmed_read_state.dart';
import 'package:liza/utils/journey.dart';
import 'package:liza/utils/read_receipt_outbox.dart';
import 'package:liza/utils/screen_lock_state.dart';
import 'package:liza/utils/unread_dot.dart';
import 'package:liza/utils/unseen_messages.dart';
import 'package:liza/widgets/matrix.dart' as liza_matrix;

import '../../utils/media_qoe_test_support.dart';
import '../../utils/test_client.dart';

const _bob = '@bob:example.invalid';
const _height = 600.0;
final _longDigest = List.filled(140, 'Строка длинного дайджеста мониторинга.').join('\n');

enum _NetworkMode { ok, contextOffline, offline }

class _ServerApi extends FakeMatrixApi {
  List<Map<String, Object?>> log = [];
  _NetworkMode networkMode = _NetworkMode.ok;
  Completer<void>? futureGate;
  Completer<void>? readMarkerGate;
  final Map<String, Completer<void>> readMarkerGatesByEventId = {};
  int contextRequests = 0;
  int messagesRequests = 0;
  int futureRequests = 0;
  final receipts = <Map<String, dynamic>>[];

  http.Response _json(Object body, [int status = 200]) => http.Response(
    jsonEncode(body),
    status,
    headers: {'content-type': 'application/json'},
  );

  @override
  FutureOr<http.Response> mockIntercept(http.Request request) {
    final path = Uri.decodeFull(request.url.path);
    if (path.endsWith('/read_markers')) {
      final body = jsonDecode(request.body) as Map<String, dynamic>;
      receipts.add(body);
      final target = body['m.fully_read'] as String?;
      final perEventGate = target == null
          ? null
          : readMarkerGatesByEventId[target];
      if (perEventGate != null) {
        return perEventGate.future.then((_) => _json({}));
      }
      final gate = readMarkerGate;
      if (gate != null) {
        return gate.future.then((_) => _json({}));
      }
      return _json({});
    }
    if (request.url.queryParameters['dir'] == 'f' && futureGate != null) {
      return futureGate!.future.then((_) => _answer(request));
    }
    return _answer(request);
  }

  FutureOr<http.Response> _answer(http.Request request) {
    final path = Uri.decodeFull(request.url.path);
    if (path.endsWith('/state/io.element.call_link') ||
        path.endsWith('/state/io.element.call_link/')) {
      return _json({'errcode': 'M_NOT_FOUND', 'error': 'not found'}, 404);
    }
    if (path.contains('/context/')) {
      contextRequests++;
      if (networkMode == _NetworkMode.offline ||
          networkMode == _NetworkMode.contextOffline) {
        throw http.ClientException('offline');
      }
      final id = path.split('/').last;
      final at = log.indexWhere((e) => e['event_id'] == id);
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
      messagesRequests++;
      if (networkMode == _NetworkMode.offline) {
        throw http.ClientException('offline');
      }
      final query = request.url.queryParameters;
      final token = query['from']!;
      if (token.isEmpty) return _json({'chunk': <Object>[], 'start': ''});
      final at = int.parse(token.substring(1));
      final limit = int.parse(query['limit']!);
      if (query['dir'] == 'f') {
        futureRequests++;
        final to = (at + limit).clamp(at, log.length);
        if (to == at) return _json({'chunk': <Object>[], 'start': token});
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
  Widget build(BuildContext context) {
    return SizedBox(
      height: _height,
      child: FutureBuilder(
        future: loadTimelineFuture,
        builder: (_, _) => Stack(
          fit: StackFit.expand,
          children: [
            Opacity(
              key: const ValueKey('chat_list_opacity'),
              opacity: hideListDuringOpenPositioning ? 0.0 : 1.0,
              child: IgnorePointer(
                key: const ValueKey('chat_list_ignore_pointer'),
                ignoring: hideListDuringOpenPositioning,
                child: ChatEventList(controller: this),
              ),
            ),
            if (hideListDuringOpenPositioning)
              const Center(child: CircularProgressIndicator()),
          ],
        ),
      ),
    );
  }
}

class _Host extends ChatPageWithRoom {
  const _Host({required super.key, required super.room});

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
    UnseenOrderCache.reset();
    api = _ServerApi();
    client = await prepareTestClient(loggedIn: true, httpClient: api);
    client.backgroundSync = false;
    await client.abortSync();
    client.rooms.clear();
    matrixState = _MatrixState(client, await SharedPreferences.getInstance());
    AppBadge.bindPrimary(matrixState, () => client);
    room = Room(
      id: '!laba3364:example.invalid',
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
    UnseenOrderCache.reset();
    AppBadge.unbindPrimary(matrixState);
    await client
        .dispose(closeDatabase: true)
        .timeout(const Duration(seconds: 5), onTimeout: () {});
  });

  Map<String, Object?> msg(
    String id,
    int ts, {
    String? body,
    String sender = _bob,
  }) => {
    'event_id': id,
    'type': 'm.room.message',
    'sender': sender,
    'room_id': room.id,
    'origin_server_ts': ts,
    'content': {'msgtype': 'm.text', 'body': body ?? 'текст $id'},
  };

  Map<String, Object?> reaction(String id, String targetId, int ts) => {
    'event_id': id,
    'type': EventTypes.Reaction,
    'sender': _bob,
    'room_id': room.id,
    'origin_server_ts': ts,
    'content': {
      'm.relates_to': {
        'rel_type': RelationshipTypes.reaction,
        'event_id': targetId,
        'key': '👍',
      },
    },
  };

  void setFullyRead(String eventId) {
    room.roomAccountData['m.fully_read'] = BasicEvent(
      type: 'm.fully_read',
      content: {'event_id': eventId},
    );
  }

  void setOwnReceipt(String eventId, int ts) {
    room.receiptState = LatestReceiptState.fromJson({
      'global': {
        'own_private': {'e': eventId, 'ts': ts},
        'latest': {'e': eventId, 'ts': ts},
        'others': <String, dynamic>{},
      },
    });
  }

  Future<void> seedDb(
    WidgetTester tester,
    List<Map<String, Object?>> log, {
    required int unread,
    int? cachedCount,
  }) async {
    api.log = log;
    final cached = cachedCount == null
        ? (log.length > 30 ? log.length - 30 : 0)
        : (log.length - cachedCount).clamp(0, log.length);
    room.prev_batch = cached > 0 ? 't$cached' : '';
    room.notificationCount = unread;
    await tester.runAsync(() async {
      await client.database.storeRoomUpdate(
        room.id,
        JoinedRoomUpdate(timeline: TimelineUpdate(prevBatch: room.prev_batch)),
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
    final lastPreview = log.lastWhere(
      (e) => client.roomPreviewLastEvents.contains(e['type']),
    );
    room.lastEvent = Event.fromJson(lastPreview, room)
      ..status = EventStatus.synced;
  }

  Future<void> settle(WidgetTester tester, {int quiet = 25}) async {
    Object? before;
    for (var i = 0, still = 0; still < quiet; i++) {
      if (i > 4000) fail('экран не успокаивается');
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
        state?.showScrollDownButton,
      );
      still = now == before ? still + 1 : 0;
      before = now;
    }
  }

  Future<void> mount(WidgetTester tester, {bool wait = true}) async {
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
              child: _Host(key: key, room: room),
            ),
          ),
        ),
      ),
    );
    if (wait) await settle(tester);
  }

  Future<void> unmount(WidgetTester tester, {bool drainTimers = true}) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(
      drainTimers
          ? const Duration(seconds: 40)
          : const Duration(milliseconds: 20),
    );
  }

  testWidgets('AC:RL-read-receipt-viewport-based/31 R01: 1 длинное непрочитанное открывается с начала, не читается целиком до докрута', (
    tester,
  ) async {
    final log = [
      for (var i = 1; i <= 10; i++) msg('\$r$i', i * 1000),
      msg(r'$u1', 20000, body: 'НАЧАЛО_ДАЙДЖЕСТА\n$_longDigest\nКОНЕЦ_ДАЙДЖЕСТА'),
    ];
    setFullyRead(r'$r10');
    setOwnReceipt(r'$r10', 10000);
    await seedDb(tester, log, unread: 1);
    await mount(tester);

    final divider = find.text('Непрочитанное');
    expect(divider, findsOneWidget, reason: 'отсечка перед 1 длинным непрочитанным должна быть видна');
    final dividerY = tester.getCenter(divider).dy;
    expect(dividerY, inInclusiveRange(0, _height * 0.5), reason: 'отсечка должна стоять в верхней части экрана');
    expect(
      api.receipts.map((r) => r['m.fully_read']),
      isNot(contains(r'$u1')),
      reason: 'длинное 1 непрочитанное не должно помечаться прочитанным до прокрутки до конца',
    );
    expect(room.notificationCount, 1);

    key.currentState!.scrollDown();
    await settle(tester);
    expect(key.currentState!.showScrollDownButton, isFalse);
    expect(api.receipts.last['m.fully_read'], r'$u1');
    expect(room.notificationCount, 0);
    await unmount(tester);
  });

  testWidgets('AC:RL-read-receipt-viewport-based/31 R02: 1 короткое непрочитанное остаётся у низа и засчитывается прочитанным', (
    tester,
  ) async {
    final log = [
      for (var i = 1; i <= 10; i++) msg('\$r$i', i * 1000),
      msg(r'$u1', 20000, body: 'короткое непрочитанное'),
    ];
    setFullyRead(r'$r10');
    setOwnReceipt(r'$r10', 10000);
    await seedDb(tester, log, unread: 1);
    await mount(tester);

    expect(key.currentState!.scrollController.position.pixels, lessThan(2.0));
    expect(api.receipts.last['m.fully_read'], r'$u1');
    expect(room.notificationCount, 0);
    await unmount(tester);
  });

  testWidgets('AC:RL-read-receipt-viewport-based/33 R03/R04: повторный вход использует подтверждённый ACK/receipt якорь, не откатываясь к старому fullyRead', (
    tester,
  ) async {
    final log = [
      for (var i = 1; i <= 10; i++) msg('\$r$i', i * 1000),
      msg(r'$u1', 11000, body: 'дайджест 09:00'),
      msg(r'$u2', 12000, body: 'алерт 00:59\n$_longDigest'),
      msg(r'$u3', 13000, body: 'резолв 02:10'),
    ];
    // Имитация рассинхрона как на видео Liza · Видео:
    // И fullyRead, И SDK ownReceipt ещё застряли на $r10 (22:02), и ТОЛЬКО
    // локальный подтверждённый ACK продвинулся на $u1 (09:00).
    setFullyRead(r'$r10');
    setOwnReceipt(r'$r10', 10000);
    ConfirmedReadState.forClient(client).recordAcknowledgedCursor(room, r'$u1');
    await seedDb(tester, log, unread: 2);

    for (var iter = 0; iter < 3; iter++) {
      key = GlobalKey<ChatController>();
      await mount(tester);
      expect(
        key.currentState!.readMarkerEventId,
        r'$u1',
        reason:
            'итерация $iter: отсечка должна стоять под \$u1 (09:00), а не откатываться к \$r10 (22:02)',
      );
      await unmount(tester);
    }
  });

  testWidgets('AC:RL-read-receipt-viewport-based/34 R06: scrollDown() с верха ленты дожидается layout и отправляет квитанцию на невидимый хвост (reaction)', (
    tester,
  ) async {
    final log = [
      for (var i = 1; i <= 10; i++) msg('\$r$i', i * 1000),
      for (var i = 1; i <= 20; i++) msg('\$u$i', (10 + i) * 1000),
      reaction(r'$react_tail', r'$u20', 35000),
    ];
    setFullyRead(r'$r10');
    setOwnReceipt(r'$r10', 10000);
    await seedDb(tester, log, unread: 20, cachedCount: 31);
    await mount(tester);

    expect(key.currentState!.showScrollDownButton, isTrue);
    api.receipts.clear();

    key.currentState!.scrollDown();
    await settle(tester);

    expect(key.currentState!.showScrollDownButton, isFalse);
    expect(key.currentState!.scrollController.position.pixels, lessThan(2.0));
    expect(
      api.receipts.map((r) => r['m.fully_read']),
      contains(r'$react_tail'),
      reason: 'после scrollDown и layout невидимый хвост-реакция должен попасть в квитанцию',
    );
    // По AC-10 (read_marker_ack_consistency_test) хвост-реакция новее preview
    // не обнуляет notificationCount локально — точку гасит /sync со своей
    // квитанцией и notificationCount: 0. Проверяем полную сходимость после sync.
    await tester.runAsync(
      () => client.handleSync(
        SyncUpdate(
          nextBatch: 'r06-reaction-echo',
          rooms: RoomsUpdate(
            join: {
              room.id: JoinedRoomUpdate(
                unreadNotifications: UnreadNotificationCounts(
                  notificationCount: 0,
                  highlightCount: 0,
                ),
                ephemeral: [
                  BasicEvent(
                    type: 'm.receipt',
                    content: {
                      r'$react_tail': {
                        'm.read.private': {
                          client.userID!: {'ts': 36000},
                        },
                      },
                    },
                  ),
                ],
                accountData: [
                  BasicEvent(
                    type: 'm.fully_read',
                    content: {'event_id': r'$react_tail'},
                  ),
                ],
              ),
            },
          ),
        ),
      ),
    );
    await tester.runAsync(() => UnseenOrderCache.reconcileRoom(room));
    expect(room.notificationCount, 0);
    expect(room.hasUnseenMessages, isFalse);
    expect(UnreadDotState.of(room).shown, isFalse);
    await unmount(tester);

    key = GlobalKey<ChatController>();
    await mount(tester);
    expect(find.text('Непрочитанное'), findsNothing);
    expect(UnreadDotState.of(room).shown, isFalse);
    await unmount(tester);
  });

  testWidgets('AC:RL-read-receipt-viewport-based/34 R07: scrollDown() отменяет задержанный requestFuture / restoreRowAnchor и не возвращает кнопку Вниз', (
    tester,
  ) async {
    final log = [
      for (var i = 1; i <= 20; i++) msg('\$r$i', i * 1000),
      for (var i = 1; i <= 160; i++) msg('\$u$i', (20 + i) * 1000),
    ];
    setFullyRead(r'$r20');
    setOwnReceipt(r'$r20', 20000);
    final gate = api.futureGate = Completer<void>();
    await seedDb(tester, log, unread: 160);
    // Ждём открытия фрагмента и прокручиваем к его нижнему краю, чтобы
    // гарантированно стартовал задержанный на gate `requestFuture()`.
    await mount(tester);
    expect(key.currentState!.timeline!.allowNewEvent, isFalse);
    for (
      var i = 0;
      i < 20 && !key.currentState!.timeline!.isRequestingFuture;
      i++
    ) {
      await tester.drag(find.byType(ChatEventList), const Offset(0, -450));
      await tester.pump(const Duration(milliseconds: 20));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 1)),
      );
    }
    expect(
      key.currentState!.timeline!.isRequestingFuture,
      isTrue,
      reason: 'задержанный requestFuture обязан быть активным до нажатия Вниз',
    );

    // Пользователь нажимает «Вниз», пока requestFuture ещё в полёте.
    key.currentState!.scrollDown();
    gate.complete();
    await settle(tester);

    expect(key.currentState!.timeline!.allowNewEvent, isTrue);
    expect(key.currentState!.showScrollDownButton, isFalse);
    expect(key.currentState!.scrollController.position.pixels, lessThan(2.0));
    expect(api.receipts.last['m.fully_read'], r'$u160');
    expect(room.notificationCount, 0);
    await unmount(tester);
  });

  testWidgets('AC:RL-read-receipt-viewport-based/35 R09: быстрый выход до HTTP 200 подтверждает локальное покрытие и гасит точку при неизменном хвосте', (
    tester,
  ) async {
    final log = [
      for (var i = 1; i <= 10; i++) msg('\$r$i', i * 1000),
      for (var i = 1; i <= 15; i++) msg('\$u$i', (10 + i) * 1000),
    ];
    setFullyRead(r'$r10');
    setOwnReceipt(r'$r10', 10000);
    await seedDb(tester, log, unread: 15, cachedCount: 25);
    await mount(tester);

    // Задерживаем HTTP 200 на scrollDown, затем сразу закрываем чат!
    final gate = api.readMarkerGate = Completer<void>();
    key.currentState!.scrollDown();
    for (var i = 0; i < 40; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 1)),
      );
      await tester.pump(const Duration(milliseconds: 20));
      if (api.receipts.any((r) => r['m.fully_read'] == r'$u15')) break;
    }
    expect(api.receipts.any((r) => r['m.fully_read'] == r'$u15'), isTrue);

    // Уходим из чата ДО прилёта HTTP 200!
    await unmount(tester, drainTimers: false);

    // Теперь приходит HTTP 200 (без /sync!).
    gate.complete();
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );
    await tester.pump(const Duration(milliseconds: 20));

    expect(
      ConfirmedReadState.forClient(client).acknowledgedCoversCurrentTail(room),
      isTrue,
      reason: 'после HTTP 200 с неизменным хвостом доказанное покрытие ACK должно погасить точку даже после dispose чата',
    );
    expect(room.hasUnseenMessages, isFalse);
    expect(room.badgeRowCount, isNull);
    expect(UnreadDotState.of(room).shown, isFalse);
    await tester.pump(const Duration(seconds: 40));
  });

  testWidgets('AC:RL-read-receipt-viewport-based/35 R10/R21: выход до HTTP 200 + новое сообщение в /sync не затирает новое непрочитанное', (
    tester,
  ) async {
    final log = [
      for (var i = 1; i <= 10; i++) msg('\$r$i', i * 1000),
      for (var i = 1; i <= 15; i++) msg('\$u$i', (10 + i) * 1000),
    ];
    setFullyRead(r'$r10');
    setOwnReceipt(r'$r10', 10000);
    await seedDb(tester, log, unread: 15, cachedCount: 25);
    await mount(tester);

    final gate = api.readMarkerGate = Completer<void>();
    key.currentState!.scrollDown();
    for (var i = 0; i < 40; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 1)),
      );
      await tester.pump(const Duration(milliseconds: 20));
      if (api.receipts.any((r) => r['m.fully_read'] == r'$u15')) break;
    }
    expect(
      api.receipts.any((r) => r['m.fully_read'] == r'$u15'),
      isTrue,
      reason: 'квитанция на \$u15 должна быть отправлена до закрытия экрана',
    );

    await unmount(tester, drainTimers: false);

    // Пока HTTP 200 на $u15 в полёте, приходит новое чужое сообщение $u16!
    await tester.runAsync(
      () => client.handleSync(
        SyncUpdate(
          nextBatch: 'after-dispose-new-msg',
          rooms: RoomsUpdate(
            join: {
              room.id: JoinedRoomUpdate(
                unreadNotifications: UnreadNotificationCounts(
                  notificationCount: 1,
                  highlightCount: 0,
                ),
                timeline: TimelineUpdate(
                  events: [
                    MatrixEvent(
                      eventId: r'$u16',
                      senderId: _bob,
                      originServerTs: DateTime.fromMillisecondsSinceEpoch(99000),
                      type: EventTypes.Message,
                      content: {'msgtype': 'm.text', 'body': 'новое после выхода'},
                    ),
                  ],
                ),
              ),
            },
          ),
        ),
      ),
    );

    gate.complete();
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );
    await tester.pump(const Duration(milliseconds: 20));

    expect(ConfirmedReadState.forClient(client).covers(room), isFalse);
    expect(room.notificationCount, 1);
    expect(UnreadDotState.of(room).shown, isTrue);
    await tester.pump(const Duration(seconds: 40));
  });

  testWidgets('AC:RL-read-receipt-viewport-based/35 R11a/R11b: unseenWithOverlay согласован с ACK при count=0 и сохраняет точку при unknown+count>0', (
    tester,
  ) async {
    final log = [
      msg(r'$r1', 1000),
      msg(r'$u1', 5000),
    ];
    setFullyRead(r'$r1');
    setOwnReceipt(r'$r1', 1000);
    await seedDb(tester, log, unread: 0, cachedCount: 2);

    // R11a: covers=false, notificationCount=0, hasUnknownCoverage=false,
    // но HTTP 200 ACK уже зафиксирован на $u1 (SDK receipt всё ещё на $r1).
    ConfirmedReadState.forClient(client).recordAcknowledgedCursor(room, r'$u1');
    expect(ConfirmedReadState.forClient(client).covers(room), isFalse);
    expect(
      room.hasNewMessages,
      isTrue,
      reason: 'SDK сам ещё считает \$u1 непрочитанным',
    );
    expect(
      room.hasUnseenMessages,
      isFalse,
      reason: 'R11a: при известном покрытии, count=0 и ACK==last точка не должна залипать',
    );
    expect(UnreadDotState.of(room).shown, isFalse);

    // R11b: пришёл count-only sync с положительным счётчиком -> unknown coverage!
    await tester.runAsync(
      () => client.handleSync(
        SyncUpdate(
          nextBatch: 'unknown-positive-count',
          rooms: RoomsUpdate(
            join: {
              room.id: JoinedRoomUpdate(
                unreadNotifications: UnreadNotificationCounts(
                  notificationCount: 2,
                  highlightCount: 0,
                ),
              ),
            },
          ),
        ),
      ),
    );
    expect(ConfirmedReadState.forClient(client).hasUnknownCoverage(room), isTrue);
    expect(
      room.hasUnseenMessages,
      isTrue,
      reason: 'R11b: при unknown coverage и count>0 точка обязана сохраняться',
    );
    expect(UnreadDotState.of(room).shown, isTrue);
  });

  testWidgets('AC:RL-read-receipt-viewport-based/33 R15: дальний ACK-якорь (новее устаревшего fullyRead) открывает фрагмент на ACK, а не на старом fullyRead', (
    tester,
  ) async {
    final log = [
      for (var i = 1; i <= 20; i++) msg('\$r$i', i * 1000),
      for (var i = 1; i <= 150; i++) msg('\$u$i', (20 + i) * 1000),
    ];
    // И fullyRead, и SDK ownReceipt устарели ($r20), и ТОЛЬКО подтверждённый
    // ACK стоит на $u50 (вне последних 30).
    setFullyRead(r'$r20');
    setOwnReceipt(r'$r20', 20000);
    ConfirmedReadState.forClient(client).recordAcknowledgedCursor(room, r'$u50');
    await seedDb(tester, log, unread: 100);
    await mount(tester);

    expect(key.currentState!.readMarkerEventId, r'$u50');
    expect(find.text('Непрочитанное'), findsOneWidget);
    expect(find.text('текст \$u51'), findsOneWidget);
    await unmount(tester);
  });

  testWidgets('AC:RL-read-receipt-viewport-based/32 R22: 200 непрочитанных уже локально в БД при полном offline — позиционируется без единого сетевого запроса', (
    tester,
  ) async {
    final log = [
      for (var i = 1; i <= 20; i++) msg('\$r$i', i * 1000),
      for (var i = 1; i <= 200; i++) msg('\$u$i', (20 + i) * 1000),
    ];
    setFullyRead(r'$r20');
    setOwnReceipt(r'$r20', 20000);
    api.networkMode = _NetworkMode.offline;
    await seedDb(tester, log, unread: 200, cachedCount: 220);
    await mount(tester);

    expect(api.contextRequests, 0, reason: 'все события уже локально, сетевой /context не нужен');
    expect(api.messagesRequests, 0, reason: 'при наличии событий в БД сетевой /messages не нужен');
    expect(find.text('Непрочитанное'), findsOneWidget);
    expect(find.text('текст \$u1'), findsOneWidget);
    expect(key.currentState!.scrollUpBannerEventId, isNull);
    await unmount(tester);
  });

  testWidgets('AC:RL-read-receipt-viewport-based/34 R05: scrollDown() с верха ленты дожидается layout и отправляет квитанцию на редакцию (edit)', (
    tester,
  ) async {
    final editEvent = <String, Object?>{
      'event_id': r'$u20_edit',
      'type': 'm.room.message',
      'sender': _bob,
      'room_id': room.id,
      'origin_server_ts': 35000,
      'content': {
        'msgtype': 'm.text',
        'body': '* исправленный текст u20',
        'm.new_content': {
          'msgtype': 'm.text',
          'body': 'исправленный текст u20',
        },
        'm.relates_to': {
          'rel_type': RelationshipTypes.edit,
          'event_id': r'$u20',
        },
      },
    };
    final log = [
      for (var i = 1; i <= 10; i++) msg('\$r$i', i * 1000),
      for (var i = 1; i <= 20; i++) msg('\$u$i', (10 + i) * 1000),
      editEvent,
    ];
    setFullyRead(r'$r10');
    setOwnReceipt(r'$r10', 10000);
    await seedDb(tester, log, unread: 20, cachedCount: 31);
    await mount(tester);

    expect(key.currentState!.showScrollDownButton, isTrue);
    api.receipts.clear();

    key.currentState!.scrollDown();
    await settle(tester);

    expect(key.currentState!.showScrollDownButton, isFalse);
    expect(key.currentState!.scrollController.position.pixels, lessThan(2.0));
    expect(
      api.receipts.map((r) => r['m.fully_read']),
      contains(r'$u20_edit'),
      reason: 'после scrollDown и layout квитанция должна уйти на показанную редакцию \$u20_edit',
    );
    await unmount(tester);
  });

  testWidgets('AC:RL-read-receipt-viewport-based/32 R14: покадровая проверка — первый видимый пользователю кадр уже на отсечке, 0 кадров конца чата и 0 isAutoScrolling', (
    tester,
  ) async {
    final log = [
      for (var i = 1; i <= 20; i++) msg('\$r$i', i * 1000),
      for (var i = 1; i <= 40; i++) msg('\$u$i', (20 + i) * 1000),
    ];
    setFullyRead(r'$r20');
    setOwnReceipt(r'$r20', 20000);
    await seedDb(tester, log, unread: 40, cachedCount: 60);
    await mount(tester, wait: false);

    var sawHiddenOpacity = false;
    var sawVisibleFrame = false;
    var sawBottomWhenVisible = false;
    var sawAutoScroll = false;

    for (var i = 0; i < 200; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 1)),
      );
      await tester.pump(const Duration(milliseconds: 16));
      final state = key.currentState;
      if (state == null) continue;
      if (state.scrollController.isAutoScrolling) {
        sawAutoScroll = true;
      }
      final opacityWidget = tester.widget<Opacity>(
        find.byKey(const ValueKey('chat_list_opacity')),
      );
      final ignoreWidget = tester.widget<IgnorePointer>(
        find.byKey(const ValueKey('chat_list_ignore_pointer')),
      );
      if (opacityWidget.opacity == 0.0) {
        expect(ignoreWidget.ignoring, isTrue);
        sawHiddenOpacity = true;
      }
      if (opacityWidget.opacity == 1.0 && state.timeline != null) {
        expect(ignoreWidget.ignoring, isFalse);
        sawVisibleFrame = true;
        final geometry = collectTagGeometry(state.scrollController);
        if (geometry != null) {
          final visibleIds = geometry.tags
              .where((t) => t.rect.bottom > 0 && t.rect.top < _height)
              .map((t) => t.eventId)
              .toSet();
          if (visibleIds.contains(r'$u40')) {
            sawBottomWhenVisible = true;
          }
        }
      }
    }

    expect(sawHiddenOpacity, isTrue, reason: 'лента должна быть скрыта Opacity(0) во время позиционирования');
    expect(sawVisibleFrame, isTrue, reason: 'лента обязана показаться пользователю');
    expect(
      sawBottomWhenVisible,
      isFalse,
      reason: 'конец чата (\$u40) не должен мелькать на видимых кадрах при открытии на отсечке',
    );
    expect(
      sawAutoScroll,
      isFalse,
      reason: 'открытие на отсечке должно позиционироваться мгновенно без isAutoScrolling',
    );
    expect(find.text('Непрочитанное'), findsOneWidget);
    expect(find.text('текст \$u1'), findsOneWidget);
    await unmount(tester);
  });

  testWidgets('AC:RL-read-receipt-viewport-based/32 R20: закрытие чата, пока лента скрыта (Opacity 0), не отправляет ни одной квитанции', (
    tester,
  ) async {
    final log = [
      for (var i = 1; i <= 20; i++) msg('\$r$i', i * 1000),
      for (var i = 1; i <= 150; i++) msg('\$u$i', (20 + i) * 1000),
    ];
    setFullyRead(r'$r20');
    setOwnReceipt(r'$r20', 20000);
    await seedDb(tester, log, unread: 150);
    await mount(tester, wait: false);

    // Сразу закрываем чат в первые миллисекунды, пока реальный Opacity == 0.0.
    await tester.pump(const Duration(milliseconds: 16));
    expect(
      tester.widget<Opacity>(find.byKey(const ValueKey('chat_list_opacity'))).opacity,
      0.0,
    );
    expect(
      tester.widget<IgnorePointer>(find.byKey(const ValueKey('chat_list_ignore_pointer'))).ignoring,
      isTrue,
    );
    await unmount(tester);

    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );
    await tester.pump(const Duration(milliseconds: 20));
    expect(
      api.receipts,
      isEmpty,
      reason: 'скрытая при подготовке лента не должна порождать квитанций при раннем выходе',
    );
  });

  testWidgets('AC:RL-read-receipt-viewport-based/35 P0.3: поздний HTTP 200 старого экрана (A) не откатывает более новый ACK (B)', (
    tester,
  ) async {
    final log = [
      for (var i = 1; i <= 5; i++) msg('\$r$i', i * 1000),
      for (var i = 1; i <= 15; i++) msg('\$u$i', (5 + i) * 1000),
    ];
    setFullyRead(r'$r5');
    setOwnReceipt(r'$r5', 5000);
    await seedDb(tester, log, unread: 15, cachedCount: 20);

    // Экран 1 отправляет частичную квитанцию (задержана на gateA) и закрывается.
    final gateA = api.readMarkerGate = Completer<void>();
    await mount(tester, wait: false);
    for (var i = 0; i < 60; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 1)),
      );
      await tester.pump(const Duration(milliseconds: 20));
      if (api.receipts.isNotEmpty) break;
    }
    expect(api.receipts, isNotEmpty);
    final firstSentId = api.receipts.first['m.fully_read'] as String;
    expect(firstSentId, isNot(r'$u15'));
    await unmount(tester, drainTimers: false);

    // Экран 2 открывается, нажимает «Вниз» и мгновенно получает HTTP 200 на $u15 (B).
    api.readMarkerGate = null;
    key = GlobalKey<ChatController>();
    await mount(tester);
    key.currentState!.scrollDown();
    await settle(tester);
    expect(
      ConfirmedReadState.forClient(client).acknowledgedCursorFor(room),
      r'$u15',
    );

    // Теперь прилетает запоздалый HTTP 200 от старого экрана 1 (A).
    gateA.complete();
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );
    await tester.pump(const Duration(milliseconds: 20));

    expect(
      ConfirmedReadState.forClient(client).acknowledgedCursorFor(room),
      r'$u15',
      reason: 'поздний HTTP 200 от старого экрана не должен откатить подтверждённый ACK \$u15 назад на $firstSentId',
    );
    await unmount(tester);
  });

  testWidgets('AC:RL-read-receipt-viewport-based/32 P1.1: retryAlignRowBottomToDivider не самопрерывается на собственном instantJumpToEventRow', (
    tester,
  ) async {
    final log = [
      for (var i = 1; i <= 20; i++) msg('\$r$i', i * 1000),
      for (var i = 1; i <= 40; i++) msg('\$u$i', (20 + i) * 1000),
    ];
    setFullyRead(r'$r20');
    setOwnReceipt(r'$r20', 20000);
    await seedDb(tester, log, unread: 40, cachedCount: 60);
    await mount(tester);

    // Сдвигаем ленту обратно в самый низ (pixels == 0), чтобы $r20 ушёл из tagMap,
    // и запускаем retryAlignRowBottomToDivider напрямую.
    final ctrl = key.currentState!;
    ctrl.scrollController.jumpTo(0);
    await tester.pump();
    final future = retryAlignRowBottomToDivider(
      ctrl.scrollController,
      r'$r20',
      recomputeIndex: () => scrollTargetIndex(ctrl.timeline!.events, r'$r20'),
      isAlive: () => true,
    );
    Object? result;
    var done = false;
    future.then((v) {
      result = v;
      done = true;
    });
    for (var i = 0; i < 120 && !done; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(done, isTrue);
    expect(
      result,
      isNotNull,
      reason: 'retryAlignRowBottomToDivider не должен принимать собственный jumpTo за пользовательский скролл',
    );
    await unmount(tester);
  });

  testWidgets('AC:RL-read-receipt-viewport-based/32 P0.3-hidden: частичная квитанция с более поздним ts (SDK hasNewMessages==false, lookup==null) скрывает ленту до reconcileRoom и не мелькает концом чата', (
    tester,
  ) async {
    final log = [
      for (var i = 1; i <= 20; i++) msg('\$r$i', i * 1000),
      for (var i = 1; i <= 40; i++) msg('\$u$i', (20 + i) * 1000),
    ];
    // Частичная квитанция на $r20 имеет ts больше последнего сообщения ($u40 = 60000),
    // поэтому до reconcileRoom SDK врёт hasNewMessages == false!
    setFullyRead(r'$r20');
    setOwnReceipt(r'$r20', 999999);
    await seedDb(tester, log, unread: 0, cachedCount: 60);
    expect(room.hasNewMessages, isFalse, reason: 'SDK должен врать false по ts до reconcile');
    expect(UnseenOrderCache.lookup(room), isNull);

    await mount(tester, wait: false);
    var sawHidden = false;
    var sawBottomVisible = false;
    for (var i = 0; i < 200; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 1)),
      );
      await tester.pump(const Duration(milliseconds: 16));
      final state = key.currentState;
      if (state == null) continue;
      final opacity = tester
          .widget<Opacity>(find.byKey(const ValueKey('chat_list_opacity')))
          .opacity;
      if (opacity == 0.0) {
        sawHidden = true;
      } else if (state.timeline != null) {
        final geometry = collectTagGeometry(state.scrollController);
        if (geometry != null &&
            geometry.tags.any(
              (t) =>
                  t.eventId == r'$u40' &&
                  t.rect.bottom > 0 &&
                  t.rect.top < _height,
            )) {
          sawBottomVisible = true;
        }
      }
    }
    expect(sawHidden, isTrue, reason: 'лента обязана быть скрыта до reconcileRoom');
    expect(
      sawBottomVisible,
      isFalse,
      reason: 'конец чата (\$u40) не должен мелькать до reconcileRoom',
    );
    expect(find.text('Непрочитанное'), findsOneWidget);
    expect(find.text('текст \$u1'), findsOneWidget);
    await unmount(tester);
  });

  testWidgets('AC:RL-read-receipt-viewport-based/32 P0.2-AC28: при сбое /context HTTP-квитанция не уходит, пока лента скрыта Opacity(0)', (
    tester,
  ) async {
    final log = [
      for (var i = 1; i <= 20; i++) msg('\$r$i', i * 1000),
      for (var i = 1; i <= 160; i++) msg('\$u$i', (20 + i) * 1000),
    ];
    setFullyRead(r'$r20');
    setOwnReceipt(r'$r20', 20000);
    api.networkMode = _NetworkMode.contextOffline;
    await seedDb(tester, log, unread: 160);
    await mount(tester, wait: false);

    var receiptSentWhileHidden = false;
    for (var i = 0; i < 200; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 1)),
      );
      await tester.pump(const Duration(milliseconds: 16));
      final opacity = tester
          .widget<Opacity>(find.byKey(const ValueKey('chat_list_opacity')))
          .opacity;
      if (opacity == 0.0 && api.receipts.isNotEmpty) {
        receiptSentWhileHidden = true;
      }
    }
    expect(
      receiptSentWhileHidden,
      isFalse,
      reason: 'AC-28: квитанция не должна отправляться до первого видимого кадра Opacity(1)',
    );
    expect(key.currentState!.scrollUpBannerEventId, r'$r20');
    expect(api.receipts.last['m.fully_read'], r'$u160');
    await unmount(tester);
  });

  testWidgets('AC:RL-read-receipt-viewport-based/34 жалоба Александра: 4 цикла вход -> Вниз -> быстрый выход с переменной высотой и задержанным ACK', (
    tester,
  ) async {
    final log = [
      for (var i = 1; i <= 8; i++) msg('\$r$i', i * 1000),
      msg(r'$u1', 10000, body: 'короткое u1'),
      msg(r'$u2', 11000, body: 'длинное u2\n$_longDigest'),
      msg(r'$u3', 12000, body: 'короткое u3'),
      msg(r'$u4', 13000, body: 'длинное u4\n$_longDigest'),
      msg(r'$u5', 14000, body: 'финальное u5'),
    ];
    setFullyRead(r'$r8');
    setOwnReceipt(r'$r8', 8000);
    await seedDb(tester, log, unread: 5, cachedCount: 13);

    // Итерация 1: вход -> сразу на $r8 -> кнопка Вниз -> быстрый выход до HTTP 200 ->
    // HTTP 200 приходит после выхода -> точка гаснет С ПЕРВОГО РАЗА!
    await mount(tester);
    expect(find.text('Непрочитанное'), findsOneWidget);
    expect(key.currentState!.showScrollDownButton, isTrue);

    final gate = api.readMarkerGate = Completer<void>();
    key.currentState!.scrollDown();
    for (var i = 0; i < 40; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 1)),
      );
      await tester.pump(const Duration(milliseconds: 20));
      if (api.receipts.any((r) => r['m.fully_read'] == r'$u5')) break;
    }
    expect(key.currentState!.showScrollDownButton, isFalse);
    expect(api.receipts.any((r) => r['m.fully_read'] == r'$u5'), isTrue);
    await unmount(tester, drainTimers: false);

    gate.complete();
    api.readMarkerGate = null;
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 40)),
    );
    await tester.pump(const Duration(milliseconds: 20));
    expect(UnreadDotState.of(room).shown, isFalse);

    // Повторные входы 2..4 (даже при всё ещё не обновлённом /sync!):
    // точка не возвращается, чат открывается чисто у низа без отсечки и кнопки Вниз.
    for (var iter = 2; iter <= 4; iter++) {
      key = GlobalKey<ChatController>();
      await mount(tester);
      expect(
        UnreadDotState.of(room).shown,
        isFalse,
        reason: 'итерация $iter: точка не должна залипать или возвращаться',
      );
      expect(
        find.text('Непрочитанное'),
        findsNothing,
        reason: 'итерация $iter: отсечка не должна возвращаться после прочтения',
      );
      expect(key.currentState!.showScrollDownButton, isFalse);
      await unmount(tester, drainTimers: false);
    }
    await tester.pump(const Duration(seconds: 40));
  });
}

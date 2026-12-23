// ledger:RL-post-join-timeline-backfill
// ignore_for_file: depend_on_referenced_packages
//
// LABA-1898 на экране: после вступления сообщения, пришедшие до входа, видны в
// ленте, а не только в превью списка. Настоящие `_tryLoadTimeline`, `Timeline`
// SDK и `ChatEventList`; сервер подменён на уровне HTTP (`/messages`).
//
// В локальной ленте после входа лежит 60 служебных событий (реакции), ни одного
// видимого. Без них `ChatEventList` сам дозапрашивает историю (порог — 50
// событий) и пропажу догрузки при открытии не видно.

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
import 'package:liza/utils/read_receipt_outbox.dart';
import 'package:liza/utils/screen_lock_state.dart';
import 'package:liza/utils/unread_dot.dart';
import 'package:liza/widgets/matrix.dart' as liza_matrix;

import '../../utils/test_client.dart';

const _bob = '@bob:example.invalid';
const _height = 600.0;

/// Сервер отдаёт историю до входа: от новых к старым, одним куском.
class _ServerApi extends FakeMatrixApi {
  List<Map<String, Object?>> history = [];
  int messagesRequests = 0;

  http.Response _json(Object body) => http.Response(
    jsonEncode(body),
    200,
    headers: {'content-type': 'application/json'},
  );

  @override
  FutureOr<http.Response> mockIntercept(http.Request request) {
    final path = Uri.decodeFull(request.url.path);
    if (path.endsWith('/read_markers')) return _json({});
    if (path.endsWith('/messages')) {
      messagesRequests++;
      final token = request.url.queryParameters['from'] ?? '';
      // Дальше начала комнаты сервер ничего не отдаёт.
      if (token != 'join') return _json({'chunk': <Object>[], 'start': token});
      return _json({
        'chunk': history.reversed.toList(),
        'start': token,
        'end': 'begin',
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
  const _Host({required super.key, required super.room});
  @override
  ChatController createState() => _Controller();
}

void main() {
  late Client client;
  late _ServerApi api;
  late GlobalKey<ChatController> key;
  late _MatrixState matrixState;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await AppSettings.init(loadWebConfigFile: false);
    api = _ServerApi();
    client = await prepareTestClient(loggedIn: true, httpClient: api);
    client.backgroundSync = false;
    await client.abortSync();
    client.rooms.clear();
    matrixState = _MatrixState(client, await SharedPreferences.getInstance());
    AppBadge.bindPrimary(matrixState, () => client);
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
    ReadReceiptOutbox.instance.reset();
    AppBadge.unbindPrimary(matrixState);
    await client
        .dispose(closeDatabase: true)
        .timeout(const Duration(seconds: 5), onTimeout: () {});
  });

  /// Комната сразу после принятия приглашения: локальная лента пуста, есть
  /// только токен и (если в комнате писали) превью последнего сообщения.
  Room joined(List<String> texts, {required bool direct}) {
    final room = Room(
      id: '!joined-$direct-${texts.length}:example.invalid',
      client: client,
      membership: Membership.join,
    )..prev_batch = 'join';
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
    if (direct) {
      client.accountData['m.direct'] = BasicEvent(
        type: 'm.direct',
        content: {
          _bob: [room.id],
        },
      );
    }
    api.history = [
      for (final (i, text) in texts.indexed)
        {
          'event_id': '\$m$i',
          'type': 'm.room.message',
          'sender': _bob,
          'room_id': room.id,
          'origin_server_ts': 1000 * (i + 1),
          'content': {'msgtype': 'm.text', 'body': text},
        },
    ];
    room.lastEvent = Event.fromJson(api.history.last, room);
    client.rooms.add(room);
    expect(room.isDirectChat, direct);
    return room;
  }

  Future<void> open(WidgetTester tester, Room room) async {
    await tester.runAsync(() async {
      await client.database.storeRoomUpdate(
        room.id,
        JoinedRoomUpdate(timeline: TimelineUpdate(prevBatch: 'join')),
        null,
        client,
      );
      for (var i = 0; i < 60; i++) {
        await client.database.storeEventUpdate(
          room.id,
          Event.fromJson({
            'event_id': '\$s$i',
            'type': 'm.reaction',
            'sender': _bob,
            'room_id': room.id,
            'origin_server_ts': 100000 + i,
            'content': {
              'm.relates_to': {
                'rel_type': 'm.annotation',
                'event_id': r'$m0',
                'key': '+',
              },
            },
          }, room)..status = EventStatus.synced,
          EventUpdateType.timeline,
          client,
        );
      }
    });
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
    // База и запросы идут вне FakeAsync.
    for (var i = 0; i < 100; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 2)),
      );
      await tester.pump(const Duration(milliseconds: 20));
    }
  }

  Future<void> close(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    for (var i = 0; i < 20; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 2)),
      );
      await tester.pump(const Duration(milliseconds: 20));
    }
    await tester.pump(const Duration(seconds: 40));
  }

  const texts = ['первое до входа', 'второе до входа', 'третье до входа'];

  for (final direct in [true, false]) {
    final kind = direct ? 'личка' : 'группа';
    testWidgets(
      'AC:RL-post-join-timeline-backfill/1 AC:RL-post-join-timeline-backfill/2 '
      'AC:RL-post-join-timeline-backfill/5 $kind: сообщения до входа видны в '
      'ленте по порядку',
      (tester) async {
        await open(tester, joined(texts, direct: direct));

        for (final text in texts) {
          expect(find.text(text), findsOneWidget, reason: '$kind: $text');
        }
        final ys = [for (final t in texts) tester.getTopLeft(find.text(t)).dy];
        expect(ys, orderedEquals([...ys]..sort()), reason: 'новые ниже');
        await close(tester);
      },
    );
  }
}

// ledger:RL-channel-redacted-post-hidden
//
// Настоящая лента ChatEventList и настоящий Message: что человек видит на месте
// удалённого поста канала и удалённого сообщения обычного чата.

// ignore_for_file: depend_on_referenced_packages

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';
import 'package:provider/provider.dart';
import 'package:scroll_to_index/scroll_to_index.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/config/setting_keys.dart';
import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat/chat.dart';
import 'package:liza/pages/chat/chat_event_list.dart';
import 'package:liza/pages/chat/events/message.dart';
import 'package:liza/utils/channel_discussion.dart';
import 'package:liza/utils/channel_peek.dart';
import 'package:liza/utils/chat_topology.dart';
import 'package:liza/widgets/matrix.dart' as liza_matrix;
import 'package:liza/widgets/read_version_witness.dart';

import '../../utils/test_client.dart';

class _State extends liza_matrix.MatrixState {
  _State(this._client);
  final Client _client;
  @override
  Client get client => _client;
}

class _Controller extends Fake implements ChatController {
  _Controller(this.room, this.timeline);

  @override
  final Room room;
  @override
  Timeline? timeline;
  @override
  String? get activeThreadId => null;
  @override
  int? animateInEventIndex;
  @override
  String get readMarkerEventId => '';
  @override
  String? get scrollToEventIdMarker => null;
  @override
  final AutoScrollController scrollController = AutoScrollController();
  @override
  List<Event> get selectedEvents => [];
  @override
  Set<String> get expandedEventIds => const {};
  @override
  bool get showCapsuleUploadWidget => false;
  @override
  bool get autoLoadsFuture => false;
  @override
  List<Map<String, dynamic>> get discussionEvents => const [];
  @override
  ValueChanged<ReadVersionEvidence> readVersionObserver(Timeline timeline) =>
      (_) {};
  @override
  void requestHistory([dynamic _]) {}
  @override
  GlobalKey bubbleKeyOf(String eventId) => _keys[eventId] ??= GlobalKey();
  final _keys = <String, GlobalKey>{};
  @override
  int? findChildIndexCallback(Key key, Map<String, int> map) => null;
  @override
  void onMessageContextMenu(Event event) {}
  @override
  void onSelectMessage(Event event) {}
  @override
  void replyAction({Event? replyTo}) {}
  @override
  void showEventInfo([Event? event]) {}
  @override
  void editSelectedEventAction() {}
  @override
  void enterThread(String eventId) {}
  @override
  Future<void> reloadDiscussionEvents() async {}

  @override
  String toString({DiagnosticLevel minLevel = DiagnosticLevel.info}) =>
      '_Controller';
}

const _livePost = 'Живой пост канала';

void main() {
  late Client client;
  late L10n ru;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    ru = await L10n.delegate.load(const Locale('ru'));
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await AppSettings.init(loadWebConfigFile: false);
    await AppSettings.hideRedactedEvents.setItem(false);
    client = await prepareTestClient(loggedIn: true);
    client.backgroundSync = false;
  });

  tearDown(() async {
    await Future<void>.delayed(const Duration(milliseconds: 100));
    await client.dispose(closeDatabase: true);
  });

  /// [type] — значение com.liza.chat.type комнаты; null — обычный чат.
  /// Обсуждение привязано всегда, чтобы у поста канала была кнопка
  /// «Прокомментировать».
  Room buildRoom(String? type) {
    final room = Room(id: '!r:example.invalid', client: client);
    void state(String eventType, Map<String, Object?> content) => room.setState(
      Event(
        eventId: '\$state-$eventType',
        senderId: client.userID!,
        originServerTs: DateTime(2026, 8, 1),
        type: eventType,
        content: content,
        room: room,
        stateKey: '',
      ),
    );
    state(EventTypes.RoomCreate, {'com.liza.chat.type': ?type});
    state(channelDiscussionState, {'room_id': '!talk:example.invalid'});
    return room;
  }

  Event event(
    Room room,
    String id,
    Map<String, Object?> content, {
    String type = EventTypes.Message,
    bool redacted = false,
  }) => Event(
    eventId: id,
    senderId: client.userID!,
    originServerTs: DateTime(2026, 8, 1, 12),
    type: type,
    content: redacted ? <String, Object?>{} : content,
    room: room,
    status: EventStatus.synced,
    unsigned: redacted
        ? {
            'redacted_because': {
              'event_id': '\$redaction',
              'sender': client.userID!,
              'origin_server_ts': 3000,
              'type': EventTypes.Redaction,
              'redacts': id,
              'content': <String, Object?>{},
            },
          }
        : null,
  );

  /// Удалённое сообщение с оставшейся реакцией и, если [withLive], живое.
  Timeline timelineOf(Room room, {bool withLive = true}) =>
      buildPeekTimeline(room, [
        event(room, r'$reaction', {
          'm.relates_to': {
            'rel_type': 'm.annotation',
            'event_id': r'$deleted',
            'key': '🔥',
          },
        }, type: EventTypes.Reaction),
        event(room, r'$deleted', {}, redacted: true),
        if (withLive)
          event(room, r'$live', {
            'msgtype': MessageTypes.Text,
            'body': _livePost,
          }),
      ]);

  Future<void> pump(WidgetTester tester, Widget child) async {
    tester.view.physicalSize = const Size(400, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('ru'),
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        home: Provider<liza_matrix.MatrixState>.value(
          value: _State(client),
          child: Scaffold(body: child),
        ),
      ),
    );
    for (var i = 0; i < 3; i++) {
      await tester.pump(const Duration(milliseconds: 500));
    }
  }

  /// Снимает дерево и даёт догореть таймаутам запросов профилей (10 с).
  Future<void> unmount(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 200)),
    );
    await tester.pump(const Duration(seconds: 30));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 200)),
    );
    await tester.pump(const Duration(seconds: 30));
  }

  Finder messageOf(String id) =>
      find.byWidgetPredicate((w) => w is Message && w.event.eventId == id);

  testWidgets(
    'AC:RL-channel-redacted-post-hidden/1 — в ленте канала удалённый пост не '
    'занимает места, живой на месте',
    (tester) async {
      final room = buildRoom(channelChatType);
      await pump(
        tester,
        ChatEventList(controller: _Controller(room, timelineOf(room))),
      );

      expect(messageOf(r'$live'), findsOneWidget);
      expect(find.textContaining(_livePost), findsOneWidget);
      expect(messageOf(r'$deleted'), findsNothing);
      expect(find.text('🔥'), findsNothing);
      // Кнопка комментариев только у живого поста.
      expect(find.text(ru.channelAddComment), findsOneWidget);
      await unmount(tester);
    },
  );

  for (final type in [null, channelDiscussionChatType]) {
    testWidgets(
      'AC:RL-channel-redacted-post-hidden/4 — ${type ?? 'обычный чат'}: '
      'удалённое сообщение исчезает без следа, живое на месте',
      (tester) async {
        final room = buildRoom(type);
        await pump(
          tester,
          ChatEventList(controller: _Controller(room, timelineOf(room))),
        );

        expect(messageOf(r'$live'), findsOneWidget);
        expect(messageOf(r'$deleted'), findsNothing);
        expect(find.text('🔥'), findsNothing);
        await unmount(tester);
      },
    );
  }

  testWidgets(
    'AC:RL-channel-redacted-post-hidden/5 AC:RL-silent-message-delete/2 — '
    'Message удалённого поста канала в обход фильтра: схлопывается в ноль '
    'без реакций и «Прокомментировать»',
    (tester) async {
      final room = buildRoom(channelChatType);
      final timeline = timelineOf(room, withLive: false);
      final scrollController = ScrollController();
      addTearDown(scrollController.dispose);
      await pump(
        tester,
        ListView(
          controller: scrollController,
          children: [
            Message(
              timeline.events.firstWhere((e) => e.eventId == r'$deleted'),
              timeline: timeline,
              scrollController: scrollController,
              colors: const [Colors.grey, Colors.blue],
              onSelect: (_) {},
              onInfoTab: (_) {},
              scrollToEventId: (_) {},
              onSwipe: () {},
              onMention: () {},
              onEdit: () {},
              enterThread: null,
            ),
          ],
        ),
      );

      expect(
        find.byWidgetPredicate(
          (w) => w is Message && w.event.eventId == r'$deleted',
          skipOffstage: false,
        ),
        findsOneWidget,
      );
      expect(find.byType(ChannelPostFooter), findsNothing);
      expect(find.text(ru.channelAddComment), findsNothing);
      expect(find.text('🔥'), findsNothing);
      await unmount(tester);
    },
  );
}

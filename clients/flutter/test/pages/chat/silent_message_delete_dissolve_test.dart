// ledger:RL-silent-message-delete
//
// Мультиплатформенный страж бесследного удаления сообщений и анимации
// рассыпания на частицы:
// - AC-1: удалённые сообщения скрываются во всех типах чатов (ЛС, группа,
//         канал, обсуждение, тред) и не воскрешаются по exceptionEventId;
// - AC-2: Message при прямом рендере redacted-события возвращает SizedBox.shrink;
// - AC-3: аватарки прочтения переносятся с удалённого сообщения на предыдущее;
// - AC-4: превью списка чатов откатывается к предыдущему живому сообщению
//         (или «Пока нет сообщений»), не показывая «Удалено пользователем …»;
// - AC-5: DissolveParticleGrid бесшовно стартует (alpha=255, смещение=0 при t=0),
//         плавно дрейфует и полностью затухает к t=1;
// - AC-6: MessageDissolveTile проигрывает рассыпание, плавно схлопывает высоту,
//         вызывает onCompleted и освобождает ui.Image на всех платформах;
// - AC-7: ChatEventList переводит удаляемое сообщение в MessageDissolveTile,
//         убирает без следа по завершении и восстанавливает при rollback;
// - AC-8: отредактированное последнее сообщение (m.replace) отображается в
//         превью списка чатов, а при удалённом/скрытом хвосте и пустой БД
//         RoomPreviewFallback догружает живой фолбэк с сервера (с учётом его
//         последней правки) и поддерживает оптимистичный откат.

// ignore_for_file: depend_on_referenced_packages

import 'dart:convert';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:matrix/matrix.dart';
import 'package:provider/provider.dart';
import 'package:scroll_to_index/scroll_to_index.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/config/setting_keys.dart';
import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat/chat.dart';
import 'package:liza/pages/chat/chat_event_list.dart';
import 'package:liza/pages/chat/events/message_dissolve.dart';
import 'package:liza/pages/chat_list/chat_list_item.dart';
import 'package:liza/utils/channel_peek.dart';
import 'package:liza/utils/chat_topology.dart';
import 'package:liza/utils/matrix_sdk_extensions/filtered_timeline_extension.dart';
import 'package:liza/utils/room_preview_fallback.dart';
import 'package:liza/utils/room_status_extension.dart';
import 'package:liza/widgets/matrix.dart' as liza_matrix;
import 'package:liza/widgets/read_version_witness.dart';

import '../../utils/test_client.dart';

const _allPlatforms = TargetPlatformVariant({
  TargetPlatform.iOS,
  TargetPlatform.android,
  TargetPlatform.macOS,
  TargetPlatform.windows,
});

class _MatrixStateStub extends liza_matrix.MatrixState {
  _MatrixStateStub(this._client);
  final Client _client;
  @override
  Client get client => _client;
}

class _FakeChatCtrl extends Fake implements ChatController {
  _FakeChatCtrl(this.room, this.timeline, {this.onFinish});

  @override
  final Room room;
  @override
  Timeline? timeline;
  final VoidCallback? onFinish;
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
  int? findChildIndexCallback(Key key, Map<String, int> map) {
    if (key is! ValueKey<String>) return null;
    final idx = map[key.value];
    return idx == null ? null : idx + 1;
  }

  @override
  void finishDissolving(String eventId) {
    final removed = MessageDissolveCoordinator.maybeOf(
      this,
    )?.finishDissolving(eventId);
    if (removed == true) onFinish?.call();
  }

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
      '_FakeChatCtrl';
}

Future<ui.Image> _solidImage(int width, int height, Color color) async {
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  canvas.drawRect(
    Rect.fromLTWH(0, 0, width.toDouble(), height.toDouble()),
    Paint()..color = color,
  );
  final picture = recorder.endRecording();
  final image = await picture.toImage(width, height);
  picture.dispose();
  return image;
}

class _MessagesFakeMatrixApi extends FakeMatrixApi {
  Map<String, Object?>? Function(http.Request request)? onMessages;

  @override
  Future<http.Response> mockIntercept(http.Request request) async {
    if (request.method == 'GET' && request.url.path.endsWith('/messages')) {
      final payload = onMessages?.call(request);
      if (payload != null) {
        return http.Response(
          jsonEncode(payload),
          200,
          headers: const {'content-type': 'application/json; charset=utf-8'},
        );
      }
    }
    return super.mockIntercept(request);
  }
}

void main() {
  late Client client;
  late _MessagesFakeMatrixApi api;

  setUp(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
    RoomPreviewFallback.resetForTesting();
    await AppSettings.init(loadWebConfigFile: false);
    // Даже при сохранённом false в старых настройках следов быть не должно.
    await AppSettings.hideRedactedEvents.setItem(false);
    api = _MessagesFakeMatrixApi();
    client = await prepareTestClient(loggedIn: true, httpClient: api);
    client.backgroundSync = false;
  });

  tearDown(() async {
    RoomPreviewFallback.resetForTesting();
    await client.dispose(closeDatabase: true);
  });

  Room makeRoom({String id = '!r:example.invalid', String? chatType}) {
    final room = Room(id: id, client: client);
    client.rooms.add(room);
    room.setState(
      Event(
        eventId: '\$create-$id',
        senderId: client.userID!,
        originServerTs: DateTime(2026, 12, 1),
        type: EventTypes.RoomCreate,
        content: {if (chatType != null) 'com.liza.chat.type': chatType},
        room: room,
        stateKey: '',
      ),
    );
    return room;
  }

  Event makeMessage(
    Room room,
    String id, {
    String body = 'Привет',
    bool redacted = false,
    String? sender,
    int ts = 2000,
    String? threadRootId,
  }) => Event(
    eventId: id,
    senderId: sender ?? client.userID!,
    originServerTs: DateTime.fromMillisecondsSinceEpoch(ts),
    type: EventTypes.Message,
    content: redacted
        ? <String, Object?>{}
        : {
            'msgtype': MessageTypes.Text,
            'body': body,
            if (threadRootId != null)
              'm.relates_to': {
                'rel_type': RelationshipTypes.thread,
                'event_id': threadRootId,
              },
          },
    room: room,
    status: EventStatus.synced,
    unsigned: redacted
        ? {
            'redacted_because': {
              'event_id': '\$redaction-$id',
              'sender': sender ?? client.userID!,
              'origin_server_ts': ts + 500,
              'type': EventTypes.Redaction,
              'redacts': id,
              'content': <String, Object?>{},
            },
          }
        : null,
  );

  group('Бесследное скрытие во всех типах чатов', () {
    // AC:RL-silent-message-delete/1
    test(
      'удалённое сообщение скрыто в ЛС, группе, обсуждении, канале и треде',
      () {
        for (final type in [null, channelChatType, channelDiscussionChatType]) {
          final room = makeRoom(
            id: '!r-${type ?? 'plain'}:example.invalid',
            chatType: type,
          );
          final live = makeMessage(room, r'$live', body: 'Живое');
          final deleted = makeMessage(room, r'$del', redacted: true);
          final threadDeleted = makeMessage(
            room,
            r'$tdel',
            redacted: true,
            threadRootId: r'$live',
          );

          expect(deleted.isVisibleInGui, isFalse);
          expect([deleted, live].filterByVisibleInGui(), [live]);
          expect(
            [deleted, live].filterByVisibleInGui(exceptionEventId: r'$del'),
            [live],
          );
          expect(
            [threadDeleted, live].filterByVisibleInGui(threadId: r'$live'),
            [live],
          );
        }
        expect(AppSettings.hideRedactedEvents.defaultValue, isTrue);
      },
    );

    // AC:RL-silent-message-delete/3
    test(
      'аватарки прочтения переносятся с удалённого сообщения на предыдущее',
      () {
        final room = makeRoom(id: '!receipts:example.invalid');
        const bob = '@bob:example.invalid';
        final older = makeMessage(room, r'$m1', body: 'Старое', ts: 1000);
        final deleted = makeMessage(room, r'$m2', redacted: true, ts: 2000);
        room.receiptState.global.otherUsers[bob] = LatestReceiptStateData(
          r'$m2',
          2500,
        );
        final timeline = buildPeekTimeline(room, [deleted, older]);
        final map = room.getReadReceiptsPerMessage(timeline);

        expect(map[r'$m2'], isNull);
        expect(map[r'$m1']?.any((r) => r.user.id == bob), isTrue);
      },
    );
  });

  group('Превью списка чатов без следов удаления', () {
    // AC:RL-silent-message-delete/4
    testWidgets(
      'при удалении последнего сообщения превью показывает предыдущее живое',
      (tester) async {
        final room = makeRoom(id: '!preview:example.invalid');
        final older = makeMessage(
          room,
          r'$old',
          body: 'Предыдущее сообщение',
          ts: 1000,
        );
        final deleted = makeMessage(room, r'$del', redacted: true, ts: 2000);
        room.lastEvent = deleted;
        RoomPreviewFallback.record(
          room,
          redactedEventId: deleted.eventId,
          fallback: older,
        );

        await tester.pumpWidget(
          MaterialApp(
            locale: const Locale('ru'),
            localizationsDelegates: L10n.localizationsDelegates,
            supportedLocales: L10n.supportedLocales,
            home: liza_matrix.Matrix(
              clients: [client],
              store: AppSettings.store,
              child: Scaffold(body: ChatListItem(room, onTap: () {})),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));

        expect(find.textContaining('Предыдущее сообщение'), findsOneWidget);
        expect(find.textContaining('Удалено пользователем'), findsNothing);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(minutes: 1));
      },
    );

    // AC:RL-silent-message-delete/8
    testWidgets(
      'отредактированное последнее сообщение (m.replace) показывает новый текст на всех платформах',
      (tester) async {
        for (final entry in <({String id, String? chatType, bool direct})>[
          (id: '!edit-dm:example.invalid', chatType: null, direct: true),
          (id: '!edit-group:example.invalid', chatType: null, direct: false),
          (
            id: '!edit-chan:example.invalid',
            chatType: channelChatType,
            direct: false,
          ),
        ]) {
          final room = makeRoom(id: entry.id, chatType: entry.chatType);
          const peer = '@nadya:example.invalid';
          room.setState(
            Event(
              eventId: '\$m-peer-${entry.id}',
              senderId: peer,
              originServerTs: DateTime(2026, 12, 1),
              type: EventTypes.RoomMember,
              content: const {'membership': 'join', 'displayname': 'Надя'},
              room: room,
              stateKey: peer,
            ),
          );
          if (entry.direct) {
            client.accountData['m.direct'] = BasicEvent(
              type: 'm.direct',
              content: {
                peer: [entry.id],
              },
            );
          }
          room.lastEvent = Event(
            eventId: '\$edit-${entry.id}',
            senderId: client.userID!,
            originServerTs: DateTime.fromMillisecondsSinceEpoch(3000),
            type: EventTypes.Message,
            content: const {
              'msgtype': MessageTypes.Text,
              'body': '* проверяю в чем дело',
              'm.new_content': {
                'msgtype': MessageTypes.Text,
                'body': 'проверяю в чем дело',
              },
              'm.relates_to': {
                'rel_type': RelationshipTypes.edit,
                'event_id': r'$orig',
              },
            },
            room: room,
            status: EventStatus.synced,
          );

          await tester.pumpWidget(
            MaterialApp(
              locale: const Locale('ru'),
              localizationsDelegates: L10n.localizationsDelegates,
              supportedLocales: L10n.supportedLocales,
              home: liza_matrix.Matrix(
                clients: [client],
                store: AppSettings.store,
                child: Scaffold(body: ChatListItem(room, onTap: () {})),
              ),
            ),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 200));

          expect(
            find.textContaining('проверяю в чем дело'),
            findsOneWidget,
            reason: 'чат ${entry.id} не должен показывать «Пока нет сообщений»',
          );
          expect(find.textContaining('Пока нет сообщений'), findsNothing);
          expect(find.textContaining('* проверяю'), findsNothing);

          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump(const Duration(minutes: 1));
        }
      },
      variant: _allPlatforms,
    );

    // AC:RL-silent-message-delete/8
    testWidgets(
      'холодная БД: при удалённом последнем сообщении фолбэк догружается с сервера с последней правкой и без сиротских правок',
      (tester) async {
        const roomId = '!cold-db:example.invalid';
        api.onMessages = (_) => {
          'start': 't1',
          'end': 't0',
          'chunk': [
            // Сиротская правка удалённого сообщения — не должна воскрешать его.
            {
              'type': EventTypes.Message,
              'event_id': r'$orphan-edit',
              'room_id': roomId,
              'sender': client.userID!,
              'origin_server_ts': 4000,
              'content': {
                'msgtype': MessageTypes.Text,
                'body': '* удалённый текст',
                'm.new_content': {
                  'msgtype': MessageTypes.Text,
                  'body': 'удалённый текст',
                },
                'm.relates_to': {
                  'rel_type': RelationshipTypes.edit,
                  'event_id': r'$del',
                },
              },
            },
            // Удалённое последнее сообщение.
            {
              'type': EventTypes.Message,
              'event_id': r'$del',
              'room_id': roomId,
              'sender': client.userID!,
              'origin_server_ts': 3000,
              'content': <String, Object?>{},
              'unsigned': {
                'redacted_because': {
                  'type': EventTypes.Redaction,
                  'event_id': r'$red',
                  'sender': client.userID!,
                  'origin_server_ts': 3500,
                  'redacts': r'$del',
                  'content': <String, Object?>{},
                },
              },
            },
            // Правка предыдущего живого сообщения.
            {
              'type': EventTypes.Message,
              'event_id': r'$prev-edit',
              'room_id': roomId,
              'sender': client.userID!,
              'origin_server_ts': 2500,
              'content': {
                'msgtype': MessageTypes.Text,
                'body': '* исправленное предыдущее',
                'm.new_content': {
                  'msgtype': MessageTypes.Text,
                  'body': 'исправленное предыдущее',
                },
                'm.relates_to': {
                  'rel_type': RelationshipTypes.edit,
                  'event_id': r'$prev',
                },
              },
            },
            // Оригинал предыдущего живого сообщения.
            {
              'type': EventTypes.Message,
              'event_id': r'$prev',
              'room_id': roomId,
              'sender': client.userID!,
              'origin_server_ts': 2000,
              'content': {
                'msgtype': MessageTypes.Text,
                'body': 'старое до правки',
              },
            },
          ],
        };

        final room = makeRoom(id: roomId);
        room.lastEvent = makeMessage(room, r'$del', redacted: true, ts: 3000);

        await tester.pumpWidget(
          MaterialApp(
            locale: const Locale('ru'),
            localizationsDelegates: L10n.localizationsDelegates,
            supportedLocales: L10n.supportedLocales,
            home: liza_matrix.Matrix(
              clients: [client],
              store: AppSettings.store,
              child: Scaffold(body: ChatListItem(room, onTap: () {})),
            ),
          ),
        );
        await tester.runAsync(() async {
          for (var i = 0; i < 40; i++) {
            final res = RoomPreviewFallback.resolve(
              room,
              pickPreview: previewEventFrom,
            );
            if (!res.pending) break;
            await Future<void>.delayed(const Duration(milliseconds: 10));
          }
        });
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));

        expect(find.textContaining('исправленное предыдущее'), findsOneWidget);
        expect(find.textContaining('удалённый текст'), findsNothing);
        expect(find.textContaining('старое до правки'), findsNothing);
        expect(find.textContaining('Пока нет сообщений'), findsNothing);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(minutes: 1));
      },
    );

    // AC:RL-silent-message-delete/8
    test(
      'оптимистичный откат удаления отредактированного lastEvent держится до и после sync и сбрасывается через clear',
      () {
        final room = makeRoom(id: '!opt-edit-del:example.invalid');
        final older = makeMessage(room, r'$older', body: 'Старое', ts: 1000);
        final editLast = Event(
          eventId: r'$edit-last',
          senderId: client.userID!,
          originServerTs: DateTime.fromMillisecondsSinceEpoch(2500),
          type: EventTypes.Message,
          content: const {
            'msgtype': MessageTypes.Text,
            'body': '* новое после правки',
            'm.new_content': {
              'msgtype': MessageTypes.Text,
              'body': 'новое после правки',
            },
            'm.relates_to': {
              'rel_type': RelationshipTypes.edit,
              'event_id': r'$orig-last',
            },
          },
          room: room,
        );
        room.lastEvent = editLast;

        // До удаления — показывается само отредактированное событие.
        expect(
          RoomPreviewFallback.resolve(
            room,
            pickPreview: previewEventFrom,
          ).event?.eventId,
          r'$edit-last',
        );

        // Оптимистичное удаление: превью сразу откатывается на $older.
        RoomPreviewFallback.record(
          room,
          redactedEventId: r'$edit-last',
          targetEventId: r'$orig-last',
          fallback: older,
          optimistic: true,
        );
        expect(
          RoomPreviewFallback.resolve(
            room,
            pickPreview: previewEventFrom,
          ).event?.eventId,
          r'$older',
        );

        // После /sync SDK заменяет room.lastEvent на redacted-оригинал $orig-last:
        // кэш совпадает по targetEventId без повторного запроса.
        room.lastEvent = makeMessage(
          room,
          r'$orig-last',
          redacted: true,
          ts: 2000,
        );
        final afterSync = RoomPreviewFallback.resolve(
          room,
          pickPreview: previewEventFrom,
        );
        expect(afterSync.pending, isFalse);
        expect(afterSync.event?.eventId, r'$older');

        // Rollback через clear восстанавливает живой lastEvent.
        room.lastEvent = editLast;
        RoomPreviewFallback.clear(room, redactedEventId: r'$edit-last');
        expect(
          RoomPreviewFallback.resolve(
            room,
            pickPreview: previewEventFrom,
          ).event?.eventId,
          r'$edit-last',
        );
      },
    );
  });

  group('Движок частиц и слияние ленты', () {
    // AC:RL-silent-message-delete/5
    test(
      'DissolveParticleGrid: бесшовный старт, мягкий дрейф и полное затухание',
      () {
        for (final own in [true, false]) {
          final grid = DissolveParticleGrid.build(
            bubbleSize: const Size(220, 64),
            pixelRatio: 2.0,
            seed: 42,
            ownMessage: own,
            imageWidth: 440,
            imageHeight: 128,
          );

          expect(grid.count, greaterThan(100));
          expect(grid.count, lessThanOrEqualTo(1600));

          // При t = 0 ни одна частица не сдвинута и все непрозрачны.
          grid.computeFrame(0.0, 100.0, 20.0);
          for (var i = 0; i < grid.count; i++) {
            expect(grid.fallbackAlpha[i], 255);
          }
          final startMeanX =
              grid.fallbackX.fold<double>(0, (a, b) => a + b) / grid.count;
          final startMeanY =
              grid.fallbackY.fold<double>(0, (a, b) => a + b) / grid.count;

          // В середине анимации частицы поднялись вверх и дрейфуют к центру ленты.
          grid.computeFrame(0.55, 100.0, 20.0);
          final midMeanX =
              grid.fallbackX.fold<double>(0, (a, b) => a + b) / grid.count;
          final midMeanY =
              grid.fallbackY.fold<double>(0, (a, b) => a + b) / grid.count;
          expect(midMeanY, lessThan(startMeanY));
          if (own) {
            expect(midMeanX, lessThan(startMeanX));
          } else {
            expect(midMeanX, greaterThan(startMeanX));
          }

          // При t = 1 все частицы полностью прозрачны.
          grid.computeFrame(1.0, 100.0, 20.0);
          for (var i = 0; i < grid.count; i++) {
            expect(grid.fallbackAlpha[i], 0);
          }
        }
      },
    );

    test(
      'mergeDissolvingEvents сохраняет точный порядок при множественном удалении',
      () {
        final room = makeRoom(id: '!merge:example.invalid');
        final m3 = makeMessage(room, r'$m3', body: 'Третье', ts: 3000);
        final m2 = makeMessage(room, r'$m2', redacted: true, ts: 2000);
        final m1 = makeMessage(room, r'$m1', body: 'Первое', ts: 1000);
        final raw = [m3, m2, m1];
        final visible = raw.filterByVisibleInGui();
        expect(visible.map((e) => e.eventId), [r'$m3', r'$m1']);

        final merged = mergeDissolvingEvents(
          visibleEvents: visible,
          rawTimelineEvents: raw,
          dissolving: {
            r'$m2': DissolvingMessageData(
              event: m2,
              image: null,
              imagePixelRatio: 1.0,
              bubbleSize: const Size(120, 44),
              rowHeight: 52,
              rowWidth: 400,
              bubbleOffsetInRow: const Offset(240, 4),
              ownMessage: true,
              fallbackColor: Colors.deepPurple,
              nextOlderEventId: r'$m1',
            ),
          },
        );
        expect(merged.map((e) => e.eventId), [r'$m3', r'$m2', r'$m1']);
      },
    );
  });

  group('Виджет рассыпания и лента на всех платформах', () {
    // AC:RL-silent-message-delete/6
    testWidgets(
      'MessageDissolveTile рассыпает снимок, схлопывает высоту и освобождает текстуру',
      (tester) async {
        final room = makeRoom(id: '!tile:example.invalid');
        final event = makeMessage(room, r'$m1', body: 'Удаляемое');
        final image = await tester.runAsync(
          () => _solidImage(160, 48, Colors.indigo),
        );
        final data = DissolvingMessageData(
          event: event,
          image: image,
          imagePixelRatio: 1.0,
          bubbleSize: const Size(160, 48),
          rowHeight: 60,
          rowWidth: 360,
          bubbleOffsetInRow: const Offset(180, 6),
          ownMessage: true,
          fallbackColor: Colors.indigo,
        );
        addTearDown(data.dispose);

        var completed = false;
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SizedBox(
                width: 360,
                child: MessageDissolveTile(
                  data: data,
                  onCompleted: () {
                    completed = true;
                    data.dispose();
                  },
                ),
              ),
            ),
          ),
        );

        final startHeight = tester
            .getSize(find.byType(MessageDissolveTile))
            .height;
        expect(startHeight, closeTo(60, 0.5));
        expect(completed, isFalse);

        // В середине анимации высота уже начала схлопываться.
        await tester.pump(const Duration(milliseconds: 350));
        final midHeight = tester
            .getSize(find.byType(MessageDissolveTile))
            .height;
        expect(midHeight, lessThan(startHeight));
        expect(midHeight, greaterThan(0));

        // После 520 мс анимация завершается и освобождает текстуру.
        await tester.pump(const Duration(milliseconds: 250));
        expect(completed, isTrue);
        expect(data.isDisposed, isTrue);
      },
      variant: _allPlatforms,
    );

    // AC:RL-silent-message-delete/7
    testWidgets(
      'ChatEventList проигрывает рассыпание, убирает без следа и поддерживает rollback',
      (tester) async {
        tester.view.physicalSize = const Size(400, 800);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);

        final room = makeRoom(id: '!list:example.invalid');
        final keep = makeMessage(room, r'$keep', body: 'Остаётся', ts: 1000);
        final target = makeMessage(
          room,
          r'$target',
          body: 'Рассыпается',
          ts: 2000,
        );
        final timeline = buildPeekTimeline(room, [target, keep]);

        late StateSetter rebuild;
        final ctrl = _FakeChatCtrl(
          room,
          timeline,
          onFinish: () => rebuild(() {}),
        );
        addTearDown(() {
          MessageDissolveCoordinator.disposeFor(ctrl);
          ctrl.scrollController.dispose();
        });

        await tester.pumpWidget(
          MaterialApp(
            locale: const Locale('ru'),
            localizationsDelegates: L10n.localizationsDelegates,
            supportedLocales: L10n.supportedLocales,
            home: Provider<liza_matrix.MatrixState>.value(
              value: _MatrixStateStub(client),
              child: Scaffold(
                body: StatefulBuilder(
                  builder: (context, setState) {
                    rebuild = setState;
                    return ChatEventList(controller: ctrl);
                  },
                ),
              ),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 100));
        expect(find.textContaining('Рассыпается'), findsOneWidget);
        expect(find.textContaining('Остаётся'), findsOneWidget);

        // Запускаем локальное удаление с захватом снимка.
        final data = DissolvingMessageData.captureFromBubbleKey(
          event: target,
          bubbleKey: ctrl.bubbleKeyOf(target.eventId),
          ownMessage: true,
          devicePixelRatio: 1.0,
          fallbackColor: Colors.blue,
          nextOlderEventId: keep.eventId,
        );
        expect(data, isNotNull);

        final coordinator = MessageDissolveCoordinator.forController(ctrl);
        coordinator.startLocalDelete(target.eventId, data: data);
        rebuild(() {});
        await tester.pump();

        expect(find.byType(MessageDissolveTile), findsOneWidget);
        expect(find.textContaining('Рассыпается'), findsNothing);
        expect(find.textContaining('Остаётся'), findsOneWidget);

        // Даём анимации завершиться: плитка исчезает, текстура освобождена.
        await tester.pump(const Duration(milliseconds: 600));
        await tester.pump();
        expect(find.byType(MessageDissolveTile), findsNothing);
        expect(find.textContaining('Рассыпается'), findsNothing);
        expect(find.textContaining('удалил сообщение'), findsNothing);
        expect(data!.isDisposed, isTrue);

        // При ошибке сети rollback возвращает сообщение в ленту.
        coordinator.rollbackLocalDelete(target.eventId);
        rebuild(() {});
        await tester.pump();
        expect(find.textContaining('Рассыпается'), findsOneWidget);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 30));
      },
      variant: _allPlatforms,
    );
  });
}

// ignore_for_file: depend_on_referenced_packages

import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:matrix/matrix.dart';

import 'package:liza/utils/confirmed_read_state.dart';
import 'package:liza/utils/journey.dart';
import 'package:liza/utils/read_receipt_outbox.dart';
import 'package:liza/utils/unread_count_fetch.dart';
import 'package:liza/utils/unread_dot.dart';
import 'package:liza/utils/unseen_messages.dart';

import 'media_qoe_test_support.dart';
import 'test_client.dart';

class _ReadApi extends FakeMatrixApi {
  final bodies = <Map<String, dynamic>>[];
  final readMarkerRooms = <String>[];
  final contextRequests = <String>[];
  final contextEvents = <Map<String, dynamic>>[];
  final messagePages = <String, Map<String, dynamic>>{};
  final statusByRoom = <String, int>{};
  int status = 200;

  @override
  FutureOr<http.Response> mockIntercept(http.Request request) {
    if (request.url.path.endsWith('/read_markers')) {
      final parts = request.url.pathSegments;
      final roomIdx = parts.indexOf('rooms');
      final roomId = roomIdx >= 0 && roomIdx + 1 < parts.length
          ? Uri.decodeComponent(parts[roomIdx + 1])
          : '';
      readMarkerRooms.add(roomId);
      bodies.add(jsonDecode(request.body) as Map<String, dynamic>);
      final code = statusByRoom[roomId] ?? status;
      return http.Response(
        code == 200 ? '{}' : '{"errcode":"M_UNKNOWN","error":"fail"}',
        code,
        headers: {'content-type': 'application/json'},
      );
    }
    if (request.url.path.contains('/context/')) {
      contextRequests.add(Uri.decodeComponent(request.url.path));
      return http.Response(
        jsonEncode({'start': 's0', 'end': 'tok1', 'events_before': []}),
        200,
        headers: {'content-type': 'application/json'},
      );
    }
    if (request.url.path.endsWith('/messages')) {
      final from = request.url.queryParameters['from'] ?? 'tok1';
      final page = messagePages[from];
      if (page != null) {
        return http.Response(
          jsonEncode(page),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      return http.Response(
        jsonEncode({'start': from, 'end': null, 'chunk': contextEvents}),
        200,
        headers: {'content-type': 'application/json'},
      );
    }
    return super.mockIntercept(request);
  }
}

class _MemoryStore implements ReadReceiptOutboxStore {
  final data = <String, String>{};
  @override
  Future<String?> read(String key) async => data[key];
  @override
  Future<void> write(String key, String? value) async {
    if (value == null) {
      data.remove(key);
    } else {
      data[key] = value;
    }
  }
}

Event _msg(
  Room room,
  String id, {
  String sender = '@other:example.invalid',
  int ts = 1000,
  String body = 'msg',
}) => Event(
  eventId: id,
  senderId: sender,
  originServerTs: DateTime.fromMillisecondsSinceEpoch(ts),
  type: EventTypes.Message,
  content: {'msgtype': 'm.text', 'body': body},
  room: room,
  status: EventStatus.synced,
);

void main() {
  late Client client;
  late _ReadApi api;
  late _MemoryStore store;
  late Room room;
  late RecordingSink sink;
  late DateTime now;
  final outbox = ReadReceiptOutbox.instance;

  Future<void> sync() async {
    client.onSync.add(SyncUpdate(nextBatch: 'b${now.millisecondsSinceEpoch}'));
    await Future<void>.delayed(Duration.zero);
    await outbox.flush(client);
    await outbox.settle(client);
  }

  setUp(() async {
    api = _ReadApi();
    client = await prepareTestClient(loggedIn: true, httpClient: api);
    store = _MemoryStore();
    now = DateTime.fromMillisecondsSinceEpoch(1700000000000);
    outbox.reset();
    ReadReceiptOutbox.enableDueTimer = false;
    outbox.store = store;
    outbox.now = () => now;
    UnreadCountFetch.reset();
    UnreadCountFetch.inForeground = () => true;
    UnreadCountFetch.clock = () => now;
    UnseenOrderCache.reset();
    sink = RecordingSink();
    Journey.sink = sink;
    Journey.resetForTest();
    room = Room(
      id: '!sys:example.invalid',
      client: client,
      membership: Membership.join,
    );
    room.lastEvent = _msg(room, r'$m3', ts: 3000);
    client.rooms.add(room);
  });

  tearDown(() async {
    ReadReceiptOutbox.enableDueTimer = false;
    outbox.reset();
    UnreadCountFetch.reset();
    UnseenOrderCache.reset();
    Journey.sink = null;
    await client.dispose(closeDatabase: true);
  });

  group('U1 — ReadReceiptOutbox convergence & ownership', () {
    test(
      'pending запись в muted/m.notice комнате (notif == 0) НЕ закрывается на sync до HTTP ACK',
      () async {
        room.notificationCount = 0;
        room.highlightCount = 0;

        outbox.intend(room, r'$m3', public: false, owned: true);
        await sync();

        // Главная защита от read_stuck в Liza · Алерты (prod) и muted-чатах:
        // без своей квитанции и без ACK нулевой счётчик не смеет закрыть запись.
        expect(outbox.openCount(client), 1);
        expect(api.bodies, isEmpty);

        // Имитируем сетевой сбой исходного запроса и передачу в outbox.
        outbox.failed(room, r'$m3', TimeoutException('net'));
        outbox.release(room, dueNow: true);
        await sync();

        expect(api.bodies, hasLength(1));
        expect(api.bodies.single['m.read.private'], r'$m3');
        expect(api.bodies.single['m.fully_read'], r'$m3');

        // После HTTP 200 (state == acked) + notif == 0 запись сходится.
        await sync();
        expect(outbox.openCount(client), 0);
        final recorded = sink.finishes
            .cast<Map<String, Object?>>()
            .where((e) => e['kind'] == 'read_receipt')
            .single;
        expect(recorded['outcome'], 'confirmed_resent');
      },
    );

    test(
      'adopt старого провалившегося курсора НЕ вытесняет более новое намерение в outbox',
      () async {
        room.notificationCount = 2;
        outbox.intend(room, r'$m2', public: false, owned: true);
        outbox.intend(room, r'$m3', public: false, owned: true);

        // Поздний сбой старого запроса на $m2 не должен перезаписать $m3.
        outbox.adopt(room, r'$m2', public: false);
        outbox.release(room, dueNow: true);
        await sync();

        expect(api.bodies, hasLength(1));
        expect(api.bodies.single['m.read.private'], r'$m3');
      },
    );

    test(
      'per-client due timer досылает осиротевшую квитанцию без нового onSync',
      () async {
        ReadReceiptOutbox.enableDueTimer = true;
        room.notificationCount = 1;
        outbox.intend(room, r'$m3', public: false, owned: true);
        outbox.release(room, dueNow: true);

        // Ждём срабатывания встроенного таймера (~2с) без ручного sync().
        await Future<void>.delayed(const Duration(milliseconds: 2300));
        expect(api.bodies, hasLength(1));
        expect(api.bodies.single['m.read.private'], r'$m3');
        expect(
          ConfirmedReadState.existing(client)?.acknowledgedCursorFor(room),
          r'$m3',
        );
      },
    );
  });

  group('U4 — ConfirmedReadState ACK-anchor & UnreadCountFetch', () {
    test(
      'сценарий Новокошонова (sync_stall + own_empty): локальный ACK-anchor сохраняет точный счёт 1 вместо сырого 4, не скрывая новое сообщение',
      () async {
        final m1 = _msg(room, r'$m1', ts: 1000, body: 'msg1');
        final m2 = _msg(room, r'$m2', ts: 2000, body: 'msg2');
        final m3 = _msg(room, r'$m3', ts: 3000, body: 'msg3');

        // Сохраняем в локальную БД комнаты 3 события (от новых к старым).
        await client.database.transaction(() async {
          await client.database.storeEventUpdate(
            room.id,
            m1,
            EventUpdateType.timeline,
            client,
          );
          await client.database.storeEventUpdate(
            room.id,
            m2,
            EventUpdateType.timeline,
            client,
          );
          await client.database.storeEventUpdate(
            room.id,
            m3,
            EventUpdateType.timeline,
            client,
          );
        });

        // Клиент получил HTTP 200 на $m2, но /sync завис: receiptState и
        // fullyRead в SDK пусты (own_empty), а notificationCount = 4.
        room.lastEvent = m3;
        room.notificationCount = 4;
        ConfirmedReadState.forClient(client).recordAcknowledgedCursor(
          room,
          r'$m2',
        );

        // Якорь не потерян!
        expect(room.unreadCountAnchor, r'$m2');
        // Новое сообщение $m3 после $m2 честно остаётся непрочитанным!
        expect(room.hasUnseenMessages, isTrue);

        await UnseenOrderCache.reconcileRoom(room);
        final dot = UnreadDotState.of(room);
        expect(dot.unread, isTrue);
        expect(dot.exact, 1, reason: 'ровно одно сообщение ($m3) новее $m2');
        expect(dot.displayCount, 1);
        expect(dot.displayLabel, '1');
      },
    );

    test(
      'ACK-anchor изолирован по аккаунту и сбрасывается при leave',
      () async {
        final crs = ConfirmedReadState.forClient(client);
        crs.recordAcknowledgedCursor(room, r'$m2');
        expect(crs.acknowledgedCursorFor(room), r'$m2');

        client.onSync.add(
          SyncUpdate(
            nextBatch: 'leave1',
            rooms: RoomsUpdate(leave: {room.id: LeftRoomUpdate()}),
          ),
        );
        await Future<void>.delayed(Duration.zero);
        expect(crs.acknowledgedCursorFor(room), isNull);
      },
    );

    test(
      'UnreadCountFetch временная ошибка истекает через retryCooldown и повторяется',
      () async {
        room.notificationCount = 5;
        room.receiptState.global.latestOwnReceipt = LatestReceiptStateData(
          r'$m1',
          1000,
        );
        room.lastEvent = _msg(room, r'$m3', ts: 3000);
        var calls = 0;
        UnreadCountFetch.fetcher = (r, anchor) async {
          calls++;
          if (calls == 1) throw TimeoutException('transient');
          return 2;
        };

        UnreadCountFetch.want(room, r'$m1', r'$m3');
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(calls, 1);
        expect(UnreadCountFetch.lookup(room, r'$m1', r'$m3'), isNull);

        // Внутри cooldown повторный want не шлёт сеть.
        now = now.add(const Duration(seconds: 10));
        UnreadCountFetch.want(room, r'$m1', r'$m3');
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(calls, 1);

        // После retryCooldown повторный want успешно досчитывает точное число.
        now = now.add(UnreadCountFetch.retryCooldown);
        UnreadCountFetch.want(room, r'$m1', r'$m3');
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(calls, 2);
        expect(UnreadCountFetch.lookup(room, r'$m1', r'$m3'), 2);
      },
    );

    test(
      'UnreadCountFetch поздний ответ старого запроса НЕ перезаписывает результат более свежего',
      () async {
        room.notificationCount = 3;
        room.receiptState.global.latestOwnReceipt = LatestReceiptStateData(
          r'$m1',
          1000,
        );
        final slowOld = Completer<int?>();
        final fastNew = Completer<int?>();
        var call = 0;
        UnreadCountFetch.fetcher = (r, anchor) {
          call++;
          return call == 1 ? slowOld.future : fastNew.future;
        };

        room.lastEvent = _msg(room, r'$m2', ts: 2000);
        UnreadCountFetch.want(room, r'$m1', r'$m2');
        await Future<void>.delayed(Duration.zero);
        expect(call, 1);

        // Пришло новое сообщение $m3 пока первый запрос ещё в полёте.
        room.lastEvent = _msg(room, r'$m3', ts: 3000);
        UnreadCountFetch.want(room, r'$m1', r'$m3');
        await Future<void>.delayed(Duration.zero);
        expect(call, 2);

        fastNew.complete(2);
        await Future<void>.delayed(const Duration(milliseconds: 10));
        expect(UnreadCountFetch.lookup(room, r'$m1', r'$m3'), 2);

        // Поздний ответ старого запроса завершается после нового — игнорируется.
        slowOld.complete(99);
        await Future<void>.delayed(const Duration(milliseconds: 10));
        expect(UnreadCountFetch.lookup(room, r'$m1', r'$m3'), 2);
        expect(UnreadCountFetch.lookup(room, r'$m1', r'$m2'), isNull);
      },
    );

    test(
      'UnreadCountFetch ограничивает подсчёт границей захваченного lastId',
      () async {
        room.notificationCount = 5;
        room.receiptState.global.latestOwnReceipt = LatestReceiptStateData(
          r'$m1',
          1000,
        );
        room.lastEvent = _msg(room, r'$m2', ts: 2000);
        // Сервер возвращает 4 события после $m1, но $m2 — второе из них.
        api.contextEvents.addAll([
          {
            'event_id': r'$m2a',
            'type': EventTypes.Message,
            'sender': '@other:example.invalid',
            'origin_server_ts': 1500,
            'content': {'msgtype': 'm.text', 'body': 'a'},
          },
          {
            'event_id': r'$m2',
            'type': EventTypes.Message,
            'sender': '@other:example.invalid',
            'origin_server_ts': 2000,
            'content': {'msgtype': 'm.text', 'body': 'b'},
          },
          {
            'event_id': r'$m3_after_snapshot',
            'type': EventTypes.Message,
            'sender': '@other:example.invalid',
            'origin_server_ts': 3000,
            'content': {'msgtype': 'm.text', 'body': 'c'},
          },
          {
            'event_id': r'$m4_after_snapshot',
            'type': EventTypes.Message,
            'sender': '@other:example.invalid',
            'origin_server_ts': 4000,
            'content': {'msgtype': 'm.text', 'body': 'd'},
          },
        ]);

        UnreadCountFetch.want(room, r'$m1', r'$m2');
        await Future<void>.delayed(const Duration(milliseconds: 30));
        expect(
          UnreadCountFetch.lookup(room, r'$m1', r'$m2'),
          2,
          reason: r'события новее lastId ($m2) не должны раздувать снимок',
        );
      },
    );

    test(
      'UnseenOrderCache.countFor не отдаёт устаревшее завышенное число после сдвига квитанции',
      () async {
        final m1 = _msg(room, r'$m1', ts: 1000);
        final m2 = _msg(room, r'$m2', ts: 2000);
        final m3 = _msg(room, r'$m3', ts: 3000);
        await client.database.transaction(() async {
          for (final e in [m1, m2, m3]) {
            await client.database.storeEventUpdate(
              room.id,
              e,
              EventUpdateType.timeline,
              client,
            );
          }
        });
        room.lastEvent = m3;
        room.notificationCount = 2;
        room.receiptState.global.ownPrivate = LatestReceiptStateData(r'$m1', 1);

        await UnseenOrderCache.reconcileRoom(room);
        expect(UnseenOrderCache.countFor(room), (known: true, count: 2));

        // Сдвигаем квитанцию вперёд на $m2 — до следующего reconcile старое «2»
        // больше не должно отдаваться.
        room.receiptState.global.ownPrivate = LatestReceiptStateData(r'$m2', 2);
        final stale = UnseenOrderCache.countFor(room);
        expect(stale.known, isFalse);
        expect(stale.count, isNull);

        await UnseenOrderCache.reconcileRoom(room);
        expect(UnseenOrderCache.countFor(room), (known: true, count: 1));
      },
    );

    test(
      'Новокшонов (точный сценарий): 1 прочитано (ACK m1), 3 новых (m2..m4), '
      'устаревшая SDK-квитанция m0, нет локального порядка → серверный дочёт '
      'стартует от m1 и отдаёт ровно 3 (не 4)',
      () async {
        room.receiptState.global.latestOwnReceipt = LatestReceiptStateData(
          r'$m0',
          1000,
        );
        room.roomAccountData['m.fully_read'] = BasicEvent(
          type: 'm.fully_read',
          content: {'event_id': r'$m0'},
        );
        room.notificationCount = 4;

        // Пользователь прочитал m1, сервер вернул HTTP 200 (но /sync ещё не
        // доставил эхо квитанции).
        ConfirmedReadState.forClient(client).recordAcknowledgedCursor(
          room,
          r'$m1',
          notify: true,
        );
        // Пришли 3 новых сообщения m2..m4 (локального порядка для m1 нет).
        room.lastEvent = _msg(room, r'$m4', ts: 4000);
        expect(room.unreadCountAnchor, r'$m1');
        expect(room.unseenBranch, isNot('own_empty'));

        api.contextEvents.addAll([
          {
            'event_id': r'$m2',
            'type': EventTypes.Message,
            'sender': '@other:example.invalid',
            'origin_server_ts': 2000,
            'content': {'msgtype': 'm.text', 'body': 'two'},
          },
          {
            'event_id': r'$m3',
            'type': EventTypes.Message,
            'sender': '@other:example.invalid',
            'origin_server_ts': 3000,
            'content': {'msgtype': 'm.text', 'body': 'three'},
          },
          {
            'event_id': r'$m4',
            'type': EventTypes.Message,
            'sender': '@other:example.invalid',
            'origin_server_ts': 4000,
            'content': {'msgtype': 'm.text', 'body': 'four'},
          },
        ]);

        UnreadCountFetch.want(room, room.unreadCountAnchor!, r'$m4');
        await Future<void>.delayed(const Duration(milliseconds: 30));
        expect(
          api.contextRequests.single,
          contains(r'/context/$m1'),
          reason: 'дочёт обязан стартовать от подтверждённого ACK m1, а не от устаревшего m0',
        );
        expect(UnreadCountFetch.lookup(room, r'$m1', r'$m4'), 3);

        // Если /sync доставил m.fully_read == m1, но m.receipt ещё застрял на m0,
        // unreadCountAnchor обязан по-прежнему выбирать m1 (не m0!).
        room.roomAccountData['m.fully_read'] = BasicEvent(
          type: 'm.fully_read',
          content: {'event_id': r'$m1'},
        );
        expect(room.unreadCountAnchor, r'$m1');

        // Если позже /sync принёс более свежую квитанцию m5 с другого устройства,
        // SDK снова имеет приоритет над старым ACK m1.
        room.receiptState.global.latestOwnReceipt = LatestReceiptStateData(
          r'$m5',
          5000,
        );
        expect(room.unreadCountAnchor, r'$m5');
      },
    );

    test(
      'UnreadCountFetch продолжает пагинацию при пустом chunk и непустом end (Matrix spec)',
      () async {
        room.notificationCount = 2;
        room.receiptState.global.latestOwnReceipt = LatestReceiptStateData(
          r'$m0',
          1000,
        );
        room.lastEvent = _msg(room, r'$m2', ts: 2000);
        api.messagePages['tok1'] = {
          'start': 'tok1',
          'end': 'tok2',
          'chunk': <Map<String, dynamic>>[],
        };
        api.messagePages['tok2'] = {
          'start': 'tok2',
          'end': null,
          'chunk': [
            {
              'event_id': r'$m1',
              'type': EventTypes.Message,
              'sender': '@other:example.invalid',
              'origin_server_ts': 1500,
              'content': {'msgtype': 'm.text', 'body': 'one'},
            },
            {
              'event_id': r'$m2',
              'type': EventTypes.Message,
              'sender': '@other:example.invalid',
              'origin_server_ts': 2000,
              'content': {'msgtype': 'm.text', 'body': 'two'},
            },
          ],
        };
        UnreadCountFetch.want(room, r'$m0', r'$m2');
        await Future<void>.delayed(const Duration(milliseconds: 30));
        expect(UnreadCountFetch.lookup(room, r'$m0', r'$m2'), 2);
      },
    );

    test(
      'ReadReceiptOutbox: timer → transient 503 → backoff retry без /sync, '
      'ошибка первой комнаты не блокирует вторую',
      () async {
        final room2 = Room(
          id: '!unread2:example.invalid',
          client: client,
          membership: Membership.join,
        );
        room2.lastEvent = _msg(room2, r'$r2_m1', ts: 1500);
        room2.notificationCount = 1;
        client.rooms.add(room2);

        ReadReceiptOutbox.enableDueTimer = true;
        ReadReceiptOutbox.immediateDueDelay = const Duration(milliseconds: 60);
        ReadReceiptOutbox.transientBackoffDelays = const [
          Duration(milliseconds: 120),
        ];
        outbox.now = DateTime.now;
        addTearDown(() => ReadReceiptOutbox.enableDueTimer = false);

        api.statusByRoom[room.id] = 503;
        api.statusByRoom[room2.id] = 200;

        final gen1 = outbox.intend(room, r'$m1', public: false, owned: true);
        final gen2 = outbox.intend(
          room2,
          r'$r2_m1',
          public: false,
          owned: true,
        );
        outbox.release(room, dueNow: true, eventId: r'$m1', generation: gen1);
        outbox.release(
          room2,
          dueNow: true,
          eventId: r'$r2_m1',
          generation: gen2,
        );

        // Первый срабатывающий таймер: room падает 503, но room2
        // доставляется в том же проходе (continue, не return)!
        await Future<void>.delayed(const Duration(milliseconds: 140));
        expect(api.readMarkerRooms, contains(room.id));
        expect(api.readMarkerRooms, contains(room2.id));
        expect(
          ConfirmedReadState.forClient(client).acknowledgedCursorFor(room2),
          r'$r2_m1',
        );

        // Сеть для room починилась; без единого /sync таймер backoff
        // автоматически доставляет room!
        api.statusByRoom[room.id] = 200;
        await Future<void>.delayed(const Duration(milliseconds: 220));
        expect(
          api.readMarkerRooms.where((id) => id == room.id).length,
          greaterThanOrEqualTo(2),
          reason: 'таймер backoff обязан повторить доставку без /sync',
        );
        expect(
          ConfirmedReadState.forClient(client).acknowledgedCursorFor(room),
          r'$m1',
        );
      },
    );

    test(
      'ReadReceiptOutbox: generation защищает новое намерение от старого release '
      'и detach отменяет работу при logout во время restore/запроса',
      () async {
        final gen1 = outbox.intend(room, r'$m1', public: false, owned: true);
        final gen2 = outbox.intend(room, r'$m2', public: false, owned: true);
        expect(gen2, greaterThan(gen1));

        // Старый экран вызывает release со старым поколением — новое owned
        // намерение $m2 НЕ должно потерять владение.
        outbox.release(room, dueNow: true, eventId: r'$m1', generation: gen1);
        await outbox.flush(client);
        expect(api.bodies, isEmpty);

        // Повторное intend с тем же eventId выдаёт НОВОЕ поколение: старый
        // release первого экрана не снимает владение второго экрана.
        final gen2b = outbox.intend(room, r'$m2', public: false, owned: true);
        expect(gen2b, greaterThan(gen2));
        outbox.release(room, dueNow: true, eventId: r'$m2', generation: gen2);
        await outbox.flush(client);
        expect(api.bodies, isEmpty);

        // detach(client) при logout немедленно отвязывает очередь и не даёт
        // позднему adopt() воскресить её.
        outbox.detach(client);
        expect(outbox.openCount(client), 0);
        outbox.adopt(room, r'$m2', public: false, generation: gen2b);
        expect(outbox.openCount(client), 0);
      },
    );

    test(
      'ReadReceiptOutbox: backoff на 503/429 соблюдается и на /sync до истечения паузы',
      () async {
        api.status = 503;
        final gen = outbox.intend(room, r'$m1', public: false, owned: true);
        outbox.release(room, dueNow: true, eventId: r'$m1', generation: gen);

        // Первая попытка падает 503 → выставляет backoff 5 с.
        await outbox.flush(client);
        expect(api.bodies, hasLength(1));

        // Повторный /sync через 1 с НЕ должен долбить сервер внутри backoff.
        now = now.add(const Duration(seconds: 1));
        await outbox.flush(client);
        expect(api.bodies, hasLength(1));

        // После истечения 5 с backoff следующий /sync успешно доставляет.
        api.status = 200;
        now = now.add(const Duration(seconds: 5));
        await outbox.flush(client);
        expect(api.bodies, hasLength(2));
      },
    );

    test(
      'ReadReceiptOutbox: первая ошибка 429 (Retry-After) в failed() '
      'сохраняется через release(dueNow: true) и adopt()',
      () async {
        final gen = outbox.intend(room, r'$m1', public: false, owned: true);
        final rateLimit = MatrixException(
          http.Response(
            '{"errcode":"M_LIMIT_EXCEEDED","error":"Too Many Requests","retry_after_ms":15000}',
            429,
          ),
        );
        outbox.failed(room, r'$m1', rateLimit, generation: gen);
        outbox.release(room, dueNow: true, eventId: r'$m1', generation: gen);
        outbox.adopt(room, r'$m1', public: false, generation: gen);

        // Через 10 с (< 15 с Retry-After) /sync НЕ должен слать запрос раньше срока.
        now = now.add(const Duration(seconds: 10));
        await outbox.flush(client);
        expect(api.bodies, isEmpty);

        // Через 16 с (>= 15 с Retry-After) запрос уходит и доставляется.
        now = now.add(const Duration(seconds: 6));
        await outbox.flush(client);
        expect(api.bodies, hasLength(1));
      },
    );
  });
}

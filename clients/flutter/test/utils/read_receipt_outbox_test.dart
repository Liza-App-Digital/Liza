// ledger:RL-read-receipt-outbox
// ignore_for_file: depend_on_referenced_packages

import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:matrix/matrix.dart';

import 'package:liza/utils/journey.dart';
import 'package:liza/utils/read_receipt_outbox.dart';

import 'media_qoe_test_support.dart';
import 'test_client.dart';

/// Намерение «прочитал» доживает до сервера: диск, сходимость по sync,
/// бюджет досылок (спека 2026-12-11-read-receipt-convergent-outbox-design).

class _Api extends FakeMatrixApi {
  final bodies = <Map<String, dynamic>>[];
  final accountData = <Map<String, dynamic>>[];
  int status = 200;

  @override
  FutureOr<http.Response> mockIntercept(http.Request request) {
    if (request.url.path.endsWith('/read_markers')) {
      bodies.add(jsonDecode(request.body) as Map<String, dynamic>);
      return http.Response(
        status == 200 ? '{}' : '{"errcode":"M_UNKNOWN","error":"x"}',
        status,
        headers: {'content-type': 'application/json'},
      );
    }
    if (request.url.path.endsWith('/account_data/m.marked_unread')) {
      accountData.add(jsonDecode(request.body) as Map<String, dynamic>);
      return http.Response('{}', 200);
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

Event _event(Room room, String id) => Event(
  eventId: id,
  senderId: '@other:example.invalid',
  originServerTs: DateTime.fromMillisecondsSinceEpoch(5000),
  type: EventTypes.Message,
  content: {'msgtype': 'm.text', 'body': 'hi'},
  room: room,
);

void main() {
  late Client client;
  late _Api api;
  late _MemoryStore store;
  late Room room;
  late RecordingSink sink;
  late DateTime now;
  final outbox = ReadReceiptOutbox.instance;

  Future<void> sync() async {
    client.onSync.add(SyncUpdate(nextBatch: 'n${now.millisecond}'));
    await Future<void>.delayed(Duration.zero);
    await outbox.flush(client);
    await outbox.settle(client);
  }

  List<Map<String, Object?>> receipts() => sink.finishes
      .cast<Map<String, Object?>>()
      .where((e) => e['kind'] == 'read_receipt')
      .toList();

  setUp(() async {
    api = _Api();
    client = await prepareTestClient(loggedIn: true, httpClient: api);
    store = _MemoryStore();
    now = DateTime.fromMillisecondsSinceEpoch(1000000000);
    outbox.reset();
    outbox.store = store;
    outbox.now = () => now;
    sink = RecordingSink();
    Journey.sink = sink;
    Journey.resetForTest();
    room = Room(
      id: '!outbox:example.invalid',
      client: client,
      membership: Membership.join,
    );
    room.lastEvent = _event(room, r'$last');
    room.notificationCount = 3;
    client.rooms.add(room);
  });

  tearDown(() async {
    outbox.reset();
    Journey.sink = null;
    await client.dispose(closeDatabase: true);
  });

  test('AC-1/AC-4: намерение переживает смерть процесса и уходит тем же '
      'курсором, не lastEvent', () async {
    outbox.intend(room, r'$cursor', public: false);
    await outbox.settle(client);
    outbox.dropMemory();
    expect(outbox.openCount(client), 0);
    await outbox.restore(client);
    // AC:RL-read-receipt-outbox/1
    expect(outbox.openCount(client), 1);
    await sync();
    // AC:RL-read-receipt-outbox/1 AC:RL-read-receipt-outbox/4
    expect(api.bodies, hasLength(1));
    expect(api.bodies.single['m.read.private'], r'$cursor');
    expect(api.bodies.single['m.fully_read'], r'$cursor');
    room.notificationCount = 0;
    await sync();
    final e = receipts().single;
    expect(e['outcome'], 'confirmed_resent');
    expect(e['restored'], isTrue);
    expect(outbox.openCount(client), 0);
    expect(store.data, isEmpty, reason: 'закрытое не остаётся на диске');
  });

  test('AC-2: ACK без сходимости → не больше 3 досылок, затем '
      'dropped_budget', () async {
    outbox.intend(room, r'$cursor', public: false, owned: true);
    outbox.acked(room, r'$cursor');
    await sync();
    expect(api.bodies, isEmpty, reason: 'своя квитанция ещё может прийти');
    for (var i = 0; i < 6; i++) {
      now = now.add(ReadReceiptOutbox.ackGrace);
      await sync();
    }
    // AC:RL-read-receipt-outbox/2
    expect(api.bodies, hasLength(ReadReceiptOutbox.maxResends));
    final e = receipts().single;
    expect(e['outcome'], 'dropped_budget');
    expect(e['attempts'], ReadReceiptOutbox.maxResends);
    // AC:RL-read-receipt-outbox/7
    expect(receipts(), hasLength(1));
  });

  test('AC-2: сходимость по своей квитанции в sync снимает запись без '
      'досылки', () async {
    outbox.intend(room, r'$cursor', public: false, owned: true);
    outbox.acked(room, r'$cursor');
    room.receiptState.global.latestOwnReceipt = LatestReceiptStateData(
      r'$cursor',
      1,
    );
    await sync();
    // AC:RL-read-receipt-outbox/2
    expect(receipts().single['outcome'], 'confirmed');
    expect(receipts().single['acked'], isTrue);
    expect(api.bodies, isEmpty);
  });

  test('AC-3: одна запись на комнату, новое намерение вытесняет '
      'старое', () async {
    outbox.intend(room, r'$a', public: false);
    outbox.intend(room, r'$b', public: false);
    // AC:RL-read-receipt-outbox/3
    expect(outbox.openCount(client), 1);
    now = now.add(ReadReceiptOutbox.pendingGrace);
    await sync();
    expect(api.bodies.single['m.read.private'], r'$b');
  });

  test('экран чата владеет своим запросом: outbox не дублирует, пока не '
      'release', () async {
    outbox.intend(room, r'$cursor', public: false, owned: true);
    now = now.add(ReadReceiptOutbox.pendingGrace * 3);
    await sync();
    expect(api.bodies, isEmpty);
    outbox.release(room);
    await sync();
    expect(api.bodies, hasLength(1));
  });

  test('AC-5: сетевой сбой действия уведомления оставляет запись, '
      'досылка на sync', () async {
    api.status = 503;
    await expectLater(
      sendReadMarkerViaOutbox(
        room,
        r'$push',
        writer: ReadReceiptWriter.notifAction,
      ),
      throwsA(anything),
    );
    // AC:RL-read-receipt-outbox/5
    expect(outbox.openCount(client), 1);
    expect(store.data, isNotEmpty);
    api.status = 200;
    await sync();
    expect(api.bodies.last['m.read.private'], r'$push');
    room.notificationCount = 0;
    await sync();
    final e = receipts().single;
    expect(e['writer'], 'notif_action');
    expect(e['outcome'], 'confirmed_resent');
    expect(e['err'], 'http5xx');
  });

  test('временный сбой сети не тратит бюджет досылок: после 5 неудачных sync '
      'прочтение всё равно уходит', () async {
    api.status = 503;
    await expectLater(
      sendReadMarkerViaOutbox(
        room,
        r'$flaky',
        writer: ReadReceiptWriter.notifAction,
      ),
      throwsA(anything),
    );
    for (var i = 0; i < 5; i++) {
      now = now.add(const Duration(minutes: 2));
      await sync();
    }
    expect(outbox.openCount(client), 1);
    expect(api.bodies.length, greaterThanOrEqualTo(6));
    api.status = 200;
    now = now.add(const Duration(minutes: 2));
    await sync();
    expect(api.bodies.last['m.read.private'], r'$flaky');
    room.notificationCount = 0;
    await sync();
    expect(receipts().single['outcome'], 'confirmed_resent');
  });

  // AC:RL-read-receipt-outbox/5
  test('LABA-3230 AC-9: действие уведомления снимает ручную пометку '
      '«непрочитанное»', () async {
    room.roomAccountData['m.marked_unread'] = BasicEvent(
      type: 'm.marked_unread',
      content: {'unread': true},
    );
    expect(room.markedUnread, isTrue);
    await sendReadMarkerViaOutbox(
      room,
      r'$push',
      writer: ReadReceiptWriter.notifAction,
    );
    expect(api.accountData.single['unread'], isFalse);
    expect(api.bodies.last['m.read.private'], r'$push');
  });

  test('AC-5: 4xx действия уведомления — failed_permanent, без '
      'повторов', () async {
    api.status = 403;
    await expectLater(
      sendReadMarkerViaOutbox(
        room,
        r'$push',
        writer: ReadReceiptWriter.desktopSeen,
      ),
      throwsA(anything),
    );
    // AC:RL-read-receipt-outbox/5
    expect(outbox.openCount(client), 0);
    expect(receipts().single['outcome'], 'failed_permanent');
    expect(receipts().single['writer'], 'desktop_seen');
    expect(receipts().single['err'], 'http4xx');
    await sync();
    expect(api.bodies, hasLength(1));
  });

  test('сутки без сходимости → dropped_ttl', () async {
    outbox.intend(room, r'$cursor', public: false, owned: true);
    now = now.add(ReadReceiptOutbox.maxAge + const Duration(minutes: 1));
    await sync();
    expect(receipts().single['outcome'], 'dropped_ttl');
  });
}

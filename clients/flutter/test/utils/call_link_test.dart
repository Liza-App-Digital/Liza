// ledger:RL-call-link-server-source
//
// «Ссылка на созвон» берётся у сервера, а не только из локального кеша:
// потерянная локально запись не должна прятать трубку при живом событии.
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';

import 'package:liza/utils/call_link.dart';
import 'package:liza/utils/journey.dart';

import 'media_qoe_test_support.dart';
import 'test_client.dart';

const _roomId = '!cl:fakeServer.notExisting';
final _path =
    '/client/v3/rooms/!cl%3AfakeServer.notExisting/state/io.element.call_link';

Future<(Client, Room, FakeMatrixApi)> _setup({String? localUrl}) async {
  final api = FakeMatrixApi();
  final client = await prepareTestClient(loggedIn: true, httpClient: api);
  while (client.prevBatch == null) {
    await client.onSync.stream.first;
  }
  await client.handleSync(
    SyncUpdate(
      nextBatch: 'n',
      rooms: RoomsUpdate(
        join: {
          _roomId: JoinedRoomUpdate(
            state: [
              if (localUrl != null)
                MatrixEvent(
                  type: CallLink.eventType,
                  stateKey: '',
                  content: {'url': localUrl},
                  senderId: '@a:fakeServer.notExisting',
                  eventId: r'$cl',
                  originServerTs: DateTime.utc(2026, 9, 1),
                ),
            ],
          ),
        },
      ),
    ),
  );
  final room = client.getRoomById(_roomId)!;
  await room.postLoad();
  return (client, room, api);
}

void main() {
  // AC:RL-call-link-server-source/7
  for (final missing in [false, true]) {
    test('поздний GET (404=$missing) не отменяет изменение state', () async {
      final (client, room, api) = await _setup();
      addTearDown(() => client.dispose(closeDatabase: true));
      var calls = 0;
      api.api['GET']![_path] = (_) {
        calls++;
        return missing
            ? {'errcode': 'M_NOT_FOUND', 'error': 'gone'}
            : {'url': 'https://old.example'};
      };
      final chat = CallLink.sync(room);
      final details = CallLink.sync(room, force: true);
      room.setState(
        StrippedStateEvent(
          type: CallLink.eventType,
          content: {'url': 'https://new.example'},
          stateKey: '',
          senderId: client.userID!,
        ),
      );
      expect(await chat, isFalse);
      expect(await details, isFalse);
      expect(calls, 1);
      expect(CallLink.urlOf(room), 'https://new.example');
      expect(await CallLink.sync(room), isTrue);
      expect(calls, 2);
    });
  }

  test('ответ предыдущей сессии не применяется после выхода', () async {
    final (client, room, api) = await _setup();
    addTearDown(() => client.dispose(closeDatabase: true));
    api.api['GET']![_path] = (_) => {'url': 'https://old.example'};
    final pending = CallLink.sync(room);
    client.accessToken = null;
    expect(await pending, isFalse);
    expect(CallLink.urlOf(room), isNull);
  });

  // AC:RL-call-link-server-source/1
  test('локально пусто, на сервере ссылка — подтягивается', () async {
    final (_, room, api) = await _setup();
    expect(CallLink.urlOf(room), isNull);
    api.api['GET']![_path] = (_) => {'url': 'https://telemost.yandex.ru/j/1'};
    expect(await CallLink.sync(room, force: true), isTrue);
    expect(CallLink.urlOf(room), 'https://telemost.yandex.ru/j/1');
  });

  // AC:RL-call-link-server-source/2
  test('на сервере ссылки нет (M_NOT_FOUND) — локальная снимается', () async {
    final (_, room, api) = await _setup(localUrl: 'https://old.example/j/1');
    expect(CallLink.urlOf(room), isNotNull);
    api.api['GET']![_path] = (_) => {
      'errcode': 'M_NOT_FOUND',
      'error': 'Event not found.',
    };
    expect(await CallLink.sync(room, force: true), isTrue);
    expect(CallLink.urlOf(room), isNull);
  });

  // AC:RL-call-link-server-source/3
  test('сбой сервера не затирает показанную ссылку', () async {
    final (_, room, api) = await _setup(localUrl: 'https://keep.example/j/1');
    api.api['GET']![_path] = (_) => {'errcode': 'M_UNKNOWN', 'error': 'boom'};
    expect(await CallLink.sync(room, force: true), isFalse);
    expect(CallLink.urlOf(room), 'https://keep.example/j/1');
  });

  // AC:RL-call-link-server-source/4
  test('совпадает с сервером — перерисовка не нужна', () async {
    final (_, room, api) = await _setup(localUrl: 'https://same.example/j/1');
    api.api['GET']![_path] = (_) => {'url': 'https://same.example/j/1'};
    expect(await CallLink.sync(room, force: true), isFalse);
  });

  // AC:RL-call-link-server-source/5
  // Окончательный отказ сервера (комната в превью/инвайте) — без повторного
  // запроса на каждое открытие чата до истечения TTL.
  test('M_FORBIDDEN запоминается до TTL', () async {
    CallLink.resetChecksForTest();
    final (_, room, api) = await _setup(localUrl: 'https://keep.example/j/2');
    var calls = 0;
    api.api['GET']![_path] = (_) {
      calls++;
      return {'errcode': 'M_FORBIDDEN', 'error': 'no'};
    };
    expect(await CallLink.sync(room, force: true), isFalse);
    expect(await CallLink.sync(room), isFalse);
    expect(calls, 1);
    expect(CallLink.urlOf(room), 'https://keep.example/j/2');
  });

  // AC:RL-call-link-copy/7 — ledger:RL-call-link-copy
  test('не-http(s) ссылку из state не показываем; пробелы обрезаем', () async {
    for (final bad in [
      'file:///etc/hosts',
      'intent:#Intent;end',
      'tel:+7',
      '   ',
      '@x:y',
    ]) {
      final (_, room, _) = await _setup(localUrl: bad);
      expect(CallLink.urlOf(room), isNull, reason: bad);
    }
    final (_, room, _) = await _setup(localUrl: '  HTTPS://t.example/j/1 ');
    expect(CallLink.urlOf(room), 'HTTPS://t.example/j/1');
  });

  // AC:RL-call-link-copy/9 — ledger:RL-call-link-copy
  test(
    'сверка с сервером нормализует так же, как urlOf: нет ложного расхождения',
    () async {
      final (_, room, api) = await _setup(localUrl: 'https://x.example/j/1');
      api.api['GET']![_path] = (_) => {'url': '  https://x.example/j/1 '};
      expect(await CallLink.sync(room, force: true), isFalse);

      final (_, room2, api2) = await _setup();
      api2.api['GET']![_path] = (_) => {'url': 'file:///etc/hosts'};
      expect(await CallLink.sync(room2, force: true), isFalse);
      expect(CallLink.urlOf(room2), isNull);
    },
  );

  test('датчик call_link фиксирует все исходы без URL и roomId, TTL изолирован по аккаунту', () async {
    final sink = RecordingSink();
    Journey.sink = sink;
    Journey.resetForTest();
    CallLink.resetChecksForTest();
    addTearDown(() {
      Journey.sink = null;
      CallLink.resetChecksForTest();
    });

    final (client1, room1, api1) = await _setup();
    addTearDown(() => client1.dispose(closeDatabase: true));

    // missing_local
    api1.api['GET']![_path] = (_) => {'url': 'https://secret-meet.example/j/42'};
    expect(await CallLink.sync(room1, force: true), isTrue);
    expect(sink.finishes.last['kind'], 'call_link');
    expect(sink.finishes.last['outcome'], 'missing_local');
    expect(jsonEncode(sink.finishes.last), isNot(contains('secret-meet')));
    expect(jsonEncode(sink.finishes.last), isNot(contains(_roomId)));

    // consistent
    expect(await CallLink.sync(room1, force: true), isFalse);
    expect(sink.finishes.last['outcome'], 'consistent');

    // mismatch
    api1.api['GET']![_path] = (_) => {'url': 'https://other-meet.example/j/99'};
    expect(await CallLink.sync(room1, force: true), isTrue);
    expect(sink.finishes.last['outcome'], 'mismatch');

    // stale_local (M_NOT_FOUND)
    api1.api['GET']![_path] = (_) => {'errcode': 'M_NOT_FOUND', 'error': 'gone'};
    expect(await CallLink.sync(room1, force: true), isTrue);
    expect(sink.finishes.last['outcome'], 'stale_local');

    // probe_failed (M_FORBIDDEN)
    api1.api['GET']![_path] = (_) => {'errcode': 'M_FORBIDDEN', 'error': 'no'};
    expect(await CallLink.sync(room1, force: true), isFalse);
    expect(sink.finishes.last['outcome'], 'probe_failed');

    // Изоляция _checkedAt по аккаунту: второй аккаунт с тем же roomId НЕ блокируется TTL первого.
    final api2 = FakeMatrixApi();
    var calls2 = 0;
    api2.api['GET']![_path] = (_) {
      calls2++;
      return {'url': 'https://acc2.example/j/1'};
    };
    final client2 = Client(
      'Second Account',
      httpClient: api2,
      database: client1.database,
      verificationMethods: const {},
    )..homeserver = client1.homeserver
     ..accessToken = client1.accessToken;
    addTearDown(() => client2.dispose(closeDatabase: false));
    final room2 = Room(id: _roomId, client: client2);
    expect(await CallLink.sync(room2), isTrue);
    expect(calls2, 1);
  });
}

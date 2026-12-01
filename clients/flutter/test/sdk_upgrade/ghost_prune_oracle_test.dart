// ledger:RL-matrix-sdk-upgrade
// AC:RL-matrix-sdk-upgrade/11
//
// Оракул чистки призраков (AC-11). Снят на matrix 4.1.0 (25.11.2026).
// SDK-зависимые места `pruneGhostRooms`: точечное удаление через
// `handleSync(leave)` + вычистка архива в памяти (С3: `archivedRooms` удалён)
// и `clientHasUnsentEvents` (С1: файловые плейсхолдеры `sendingFilePlaceholders`
// заменены кэшем байт по txid). Обязаны остаться: призрак уходит из списка и
// архива, живая комната и её сообщения не тронуты, сервер не трогаем
// (ни /leave, ни /forget), неотправленный файл блокирует полный ресинк.
// Отбор/лимиты (ghost_rooms.dart) от SDK не зависят — их держит
// RL-ghost-room-local-prune, здесь не дублируем.

// ignore_for_file: depend_on_referenced_packages

import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';

import 'package:liza/utils/ghost_room_prune.dart';

import '../utils/test_client.dart';
import 'sdk_adapter.dart';

const _host = 'fakeServer.notExisting';
const _ghost = '!ghost-oracle:$_host';
const _alive = '!alive-oracle:$_host';
const _sasha = '@sasha:$_host';

String _roomPath(String roomId) =>
    '/client/v3/rooms/${Uri.encodeComponent(roomId)}';

String _probePath(String roomId, String me) =>
    '${_roomPath(roomId)}/state/m.room.member/${Uri.encodeComponent(me)}';

RawEvent _msg(String id, String body, DateTime at) => rawEvent(
  type: EventTypes.Message,
  sender: _sasha,
  eventId: id,
  ts: at.millisecondsSinceEpoch,
  content: {'msgtype': MessageTypes.Text, 'body': body},
);

void main() {
  late FakeMatrixApi api;
  late Client client;
  late String me;

  setUp(() async {
    api = FakeMatrixApi();
    client = await prepareTestClient(loggedIn: true, httpClient: api);
    while (client.prevBatch == null) {
      await client.onSync.stream.first;
    }
    me = client.userID!;
    final old = DateTime.utc(2026, 10, 7, 16);
    await seedRoom(
      client,
      _ghost,
      timeline: [_msg(r'$lost', 'потерянное', old)],
      notificationCount: 1,
    );
    // Тоже нет в /joined_rooms (сервер отстаёт), но пробник говорит join —
    // живая комната; её сообщения обязаны пережить чистку.
    await seedRoom(
      client,
      _alive,
      timeline: [
        _msg(r'$alive1', 'живое 1', old),
        _msg(r'$alive2', 'живое 2', old.add(const Duration(minutes: 1))),
      ],
    );
    api.api['GET']!['/client/v3/joined_rooms'] = (_) => {
      'joined_rooms': [
        for (final r in client.rooms)
          if (r.id != _ghost && r.id != _alive) r.id,
      ],
    };
    api.api['GET']![_probePath(_ghost, me)] = (_) => {
      'errcode': 'M_FORBIDDEN',
      'error': 'not in room',
    };
    api.api['GET']![_probePath(_alive, me)] = (_) => {'membership': 'join'};
  });

  tearDown(() => client.dispose(closeDatabase: true));

  test('точечное удаление: призрак ушёл из списка и архива, живая цела, '
      'сервер не тронут AC:RL-matrix-sdk-upgrade/11', () async {
    final removed = <String>[];
    var resyncs = 0;
    FakeMatrixApi.calledEndpoints.clear();

    await pruneGhostRooms(
      client,
      seenInSync: {},
      onRemoved: removed.add,
      onResync: () => resyncs++,
      hasUnsentEvents: (_) async => true,
      jitter: Duration.zero,
    );

    expect(resyncs, 0);
    expect(removed, [_ghost]);
    expect(client.getRoomById(_ghost), isNull);
    expect(archivedRoomIds(client), isNot(contains(_ghost)));

    final alive = client.getRoomById(_alive);
    expect(alive, isNotNull);
    expect(alive!.membership, Membership.join);
    expect(alive.lastEvent?.eventId, r'$alive2');
    expect((await client.database.getEventById(r'$alive1', alive)), isNotNull);

    final called = FakeMatrixApi.calledEndpoints.keys;
    for (final roomId in [_ghost, _alive]) {
      expect(called, isNot(contains('${_roomPath(roomId)}/leave')));
      expect(called, isNot(contains('${_roomPath(roomId)}/forget')));
    }
    expect(called, contains(_probePath(_alive, me)));
  });

  test(
    'неотправленный файл (упал upload) → clientHasUnsentEvents=true, '
    'вместо ресинка — точечное удаление AC:RL-matrix-sdk-upgrade/11',
    () async {
      expect(await clientHasUnsentEvents(client), isFalse);

      api.api['POST']!['/media/v3/upload?filename=file.jpeg'] = (_) => {
        'errcode': 'M_FORBIDDEN',
        'error': 'upload denied',
      };
      final alive = client.getRoomById(_alive)!;
      await sendFile(
        alive,
        MatrixFile(bytes: Uint8List.fromList([1, 2, 3]), name: 'file.jpeg'),
        txid: 'oracle-unsent',
      ).then<void>((_) {}, onError: (_) {});

      expect(
        await clientHasUnsentEvents(client),
        isTrue,
        reason: 'упавший файл — неотправленное, ресинк стёр бы его',
      );

      var resyncs = 0;
      final removed = <String>[];
      await pruneGhostRooms(
        client,
        seenInSync: {},
        onRemoved: removed.add,
        onResync: () => resyncs++,
        jitter: Duration.zero,
      );
      expect(resyncs, 0);
      expect(client.prevBatch, isNotNull, reason: 'since не сброшен');
      expect(removed, [_ghost]);
      expect(client.getRoomById(_alive), isNotNull);
      expect(await clientHasUnsentEvents(client), isTrue);
    },
  );
}

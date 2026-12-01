// С3 (matrix 16.0.4): SDK 12.0 убрал кэш архива из Client. LizaClient
// возвращает его, чтобы архивный чат открывался по `/rooms/archive/:roomid`
// и по ссылке, а открытый чат после выхода не превращался в peek-заглушку
// (ChatPage берёт комнату через `getRoomById`). Страж поведения до 12.0.

import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';

import 'package:liza/utils/liza_client.dart';

import 'test_client.dart';

const _archived = '!5345234234:example.com';
const _joined = '!726s6s6q:example.com';

void main() {
  late LizaClient client;
  late FakeMatrixApi api;

  setUp(() async {
    api = FakeMatrixApi();
    client =
        await prepareTestClient(loggedIn: true, httpClient: api) as LizaClient;
  });
  tearDown(() async {
    await Future<void>.delayed(const Duration(milliseconds: 50));
    await client.dispose(closeDatabase: true);
  });

  Future<void> sync(RoomsUpdate rooms) => client.handleSync(
    SyncUpdate(
      nextBatch: 'n${DateTime.now().microsecondsSinceEpoch}',
      rooms: rooms,
    ),
  );

  test('loadArchive → архивная комната находится по getRoomById', () async {
    expect(client.getRoomById(_archived), isNull);

    final archive = await client.loadArchive();

    expect(archive.map((r) => r.id), contains(_archived));
    final room = client.getRoomById(_archived);
    expect(room, isNotNull);
    expect(room!.membership, Membership.leave);
    expect(client.rooms.map((r) => r.id), isNot(contains(_archived)));
  });

  test(
    'выход по синку: комната уходит из списка, но открывается как leave',
    () async {
      final before = client.getRoomById(_joined);
      expect(before?.membership, Membership.join);

      await sync(RoomsUpdate(leave: {_joined: LeftRoomUpdate()}));

      expect(client.rooms.map((r) => r.id), isNot(contains(_joined)));
      final after = client.getRoomById(_joined);
      expect(
        after,
        same(before),
        reason: 'тот же объект: открытый чат не теряет состояние',
      );
      expect(after!.membership, Membership.leave);
      expect(client.archivedRoomIds, contains(_joined));
    },
  );

  test('повторное вступление вынимает комнату из архива', () async {
    await sync(RoomsUpdate(leave: {_joined: LeftRoomUpdate()}));
    await sync(RoomsUpdate(join: {_joined: JoinedRoomUpdate()}));

    expect(client.archivedRoomIds, isNot(contains(_joined)));
    final room = client.getRoomById(_joined);
    expect(room?.membership, Membership.join);
    expect(client.rooms.map((r) => r.id), contains(_joined));
  });

  test('forget вычищает комнату из архива', () async {
    final path = '/client/v3/rooms/${Uri.encodeComponent(_archived)}/forget';
    api.api['POST']![path] = (_) => {};
    await client.loadArchive();
    await client.getRoomById(_archived)!.forget();
    expect(client.getRoomById(_archived), isNull);
  });

  test('clearArchivesFromCache вычищает архив', () async {
    await client.loadArchive();
    expect(client.getRoomById(_archived), isNotNull);
    client.clearArchivesFromCache();
    expect(client.getRoomById(_archived), isNull);
  });
}

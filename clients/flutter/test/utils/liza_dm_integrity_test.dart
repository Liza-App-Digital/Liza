import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';

import 'package:liza/utils/liza_dm.dart';
import 'test_client.dart';

const _liza = '@liza:bots.liza.ru';
const _nadya = '@nadezhda.rozental:synapse.liza.laba.prodamus.tech';

void _setMember(
  Room room,
  String userId,
  String membership, {
  String? senderId,
}) {
  room.setState(
    Event(
      type: EventTypes.RoomMember,
      eventId: '\$${room.id}-member-$userId',
      senderId: senderId ?? userId,
      originServerTs: DateTime.now(),
      room: room,
      content: {'membership': membership},
      stateKey: userId,
    ),
  );
}

void main() {
  late Client client;

  List<Map<String, Object?>> putDirectBodies() {
    final path =
        '/client/v3/user/${Uri.encodeComponent(client.userID!)}/account_data/m.direct';
    final raw = FakeMatrixApi.calledEndpoints[path] ?? const <dynamic>[];
    return [
      for (final item in raw)
        Map<String, Object?>.from(
          (item is String ? jsonDecode(item) : item) as Map,
        ),
    ];
  }

  setUp(() async {
    client = await prepareTestClient(loggedIn: true);
    client.rooms.clear();
    FakeMatrixApi.client = client;
    FakeMatrixApi.calledEndpoints.clear();
  });

  tearDown(() => client.dispose(closeDatabase: true));

  group('findLizaAssistantDm — защита от чужих DM и групп с Лизой', () {
    test('игнорирует свежую личку с человеком, куда пригласили Лизу', () {
      final selfId = client.userID!;
      final nadyaDm = Room(
        id: '!nadya:example.invalid',
        client: client,
        summary: RoomSummary.fromJson({
          'm.joined_member_count': 3,
          'm.invited_member_count': 0,
          'm.heroes': [_nadya, _liza],
        }),
      );
      _setMember(nadyaDm, selfId, 'join');
      _setMember(nadyaDm, _nadya, 'join');
      _setMember(nadyaDm, _liza, 'join');

      final realLizaDm = Room(
        id: '!liza-main:example.invalid',
        client: client,
        summary: RoomSummary.fromJson({
          'm.joined_member_count': 2,
          'm.invited_member_count': 0,
          'm.heroes': [_liza],
        }),
      );
      _setMember(realLizaDm, selfId, 'join');
      _setMember(realLizaDm, _liza, 'join');

      // Чат с Надей свежее и стоит первым в client.rooms.
      client.rooms.addAll([nadyaDm, realLizaDm]);
      client.accountData['m.direct'] = BasicEvent(
        type: 'm.direct',
        content: {
          _liza: [realLizaDm.id],
          _nadya: [nadyaDm.id],
        },
      );

      expect(findLizaAssistantDm(client, _liza)?.id, realLizaDm.id);
    });

    test('игнорирует чужой DM по m.direct даже без загруженного summary', () {
      final nadyaDm = Room(id: '!nadya-lazy:example.invalid', client: client);
      _setMember(nadyaDm, _liza, 'join');
      client.rooms.add(nadyaDm);
      client.accountData['m.direct'] = BasicEvent(
        type: 'm.direct',
        content: {
          _nadya: [nadyaDm.id],
        },
      );

      expect(findLizaAssistantDm(client, _liza), isNull);
    });

    test(
      'предпочитает валидный DM из m.direct перед безымянной 2-участной группой',
      () {
        final selfId = client.userID!;
        final unnamedGroup = Room(
          id: '!group-2:example.invalid',
          client: client,
          summary: RoomSummary.fromJson({
            'm.joined_member_count': 2,
            'm.invited_member_count': 0,
          }),
        );
        _setMember(unnamedGroup, selfId, 'join');
        _setMember(unnamedGroup, _liza, 'join');

        final realLizaDm = Room(
          id: '!liza-main:example.invalid',
          client: client,
          summary: RoomSummary.fromJson({
            'm.joined_member_count': 2,
            'm.invited_member_count': 0,
          }),
        );
        _setMember(realLizaDm, selfId, 'join');
        _setMember(realLizaDm, _liza, 'join');

        client.rooms.addAll([unnamedGroup, realLizaDm]);
        client.accountData['m.direct'] = BasicEvent(
          type: 'm.direct',
          content: {
            _liza: [realLizaDm.id],
          },
        );

        expect(findLizaAssistantDm(client, _liza)?.id, realLizaDm.id);
      },
    );

    test('сохраняет самолечение настоящего 1:1 DM с Лизой без m.direct', () {
      final selfId = client.userID!;
      final realLizaDm = Room(
        id: '!liza-unmapped:example.invalid',
        client: client,
        summary: RoomSummary.fromJson({
          'm.joined_member_count': 2,
          'm.invited_member_count': 0,
          'm.heroes': [_liza],
        }),
      );
      _setMember(realLizaDm, selfId, 'join');
      _setMember(realLizaDm, _liza, 'join');
      client.rooms.add(realLizaDm);

      expect(findLizaAssistantDm(client, _liza)?.id, realLizaDm.id);
    });
  });

  group('healPoisonedLizaDirectChats — очистка отравленного m.direct', () {
    test(
      'удаляет дубль чужого DM из ключа Лизы и возвращает собеседника',
      () async {
        final selfId = client.userID!;
        final lizaDm = Room(
          id: '!liza-main:example.invalid',
          client: client,
          summary: RoomSummary.fromJson({'m.joined_member_count': 2}),
        );
        _setMember(lizaDm, selfId, 'join');
        _setMember(lizaDm, _liza, 'join');

        final nadyaDm = Room(
          id: '!nadya:example.invalid',
          client: client,
          summary: RoomSummary.fromJson({
            'm.joined_member_count': 2,
            'm.heroes': [_nadya],
          }),
        );
        _setMember(nadyaDm, selfId, 'join');
        _setMember(nadyaDm, _nadya, 'join');
        _setMember(nadyaDm, _liza, 'leave', senderId: selfId);

        client.rooms.addAll([nadyaDm, lizaDm]);
        client.accountData['m.direct'] = BasicEvent(
          type: 'm.direct',
          content: {
            _liza: [lizaDm.id, nadyaDm.id],
            _nadya: [nadyaDm.id],
          },
        );

        // До очистки кэш directChatMatrixID указывает на Лизу.
        expect(nadyaDm.directChatMatrixID, _liza);

        final removed = await healPoisonedLizaDirectChats(client, _liza);

        expect(removed, {nadyaDm.id});
        expect(putDirectBodies(), [
          {
            _liza: [lizaDm.id],
            _nadya: [nadyaDm.id],
          },
        ]);
        expect(client.directChats[_liza], [lizaDm.id]);
        expect(client.directChats[_nadya], [nadyaDm.id]);
        // Кэш directChatMatrixID инвалидируется и сразу возвращает Надю.
        expect(nadyaDm.directChatMatrixID, _nadya);
      },
    );

    test(
      'не трогает чистый m.direct с основным DM, запросом и mini App',
      () async {
        final selfId = client.userID!;
        final mainDm = Room(
          id: '!liza-main:example.invalid',
          client: client,
          summary: RoomSummary.fromJson({'m.joined_member_count': 2}),
        );
        final reqDm = Room(
          id: '!liza-req:example.invalid',
          client: client,
          summary: RoomSummary.fromJson({'m.joined_member_count': 2}),
        );
        final appDm = Room(
          id: '!liza-app:example.invalid',
          client: client,
          summary: RoomSummary.fromJson({'m.joined_member_count': 2}),
        );
        for (final r in [mainDm, reqDm, appDm]) {
          _setMember(r, selfId, 'join');
          _setMember(r, _liza, 'join');
        }
        client.rooms.addAll([mainDm, reqDm, appDm]);
        client.accountData['m.direct'] = BasicEvent(
          type: 'm.direct',
          content: {
            _liza: [mainDm.id, reqDm.id, appDm.id],
          },
        );

        final removed = await healPoisonedLizaDirectChats(client, _liza);

        expect(removed, isEmpty);
        expect(putDirectBodies(), isEmpty);
      },
    );
  });
}

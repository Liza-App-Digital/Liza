import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';

import 'package:liza/utils/accepted_direct_chat.dart';
import 'invite_test_data.dart';

const _peer = '@anna:office.example';
const _self = '@tester:user.liza.ru';
const _id = '!accepted:office.example';

void main() {
  late Client client;

  setUp(() async {
    client = await directoryTestClient('user.liza.ru');
    FakeMatrixApi.client = client;
    FakeMatrixApi.calledEndpoints.clear();
  });
  tearDown(() async => client.dispose());

  List<dynamic> writes() =>
      FakeMatrixApi
          .calledEndpoints['/client/v3/user/${Uri.encodeComponent(_self)}/account_data/m.direct'] ??
      const [];

  Room conversation({
    String? target = _self,
    String author = _peer,
    Membership membership = Membership.join,
    int count = 2,
    bool space = false,
    String id = _id,
  }) {
    final room = Room(
      id: id,
      client: client,
      membership: membership,
      summary: RoomSummary.fromJson({'m.joined_member_count': count}),
    );
    room.setState(
      Event(
        type: EventTypes.RoomCreate,
        senderId: author,
        eventId: '\$creation',
        stateKey: '',
        originServerTs: DateTime.now(),
        room: room,
        content: {
          if (target != null) 'io.liza.direct_to': target,
          if (space) 'type': 'm.space',
        },
      ),
    );
    client.rooms.add(room);
    return room;
  }

  test(
    'принятый диалог привязан к автору один раз, прежняя история цела',
    () async {
      const other = '@maxim:user.liza.ru';
      client.accountData['m.direct'] = BasicEvent(
        type: 'm.direct',
        content: {
          other: ['!personal:user.liza.ru'],
          _peer: ['!older:office.example'],
        },
      );
      final room = conversation();
      expect(room.isDirectChat, isFalse);
      expect(await restoreAcceptedDirectChat(room), isTrue);
      expect(room.directChatMatrixID, _peer);
      expect(await restoreAcceptedDirectChat(room), isFalse);
      final raw = writes().single;
      expect(raw is String ? jsonDecode(raw) : raw, {
        other: ['!personal:user.liza.ru'],
        _peer: ['!older:office.example', _id],
      });
    },
  );

  test(
    'до принятия, после выхода, чужой адресат и группа остаются без изменений',
    () async {
      for (final room in [
        conversation(membership: Membership.invite),
        conversation(membership: Membership.leave),
        conversation(target: null),
        conversation(target: '@alice:user.liza.ru'),
        conversation(author: '@sam:user.liza.ru'),
        conversation(author: '@bot:bots.liza.ru'),
        conversation(count: 3),
        conversation(space: true),
      ]) {
        expect(await restoreAcceptedDirectChat(room), isFalse);
      }
      expect(writes(), isEmpty);
    },
  );

  test('существующая привязка к другому контакту не переписывается', () async {
    client.accountData['m.direct'] = BasicEvent(
      type: 'm.direct',
      content: {
        '@other:office.example': [_id],
      },
    );
    expect(await restoreAcceptedDirectChat(conversation()), isFalse);
    expect(writes(), isEmpty);
  });

  test(
    'параллельное открытие двух принятых диалогов сохраняет обе записи',
    () async {
      final results = await Future.wait([
        restoreAcceptedDirectChat(conversation()),
        restoreAcceptedDirectChat(
          conversation(
            author: '@oleg:work.example',
            id: '!second:work.example',
          ),
        ),
      ]);
      expect(results, [true, true]);
      expect(client.directChats, {
        _peer: [_id],
        '@oleg:work.example': ['!second:work.example'],
      });
    },
  );
}

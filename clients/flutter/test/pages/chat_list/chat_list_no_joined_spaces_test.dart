// ignore_for_file: depend_on_referenced_packages
// ledger:RL-chat-list-no-joined-spaces
//
// Компании (пространства) не показываются строкой в ленте чатов «Все» и
// «Непрочитанные» — только на левой панели и во вкладке «Компании».
// Фильтр — РЕАЛЬНЫЙ roomMatchesFilter на реальных Room.
import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';

import 'package:liza/pages/chat_list/chat_list.dart';

import '../../utils/test_client.dart';

void main() {
  late Client client;

  setUp(() async {
    client = await prepareTestClient(loggedIn: true);
    client.rooms.clear();
  });

  tearDown(() async {
    await Future<void>.delayed(const Duration(milliseconds: 50));
    await client.dispose(closeDatabase: true);
  });

  Room addRoom(
    String id, {
    bool space = false,
    Membership membership = Membership.join,
    int notificationCount = 0,
  }) {
    final room = Room(
      id: id,
      client: client,
      membership: membership,
      notificationCount: notificationCount,
    );
    room.setState(
      Event(
        eventId: '\$create-$id',
        senderId: client.userID!,
        originServerTs: DateTime.fromMillisecondsSinceEpoch(1000),
        type: EventTypes.RoomCreate,
        stateKey: '',
        content: {if (space) 'type': 'm.space'},
        room: room,
      ),
    );
    client.rooms.add(room);
    return room;
  }

  bool matches(Room r, ActiveFilter f) =>
      roomMatchesFilter(r, f, isBotOrAi: (_) => false);

  test('AC-1: компания, где я состою, не видна в «Все» и «Непрочитанных», '
      'но видна в «Компаниях» — AC:RL-chat-list-no-joined-spaces/1', () {
    final company = addRoom('!laba', space: true, notificationCount: 1);
    expect(matches(company, ActiveFilter.allChats), isFalse);
    expect(matches(company, ActiveFilter.unread), isFalse);
    expect(matches(company, ActiveFilter.spaces), isTrue);
  });

  test('AC-2: приглашение в компанию остаётся в «Все» и «Непрочитанных» '
      '— AC:RL-chat-list-no-joined-spaces/2', () {
    final invite = addRoom(
      '!invite',
      space: true,
      membership: Membership.invite,
    );
    expect(matches(invite, ActiveFilter.allChats), isTrue);
    expect(matches(invite, ActiveFilter.unread), isTrue);
  });

  test('AC-3: обычный чат и непрочитанный чат по-прежнему видны '
      '— AC:RL-chat-list-no-joined-spaces/3', () {
    final group = addRoom('!group');
    final unread = addRoom('!unread', notificationCount: 2);
    expect(matches(group, ActiveFilter.allChats), isTrue);
    expect(matches(unread, ActiveFilter.allChats), isTrue);
    expect(matches(unread, ActiveFilter.unread), isTrue);
  });
}

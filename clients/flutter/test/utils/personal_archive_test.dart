// ignore_for_file: depend_on_referenced_packages

import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';

import 'package:liza/utils/personal_archive.dart';

import 'test_client.dart';

/// Личный архив (как в Telegram) — правило «чат в архиве / вернулся в список».
///
/// Запрос Романа Мамуткина 20.12: «чтобы владелец чата мог перемещать чат в
/// архив через меню, которое вылазит через длинный тап». Решение владельца
/// 21.12 — личный архив: чат пропадает из списка только у меня, я остаюсь
/// участником и владельцем.
///
/// ledger:RL-personal-archive
void main() {
  late Client client;
  const roomId = '!archived:example.invalid';
  const archivedAt = 10000;

  setUp(() async {
    client = await prepareTestClient(loggedIn: true);
  });

  tearDown(() async {
    await client.dispose(closeDatabase: true);
  });

  Room newRoom({int? archivedTs = archivedAt}) {
    final room = Room(id: roomId, client: client, membership: Membership.join);
    if (archivedTs != null) {
      room.roomAccountData['m.tag'] = BasicEvent(
        type: 'm.tag',
        content: {
          'tags': {
            personalArchiveTag: {'ts': archivedTs},
          },
        },
      );
    }
    return room;
  }

  Event message(Room room, {required String sender, required int ts}) => Event(
    eventId: '\$m$ts',
    senderId: sender,
    originServerTs: DateTime.fromMillisecondsSinceEpoch(ts),
    type: EventTypes.Message,
    content: {'msgtype': 'm.text', 'body': 'x'},
    room: room,
  );

  void mute(Room room) {
    client.accountData['m.push_rules'] = BasicEvent(
      type: 'm.push_rules',
      content: {
        'global': {
          'override': [
            {
              'rule_id': room.id,
              'default': false,
              'enabled': true,
              'conditions': [
                {'kind': 'event_match', 'key': 'room_id', 'pattern': room.id},
              ],
              'actions': [],
            },
          ],
        },
      },
    );
  }

  test('AC:RL-personal-archive/1 без тега чат не в архиве', () {
    expect(isPersonallyArchived(newRoom(archivedTs: null)), isFalse);
  });

  test('AC:RL-personal-archive/2 с тегом, старые сообщения — в архиве', () {
    final room = newRoom();
    room.lastEvent = message(room, sender: '@other:x', ts: archivedAt - 1);
    expect(personalArchivedAt(room), archivedAt);
    expect(isPersonallyArchived(room), isTrue);
  });

  test('AC:RL-personal-archive/3 уведомления включены, после архивации написал '
      'другой — чат вернулся в список', () {
    final room = newRoom();
    room.lastEvent = message(room, sender: '@other:x', ts: archivedAt + 1);
    expect(room.pushRuleState, PushRuleState.notify); // sanity
    expect(isPersonallyArchived(room), isFalse);
  });

  test('AC:RL-personal-archive/4 своё сообщение чат из архива не достаёт', () {
    final room = newRoom();
    room.lastEvent = message(room, sender: client.userID!, ts: archivedAt + 1);
    expect(isPersonallyArchived(room), isTrue);
  });

  test('AC:RL-personal-archive/5 уведомления выключены — чат остаётся в архиве '
      'и при новых сообщениях', () {
    final room = newRoom();
    mute(room);
    room.lastEvent = message(room, sender: '@other:x', ts: archivedAt + 1);
    expect(room.pushRuleState, isNot(PushRuleState.notify)); // sanity
    expect(isPersonallyArchived(room), isTrue);
  });

  test('AC:RL-personal-archive/6 покинутый чат — не личный архив', () {
    final room = newRoom()..membership = Membership.leave;
    expect(isPersonallyArchived(room), isFalse);
  });
}

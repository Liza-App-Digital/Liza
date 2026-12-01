// С1 (matrix 4.1 → 8.1), «число участников для push-rules». С 8.0 новая
// комната без summary из sync больше не считается «0 участников»: счётчики
// `m.joined_member_count`/`m.invited_member_count` = null. Локальный
// эвалюатор push-rules SDK (`Client.pushruleEvaluator`) считает участников по
// загруженным member-событиям, а не по summary — правило `room_member_count`
// (`.m.rule.room_one_to_one`, `is: 2`) обязано срабатывать и без summary.
// Прочие читатели summary в lib/ уже пишут `?? 0`/`?? 1` или явно разбирают
// null (`owner_leave.dart` `_mayHaveOthers`).

import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';

import 'test_client.dart';

void main() {
  late Client client;

  setUp(() async => client = await prepareTestClient(loggedIn: true));
  tearDown(() async {
    await Future<void>.delayed(const Duration(milliseconds: 50));
    await client.dispose(closeDatabase: true);
  });

  Room roomWith(List<String> joined) {
    final room = Room(id: '!dm:example.invalid', client: client);
    for (final id in joined) {
      room.setState(
        Event(
          eventId: '\$m-$id',
          senderId: id,
          stateKey: id,
          type: EventTypes.RoomMember,
          content: {'membership': 'join'},
          originServerTs: DateTime(2026),
          room: room,
        ),
      );
    }
    return room;
  }

  Event message(Room room) => Event(
    eventId: '\$msg',
    senderId: '@bob:example.invalid',
    type: EventTypes.Message,
    content: {'msgtype': 'm.text', 'body': 'привет'},
    originServerTs: DateTime(2026),
    room: room,
  );

  final evaluator = PushruleEvaluator.fromRuleset(
    PushRuleSet.fromJson({
      'underride': [
        {
          'rule_id': '.m.rule.room_one_to_one',
          'default': true,
          'enabled': true,
          'conditions': [
            {'kind': 'room_member_count', 'is': '2'},
            {'kind': 'event_match', 'key': 'type', 'pattern': 'm.room.message'},
          ],
          'actions': ['notify'],
        },
      ],
    }),
  );

  test('новая комната: счётчики summary неизвестны, а не 0', () {
    final room = Room(id: '!new:example.invalid', client: client);
    expect(room.summary.mJoinedMemberCount, isNull);
    expect(room.summary.mInvitedMemberCount, isNull);
  });

  test('1:1 без summary — правило room_member_count срабатывает', () {
    final room = roomWith([client.userID!, '@bob:example.invalid']);
    expect(room.summary.mJoinedMemberCount, isNull);
    expect(evaluator.match(message(room)).notify, isTrue);
  });

  test('трое участников — правило 1:1 не срабатывает', () {
    final room = roomWith([
      client.userID!,
      '@bob:example.invalid',
      '@eve:example.invalid',
    ]);
    expect(evaluator.match(message(room)).notify, isFalse);
  });
}

// ledger:RL-unread-divider-hidden-marker
// Эталон UNREAD-DIVIDER, 07.12: `m.fully_read` на правке/реакции/удалении —
// строки с таким id в ленте нет, отсечка не рисовалась вовсе. dividerRowId
// переносит её под ближайшую СТАРШУЮ видимую строку.

// ignore_for_file: depend_on_referenced_packages

import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/config/setting_keys.dart';
import 'package:liza/utils/matrix_sdk_extensions/filtered_timeline_extension.dart';
import 'package:liza/utils/read_marker_logic.dart';

import 'test_client.dart';

const _other = '@other:example.invalid';

void main() {
  late Client client;
  late Room room;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await AppSettings.init(loadWebConfigFile: false);
    client = await prepareTestClient(loggedIn: true);
    room = Room(id: '!r:example.invalid', client: client);
  });

  tearDown(() async {
    await client.dispose(closeDatabase: true);
  });

  Event ev(String id, {String type = EventTypes.Message, Map? content}) =>
      Event(
        eventId: id,
        senderId: _other,
        originServerTs: DateTime.fromMillisecondsSinceEpoch(1000),
        type: type,
        content: Map<String, Object?>.from(
          content ?? {'msgtype': 'm.text', 'body': id},
        ),
        room: room,
      );

  final hidden = <String, Event Function()>{
    'правка': () => ev(
      'H',
      content: {
        'msgtype': 'm.text',
        'body': '* новое',
        'm.new_content': {'msgtype': 'm.text', 'body': 'новое'},
        'm.relates_to': {'rel_type': RelationshipTypes.edit, 'event_id': 'A'},
      },
    ),
    'реакция': () => ev(
      'H',
      type: EventTypes.Reaction,
      content: {
        'm.relates_to': {
          'rel_type': RelationshipTypes.reaction,
          'event_id': 'A',
          'key': '👍',
        },
      },
    ),
    'удаление': () =>
        ev('H', type: EventTypes.Redaction, content: {'redacts': 'A'}),
  };

  for (final entry in hidden.entries) {
    test('AC:RL-unread-divider-hidden-marker/2 маркер на скрытом '
        '(${entry.key}) → ближайшая старшая видимая строка', () {
      // Новейшие первыми: N2, N1 (непрочитанное), H (скрытый маркер), B, A.
      final all = [ev('N2'), ev('N1'), entry.value(), ev('B'), ev('A')];
      final visible = all.filterByVisibleInGui();
      expect(visible.map((e) => e.eventId), isNot(contains('H')));
      expect(dividerRowId(all, visible, 'H'), 'B');
    });
  }

  test('AC:RL-unread-divider-hidden-marker/3 видимый маркер, пустой и '
      'отсутствующий в ленте — без изменений', () {
    final all = [ev('N1'), ev('B'), ev('A')];
    final visible = all.filterByVisibleInGui();
    expect(dividerRowId(all, visible, 'B'), 'B');
    expect(dividerRowId(all, visible, ''), '');
    expect(dividerRowId(all, visible, 'нет'), 'нет');
  });

  test('AC:RL-unread-divider-hidden-marker/4 скрытый маркер старше всех '
      'видимых строк загруженной ленты → null (догрузка истории)', () {
    final all = [ev('N1'), hidden['реакция']!()];
    expect(dividerRowId(all, all.filterByVisibleInGui(), 'H'), isNull);
  });
}

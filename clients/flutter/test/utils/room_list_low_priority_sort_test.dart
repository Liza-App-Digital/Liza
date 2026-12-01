// С1 (matrix 4.1 → 8.1): `Client.defaultRoomSorter` с 8.x опускает комнаты с
// тегом `m.lowpriority` ниже прочих. Список чатов Лизы берёт порядок SDK как
// есть (`chat_list.dart` `filteredRooms`, поднимается только чат @liza), а
// своего переключателя «низкий приоритет» у Лизы нет — тег ставят только
// другие клиенты (Element). Решение ступени: принять порядок 8.1; тест
// закрепляет его, чтобы смена поведения SDK не прошла незамеченной.

import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';

import 'test_client.dart';

void main() {
  late Client client;

  setUp(() async => client = await prepareTestClient(loggedIn: true));
  tearDown(() async => client.dispose(closeDatabase: true));

  Room room(String id, int ts, {List<String> tags = const []}) {
    final r = Room(id: id, client: client, membership: Membership.join);
    r.lastEvent = Event(
      eventId: '\$$id',
      senderId: '@a:example.invalid',
      originServerTs: DateTime.fromMillisecondsSinceEpoch(ts),
      type: EventTypes.Message,
      content: {'msgtype': 'm.text', 'body': id},
      room: r,
    );
    if (tags.isNotEmpty) {
      r.roomAccountData['m.tag'] = BasicEvent(
        type: 'm.tag',
        content: {
          'tags': {for (final t in tags) t: <String, Object?>{}},
        },
      );
    }
    return r;
  }

  List<String> sorted(List<Room> rooms) =>
      (rooms..sort(client.defaultRoomSorter)).map((r) => r.id).toList();

  test('низкий приоритет ниже обычных, даже с более свежим сообщением', () {
    final low = room('!low', 3000, tags: [TagType.lowPriority]);
    final old = room('!old', 1000);
    final mid = room('!mid', 2000);
    expect(sorted([low, old, mid]), ['!mid', '!old', '!low']);
  });

  test('избранное выше обычных, среди низкого приоритета — по времени', () {
    final fav = room('!fav', 500, tags: [TagType.favourite]);
    final low1 = room('!low1', 3000, tags: [TagType.lowPriority]);
    final low2 = room('!low2', 4000, tags: [TagType.lowPriority]);
    final plain = room('!plain', 1000);
    expect(sorted([low1, plain, low2, fav]), [
      '!fav',
      '!plain',
      '!low2',
      '!low1',
    ]);
  });
}

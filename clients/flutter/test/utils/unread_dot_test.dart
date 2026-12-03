// ignore_for_file: depend_on_referenced_packages

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';

import 'package:liza/utils/journey.dart';
import 'package:liza/utils/unread_dot.dart';

import 'media_qoe_test_support.dart';
import 'test_client.dart';

/// ledger:RL-etalon-unread-dot
void _markUnread(Room room) => room.roomAccountData['m.marked_unread'] =
    BasicEvent(type: 'm.marked_unread', content: {'unread': true});

void main() {
  late Client client;
  late RecordingSink sink;
  late Room room;

  setUp(() async {
    client = await prepareTestClient(loggedIn: true);
    sink = RecordingSink();
    Journey.sink = sink;
    Journey.resetForTest();
    JourneyUnreadDot.resetForTest();
    JourneyUnreadDot.reportsFor = (c) => identical(c, client);
    JourneyUnreadDot.inForeground = () => true;
    JourneyUnreadDot.activeRoomId = () => null;
    room = Room(id: '!dot:example.invalid', client: client);
    room.lastEvent = Event(
      eventId: r'$m1',
      senderId: '@other:example.invalid',
      originServerTs: DateTime.fromMillisecondsSinceEpoch(5000),
      type: EventTypes.Message,
      content: {'msgtype': 'm.text', 'body': 'hi'},
      room: room,
    );
    client.rooms.add(room);
  });

  tearDown(() async {
    Journey.sink = null;
    Journey.clock = () => DateTime.now().millisecondsSinceEpoch;
    await client.dispose(closeDatabase: true);
  });

  group('AC:RL-etalon-unread-dot/1 — предикат один и тот же', () {
    test('точка без квитанций: shown, кандидат, ветка own_empty', () {
      final s = UnreadDotState.of(room);
      expect(s.shown, isTrue);
      expect(s.isCandidate(room), isTrue);
      expect(s.branch, 'own_empty');
    });

    test('серверный счётчик > 0 — не кандидат', () {
      room.notificationCount = 2;
      expect(UnreadDotState.of(room).isCandidate(room), isFalse);
    });

    test('AC:RL-etalon-unread-dot/4 — markedUnread — не кандидат', () {
      _markUnread(room);
      expect(UnreadDotState.of(room).isCandidate(room), isFalse);
    });
  });

  group('AC:RL-etalon-unread-dot/6 AC:RL-etalon-unread-dot/13 AC:RL-etalon-unread-dot/9 — stale только после 30 с', () {
    test('<30 с — записи нет; ≥30 с — stale/own_empty без roomId', () {
      fakeAsync((fa) {
        var now = 1000000;
        Journey.clock = () => now;
        JourneyUnreadDot.scan(client);
        now += 20000;
        JourneyUnreadDot.scan(client);
        expect(sink.finishes, isEmpty);
        now += 15000;
        JourneyUnreadDot.scan(client);
        now += 60000;
        JourneyUnreadDot.scan(client);
        final e = sink.finishes.single;
        expect(e['kind'], 'unread_dot');
        expect(e['outcome'], 'stale');
        expect(e['cause'], 'own_empty');
        expect(e.toString(), isNot(contains('!dot')));
      });
    });

    test('точка погасла после показа — cleared', () {
      var now = 1000000;
      Journey.clock = () => now;
      JourneyUnreadDot.scan(client);
      room.notificationCount = 0;
      _markUnread(room);
      now += 5000;
      JourneyUnreadDot.scan(client);
      expect(sink.finishes.single['outcome'], 'cleared');
    });
  });

  group('AC:RL-etalon-unread-dot/7 — фон и открытая комната не пишут', () {
    test('фон сбрасывает отсчёт', () {
      var now = 1000000;
      Journey.clock = () => now;
      JourneyUnreadDot.scan(client);
      JourneyUnreadDot.inForeground = () => false;
      now += 60000;
      JourneyUnreadDot.scan(client);
      JourneyUnreadDot.inForeground = () => true;
      now += 1000;
      JourneyUnreadDot.scan(client);
      expect(sink.finishes, isEmpty);
    });

    test('открытая комната не меряется', () {
      var now = 1000000;
      Journey.clock = () => now;
      JourneyUnreadDot.activeRoomId = () => room.id;
      JourneyUnreadDot.scan(client);
      now += 60000;
      JourneyUnreadDot.scan(client);
      expect(sink.finishes, isEmpty);
    });
  });

  test('AC:RL-etalon-unread-dot/11 — исключение sink не роняет скан', () {
    Journey.sink = ThrowingSink();
    var now = 1000000;
    Journey.clock = () => now;
    JourneyUnreadDot.scan(client);
    now += 60000;
    expect(() => JourneyUnreadDot.scan(client), returnsNormally);
  });
}

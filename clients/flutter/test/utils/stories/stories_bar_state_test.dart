// ledger:RL-stories-bar-load-resilience
//
// Чистая логика ленты сторис (LABA-3003): «в сети» без прыжков, «просмотрено»
// по позиции в таймлайне, память об удалённых из редакций.
import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/utils/stories/deleted_stories_store.dart';
import 'package:liza/utils/stories/online_tracker.dart';
import 'package:liza/utils/stories/story_seen_logic.dart';

import 'test_client.dart';

void main() {
  group('AC:RL-stories-bar-load-resilience/5 — место в ленте', () {
    late DateTime now;
    late OnlineTracker tracker;
    setUp(() {
      now = DateTime(2026, 12, 14, 12);
      tracker = OnlineTracker(now: () => now);
    });

    List<String> order() {
      final since = tracker.ordering();
      return since.keys.toList()
        ..sort((a, b) => since[b]!.compareTo(since[a]!));
    }

    void wait(Duration d) => now = now.add(d);

    // AC:RL-stories-bar-load-resilience/20 — залипшее «онлайн» без подтверждения.
    test('AC:RL-stories-bar-load-resilience/20 — онлайн из кэша без свежего '
        'подтверждения просит проверки; подтверждённый — нет', () {
      const age = Duration(minutes: 5);
      // ∀ возраст значения из кэша: свежее ≤5 мин не спрашиваем, старше — да.
      for (final (ago, stale) in [
        (Duration.zero, false),
        (const Duration(minutes: 4, seconds: 59), false),
        (const Duration(minutes: 5, seconds: 1), true),
        (const Duration(hours: 9), true),
      ]) {
        final t = OnlineTracker(now: () => now);
        t.apply('@u:x', online: true, confirmedAt: now.subtract(ago));
        expect(t.staleOnline(age), stale ? ['@u:x'] : isEmpty, reason: '$ago');
      }
      // Без отметки подтверждения (эпоха 0) — всегда подозрительно.
      tracker.apply(
        '@c:x',
        online: true,
        confirmedAt: DateTime.fromMillisecondsSinceEpoch(0),
      );
      expect(tracker.staleOnline(age), ['@c:x']);
      // Ответ сервера «онлайн» снимает подозрение и без смены состояния.
      expect(tracker.apply('@c:x', online: true), isFalse);
      expect(tracker.staleOnline(age), isEmpty);
      // Живое событие через 9 часов снова делает значение подозрительным.
      wait(const Duration(hours: 9));
      expect(tracker.staleOnline(age), ['@c:x']);
      // Ответ сервера «не онлайн» гасит точку и убирает запись.
      expect(tracker.apply('@c:x', online: false), isTrue);
      expect(tracker.isOnline('@c:x'), isFalse);
      expect(tracker.staleOnline(age), isEmpty);
    });

    void seed() {
      tracker.apply('@a', online: true);
      wait(const Duration(seconds: 1));
      tracker.apply('@b', online: true);
    }

    test('offline→online за 30 с не меняет порядок, точка гаснет сразу', () {
      seed();
      expect(order(), ['@b', '@a']);
      tracker.apply('@a', online: false);
      expect(tracker.isOnline('@a'), isFalse);
      expect(order(), ['@b', '@a']);
      wait(const Duration(seconds: 30));
      tracker.apply('@a', online: true);
      expect(order(), ['@b', '@a']);
    });

    test('через 5 минут место восстановлено', () {
      seed();
      tracker.apply('@a', online: false);
      wait(const Duration(minutes: 5));
      expect(order(), ['@b']);
      tracker.apply('@a', online: true);
      expect(order(), ['@b', '@a']);
    });

    test('через 11 минут — это новый вход, левее всех', () {
      seed();
      tracker.apply('@a', online: false);
      wait(const Duration(minutes: 11));
      tracker.apply('@a', online: true);
      expect(order(), ['@a', '@b']);
    });

    test('удерживаемое место освобождается по таймеру', () {
      seed();
      tracker.apply('@a', online: false);
      expect(tracker.nextRelease(), OnlineTracker.hold);
      wait(OnlineTracker.hold + const Duration(seconds: 1));
      expect(tracker.nextRelease(), isNull);
      expect(order(), ['@b']);
    });
  });

  group('AC:RL-stories-bar-load-resilience/7 — «просмотрено»', () {
    // Таймлайн новые-первыми: реакция зрителя, служебное событие, s3, s2
    // (удалена), s1.
    final index = StoryTimelineIndex(
      positions: timelinePositions([
        r'$reaction',
        r'$member',
        r'$s3',
        r'$s2',
        r'$s1',
      ]),
      anchorIds: {r'$s3', r'$s2', r'$s1'},
      ownReactions: {r'$reaction': r'$s1'},
    );
    int covered(String receipt, List<String> segments) => coveredSegmentIndex(
      segmentIds: segments,
      receiptIds: [receipt],
      index: index,
    );

    test('отметка на удалённой сторис покрывает всё, что не новее неё', () {
      expect(covered(r'$s2', [r'$s1', r'$s3']), 0);
    });

    test('отметка на последней сторис покрывает все', () {
      expect(covered(r'$s3', [r'$s1', r'$s3']), 1);
    });

    test('отметка на ранней не покрывает позднюю', () {
      expect(covered(r'$s1', [r'$s1', r'$s3']), 0);
    });

    test('служебное событие новее сторис не делает их просмотренными', () {
      expect(covered(r'$member', [r'$s1', r'$s3']), -1);
    });

    test('отметка на моей реакции считается отметкой на её сторис', () {
      expect(covered(r'$reaction', [r'$s1', r'$s3']), 0);
    });
  });

  group('AC:RL-stories-bar-load-resilience/8 — редакция запоминается', () {
    late Client client;
    late SharedPreferences prefs;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      prefs = await SharedPreferences.getInstance();
      client = await prepareTestClient(loggedIn: true);
    });
    tearDown(() => client.dispose(closeDatabase: true));

    Event redaction(String type) {
      final room = Room(id: '!$type:example.invalid', client: client);
      room.setState(
        Event(
          eventId: '\$c-$type',
          senderId: client.userID!,
          originServerTs: DateTime.now(),
          type: EventTypes.RoomCreate,
          stateKey: '',
          content: {'com.liza.chat.type': type},
          room: room,
        ),
      );
      return Event(
        eventId: r'$r',
        senderId: client.userID!,
        originServerTs: DateTime.now(),
        type: EventTypes.Redaction,
        content: const {'redacts': r'$s1'},
        room: room,
      );
    }

    DeletedStoriesStore store() =>
        DeletedStoriesStore(prefs, scope: client.userID);

    test('в сторис-комнате «ожившая» копия потом отсекается', () async {
      await rememberRedactedStory(prefs, client.userID, redaction('stories'));
      expect(store().ids, {r'$s1'});
    });

    test('в обычной комнате список не растёт', () async {
      await rememberRedactedStory(prefs, client.userID, redaction('channel'));
      expect(store().ids, isEmpty);
    });
  });
}

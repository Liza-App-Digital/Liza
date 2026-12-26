import 'dart:convert';

import 'package:flutter/foundation.dart';

import 'package:matrix/matrix.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/utils/chat_topology.dart';
import 'package:liza/utils/journey.dart';
import 'package:liza/utils/net_error_class.dart';
import 'package:liza/utils/stories/story_model.dart';

/// Круг ленты, каким его видит человек.
class StoriesFeedTile {
  const StoriesFeedTile({
    this.userId,
    this.roomId,
    this.avatar,
    this.dot,
    this.shownIds = const [],
  });

  /// Человек, у которого проверяется точка «в сети»; null — канал или бот.
  final String? userId;

  /// Сторис-комната; null — тайл личного чата без сторис.
  final String? roomId;
  final Uri? avatar;
  final bool? dot;
  final List<String> shownIds;
}

/// Состояние ленты на момент замера. Тайлы — в порядке показа, без «моего».
class StoriesFeedSnapshot {
  const StoriesFeedSnapshot({
    required this.tiles,
    this.myRoom,
    this.firstLoadMs = 0,
    this.maxRefreshGapMs = 0,
    this.roomsFailed = 0,
    this.joinFailed = 0,
    this.reorders = 0,
    this.loaded = true,
  });

  final List<StoriesFeedTile> tiles;
  final StoriesFeedTile? myRoom;
  final int firstLoadMs;
  final int maxRefreshGapMs;
  final int roomsFailed;
  final int joinFailed;

  /// Сколько раз переставились авторы сторис и онлайн-контакты между собой.
  final int reorders;

  /// false — к моменту замера лента так и не прочитала комнаты.
  final bool loaded;
}

/// Датчик «Эталона» `stories_feed_open` (LABA-3003). Эталон независим от кода,
/// который рисует ленту: сторис и их порядок читаются с сервера мимо локальной
/// БД (выборка комнат), «в сети» — `GET /presence`. Расхождение засчитывается,
/// только если повторилось на втором чтении. На сервер уходят только числа.
abstract final class JourneyStories {
  static const period = Duration(hours: 6);
  static const sampleRooms = 5;
  static const samplePeople = 10;

  /// Моложе этого — ещё могло не доехать по sync.
  static const _fresh = Duration(seconds: 30);

  static String _key(String? userId) => 'com.liza.journey.stories_feed.$userId';

  /// Окно чтения эталона: срок жизни сторис и час на расхождение часов.
  static const _window = Duration(hours: 25);
  static const _maxPages = 5;

  static final _reportedFails = <String>{};

  @visibleForTesting
  static void resetForTest() => _reportedFails.clear();

  static Map<String, Object> _status(Object? error) => {
    if (error is MatrixException)
      if (error.response?.statusCode case final int code) 'http_status': code,
    if (error != null) 'err_class': netErrorClass(error),
  };

  /// Почему комната не отдала сторис. Одна запись на комнату и операцию за
  /// запуск: лента перечитывает комнаты постоянно.
  static void roomFail(String op, String roomId, Object error) {
    if (!_reportedFails.add('$op $roomId')) return;
    Journey.record('stories_room_fail', op, _status(error));
  }

  static void receipt(String outcome, [Object? error]) =>
      Journey.record('story_receipt', outcome, _status(error));

  static void ux(String outcome, int count) =>
      Journey.record('stories_feed_ux', outcome, {'count': count});

  static bool due(SharedPreferences prefs, String? userId) =>
      Journey.sink != null &&
      Journey.clock() - (prefs.getInt(_key(userId)) ?? 0) >=
          period.inMilliseconds;

  /// [take] — текущее состояние ленты; null — ленты уже нет на экране.
  static Future<void> measure(
    Client client,
    SharedPreferences prefs,
    StoriesFeedSnapshot? Function() take, {
    Duration settle = const Duration(seconds: 5),
  }) async {
    if (!due(prefs, client.userID)) return;
    var snapshot = take();
    if (snapshot == null) return;
    final turn = Journey.clock() ~/ period.inMilliseconds;
    await prefs.setInt(_key(client.userID), Journey.clock());

    final joined = [
      for (final r in client.rooms)
        if (r.membership == Membership.join && r.lizaChatType == 'stories')
          r.id,
    ]..sort();
    final pending = client.rooms
        .where(
          (r) =>
              r.membership == Membership.invite && r.lizaChatType == 'stories',
        )
        .length;
    final sample = _rotate(joined, turn, sampleRooms);
    final people = _rotate(
      [
        for (final t in snapshot.tiles)
          if (t.userId != null && t.dot != null) t.userId!,
      ]..sort(),
      turn,
      samplePeople,
    );

    var unverified = false;
    var content = await _content(client, snapshot, sample);
    var presence = await _presence(client, snapshot, people);
    if (content.differs || presence.differs) {
      await Future<void>.delayed(settle);
      final fresh = take();
      if (fresh == null) {
        // Лента ушла с экрана во время settle — не сравниваем с устаревшим
        // снимком (P-13: ложный presence_mismatch после скрытия ленты).
        return;
      }
      snapshot = fresh;
      if (content.differs) {
        content = content.confirmedBy(await _content(client, snapshot, sample));
      }
      if (presence.differs) {
        presence = presence.confirmedBy(
          await _presence(client, snapshot, people),
        );
      }
    }
    unverified = content.failed || presence.failed;

    var photo = 0, failed = 0, waiting = 0, noUrl = 0;
    for (final tile in snapshot.tiles) {
      if (tile.avatar == null) {
        noUrl++;
        continue;
      }
      switch (avatarState(tile.avatar!)) {
        case true:
          photo++;
        case false:
          failed++;
        case null:
          waiting++;
      }
    }

    final String outcome;
    // Приглашение, принятое со следующей попытки, — не отказ.
    if (snapshot.joinFailed > 0 && pending > 0) {
      outcome = 'join_failed';
    } else if (snapshot.roomsFailed > 0 || !snapshot.loaded) {
      outcome = 'load_failed';
    } else if (content.differs) {
      outcome = 'content_mismatch';
    } else if (failed > 0) {
      outcome = 'avatar_broken';
    } else if (presence.differs) {
      outcome = 'presence_mismatch';
    } else if (unverified) {
      outcome = 'unverified';
    } else if (content.stories == 0 && presence.checked == 0) {
      // Сверять было не с чем — это не «чисто».
      outcome = 'no_data';
    } else {
      outcome = 'clean';
    }

    Journey.record('stories_feed_open', outcome, {
      'first_load_ms': snapshot.firstLoadMs,
      'max_refresh_gap_ms': snapshot.maxRefreshGapMs,
      'rooms': joined.length,
      'rooms_failed': snapshot.roomsFailed,
      'invites_pending': pending,
      'join_failed': snapshot.joinFailed,
      'tiles_photo': photo,
      'tiles_pending': waiting,
      'tiles_failed': failed,
      'tiles_no_url': noUrl,
      'ref_rooms': content.checked,
      'ref_stories': content.stories,
      'ref_truncated': content.truncated,
      'reorders': snapshot.reorders,
      'stories_missing': content.missing.length,
      'stories_extra': content.extra.length,
      'deleted_shown': content.deleted.length,
      'order_inversions': content.inversions,
      'presence_probed': presence.checked,
      'presence_missed': presence.missed.length,
      'presence_extra': presence.extra.length,
    });
  }

  /// Состояние фото аватарки (ставит лента из `MxcImage`).
  /// true — показано, false — окончательный сбой, null — ещё не грузилось.
  static bool? Function(Uri uri) avatarState = (_) => null;

  static List<String> _rotate(List<String> all, int turn, int count) {
    if (all.length <= count) return all;
    final start = (turn * count) % all.length;
    return [for (var i = 0; i < count; i++) all[(start + i) % all.length]];
  }

  static Future<_Content> _content(
    Client client,
    StoriesFeedSnapshot snapshot,
    List<String> rooms,
  ) async {
    final shownByRoom = {
      for (final t in [...snapshot.tiles, ?snapshot.myRoom])
        if (t.roomId != null) t.roomId!: t.shownIds.toSet(),
    };
    final result = _Content();
    final latest = <String, int>{};
    final now = Journey.clock();
    for (final roomId in rooms) {
      final List<MatrixEvent>? chunk;
      try {
        chunk = await _recentMessages(client, roomId, now);
      } catch (_) {
        result.failed = true;
        continue;
      }
      // До границы суток не дочитали: «лишних» и «пропавших» тут не отличить.
      if (chunk == null) {
        result.truncated++;
        continue;
      }
      result.checked++;
      final shown = shownByRoom[roomId] ?? const <String>{};
      final active = <String>{};
      for (final e in chunk) {
        if (e.type != EventTypes.Message) continue;
        if (e.unsigned?['redacted_because'] != null) {
          if (shown.contains(e.eventId)) result.deleted.add(e.eventId);
          continue;
        }
        final story = StoryContent.fromContent(e.content);
        if (story == null || !storyIsActive(story, now)) continue;
        active.add(e.eventId);
        result.stories++;
        final ts = e.originServerTs.millisecondsSinceEpoch;
        if (ts > (latest[roomId] ?? 0)) latest[roomId] = ts;
        if (!shown.contains(e.eventId) && now - ts > _fresh.inMilliseconds) {
          result.missing.add(e.eventId);
        }
      }
      result.extra.addAll(shown.difference(active).difference(result.deleted));
    }
    // Порядок: свежая публикация левее — среди проверенных комнат на экране.
    final displayed = [
      for (final t in snapshot.tiles)
        if (latest.containsKey(t.roomId)) latest[t.roomId]!,
    ];
    for (var i = 0; i < displayed.length; i++) {
      for (var j = i + 1; j < displayed.length; j++) {
        if (displayed[j] - displayed[i] > _fresh.inMilliseconds) {
          result.inversions++;
        }
      }
    }
    return result;
  }

  /// Сообщения комнаты за срок жизни сторис, мимо локальной БД. null — не
  /// дочитали до границы за [_maxPages] страниц.
  static Future<List<MatrixEvent>?> _recentMessages(
    Client client,
    String roomId,
    int now,
  ) async {
    final filter = jsonEncode(
      StateFilter(types: const [EventTypes.Message]).toJson(),
    );
    final result = <MatrixEvent>[];
    String? from;
    for (var page = 0; page < _maxPages; page++) {
      final response = await client.getRoomEvents(
        roomId,
        Direction.b,
        from: from,
        limit: 100,
        filter: filter,
      );
      result.addAll(response.chunk);
      from = response.end;
      if (from == null ||
          response.chunk.isEmpty ||
          now - response.chunk.last.originServerTs.millisecondsSinceEpoch >
              _window.inMilliseconds) {
        return result;
      }
    }
    return null;
  }

  static Future<_Presence> _presence(
    Client client,
    StoriesFeedSnapshot snapshot,
    List<String> people,
  ) async {
    final dots = {
      for (final t in snapshot.tiles)
        if (t.userId != null && t.dot != null) t.userId!: t.dot!,
    };
    final result = _Presence();
    for (final userId in people) {
      final shown = dots[userId];
      if (shown == null) continue;
      final PresenceType server;
      try {
        server = (await client.getPresence(userId)).presence;
      } catch (_) {
        result.failed = true;
        continue;
      }
      // Мобильный клиент в фоне объявляет себя unavailable каждые секунды: точка
      // при нём может быть и горящей, и погасшей — это не расхождение.
      if (server == PresenceType.unavailable) continue;
      result.checked++;
      final online = server == PresenceType.online;
      if (online && !shown) result.missed.add(userId);
      if (!online && shown) result.extra.add(userId);
    }
    return result;
  }
}

class _Content {
  int checked = 0;
  int stories = 0;
  int truncated = 0;
  int inversions = 0;
  bool failed = false;
  final missing = <String>{};
  final extra = <String>{};
  final deleted = <String>{};

  bool get differs =>
      inversions > 0 ||
      missing.isNotEmpty ||
      extra.isNotEmpty ||
      deleted.isNotEmpty;

  _Content confirmedBy(_Content second) => _Content()
    ..checked = checked
    ..stories = stories
    ..truncated = truncated
    ..failed = failed || second.failed
    ..inversions = inversions < second.inversions
        ? inversions
        : second.inversions
    ..missing.addAll(missing.intersection(second.missing))
    ..extra.addAll(extra.intersection(second.extra))
    ..deleted.addAll(deleted.intersection(second.deleted));
}

class _Presence {
  int checked = 0;
  bool failed = false;
  final missed = <String>{};
  final extra = <String>{};

  bool get differs => missed.isNotEmpty || extra.isNotEmpty;

  _Presence confirmedBy(_Presence second) => _Presence()
    ..checked = checked
    ..failed = failed || second.failed
    ..missed.addAll(missed.intersection(second.missed))
    ..extra.addAll(extra.intersection(second.extra));
}

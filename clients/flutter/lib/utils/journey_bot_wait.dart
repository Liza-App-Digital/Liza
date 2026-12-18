import 'package:matrix/matrix.dart';

import 'package:liza/utils/app_foreground_clock.dart';
import 'package:liza/utils/fluid_page.dart';
import 'package:liza/utils/journey.dart';
import 'package:liza/utils/liza_request_room.dart';

/// Датчик «Эталона» `bot_wait` (LABA-3014): ждал ли человек ответа Лизы на
/// СВОЁМ экране. Серверный BOT-REPLY сверяет переписку, но не видит, что
/// дошло до устройства, вступила ли Лиза в чат запроса и не висит ли
/// «Собираю страницу…».
///
/// Охват — личка Лизы и чаты «Новый запрос». Исходы:
/// - `replied` / `late` — первое сообщение Лизы после отправки, ≤ [replyIn] / позже;
/// - `no_reply` — [silence] тишины, всё это время приложение на экране
///   (ушёл в фон — исхода нет: тишину, которую не ждали, не считаем);
/// - `request_no_join` — Лиза не вступила в созданный чат запроса;
/// - `page_stuck` — обещание страницы не закрылось за [pageStuck].
/// На сервер уходят только исход, задержка и вид чата — без id и текста.
abstract final class JourneyBotWait {
  static const replyIn = Duration(seconds: 60);
  static const silence = Duration(seconds: 180);
  static const pageStuck = Duration(minutes: 5);

  /// Свежесть события: история из sync после рестарта — не новая попытка.
  static const _fresh = Duration(seconds: 60);

  /// Подменяется из `MatrixState` (там прод/локальный mxid Лизы).
  static String Function() lizaMxid = () => '@liza:bots.liza.ru';

  /// Ожидание ответа: ключ `клиент|комната`, одно на комнату — пачка
  /// сообщений подряд ждёт ответа с первого.
  static final _waits = JourneyPending<_Wait>(
    ttl: silence,
    onExpire: (_, w) => w.finishIfWatched('no_reply'),
    maxEntries: 50,
  );

  /// Открытые обещания страницы: ключ `клиент|eventId обещания`.
  static final _pages = JourneyPending<_Wait>(
    ttl: pageStuck,
    onExpire: (_, w) => w.finishIfWatched('page_stuck'),
    maxEntries: 50,
  );

  /// Вид чата с Лизой или null — не её чат.
  static String? surfaceOf(Room room) {
    if (isLizaRequestRoom(room)) return 'request';
    if (room.directChatMatrixID == lizaMxid()) return 'liza_dm';
    return null;
  }

  static void onTimelineEvent(Client client, Event event) {
    if (event.type != EventTypes.Message) return;
    final room = event.room;
    final surface = surfaceOf(room);
    if (surface == null) return;
    final now = Journey.clock();
    final ts = event.originServerTs.millisecondsSinceEpoch;
    final key = '${client.clientName}|${room.id}';
    if (event.senderId == client.userID) {
      if (!event.status.isSent ||
          event.transactionId == null ||
          _waits.containsKey(key) ||
          now - ts > _fresh.inMilliseconds) {
        return;
      }
      _waits.put(key, _Wait(surface, now, ts));
      return;
    }
    if (event.senderId != lizaMxid()) return;
    final page = fluidPagePending(event);
    if (page != null) {
      final pageKey = '${client.clientName}|${page.id}';
      if (page.finished) {
        _pages.take(pageKey);
      } else if (!_pages.containsKey(pageKey) &&
          now - page.started.millisecondsSinceEpoch < _fresh.inMilliseconds) {
        _pages.put(pageKey, _Wait(surface, now, ts));
      }
    }
    // Правка (стадии страницы, дописанный стрим) — не новый ответ.
    if (event.relationshipType == RelationshipTypes.edit) return;
    final wait = _waits[key];
    // Сообщение Лизы раньше вопроса (часы серверов расходятся на секунды).
    if (wait == null || ts < wait.sentTs - 5000) return;
    _waits.take(key);
    final ms = now - wait.startMs;
    Journey.record(
      'bot_wait',
      ms <= replyIn.inMilliseconds ? 'replied' : 'late',
      {'wait_ms': ms, 'surface': wait.surface},
    );
  }

  /// «Новый запрос»: Лиза не вступила в созданный чат за таймаут ожидания.
  static void requestNoJoin(Duration waited) {
    if (AppForegroundClock.inBackground) return;
    Journey.record('bot_wait', 'request_no_join', {
      'wait_ms': waited.inMilliseconds,
      'surface': 'request',
    });
  }

  static void detach(String clientName) {
    _waits.removeWhere((k) => k.startsWith('$clientName|'));
    _pages.removeWhere((k) => k.startsWith('$clientName|'));
  }

  // Без @visibleForTesting: зовётся из JourneyClientPoints.resetForTest.
  static void resetForTest() {
    _waits.clear();
    _pages.clear();
    lizaMxid = () => '@liza:bots.liza.ru';
  }
}

class _Wait {
  _Wait(this.surface, this.startMs, this.sentTs)
    : mark = AppForegroundClock.mark();
  final String surface;
  final int startMs;
  final int sentTs;
  final AppClockMark mark;

  void finishIfWatched(String outcome) {
    if (mark.bgDuring) return;
    Journey.record('bot_wait', outcome, {
      'wait_ms': Journey.clock() - startMs,
      'surface': surface,
    });
  }
}

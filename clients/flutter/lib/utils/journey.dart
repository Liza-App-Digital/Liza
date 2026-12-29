import 'dart:async';

import 'package:flutter/foundation.dart' show visibleForTesting;

import 'package:liza/utils/app_foreground_clock.dart';
import 'package:liza/utils/media_qoe_session.dart';

/// Журнал попыток «Эталона» (спека 2026-11-26-etalon-golden-standards-monitoring-design):
/// одна запись на ИТОГ пользовательской попытки (записать голосовое, отправить
/// сообщение…) → `POST /liza/telemetry/v1/journey` (schema 2).
///
/// Схема на сервере закрытая (`etalon_protocol.KINDS`): только числа, bool и
/// значения из перечислений. Сюда нельзя класть текст, имена файлов, mxc,
/// eventId/roomId — сервер отклонит батч, а очередь его выбросит.
///
/// Старт пишется на диск ДО рискованной операции ([start]): если процесс
/// умрёт раньше итога, при следующем запуске запись уйдёт как
/// `abandoned_unknown` с последней стадией. Ошибки журнала никогда не доходят
/// до вызывающего кода.
abstract final class Journey {
  /// Приёмник; null — журнал выключен (тесты, фоновые изоляты).
  static MediaQoeSink? sink;

  static int Function() clock = () => DateTime.now().millisecondsSinceEpoch;

  /// Исходы по типам — подмножество серверного `etalon_protocol.KINDS`
  /// (страж-контракт в `journey_test.dart` читает серверный файл). Исход вне
  /// списка отбрасывается здесь, а не уходит на сервер.
  static const outcomes = <String, Set<String>>{
    'voice_record': {
      'sent', 'broken_probe', 'start_failed', 'canceled', 'discarded_short', //
      'abandoned_unknown',
    },
    'audio_play': {'playing', 'failed', 'canceled', 'abandoned_unknown'},
    'transcribe': {
      'ok', 'empty', 'failed', 'too_long', 'canceled', 'abandoned_unknown', //
    },
    'msg_send': {
      'sent', 'sent_after_retry', 'failed', 'canceled', 'abandoned_unknown', //
    },
    'utd': {'decrypted_late', 'unexpected', 'expected'},
    'push_ack': {
      'shown',
      'shown_read',
      'suppressed_read',
      'suppressed_muted',
      'dropped', //
      'late',
      'double_banner',
      'system_unconfirmed',
      'wait_timeout',
      'retract_missed',
    },
    'avatar': {'photo', 'letter_stuck', 'letter_expected', 'abandoned_unknown'},
    'room_open': {'shown', 'empty', 'failed', 'abandoned_unknown'},
    'login': {'ok', 'failed', 'canceled', 'abandoned_unknown'},
    'app_update': {'prompted', 'updated', 'deferred', 'blocked'},
    'miniapp_open': {
      'shown',
      'blank',
      'failed',
      'canceled',
      'abandoned_unknown',
    },
    'unread_jump': {'on_screen', 'off_screen', 'missing', 'no_unread'},
    'unread_dot': {
      'read_cleared',
      'read_stuck',
      'read_counter_stuck',
      'read_receipt_missing',
      'read_blocked',
      'read_superseded',
      'read_server_unread',
      'read_offline',
      'read_expired',
      'ambiguous',
    },
    'unread_badge': {'ok', 'icon_mismatch', 'platform_limit'},
    'unread_count': {
      'match',
      'mismatch_low',
      'mismatch_high',
      'dot_pending',
      'no_anchor',
    },
    'read_receipt': {
      'confirmed',
      'confirmed_resent',
      'failed_permanent',
      'dropped_budget',
      'dropped_ttl',
    },
    'result_screen': {'shown', 'unknown'},
    'bot_wait': {
      'replied',
      'late',
      'no_reply',
      'request_no_join',
      'page_stuck',
    },
    'media_download': {'ok', 'failed', 'canceled', 'abandoned_unknown'},
    'app_exit': {
      'clean',
      'startup_failure',
      'crash_confirmed',
      'unknown_fg',
      'unknown_bg',
    },
    'stories_feed_open': {
      'clean',
      'join_failed',
      'load_failed',
      'content_mismatch',
      'avatar_broken',
      'presence_mismatch',
      'unverified',
      'no_data',
    },
    'stories_room_fail': {'join', 'load', 'history', 'reactions'},
    'story_receipt': {'ok', 'retried', 'failed'},
    'stories_feed_ux': {'reorder_burst', 'resurrected'},
    'census': {'ok'},
    'sync_stall': {'recovered', 'unresolved', 'abandoned_unknown'},
    'keyboard_orphan': {'clean', 'restored', 'hidden', 'stuck'},
    'call_link': {
      'consistent',
      'missing_local',
      'stale_local',
      'mismatch',
      'probe_failed',
    },
    'ghost_rooms': {
      'consistent',
      'confirmed',
      'removed',
      'resynced',
      'probe_failed',
      'aborted_limit',
    },
    'room_create': {'created', 'failed', 'orphan_cleaned'},
    'company_action': {'ok', 'denied', 'failed'},
    'contour_switch': {'to_mirror', 'to_primary', 'mirror_failed'},
  };

  /// Типы без `abandoned_unknown`: открытая запись при смерти процесса стала
  /// бы чужим исходом, поэтому у них есть только [record].
  static Set<String> get recordOnly => {
    for (final e in outcomes.entries)
      if (!e.value.contains('abandoned_unknown')) e.key,
  };

  /// Потолок записей на запуск приложения: массовые типы (аватарки на
  /// длинном списке чатов, UTD на новом устройстве) не должны залить очередь.
  static const sessionCaps = <String, int>{
    'utd': 20,
    'avatar': 150,
    'msg_send': 500,
    'room_open': 300,
    'audio_play': 300,
    'push_ack': 300,
    'unread_dot': 100,
    'unread_badge': 50,
    'read_receipt': 150,
    'bot_wait': 200,
    'media_download': 200,
    'stories_feed_open': 8,
    'stories_room_fail': 20,
    'story_receipt': 50,
    'stories_feed_ux': 4,
    'sync_stall': 50,
    'keyboard_orphan': 100,
    'call_link': 100,
    'ghost_rooms': 20,
    'room_create': 100,
    'company_action': 100,
    'contour_switch': 100,
  };

  static final _counts = <String, int>{};

  static bool _admit(String kind) {
    final cap = sessionCaps[kind];
    final n = (_counts[kind] ?? 0) + 1;
    if (cap != null && n > cap) return false;
    _counts[kind] = n;
    return true;
  }

  @visibleForTesting
  static void resetForTest() => _counts.clear();

  /// Начать попытку. Итог — [JourneyAttempt.finish] ровно один раз. Для
  /// record-only типов и сверх потолка возвращается инертная попытка: её
  /// стадии и итог ничего не пишут.
  /// [base] — поля, известные до операции: они уходят и в `abandoned_unknown`.
  static JourneyAttempt start(
    String kind, {
    String stage = 'start',
    Map<String, Object> base = const {},
  }) {
    final live =
        outcomes[kind]?.contains('abandoned_unknown') == true &&
        sink != null &&
        _admit(kind);
    return JourneyAttempt._(kind, stage, live: live, base: base);
  }

  /// Мгновенный итог без стадий (перепись, синхронные исходы).
  static void record(
    String kind,
    String outcome, [
    Map<String, Object> fields = const {},
    String? attemptId,
  ]) {
    if (sink == null || outcomes[kind]?.contains(outcome) != true) return;
    if (!_admit(kind)) return;
    _deliver(
      (s) => s.finished({
        'attempt_id': attemptId ?? MediaQoe.newAttemptId(),
        'kind': kind,
        'outcome': outcome,
        'ts_ms': clock(),
        'net': MediaQoe.net,
        ...fields,
      }),
    );
  }

  static void _deliver(void Function(MediaQoeSink s) action) {
    final s = sink;
    if (s == null) return;
    try {
      action(s);
    } catch (_) {}
  }
}

class JourneyAttempt {
  JourneyAttempt._(
    this.kind,
    this._stage, {
    required bool live,
    Map<String, Object> base = const {},
  }) : _base = base,
       attemptId = MediaQoe.newAttemptId(),
       _started = Journey.clock(),
       _clockMark = AppForegroundClock.mark(),
       _netStart = MediaQoe.net,
       _live = live {
    if (_live) {
      Journey._deliver((s) => s.opened(_event('abandoned_unknown', const {})));
    }
  }

  final String kind;
  final Map<String, Object> _base;
  final String attemptId;
  final int _started;

  /// Фон за попытку (`bg_ms`, `bg_during`) — общий для всех типов: уход в фон
  /// посреди операции раньше был виден только в момент итога.
  final AppClockMark _clockMark;
  final String _netStart;
  final bool _live;
  String _stage;
  bool _done = false;

  bool get done => _done;

  /// false — попытка инертна (record-only тип, потолок, журнал выключен).
  bool get live => _live;

  int get elapsedMs => (Journey.clock() - _started).clamp(0, 86400000);

  /// Уходило ли приложение в фон с начала попытки.
  bool get bgDuring => _clockMark.bgDuring;

  /// Стадия попадает в `last_stage`, если итога так и не будет.
  void stage(String value) {
    if (_done || value == _stage) return;
    _stage = value;
    if (!_live) return;
    Journey._deliver((s) {
      s.dropped(attemptId);
      s.opened(_event('abandoned_unknown', const {}));
    });
  }

  /// Итог попытки. Повторный вызов игнорируется: у попытки ровно один исход.
  /// Исход вне списка типа снимает открытую запись, а не уходит на сервер.
  void finish(String outcome, [Map<String, Object> fields = const {}]) {
    if (_done) return;
    _done = true;
    if (!_live) return;
    if (Journey.outcomes[kind]?.contains(outcome) != true) {
      Journey._deliver((s) => s.dropped(attemptId));
      return;
    }
    Journey._deliver((s) => s.finished(_event(outcome, fields)));
  }

  Map<String, Object> _event(String outcome, Map<String, Object> fields) => {
    'attempt_id': attemptId,
    'kind': kind,
    'outcome': outcome,
    'ts_ms': _started,
    'net': MediaQoe.net,
    'net_start': _netStart,
    'last_stage': _stage,
    'duration_ms': (Journey.clock() - _started).clamp(0, 86400000),
    'bg_ms': _clockMark.bgMs.clamp(0, 86400000),
    'bg_during': _clockMark.bgDuring,
    ..._base,
    ...fields,
  };
}

/// fourcc/кодек файла голосового → закрытый enum сервера.
String journeyVoiceCodec(String codec) {
  final c = codec.toLowerCase();
  if (c.contains('opus')) return 'opus';
  if (c == 'mp4a' || c.contains('aac')) return 'aac';
  if (c.contains('pcm') || c == 'sowt' || c == 'twos' || c == 'lpcm') {
    return 'pcm';
  }
  return 'other';
}

/// Открытые попытки по ключу (txid, сессия ключа) с дедлайном. Ключ живёт
/// только в памяти и на сервер не уходит. Все реестры обходит ОДИН общий
/// таймер, и он существует, только пока хоть в одном реестре есть записи.
class JourneyPending<T> {
  JourneyPending({
    required this.ttl,
    required this.onExpire,
    this.maxEntries = 200,
  });

  final Duration ttl;
  final void Function(String key, T value) onExpire;
  final int maxEntries;
  final _items = <String, (T, int)>{};

  bool get isEmpty => _items.isEmpty;
  int get length => _items.length;
  bool containsKey(String key) => _items.containsKey(key);
  T? operator [](String key) => _items[key]?.$1;

  /// false — реестр полон, новая запись не принята.
  bool put(String key, T value) {
    if (!_items.containsKey(key) && _items.length >= maxEntries) return false;
    _items[key] = (value, Journey.clock() + ttl.inMilliseconds);
    _JourneySweeper.watch(this);
    return true;
  }

  T? take(String key) => _items.remove(key)?.$1;

  /// Снять всё без итогов.
  void clear() => _items.clear();

  /// Погасить общий таймер: тест в fakeAsync не должен унаследовать
  /// реальный таймер предыдущего теста.
  @visibleForTesting
  static void resetSweeperForTest() {
    _JourneySweeper._timer?.cancel();
    _JourneySweeper._timer = null;
    _JourneySweeper._watched.clear();
  }

  /// Обойти открытые записи (без итогов и без продления дедлайна).
  void forEachEntry(void Function(String key, T value) action) {
    for (final e in _items.entries) {
      action(e.key, e.value.$1);
    }
  }

  /// Снять ключи без итогов (выход из аккаунта: недосланное — не отказ).
  void removeWhere(bool Function(String key) test) =>
      _items.removeWhere((key, _) => test(key));

  void _sweep(int now) {
    final expired = [
      for (final e in _items.entries)
        if (e.value.$2 <= now) e.key,
    ];
    for (final key in expired) {
      final value = _items.remove(key)!.$1;
      try {
        onExpire(key, value);
      } catch (_) {}
    }
  }
}

abstract final class _JourneySweeper {
  static final _watched = <JourneyPending<Object?>>{};
  static Timer? _timer;

  static void watch(JourneyPending<Object?> pending) {
    _watched.add(pending);
    _timer ??= Timer.periodic(const Duration(seconds: 10), (_) => sweep());
  }

  static void sweep() {
    final now = Journey.clock();
    for (final p in _watched.toList()) {
      p._sweep(now);
    }
    _watched.removeWhere((p) => p.isEmpty);
    if (_watched.isEmpty) {
      _timer?.cancel();
      _timer = null;
    }
  }
}

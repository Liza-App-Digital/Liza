import 'package:flutter/widgets.dart';

import 'package:liza/utils/network_recovery_trigger.dart';

/// Глобальные часы «приложение на переднем плане / в фоне» для датчиков и
/// бюджетов сетевых операций (LABA-3012).
///
/// Одна попытка снимает [mark] на старте и сравнивает с ним на итоге:
/// [AppClockMark.bgDuring] — был ли уход в фон за попытку (проверка только в
/// момент итога пропускала сон посреди операции), [AppClockMark.bgMs] — сколько
/// миллисекунд попытка провела в фоне, [AppClockMark.foregroundMs] — время на
/// экране (бюджет ожидания, который сон процесса не должен съедать).
///
/// Без биндинга (host-тесты) часы считают приложение активным; состояние
/// подаёт [onStateChange].
abstract final class AppForegroundClock {
  static AppLifecycleListener? _listener;
  static bool _inBackground = false;
  static int _bgEpoch = 0;
  static int _bgMsClosed = 0;
  static DateTime? _bgSince;

  @visibleForTesting
  static DateTime Function() now = DateTime.now;

  /// Подписаться на жизненный цикл. Повторный вызов — без эффекта.
  static void ensureAttached() {
    if (_listener != null) return;
    final WidgetsBinding binding;
    try {
      binding = WidgetsBinding.instance;
    } catch (_) {
      return;
    }
    _listener = AppLifecycleListener(onStateChange: onStateChange);
    if (isSuspendingLifecycleState(binding.lifecycleState) &&
        binding.lifecycleState != null) {
      onStateChange(binding.lifecycleState!);
    }
  }

  @visibleForTesting
  static void onStateChange(AppLifecycleState state) {
    final bg = isSuspendingLifecycleState(state);
    if (bg == _inBackground) return;
    _inBackground = bg;
    if (bg) {
      _bgEpoch++;
      _bgSince = now();
    } else {
      final since = _bgSince;
      if (since != null) _bgMsClosed += now().difference(since).inMilliseconds;
      _bgSince = null;
    }
  }

  static bool get inBackground => _inBackground;

  /// Суммарное время в фоне с запуска процесса (мс), включая текущий сон.
  static int get totalBgMs {
    final since = _bgSince;
    return _bgMsClosed +
        (since == null ? 0 : now().difference(since).inMilliseconds);
  }

  static AppClockMark mark() {
    ensureAttached();
    return AppClockMark._(now(), _bgEpoch, totalBgMs, _inBackground);
  }

  @visibleForTesting
  static void resetForTest() {
    _listener?.dispose();
    _listener = null;
    _inBackground = false;
    _bgEpoch = 0;
    _bgMsClosed = 0;
    _bgSince = null;
    now = DateTime.now;
  }
}

class AppClockMark {
  AppClockMark._(this._at, this._epoch, this._bgMs, this._startedInBg);

  final DateTime _at;
  final int _epoch;
  final int _bgMs;
  final bool _startedInBg;

  /// Уходило ли приложение в фон с момента отметки (включая «стартовали в фоне»).
  bool get bgDuring =>
      _startedInBg ||
      AppForegroundClock._bgEpoch != _epoch ||
      AppForegroundClock._inBackground;

  int get bgMs => AppForegroundClock.totalBgMs - _bgMs;

  int get elapsedMs =>
      AppForegroundClock.now().difference(_at).inMilliseconds;

  int get foregroundMs => elapsedMs - bgMs;
}

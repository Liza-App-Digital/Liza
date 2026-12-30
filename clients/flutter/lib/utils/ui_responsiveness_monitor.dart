import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:sentry_flutter/sentry_flutter.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/utils/screen_lock_state.dart';

/// Класс обнаруженной паузы цикла событий UI (LABA-3370 AC #3):
/// чёткое разделение настоящих блокировок активного интерфейса от сна ОС,
/// пробуждения и фоновой паузы приложения.
enum UiPauseClass {
  /// Активное окно в фокусе, экран разблокирован, признаков сна/пробуждения нет.
  activeHang,

  /// Десктопное окно видимо без фокуса (`inactive`), без признаков сна.
  inactiveVisible,

  /// Приложение скрыто или в фоне (`paused` / `hidden` / `detached`).
  backgroundPause,

  /// Подтверждённый сон ОС или скачок настенных часов относительно монотонных.
  sleepResume,

  /// Пауза непосредственно в окне пробуждения после сна/разблокировки.
  postWake,

  /// Недостаточно данных о состоянии окна.
  unknown,
}

/// Запись об одной паузе >= порога.
class UiPauseRecord {
  const UiPauseRecord({
    required this.classification,
    required this.durationMs,
    required this.monotonicDeltaMs,
    required this.wallDeltaMs,
    required this.lifecycle,
    required this.screenLocked,
    required this.atMs,
  });

  final UiPauseClass classification;
  final int durationMs;
  final int monotonicDeltaMs;
  final int wallDeltaMs;
  final AppLifecycleState? lifecycle;
  final bool screenLocked;
  final int atMs;
}

/// Снимок статистики отзывчивости за сессию (для сверки до/после и диагностики).
class UiResponsivenessSnapshot {
  const UiResponsivenessSnapshot({
    required this.activeUsageMs,
    required this.activeHangCount,
    required this.maxActivePauseMs,
    required this.sleepOrBackgroundCount,
    required this.pausesByClass,
  });

  final int activeUsageMs;
  final int activeHangCount;
  final int maxActivePauseMs;
  final int sleepOrBackgroundCount;
  final Map<UiPauseClass, int> pausesByClass;
}

/// Лёгкий наблюдатель отзывчивости Dart event-loop (LABA-3370).
///
/// Выполняет две задачи:
/// 1. Держит актуальные теги состояния окна/сна в Sentry Scope
///    (`liza.ui_lifecycle`, `liza.screen_locked`, `liza.post_wake`), чтобы
///    нативные `AppHang` события `sentry.cocoa.flutter` в GlitchTip различали
///    активное зависание и сон/фон (в Cocoa на macOS `app.in_foreground` часто
///    отсутствует).
/// 2. Измеряет реальные паузы цикла событий и объём активного использования
///    с разделением на классы [UiPauseClass]. Существующие GT-события не
///    подавляются и контракт `app_exit` не изменяется.
class UiResponsivenessMonitor with WidgetsBindingObserver {
  UiResponsivenessMonitor._();
  static final UiResponsivenessMonitor instance = UiResponsivenessMonitor._();

  static const Duration tickInterval = Duration(milliseconds: 500);
  static const Duration hangThreshold = Duration(seconds: 5);
  static const Duration postWakeGrace = Duration(seconds: 15);
  static const int _sleepClockDriftThresholdMs = 2000;
  static const int _maxStoredPauses = 64;
  static const int _persistIntervalActiveMs = 60000;

  static const String activeMsKey = 'health.ui_active_ms';
  static const String activeHangsKey = 'health.ui_active_hangs';
  static const String maxActivePauseMsKey = 'health.ui_max_active_pause_ms';
  static const String sleepBgPausesKey = 'health.ui_sleep_bg_pauses';

  DateTime Function() wallClock = DateTime.now;
  int Function() monotonicClockMs = _defaultMonotonicMs;
  void Function(UiPauseRecord record)? onPauseRecorded;
  void Function(Map<String, String> tags)? scopeTagWriter;
  bool isDesktop = false;

  static final Stopwatch _sharedStopwatch = Stopwatch()..start();
  static int _defaultMonotonicMs() => _sharedStopwatch.elapsedMilliseconds;

  bool _running = false;
  Timer? _timer;
  int? _lastMonotonicMs;
  int? _lastWallMs;
  int? _lastWakeWallMs;
  bool _systemSleeping = false;
  AppLifecycleState? _lifecycle;
  bool _lifecycleObserved = false;
  bool _lastSyncedPostWake = false;

  // Защёлки переходов внутри текущего незавершённого тика: возврат из фона
  // или пробуждение до отложенного evaluateTick не могут замаскировать паузу
  // сна/фона под activeHang.
  bool _intervalSawSleep = false;
  bool _intervalSawBackground = false;
  bool _intervalSawInactive = false;
  bool _intervalSawScreenLock = false;
  bool _intervalSawWake = false;

  int _activeUsageMs = 0;
  int _maxActivePauseMs = 0;
  int _pendingActiveUsageMs = 0;
  int _pendingActiveHangs = 0;
  int _pendingMaxActivePauseMs = 0;
  int _pendingSleepBgPauses = 0;
  Future<void> _persistChain = Future<void>.value();
  final Map<UiPauseClass, int> _counts = {
    for (final c in UiPauseClass.values) c: 0,
  };
  final List<UiPauseRecord> _recentPauses = [];

  List<UiPauseRecord> get recentPauses => List.unmodifiable(_recentPauses);

  void start({
    required bool desktop,
    bool bindWidgets = true,
    bool startTimer = true,
  }) {
    if (_running) return;
    _running = true;
    isDesktop = desktop;
    _lastMonotonicMs = monotonicClockMs();
    _lastWallMs = wallClock().millisecondsSinceEpoch;
    if (bindWidgets) {
      _lifecycle = WidgetsBinding.instance.lifecycleState;
      WidgetsBinding.instance.addObserver(this);
      _lifecycleObserved = true;
    }
    _systemSleeping = ScreenLockState.isSleeping;
    _seedIntervalFromCurrentState();
    ScreenLockState.locked.addListener(_onScreenLockChanged);
    ScreenLockState.sleeping.addListener(_onSystemSleepChanged);
    ScreenLockState.wakeCounter.addListener(_onSystemWakeSignal);
    _syncScopeTags();
    if (startTimer) {
      _timer = Timer.periodic(tickInterval, (_) => evaluateTick());
    }
  }

  void stop() {
    if (!_running) return;
    _running = false;
    _timer?.cancel();
    _timer = null;
    if (_lifecycleObserved) {
      WidgetsBinding.instance.removeObserver(this);
      _lifecycleObserved = false;
    }
    ScreenLockState.locked.removeListener(_onScreenLockChanged);
    ScreenLockState.sleeping.removeListener(_onSystemSleepChanged);
    ScreenLockState.wakeCounter.removeListener(_onSystemWakeSignal);
  }

  static bool _isBackgroundState(AppLifecycleState? state) =>
      state == AppLifecycleState.paused ||
      state == AppLifecycleState.hidden ||
      state == AppLifecycleState.detached;

  void _seedIntervalFromCurrentState() {
    _intervalSawSleep = _systemSleeping;
    _intervalSawBackground = _isBackgroundState(_lifecycle);
    _intervalSawInactive = _lifecycle == AppLifecycleState.inactive;
    _intervalSawScreenLock = ScreenLockState.isLocked;
    _intervalSawWake = false;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    onLifecycleChanged(state);
  }

  void onLifecycleChanged(AppLifecycleState? state) {
    if (_isBackgroundState(_lifecycle) || _isBackgroundState(state)) {
      _intervalSawBackground = true;
    }
    if (_lifecycle == AppLifecycleState.inactive ||
        state == AppLifecycleState.inactive) {
      _intervalSawInactive = true;
    }
    _lifecycle = state;
    if (state == AppLifecycleState.resumed) {
      if (_systemSleeping) _intervalSawSleep = true;
      _systemSleeping = false;
    } else if (_isBackgroundState(state)) {
      unawaited(persistMetrics());
    }
    _syncScopeTags();
  }

  void recordSystemSleep() {
    _systemSleeping = true;
    _intervalSawSleep = true;
    unawaited(persistMetrics());
    _syncScopeTags();
  }

  void recordSystemWake() {
    if (_systemSleeping) _intervalSawSleep = true;
    _systemSleeping = false;
    _intervalSawWake = true;
    _lastWakeWallMs = wallClock().millisecondsSinceEpoch;
    _syncScopeTags();
  }

  void _onScreenLockChanged() {
    if (ScreenLockState.isLocked) {
      _intervalSawScreenLock = true;
    } else {
      _intervalSawScreenLock = true;
      _intervalSawWake = true;
      _lastWakeWallMs = wallClock().millisecondsSinceEpoch;
    }
    _syncScopeTags();
  }

  void _onSystemSleepChanged() {
    if (ScreenLockState.isSleeping) {
      recordSystemSleep();
    } else {
      recordSystemWake();
    }
  }

  void _onSystemWakeSignal() {
    recordSystemWake();
  }

  bool _isInPostWakeWindow(int nowWallMs) {
    final wake = _lastWakeWallMs;
    if (wake == null) return false;
    final elapsed = nowWallMs - wake;
    return elapsed >= 0 && elapsed <= postWakeGrace.inMilliseconds;
  }

  void _syncScopeTags() {
    final nowWall = wallClock().millisecondsSinceEpoch;
    final inPostWake = _isInPostWakeWindow(nowWall);
    _lastSyncedPostWake = inPostWake;
    final tags = <String, String>{
      'liza.ui_lifecycle': _lifecycle?.name ?? 'unknown',
      'liza.screen_locked': ScreenLockState.isLocked ? 'true' : 'false',
      'liza.post_wake': inPostWake ? 'true' : 'false',
    };
    final writer = scopeTagWriter;
    if (writer != null) {
      writer(tags);
      return;
    }
    try {
      Sentry.configureScope((scope) {
        for (final entry in tags.entries) {
          scope.setTag(entry.key, entry.value);
        }
      });
    } catch (_) {}
  }

  /// Оценка одного интервала цикла событий. Возвращает [UiPauseRecord], если
  /// зафиксирована пауза >= [hangThreshold], иначе `null`.
  UiPauseRecord? evaluateTick() {
    final nowMono = monotonicClockMs();
    final nowWall = wallClock().millisecondsSinceEpoch;
    final prevMono = _lastMonotonicMs;
    final prevWall = _lastWallMs;
    _lastMonotonicMs = nowMono;
    _lastWallMs = nowWall;

    final inPostWake = _isInPostWakeWindow(nowWall);
    if (inPostWake != _lastSyncedPostWake) {
      _syncScopeTags();
    }

    final sawSleep = _intervalSawSleep || _systemSleeping;
    final sawBg = _intervalSawBackground || _isBackgroundState(_lifecycle);
    final sawInactive =
        _intervalSawInactive || _lifecycle == AppLifecycleState.inactive;
    final sawLock = _intervalSawScreenLock || ScreenLockState.isLocked;
    final sawWake = _intervalSawWake;
    _seedIntervalFromCurrentState();

    if (prevMono == null || prevWall == null) return null;

    final monoDelta = nowMono - prevMono;
    final wallDelta = nowWall - prevWall;
    final effectiveDelta = monoDelta > wallDelta ? monoDelta : wallDelta;

    final isActiveWindow =
        _lifecycle == AppLifecycleState.resumed &&
        !sawSleep &&
        !sawBg &&
        !sawLock;
    if (isActiveWindow &&
        monoDelta > 0 &&
        monoDelta < hangThreshold.inMilliseconds) {
      _activeUsageMs += monoDelta;
      _pendingActiveUsageMs += monoDelta;
      if (_pendingActiveUsageMs >= _persistIntervalActiveMs) {
        unawaited(persistMetrics());
      }
    }

    if (effectiveDelta < hangThreshold.inMilliseconds) {
      return null;
    }

    final effectiveLifecycle = sawBg
        ? AppLifecycleState.paused
        : (sawInactive ? AppLifecycleState.inactive : _lifecycle);
    final classification = classifyPause(
      lifecycle: effectiveLifecycle,
      isDesktop: isDesktop,
      screenLocked: sawLock,
      systemSleeping: sawSleep,
      inPostWakeWindow: inPostWake || sawWake,
      monotonicDeltaMs: monoDelta,
      wallDeltaMs: wallDelta,
    );

    final record = UiPauseRecord(
      classification: classification,
      durationMs: effectiveDelta,
      monotonicDeltaMs: monoDelta,
      wallDeltaMs: wallDelta,
      lifecycle: _lifecycle,
      screenLocked: ScreenLockState.isLocked,
      atMs: nowWall,
    );
    _counts[classification] = (_counts[classification] ?? 0) + 1;
    if (classification == UiPauseClass.activeHang) {
      _pendingActiveHangs++;
      if (effectiveDelta > _maxActivePauseMs) {
        _maxActivePauseMs = effectiveDelta;
      }
      if (effectiveDelta > _pendingMaxActivePauseMs) {
        _pendingMaxActivePauseMs = effectiveDelta;
      }
    } else if (classification == UiPauseClass.sleepResume ||
        classification == UiPauseClass.backgroundPause ||
        classification == UiPauseClass.postWake) {
      _pendingSleepBgPauses++;
    }
    _recentPauses.add(record);
    if (_recentPauses.length > _maxStoredPauses) {
      _recentPauses.removeAt(0);
    }
    unawaited(persistMetrics());
    onPauseRecorded?.call(record);
    return record;
  }

  /// Чистая классификация паузы >= 5 с (разделение сна, фона и реального hang).
  static UiPauseClass classifyPause({
    required AppLifecycleState? lifecycle,
    required bool isDesktop,
    required bool screenLocked,
    required bool systemSleeping,
    required bool inPostWakeWindow,
    required int monotonicDeltaMs,
    required int wallDeltaMs,
  }) {
    final clockDriftMs = (wallDeltaMs - monotonicDeltaMs).abs();
    if (systemSleeping ||
        (wallDeltaMs >= hangThreshold.inMilliseconds &&
            clockDriftMs >= _sleepClockDriftThresholdMs &&
            wallDeltaMs > monotonicDeltaMs)) {
      return UiPauseClass.sleepResume;
    }
    if (screenLocked ||
        lifecycle == AppLifecycleState.paused ||
        lifecycle == AppLifecycleState.hidden ||
        lifecycle == AppLifecycleState.detached) {
      return UiPauseClass.backgroundPause;
    }
    if (inPostWakeWindow) {
      return UiPauseClass.postWake;
    }
    if (lifecycle == AppLifecycleState.inactive) {
      return isDesktop
          ? UiPauseClass.inactiveVisible
          : UiPauseClass.backgroundPause;
    }
    if (lifecycle == AppLifecycleState.resumed) {
      return UiPauseClass.activeHang;
    }
    return UiPauseClass.unknown;
  }

  UiResponsivenessSnapshot snapshot() {
    final sleepOrBg =
        (_counts[UiPauseClass.sleepResume] ?? 0) +
        (_counts[UiPauseClass.backgroundPause] ?? 0) +
        (_counts[UiPauseClass.postWake] ?? 0);
    return UiResponsivenessSnapshot(
      activeUsageMs: _activeUsageMs,
      activeHangCount: _counts[UiPauseClass.activeHang] ?? 0,
      maxActivePauseMs: _maxActivePauseMs,
      sleepOrBackgroundCount: sleepOrBg,
      pausesByClass: Map.unmodifiable(_counts),
    );
  }

  /// Сбросить накопленные в памяти дельты в SharedPreferences, чтобы статистика
  /// активных часов и зависаний (AC #3) не терялась при перезапуске процесса.
  /// Все вызовы сериализуются через [_persistChain], поэтому `await` всегда
  /// дожидается уже идущей записи.
  Future<void> persistMetrics([SharedPreferences? providedPrefs]) {
    final activeMs = _pendingActiveUsageMs;
    final activeHangs = _pendingActiveHangs;
    final maxPause = _pendingMaxActivePauseMs;
    final sleepBg = _pendingSleepBgPauses;
    if (activeMs == 0 && activeHangs == 0 && maxPause == 0 && sleepBg == 0) {
      return _persistChain;
    }
    _pendingActiveUsageMs = 0;
    _pendingActiveHangs = 0;
    _pendingMaxActivePauseMs = 0;
    _pendingSleepBgPauses = 0;
    _persistChain = _persistChain.then((_) async {
      try {
        final prefs = providedPrefs ?? await SharedPreferences.getInstance();
        await prefs.setInt(
          activeMsKey,
          (prefs.getInt(activeMsKey) ?? 0) + activeMs,
        );
        await prefs.setInt(
          activeHangsKey,
          (prefs.getInt(activeHangsKey) ?? 0) + activeHangs,
        );
        final prevMax = prefs.getInt(maxActivePauseMsKey) ?? 0;
        if (maxPause > prevMax) {
          await prefs.setInt(maxActivePauseMsKey, maxPause);
        }
        await prefs.setInt(
          sleepBgPausesKey,
          (prefs.getInt(sleepBgPausesKey) ?? 0) + sleepBg,
        );
      } catch (_) {
        // Вернём дельты в память, если prefs временно недоступны.
        _pendingActiveUsageMs += activeMs;
        _pendingActiveHangs += activeHangs;
        if (maxPause > _pendingMaxActivePauseMs) {
          _pendingMaxActivePauseMs = maxPause;
        }
        _pendingSleepBgPauses += sleepBg;
      }
    });
    return _persistChain;
  }

  /// Забрать и обнулить накопленные (межсессионные + текущие) метрики для
  /// суточного health-heartbeat (`Monitoring.reportHealthHeartbeat`, AC #3).
  static Future<UiResponsivenessSnapshot> takePersisted(
    SharedPreferences prefs,
  ) async {
    await instance.persistMetrics(prefs);
    final activeMs =
        (prefs.getInt(activeMsKey) ?? 0) + instance._pendingActiveUsageMs;
    final activeHangs =
        (prefs.getInt(activeHangsKey) ?? 0) + instance._pendingActiveHangs;
    final persistedMax = prefs.getInt(maxActivePauseMsKey) ?? 0;
    final maxPause = persistedMax > instance._pendingMaxActivePauseMs
        ? persistedMax
        : instance._pendingMaxActivePauseMs;
    final sleepBg =
        (prefs.getInt(sleepBgPausesKey) ?? 0) + instance._pendingSleepBgPauses;
    instance._pendingActiveUsageMs = 0;
    instance._pendingActiveHangs = 0;
    instance._pendingMaxActivePauseMs = 0;
    instance._pendingSleepBgPauses = 0;
    await prefs.remove(activeMsKey);
    await prefs.remove(activeHangsKey);
    await prefs.remove(maxActivePauseMsKey);
    await prefs.remove(sleepBgPausesKey);
    return UiResponsivenessSnapshot(
      activeUsageMs: activeMs,
      activeHangCount: activeHangs,
      maxActivePauseMs: maxPause,
      sleepOrBackgroundCount: sleepBg,
      pausesByClass: const {},
    );
  }

  @visibleForTesting
  void resetForTest() {
    stop();
    wallClock = DateTime.now;
    monotonicClockMs = _defaultMonotonicMs;
    onPauseRecorded = null;
    scopeTagWriter = null;
    isDesktop = false;
    _lastMonotonicMs = null;
    _lastWallMs = null;
    _lastWakeWallMs = null;
    _systemSleeping = false;
    _lifecycle = null;
    _lastSyncedPostWake = false;
    _intervalSawSleep = false;
    _intervalSawBackground = false;
    _intervalSawInactive = false;
    _intervalSawScreenLock = false;
    _intervalSawWake = false;
    _activeUsageMs = 0;
    _maxActivePauseMs = 0;
    _pendingActiveUsageMs = 0;
    _pendingActiveHangs = 0;
    _pendingMaxActivePauseMs = 0;
    _pendingSleepBgPauses = 0;
    _persistChain = Future<void>.value();
    for (final c in UiPauseClass.values) {
      _counts[c] = 0;
    }
    _recentPauses.clear();
  }
}

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart' show AppLifecycleState;

import 'package:matrix/matrix.dart';

import 'package:liza/utils/failover_routing_http_client.dart';
import 'package:liza/utils/http_stack.dart';
import 'package:liza/utils/journey.dart';
import 'package:liza/utils/media_qoe_session.dart';
import 'package:liza/utils/net_error_class.dart';
import 'package:liza/utils/net_snapshot.dart';

/// Человек видит приложение. На телефоне — строго `resumed`: при запуске в фоне
/// (пуш) состояние ещё неизвестно, а на `hidden` процесс вот-вот уснёт; оба
/// случая 22.12 дали ложные `sync_stall` (8 из 8 с чужих iPhone). На компьютере
/// процесс не засыпает — достаточно [appForeground].
bool isAppOnScreen(
  AppLifecycleState? state, {
  required bool isMobile,
  required bool appForeground,
}) => isMobile ? state == AppLifecycleState.resumed : appForeground;

/// Сторож простоя sync на экране (инцидент 18.12, спека
/// docs/superpowers/specs/2026-12-21-native-http-stack-design.md).
///
/// Человеку ничего не показывает: только чинит и докладывает.
/// - [stallAfter] без успешного sync — эпизод `sync_stall` в «Эталон»
///   (`recovered` / `unresolved`; смерть процесса — `abandoned_unknown`) с
///   ответом пробы `reach` (нет интернета вообще или не отвечаем именно мы),
///   снимком сети [NetSnapshot] и тем, что вернуло связь (`recovered_by`);
/// - через [switchAfter] пробует другой HTTP-стек и переключается
///   ([HttpStackState.toggle]), только если тот РЕАЛЬНО достучался до сервера.
///
/// Считается только время на экране. Короткий уход ([awayLimit]) счёт не
/// сбрасывает: 22.12 человек пять минут открывал и закрывал Лизу, окна были
/// короче минуты, и сбой в «Эталон» не попал. Сон процесса на экран не похож:
/// шаг счёта ограничен двумя тиками.
class SyncStallWatch {
  SyncStallWatch({
    required Stream<SyncStatusUpdate> statuses,
    required bool Function() isActive,
    required bool Function() isOnScreen,
    required void Function() onSwitchStack,
    required Future<bool> Function(HttpStack stack) probeStack,
    required Future<String> Function() probeReach,
    required Future<NetSnapshot?> Function() takeSnapshot,
    required Future<Set<String>?> Function() netSignature,
    bool Function()? isSleepingOrLocked,
    this.tick = const Duration(seconds: 10),
  }) : _statuses = statuses,
       _isActive = isActive,
       _isOnScreen = isOnScreen,
       _isSleepingOrLocked = isSleepingOrLocked,
       _onSwitchStack = onSwitchStack,
       _probeStack = probeStack,
       _probeReach = probeReach,
       _takeSnapshot = takeSnapshot,
       _netSignature = netSignature;

  static const stallAfter = Duration(seconds: 60);
  static const switchAfter = Duration(seconds: 90);
  static const maxSwitches = 2;

  /// Снимки сети: в начале простоя и раз в минуту, пока он длится — причина
  /// может смениться (22.12: сначала «нет интернета», потом мёртвый DNS).
  static const snapshotEvery = Duration(seconds: 60);
  static const maxSnapshots = 5;

  /// Ушёл дольше — это уже другой заход, а не «открыл ещё раз проверить».
  static const awayLimit = Duration(minutes: 5);

  /// Ошибка sync сразу после возврата — хвост запроса, усыплённого вместе с
  /// процессом, а не свидетельство плохой связи.
  static const resumeGrace = Duration(seconds: 10);

  final Stream<SyncStatusUpdate> _statuses;
  final bool Function() _isActive;
  final bool Function() _isOnScreen;
  final bool Function()? _isSleepingOrLocked;
  final void Function() _onSwitchStack;
  final Future<bool> Function(HttpStack stack) _probeStack;
  final Future<String> Function() _probeReach;
  final Future<NetSnapshot?> Function() _takeSnapshot;
  final Future<Set<String>?> Function() _netSignature;
  final Duration tick;

  StreamSubscription<SyncStatusUpdate>? _sub;
  Timer? _timer;
  bool _disposed = false;
  int _probeGeneration = 0;

  bool get _effectivelyOnScreen =>
      !_disposed && _isOnScreen() && !(_isSleepingOrLocked?.call() ?? false);

  bool _firstSyncDone = false;

  /// Время на экране без успешного sync: всего и с последнего возврата.
  int _stalledMs = 0;
  int _visitMs = 0;
  int? _countedAt;
  int? _leftAt;
  int _errors = 0;
  String? _lastErr;

  // Эпизод простоя.
  JourneyAttempt? _attempt;
  Map<String, Object> _base = {};
  int _switches = 0;
  int _nextSwitchMs = switchAfter.inMilliseconds;
  bool _probingStack = false;
  int _snapshots = 0;
  int _nextSnapshotMs = 0;
  bool _snapshotting = false;
  Future<Set<String>?>? _netAtStart;
  String _netTypeAtStart = 'unknown';

  void start() {
    _sub = _statuses.listen(_onStatus);
    _timer = Timer.periodic(tick, (_) => check());
    onLifecycle();
  }

  void dispose() {
    _disposed = true;
    _probeGeneration++;
    _attempt = null;
    _sub?.cancel();
    _timer?.cancel();
  }

  /// Инвалидировать пробы в полёте при смене сети (LABA-3372 P1-7).
  void onNetworkChanged() {
    _probeGeneration++;
  }

  /// Вызывать на каждую смену состояния приложения или сна/блокировки Mac.
  void onLifecycle() {
    final now = Journey.clock();
    if (!_effectivelyOnScreen) {
      // Уход с экрана / блокировка Mac инвалидируют все пробы в полёте,
      // чтобы устаревший результат после быстрого возврата не переключил стек
      // (LABA-3372 P1-7).
      _probeGeneration++;
      _count(now);
      _countedAt = null;
      _leftAt ??= now;
      return;
    }
    final left = _leftAt;
    _leftAt = null;
    if (_countedAt != null) return;
    _countedAt = now;
    _visitMs = 0;
    if (left != null && now - left > awayLimit.inMilliseconds) {
      _close('unresolved');
    }
  }

  void _count(int now) {
    final from = _countedAt;
    if (from == null) return;
    final step = (now - from).clamp(0, 2 * tick.inMilliseconds);
    _stalledMs += step;
    _visitMs += step;
    _countedAt = now;
  }

  void _onStatus(SyncStatusUpdate update) {
    switch (update.status) {
      case SyncStatus.finished:
        _firstSyncDone = true;
        unawaited(HttpStackState.markWorking());
        _count(Journey.clock());
        _close('recovered');
      case SyncStatus.error:
        if (!isSyncNetworkError(update) || _countedAt == null) return;
        _count(Journey.clock());
        if (_visitMs < resumeGrace.inMilliseconds) return;
        _errors++;
        final e = update.error?.exception;
        if (e != null) _lastErr = netErrorClass(e);
      default:
        break;
    }
  }

  /// Одно окно ≥ [stallAfter] — простой. Сумма коротких окон — простой только
  /// вместе с сетевой ошибкой: здоровый long-poll молчит до 30 с.
  bool get _isStall {
    final limit = stallAfter.inMilliseconds;
    return _visitMs >= limit || (_stalledMs >= limit && _errors > 0);
  }

  @visibleForTesting
  void check() {
    if (!_effectivelyOnScreen || !_isActive()) return;
    if (_countedAt == null) onLifecycle();
    _count(Journey.clock());
    if (!_isStall) return;
    if (_attempt == null) {
      final stack = HttpStackState.current.name;
      Logs().w(
        '[sync-stall] sync не проходит ${_stalledMs ~/ 1000} с (стек $stack)',
      );
      _base = {
        'stack_start': stack,
        'first_sync': !_firstSyncDone,
        'route_mode': FailoverState.isOnMirror ? 'mirror' : 'primary',
      };
      final attempt = _attempt = Journey.start(
        'sync_stall',
        stage: 'stalled',
        base: _base,
      );
      _netAtStart = _signature();
      _netTypeAtStart = MediaQoe.net;
      unawaited(_reach(attempt, _base));
    }
    if (_snapshots < maxSnapshots &&
        !_snapshotting &&
        _stalledMs >= _nextSnapshotMs) {
      _nextSnapshotMs = _stalledMs + snapshotEvery.inMilliseconds;
      unawaited(_snapshot(_attempt!, _base));
    }
    if (_switches < maxSwitches &&
        !_probingStack &&
        MediaQoe.net != 'none' &&
        _stalledMs >= _nextSwitchMs) {
      unawaited(_trySwitch(_attempt!));
    }
  }

  /// Ответ пробы попадает и в открытую запись: если процесс убьют посреди
  /// простоя, на сервер уйдёт `abandoned_unknown` уже с причиной.
  Future<void> _reach(JourneyAttempt attempt, Map<String, Object> base) async {
    final gen = _probeGeneration;
    final String reach;
    try {
      reach = await _probeReach();
    } catch (_) {
      return;
    }
    if (_disposed ||
        gen != _probeGeneration ||
        !_effectivelyOnScreen ||
        !identical(attempt, _attempt)) {
      return;
    }
    Logs().w('[sync-stall] проба: $reach');
    base['reach'] = reach;
    attempt.stage('probed');
  }

  Future<void> _snapshot(
    JourneyAttempt attempt,
    Map<String, Object> base,
  ) async {
    final gen = _probeGeneration;
    _snapshotting = true;
    NetSnapshot? shot;
    try {
      shot = await _takeSnapshot();
    } catch (_) {
    } finally {
      _snapshotting = false;
    }
    // Простой мог кончиться, приложение уснуть, вернуться из фона или
    // наблюдатель уничтожиться — сверяем поколение пробы (LABA-3372 P1-7).
    if (shot == null ||
        _disposed ||
        gen != _probeGeneration ||
        !_effectivelyOnScreen ||
        !identical(attempt, _attempt)) {
      return;
    }
    final n = ++_snapshots;
    // Подробности — от первого снимка, дальше важна только смена вывода.
    if (n == 1) base.addAll(shot.toFields());
    base['verdict_last'] = shot.verdict;
    base['snapshots'] = n;
    attempt.stage('net_${String.fromCharCode(96 + n)}');
  }

  Future<Set<String>?> _signature() async {
    try {
      return await _netSignature();
    } catch (_) {
      return null;
    }
  }

  /// Что изменилось к моменту восстановления. `same` — на телефоне ничего:
  /// связь вернулась сама, причина снаружи.
  Future<void> _finishRecovered(
    JourneyAttempt attempt,
    Map<String, Object> fields,
    Future<Set<String>?>? netAtStart,
    String netTypeAtStart,
    int switches,
  ) async {
    final String by;
    if (MediaQoe.net != netTypeAtStart) {
      by = 'net_type';
    } else {
      final [before, after] = await Future.wait([
        netAtStart ?? Future<Set<String>?>.value(),
        _signature(),
      ]);
      if (before == null || after == null) {
        by = 'unknown';
      } else if (!setEquals(before, after)) {
        by = 'ip_change';
      } else {
        by = switches > 0 ? 'stack' : 'same';
      }
    }
    Logs().i('[sync-stall] связь вернулась: $by');
    attempt.finish('recovered', {...fields, 'recovered_by': by});
  }

  Future<void> _trySwitch(JourneyAttempt attempt) async {
    final other = HttpStackState.other;
    if (other == null) return;
    final gen = _probeGeneration;
    _probingStack = true;
    var ok = false;
    try {
      ok = await _probeStack(other);
    } catch (_) {
    } finally {
      _probingStack = false;
    }
    // Пока проба шла, sync мог пройти, приложение уйти в фон и вернуться
    // или виджет закрыться — сверяем поколение пробы (LABA-3372 P1-7).
    if (_disposed ||
        gen != _probeGeneration ||
        !_effectivelyOnScreen ||
        !identical(attempt, _attempt)) {
      return;
    }
    if (!ok) {
      Logs().i('[sync-stall] стек ${other.name} тоже не проходит');
      _nextSwitchMs = _stalledMs + stallAfter.inMilliseconds;
      return;
    }
    HttpStackState.toggle();
    _switches++;
    _nextSwitchMs = _stalledMs + switchAfter.inMilliseconds;
    attempt.stage('switched');
    _onSwitchStack();
  }

  void _close(String outcome) {
    _probeGeneration++;
    final attempt = _attempt;
    if (attempt != null) {
      Logs().i('[sync-stall] $outcome через ${_stalledMs ~/ 1000} с');
      final fields = <String, Object>{
        'stall_ms': _stalledMs.clamp(0, 86400000),
        'errors': _errors.clamp(0, 100000),
        'switches': _switches,
        'stack': HttpStackState.current.name,
        'err_class': ?_lastErr,
      };
      if (outcome == 'recovered') {
        unawaited(
          _finishRecovered(
            attempt,
            fields,
            _netAtStart,
            _netTypeAtStart,
            _switches,
          ),
        );
      } else {
        attempt.finish(outcome, fields);
      }
    }
    _attempt = null;
    _base = {};
    _stalledMs = 0;
    _visitMs = 0;
    _errors = 0;
    _lastErr = null;
    _switches = 0;
    _snapshots = 0;
    _nextSnapshotMs = 0;
    _netAtStart = null;
    _nextSwitchMs = switchAfter.inMilliseconds;
  }
}

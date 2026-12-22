import 'dart:async';

import 'package:flutter/foundation.dart';

import 'package:matrix/matrix.dart';

import 'package:liza/utils/http_stack.dart';
import 'package:liza/utils/journey.dart';
import 'package:liza/utils/media_qoe_session.dart';
import 'package:liza/utils/net_error_class.dart';

/// Сторож простоя sync на переднем плане (инцидент 18.12, спека
/// docs/superpowers/specs/2026-12-21-native-http-stack-design.md).
///
/// Раньше 5 часов без единого успешного sync выглядели как «Ожидание
/// сервера...» без объяснения, а мы узнали о них из жалобы. Теперь:
/// - через [showAfter] без успешного sync на экране — [stalled] = true
///   (шапка списка чатов говорит прямо: нет связи с сервером);
/// - каждые [switchAfter] простоя — переключение HTTP-стека
///   ([HttpStackState.toggle]) и пересоздание клиентов, не больше
///   [maxSwitches] раз за эпизод: стек, на котором sync пройдёт, запоминается
///   для следующих запусков;
/// - эпизод уходит в «Эталон» как `sync_stall` (`recovered` / `unresolved`;
///   смерть процесса посреди эпизода — `abandoned_unknown`).
///
/// Время в фоне не считается: на iOS sync в фоне спит законно.
class SyncStallWatch {
  SyncStallWatch({
    required Stream<SyncStatusUpdate> statuses,
    required bool Function() isActive,
    required bool Function() isForeground,
    required void Function() onSwitchStack,
    this.tick = const Duration(seconds: 10),
  }) : _statuses = statuses,
       _isActive = isActive,
       _isForeground = isForeground,
       _onSwitchStack = onSwitchStack;

  static const showAfter = Duration(seconds: 60);
  static const switchAfter = Duration(seconds: 90);
  static const maxSwitches = 2;

  /// Для UI: sync стоит дольше [showAfter] на переднем плане.
  static final ValueNotifier<bool> stalled = ValueNotifier(false);

  final Stream<SyncStatusUpdate> _statuses;
  final bool Function() _isActive;
  final bool Function() _isForeground;
  final void Function() _onSwitchStack;
  final Duration tick;

  StreamSubscription<SyncStatusUpdate>? _sub;
  Timer? _timer;

  int? _okAt;
  int _fgSince = Journey.clock();
  bool _firstSyncDone = false;

  // Эпизод простоя.
  JourneyAttempt? _attempt;
  int? _stallSince;
  int _errors = 0;
  String? _lastErr;
  int _switches = 0;
  int? _switchedAt;

  void start() {
    _sub = _statuses.listen(_onStatus);
    _timer = Timer.periodic(tick, (_) => check());
  }

  void dispose() {
    _sub?.cancel();
    _timer?.cancel();
    stalled.value = false;
  }

  void onForeground() {
    _fgSince = Journey.clock();
  }

  void onBackground() => _close('unresolved');

  void _onStatus(SyncStatusUpdate update) {
    switch (update.status) {
      case SyncStatus.finished:
        _okAt = Journey.clock();
        _firstSyncDone = true;
        unawaited(HttpStackState.markWorking());
        _close('recovered');
      case SyncStatus.error:
        _errors++;
        final e = update.error?.exception;
        if (e != null) _lastErr = netErrorClass(e);
      default:
        break;
    }
  }

  /// Точка отсчёта: последний успех или выход на передний план, что позже.
  int get _since {
    final ok = _okAt ?? 0;
    return ok > _fgSince ? ok : _fgSince;
  }

  @visibleForTesting
  void check() {
    if (!_isForeground() || !_isActive()) return;
    final now = Journey.clock();
    final since = _since;
    if (now - since < showAfter.inMilliseconds) return;
    if (_stallSince == null) {
      _stallSince = since;
      stalled.value = true;
      Logs().w(
        '[sync-stall] sync не проходит ${(now - since) ~/ 1000} с '
        '(стек ${HttpStackState.current.name})',
      );
      _attempt = Journey.start(
        'sync_stall',
        stage: 'stalled',
        base: {
          'stack_start': HttpStackState.current.name,
          'first_sync': !_firstSyncDone,
        },
      );
    }
    final from = _switchedAt ?? since;
    if (_switches < maxSwitches &&
        MediaQoe.net != 'none' &&
        now - from >= switchAfter.inMilliseconds &&
        HttpStackState.toggle() != null) {
      _switches++;
      _switchedAt = now;
      _attempt?.stage('switched');
      _onSwitchStack();
    }
  }

  void _close(String outcome) {
    final since = _stallSince;
    if (since != null) {
      final stallMs = (Journey.clock() - since).clamp(0, 86400000);
      Logs().i('[sync-stall] $outcome через ${stallMs ~/ 1000} с');
      _attempt?.finish(outcome, {
        'stall_ms': stallMs,
        'errors': _errors.clamp(0, 100000),
        'switches': _switches,
        'stack': HttpStackState.current.name,
        'err_class': ?_lastErr,
      });
    }
    _attempt = null;
    _stallSince = null;
    _errors = 0;
    _lastErr = null;
    _switches = 0;
    _switchedAt = null;
    stalled.value = false;
  }
}

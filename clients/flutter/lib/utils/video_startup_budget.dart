/// Единый монотонный автомат бюджета старта и авто-восстановления видео
/// (AC-01, AC-03, AC-06, AC-14, AC-15, AC-21, AC-22, AC-29, AC-30, AC-35).
///
/// Ось времени — активное foreground-время попытки (`attempt_id`) без фона и
/// без ручной паузы пользователя:
/// - `4 с` без полезного прогресса → диагностический снимок (`snapshotDue`);
/// - `9 с` без полезного прогресса → единичный авто-fallback (`fallbackDue`);
/// - `20 с` (SLA старта) → необратимое нарушение SLA (`slaBreached`):
///   - Ветка A (fallback не активен) → немедленная окончательная остановка (`stopAt20s`);
///   - Ветка B (fallback активен) → дожитие до абсолютного потолка `35 с`
///     (на все стадии: download + verify + decrypt + open) + сторож застоя стадии `6 с`;
/// - `35 с` → безусловная окончательная остановка (`hardStopAt35s`).
enum StartupBudgetAction {
  none,
  diagnosticSnapshot,
  triggerFallback,
  slaTimeoutStop,
  slaTimeoutContinueFallback,
  fallbackStallStop,
  hardCeilingStop,
}

enum FallbackStage {
  none,
  download,
  verifyAndDecrypt,
  open,
}

class VideoStartupBudget {
  static const Duration snapshotThreshold = Duration(seconds: 4);
  static const Duration fallbackThreshold = Duration(seconds: 9);
  static const Duration slaDeadline = Duration(seconds: 20);
  static const Duration hardCeiling = Duration(seconds: 35);
  static const Duration stageStallTimeout = Duration(seconds: 6);

  Duration _activeElapsed = Duration.zero;
  Duration _lastProgressAt = Duration.zero;
  Duration _stageLastProgressAt = Duration.zero;
  int _lastProgressUnits = 0;

  bool _snapshotFired = false;
  bool _fallbackTriggered = false;
  bool _slaBreached = false;
  bool _terminated = false;
  bool _started = false;
  FallbackStage _stage = FallbackStage.none;

  Duration get activeElapsed => _activeElapsed;
  Duration get lastProgressAt => _lastProgressAt;
  bool get slaBreached => _slaBreached;
  bool get fallbackActive => _fallbackTriggered && !_terminated && !_started;
  bool get terminated => _terminated;
  bool get started => _started;
  FallbackStage get stage => _stage;

  /// Зафиксировать полезный прогресс на текущей стадии (байты загрузки,
  /// расшифрованные блоки, или переход стадии open).
  void reportProgress({int? units, FallbackStage? stage}) {
    if (_terminated || _started) return;
    if (stage != null && stage != _stage) {
      _stage = stage;
      _stageLastProgressAt = _activeElapsed;
      _lastProgressAt = _activeElapsed;
      if (units != null) _lastProgressUnits = units;
      return;
    }
    if (units == null || units > _lastProgressUnits) {
      if (units != null) _lastProgressUnits = units;
      _lastProgressAt = _activeElapsed;
      _stageLastProgressAt = _activeElapsed;
    }
  }

  /// Явно отметить запуск авто-fallback (максимум 1 на попытку).
  bool beginFallback({FallbackStage initialStage = FallbackStage.download}) {
    if (_terminated || _started || _fallbackTriggered) return false;
    _fallbackTriggered = true;
    _stage = initialStage;
    _lastProgressUnits = 0;
    _stageLastProgressAt = _activeElapsed;
    return true;
  }

  /// Отметить успешный старт воспроизведения (снимает дальнейшие дедлайны).
  /// `slaBreached` при этом НЕ сбрасывается (AC-03, AC-26).
  void markStarted() {
    if (_terminated) return;
    _started = true;
  }

  /// Продвинуть активное время попытки на [delta] (не вызывать при паузе/фоне).
  StartupBudgetAction tick(
    Duration delta, {
    required bool canFallback,
    bool liveProgressActive = false,
  }) {
    if (_terminated || _started || delta <= Duration.zero) {
      return StartupBudgetAction.none;
    }
    _activeElapsed += delta;

    // 1. Абсолютный потолок 35 с на все стадии активного fallback (AC-21).
    if (_activeElapsed >= hardCeiling &&
        (_fallbackTriggered || !liveProgressActive)) {
      _slaBreached = true;
      _terminated = true;
      return StartupBudgetAction.hardCeilingStop;
    }

    // 2. Сторож застоя активного fallback (6 с без прогресса текущей стадии).
    if (_fallbackTriggered &&
        _activeElapsed - _stageLastProgressAt >= stageStallTimeout) {
      _terminated = true;
      return StartupBudgetAction.fallbackStallStop;
    }

    // 3. Точка SLA 20 с: необратимо фиксируется нарушение SLA (AC-01, AC-15).
    if (!_slaBreached && _activeElapsed >= slaDeadline) {
      _slaBreached = true;
      if (_fallbackTriggered || liveProgressActive) {
        return StartupBudgetAction.slaTimeoutContinueFallback;
      }
      _terminated = true;
      return StartupBudgetAction.slaTimeoutStop;
    }

    // 4. 9 с без прогресса → единичный авто-fallback (если доступен).
    if (!_fallbackTriggered &&
        canFallback &&
        _activeElapsed - _lastProgressAt >= fallbackThreshold) {
      beginFallback();
      return StartupBudgetAction.triggerFallback;
    }

    // 5. 4 с без прогресса → диагностический снимок.
    if (!_snapshotFired &&
        _activeElapsed - _lastProgressAt >= snapshotThreshold) {
      _snapshotFired = true;
      return StartupBudgetAction.diagnosticSnapshot;
    }

    return StartupBudgetAction.none;
  }
}

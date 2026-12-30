import 'dart:async';

import 'package:flutter/material.dart';

import 'package:matrix/matrix.dart';

import 'package:liza/config/app_config.dart';
import 'package:liza/l10n/l10n.dart';
import 'package:liza/utils/client_manager.dart';
import 'package:liza/utils/keychain_locked.dart';
import 'package:liza/utils/matrix_sdk_extensions/flutter_matrix_dart_sdk_database/db_file_guard.dart';
import 'package:liza/utils/screen_lock_state.dart';

/// Старт приложения с повтором внутри того же процесса (LABA-3005).
///
/// Раньше любой сбой до GUI заканчивался `exit(0)` через 2 секунды — для
/// человека «Лиза сама закрывается». Повторный вызов [run], пока старт идёт,
/// не запускает второй: два `Client` на одной базе недопустимы.
class StartupRunner {
  StartupRunner(this._boot);

  final Future<void> Function() _boot;
  Future<void>? _inFlight;
  bool _done = false;

  Future<void> run() {
    if (_done) return Future.value();
    return _inFlight ??= _boot()
        .then((_) => _done = true)
        .whenComplete(() => _inFlight = null);
  }
}

/// Минимальный экран «не запустилось». Живёт вне `LizaApp`: клиентов может не
/// быть вовсе. Повтор — по кнопке, при возврате приложения на передний план,
/// а при заблокированном Keychain (Мак после сна, залоченный экран) — также
/// по разблокировке/пробуждению (`ScreenLockState`) и по таймеру с мягким
/// backoff без жёсткой остановки через 30 минут (иначе после ночного сна экран
/// сбоя зависал навсегда).
class StartupFailureApp extends StatefulWidget {
  const StartupFailureApp({super.key, required this.onRetry, this.locale});

  /// Старт идёт дольше обычного, но не упал: кнопки нет — тот же запуск
  /// продолжается, второй рядом открыл бы вторую базу.
  const StartupFailureApp.waiting({super.key, this.locale}) : onRetry = null;

  /// null — экран ожидания.
  final Future<void> Function()? onRetry;

  /// После этого ожидания повтора подсказываем перезапустить вручную.
  static const hintAfter = Duration(seconds: 30);
  final Locale? locale;

  @override
  State<StartupFailureApp> createState() => _StartupFailureAppState();
}

class _StartupFailureAppState extends State<StartupFailureApp> {
  late final AppLifecycleListener _lifecycle;
  bool _busy = false;
  bool _hint = false;
  bool _retryQueued = false;
  int _lockedAttempts = 0;
  Timer? _hintTimer;
  Timer? _lockedTimer;

  /// Первые 18 попыток (3 минуты) — каждые 10 с, далее — каждые 60 с без
  /// потолка по времени: Мак может спать всю ночь, а при разблокировке или
  /// пробуждении повтор уходит сразу.
  static const _lockedRetryFast = Duration(seconds: 10);
  static const _lockedRetrySlow = Duration(seconds: 60);
  static const _fastRetryLimit = 18;

  @override
  void initState() {
    super.initState();
    _lifecycle = AppLifecycleListener(
      onResume: _onWakeOrResume,
      onShow: _onWakeOrResume,
    );
    ScreenLockState.locked.addListener(_onScreenLockChanged);
    ScreenLockState.wakeCounter.addListener(_onWakeOrResume);
    _scheduleLockedRetry();
  }

  @override
  void didUpdateWidget(covariant StartupFailureApp oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.onRetry != widget.onRetry) {
      if (widget.onRetry != null) {
        _scheduleLockedRetry();
      } else {
        _lockedTimer?.cancel();
        _lockedTimer = null;
      }
    }
  }

  void _onScreenLockChanged() {
    if (!ScreenLockState.isLocked) {
      _onWakeOrResume(trigger: 'unlock');
    }
  }

  void _onWakeOrResume({String trigger = 'wake'}) {
    if (widget.onRetry == null || !mounted) return;
    if (_busy) {
      // Пока шла фоновая попытка, Мак успел проснуться/разблокироваться —
      // повторим сразу после завершения текущей, не теряя сигнал.
      _retryQueued = true;
      return;
    }
    _retry(manual: false, trigger: trigger);
  }

  static String _classifyReason(Object? error) {
    if (error == null) return 'unknown';
    final kc = classifyKeychainError(error);
    if (kc != KeychainErrorKind.none) return kc.name;
    if (isNotADatabaseError(error)) return 'cipher_incompatible';
    if (isCipherUnavailableError(error)) return 'cipher_unavailable';
    if (isDatabaseBusyError(error)) return 'database_busy';
    return 'other';
  }

  void _scheduleLockedRetry() {
    _lockedTimer?.cancel();
    if (widget.onRetry == null ||
        !isKeychainLockedError(ClientManager.initializationError)) {
      return;
    }
    final delay = _lockedAttempts < _fastRetryLimit
        ? _lockedRetryFast
        : _lockedRetrySlow;
    _lockedTimer = Timer(delay, () => _retry(manual: false, trigger: 'timer'));
  }

  @override
  void dispose() {
    _lockedTimer?.cancel();
    _hintTimer?.cancel();
    ScreenLockState.locked.removeListener(_onScreenLockChanged);
    ScreenLockState.wakeCounter.removeListener(_onWakeOrResume);
    _lifecycle.dispose();
    super.dispose();
  }

  Future<void> _retry({required bool manual, String trigger = 'manual'}) async {
    final onRetry = widget.onRetry;
    if (onRetry == null || !mounted) return;
    if (_busy) {
      if (manual) _retryQueued = true;
      return;
    }
    _lockedTimer?.cancel();
    _retryQueued = false;
    setState(() => _busy = true);
    final watch = Stopwatch()..start();
    final reasonBefore = _classifyReason(ClientManager.initializationError);
    _hintTimer = Timer(StartupFailureApp.hintAfter, () {
      if (mounted) setState(() => _hint = true);
    });
    var failed = false;
    try {
      await onRetry();
    } catch (_) {
      // Причину уже записал вызывающий; экран остаётся.
      failed = true;
    }
    watch.stop();
    _hintTimer?.cancel();
    final reasonAfter = _classifyReason(ClientManager.initializationError);
    Logs().i(
      '[startup-recovery] surface=startup_failure trigger=$trigger '
      'reason=${failed ? reasonAfter : reasonBefore} '
      'outcome=${failed ? 'failed' : 'recovered'} '
      'elapsed_ms=${watch.elapsedMilliseconds} '
      'attempt=${_lockedAttempts + 1}',
    );
    if (!mounted) return;
    final lockedError = isKeychainLockedError(
      ClientManager.initializationError,
    );
    if (failed && lockedError) {
      _lockedAttempts++;
    } else if (!failed) {
      _lockedAttempts = 0;
    }
    // Автоматические фоновые повторы при заблокированном Keychain во сне не
    // должны закреплять пугающую подсказку «закройте Лизу на 10 минут».
    final showHint = _hint || (failed && (manual || !lockedError));
    setState(() {
      _busy = false;
      _hint = showHint;
    });
    if (failed) {
      if (_retryQueued) {
        _retryQueued = false;
        unawaited(_retry(manual: false, trigger: 'queued_wake'));
      } else {
        _scheduleLockedRetry();
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      locale: widget.locale,
      localizationsDelegates: L10n.localizationsDelegates,
      supportedLocales: L10n.supportedLocales,
      theme: ThemeData(colorSchemeSeed: AppConfig.primaryColor),
      home: Builder(
        builder: (context) => Scaffold(
          body: Center(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Image.asset('assets/logo.png', width: 96, height: 96),
                  const SizedBox(height: 24),
                  Text(
                    widget.onRetry == null
                        ? L10n.of(context).startupTakesLonger
                        : L10n.of(context).initAppError,
                    textAlign: TextAlign.center,
                  ),
                  if (_hint) ...[
                    const SizedBox(height: 12),
                    Text(
                      L10n.of(context).startupRestartHint,
                      textAlign: TextAlign.center,
                    ),
                  ],
                  const SizedBox(height: 24),
                  if (_busy || widget.onRetry == null)
                    const CircularProgressIndicator()
                  else
                    FilledButton(
                      onPressed: () => _retry(manual: true),
                      child: Text(L10n.of(context).retry),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

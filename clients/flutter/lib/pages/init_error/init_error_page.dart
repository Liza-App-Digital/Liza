import 'dart:async';

import 'package:flutter/material.dart';

import 'package:matrix/matrix.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/utils/app_exit/app_exit_tracker.dart';
import 'package:liza/utils/app_restart.dart';
import 'package:liza/utils/client_manager.dart';
import 'package:liza/utils/keychain_locked.dart';
import 'package:liza/utils/platform_infos.dart';
import 'package:liza/utils/screen_lock_state.dart';
import 'package:liza/widgets/liza_app.dart';
import 'package:liza/widgets/matrix.dart';

/// Shown when client initialization fails. Automatically retries in a loop
/// and displays a pulsing Liza logo so the user sees a seamless loading
/// experience rather than an error screen.
class InitErrorPage extends StatefulWidget {
  const InitErrorPage({super.key});

  @override
  State<InitErrorPage> createState() => _InitErrorPageState();
}

class _InitErrorPageState extends State<InitErrorPage>
    with SingleTickerProviderStateMixin {
  static const _maxRetries = 3;
  static const _retryDelay = Duration(seconds: 2);

  bool _exhausted = false;
  bool _recovering = false;
  Timer? _lockedTimer;
  int _lockedAttempts = 0;

  /// Заблокированный Keychain (Мак после сна) снимается разблокировкой —
  /// ждём её без кнопки и без жёсткой остановки через 30 мин, плюс мгновенный
  /// повтор по сигналу пробуждения/разблокировки экрана.
  static const _lockedRetryFast = Duration(seconds: 10);
  static const _lockedRetrySlow = Duration(seconds: 60);
  static const _fastRetryLimit = 18;

  late final AnimationController _pulseController;
  late final Animation<double> _pulseAnimation;

  @override
  void initState() {
    super.initState();

    _pulseController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1200),
    )..repeat(reverse: true);

    _pulseAnimation = Tween<double>(begin: 0.85, end: 1.0).animate(
      CurvedAnimation(parent: _pulseController, curve: Curves.easeInOut),
    );

    ScreenLockState.locked.addListener(_onScreenLockChanged);
    ScreenLockState.wakeCounter.addListener(_onWakeSignal);
    _autoRecover();
  }

  void _onScreenLockChanged() {
    if (!ScreenLockState.isLocked) _onWakeSignal(trigger: 'unlock');
  }

  void _onWakeSignal({String trigger = 'wake'}) {
    if (_exhausted &&
        mounted &&
        isKeychainLockedError(ClientManager.initializationError)) {
      _retryManually(trigger: trigger);
    }
  }

  Future<void> _autoRecover({String trigger = 'auto'}) async {
    if (_recovering) return;
    _recovering = true;
    final watch = Stopwatch()..start();
    try {
      for (var attempt = 0; attempt < _maxRetries; attempt++) {
        await Future.delayed(_retryDelay);
        if (!mounted) return;

        try {
          Logs().i(
            '[Recovery] Auto-retry attempt ${attempt + 1}/$_maxRetries',
          );
          final success = await Matrix.of(context).reinitializeClients();
          if (!mounted) return;

          if (success) {
            watch.stop();
            Logs().i(
              '[startup-recovery] surface=init_error trigger=$trigger '
              'outcome=recovered elapsed_ms=${watch.elapsedMilliseconds} '
              'attempt=${attempt + 1}',
            );
            AppExitTracker.instance?.startupRecovered();
            AppExitTracker.instance?.stage('running');
            final hasLoggedIn = Matrix.of(
              context,
            ).widget.clients.any((c) => c.isLogged());
            LizaApp.router.go(hasLoggedIn ? '/rooms' : '/home');
            return;
          }
        } catch (e, s) {
          Logs().e(
            '[Recovery] Auto-retry attempt ${attempt + 1} failed',
            e,
            s,
          );
          ClientManager.initializationError ??= e;
          ClientManager.initializationErrorStack ??= s;
        }
      }

      watch.stop();
      final kcKind = classifyKeychainError(ClientManager.initializationError);
      Logs().w(
        '[startup-recovery] surface=init_error trigger=$trigger '
        'reason=${kcKind.name} outcome=failed '
        'elapsed_ms=${watch.elapsedMilliseconds}',
      );
      // Android перезапускает Activity сам; на остальных `exit(0)` выглядел как
      // самопроизвольное закрытие (LABA-3005) — оставляем экран с кнопкой.
      if (PlatformInfos.isAndroid) {
        AppRestart.restart();
        return;
      }
      if (!mounted) return;
      setState(() => _exhausted = true);
      if (isKeychainLockedError(ClientManager.initializationError)) {
        _lockedAttempts++;
        final delay = _lockedAttempts <= _fastRetryLimit
            ? _lockedRetryFast
            : _lockedRetrySlow;
        _lockedTimer = Timer(delay, () => _retryManually(trigger: 'timer'));
      }
    } finally {
      _recovering = false;
    }
  }

  void _retryManually({String trigger = 'manual'}) {
    _lockedTimer?.cancel();
    if (!mounted || _recovering) return;
    setState(() => _exhausted = false);
    _autoRecover(trigger: trigger);
  }

  @override
  void dispose() {
    _lockedTimer?.cancel();
    ScreenLockState.locked.removeListener(_onScreenLockChanged);
    ScreenLockState.wakeCounter.removeListener(_onWakeSignal);
    _pulseController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ScaleTransition(
              scale: _pulseAnimation,
              child: Image.asset('assets/logo.png', width: 120, height: 120),
            ),
            if (_exhausted) ...[
              const SizedBox(height: 24),
              Text(L10n.of(context).initAppError, textAlign: TextAlign.center),
              const SizedBox(height: 16),
              FilledButton(
                onPressed: _retryManually,
                child: Text(L10n.of(context).retry),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

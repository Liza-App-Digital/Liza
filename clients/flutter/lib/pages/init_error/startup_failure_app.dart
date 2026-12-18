import 'dart:async';

import 'package:flutter/material.dart';

import 'package:liza/config/app_config.dart';
import 'package:liza/l10n/l10n.dart';
import 'package:liza/utils/client_manager.dart';
import 'package:liza/utils/keychain_locked.dart';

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
/// быть вовсе. Повтор — по кнопке и при возврате приложения на передний план.
/// Таймер только для заблокированного Keychain (Мак после сна, залоченный
/// экран): там чтение бросает ошибку, а не возвращает null, поэтому счётчик
/// пересоздания пароля базы не растёт, и повтор сам проходит после разблокировки.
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
  Timer? _hintTimer;
  Timer? _lockedTimer;
  final _lockedSince = DateTime.now();

  /// Пауза между повторами при заблокированном Keychain и их потолок.
  static const _lockedRetryEvery = Duration(seconds: 10);
  static const _lockedGiveUpAfter = Duration(minutes: 30);

  @override
  void initState() {
    super.initState();
    _lifecycle = AppLifecycleListener(onResume: _retry);
    _scheduleLockedRetry();
  }

  void _scheduleLockedRetry() {
    _lockedTimer?.cancel();
    if (widget.onRetry == null ||
        !isKeychainLockedError(ClientManager.initializationError) ||
        DateTime.now().difference(_lockedSince) > _lockedGiveUpAfter) {
      return;
    }
    _lockedTimer = Timer(_lockedRetryEvery, _retry);
  }

  @override
  void dispose() {
    _lockedTimer?.cancel();
    _hintTimer?.cancel();
    _lifecycle.dispose();
    super.dispose();
  }

  Future<void> _retry() async {
    final onRetry = widget.onRetry;
    if (onRetry == null || _busy || !mounted) return;
    _lockedTimer?.cancel();
    setState(() => _busy = true);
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
    _hintTimer?.cancel();
    if (!mounted) return;
    setState(() {
      _busy = false;
      _hint = _hint || failed;
    });
    if (failed) _scheduleLockedRetry();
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
                      onPressed: _retry,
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

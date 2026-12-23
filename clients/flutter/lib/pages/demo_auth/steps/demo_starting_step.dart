import 'dart:async';

import 'package:flutter/material.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/demo_auth/demo_auth_flow.dart';
import 'package:liza/pages/demo_auth/resend_countdown_format.dart';
import 'package:liza/pages/demo_auth/widgets/demo_auth_scaffold.dart';

/// Ожидание ответа `/phone/start`: код ещё заказывается, канал неизвестен.
///
/// Канал доставки выбирает сервер, и до его ответа нельзя честно написать ни
/// «Код из СМС», ни «Код из письма». Раньше флоу по умолчанию рисовал экран
/// СМС и перерисовывал его в письмо, когда приходил `channel: email`, —
/// человек видел мигание чужого экрана. Здесь нейтральный текст без канала.
///
/// Каркас тот же ([DemoAuthScaffold]) и с иконкой того же размера, что на
/// экранах кода: так смена шага не сдвигает вёрстку.
/// Ошибки старта, при которых кнопка «Повторить» бессмысленна:
/// при неверном номере нужно править цифры, при исчерпанном часовом лимите —
/// ждать (повтор только усугубит лимит).
const _nonRetryableStartErrors = {
  'invalid_phone',
  'otp_rate_limited',
  'otp_request_limit_per_hour',
  'resend_limit_reached',
};

class DemoAuthStartingStep extends StatefulWidget {
  const DemoAuthStartingStep({
    super.key,
    this.controller,
    this.error,
    this.errorCode,
    this.onChangeNumber,
    this.onRetry,
  });

  /// `null` — только в тестах вёрстки: живой контроллер тянет за собой
  /// Matrix-клиент и сеть, а этому шагу от него нужны лишь «назад» и тикет.
  final DemoAuthFlowController? controller;

  /// Отказ запроса `/phone/start` в обход контроллера — только для тестов:
  /// поднимать ради состояния ошибки живой контроллер (а с ним Matrix и
  /// сеть) незачем, а проверять состояние надо на ЭТОМ виджете, а не на
  /// его реплике из `DemoAuthScaffold`.
  final String? error;
  final String? errorCode;
  final VoidCallback? onChangeNumber;
  final VoidCallback? onRetry;

  @override
  State<DemoAuthStartingStep> createState() => _DemoAuthStartingStepState();
}

class _DemoAuthStartingStepState extends State<DemoAuthStartingStep>
    with WidgetsBindingObserver {
  Timer? _timer;
  int _secondsLeft = 0;
  int _seenEpoch = -1;
  DateTime? _pausedAt;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _syncCooldown();
  }

  @override
  void didUpdateWidget(DemoAuthStartingStep oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncCooldown();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.inactive) {
      _pausedAt ??= DateTime.now();
      return;
    }
    if (state == AppLifecycleState.resumed && _pausedAt != null) {
      final elapsed = DateTime.now().difference(_pausedAt!).inSeconds;
      _pausedAt = null;
      if (elapsed > 0 && _secondsLeft > 0 && mounted) {
        setState(() {
          _secondsLeft = (_secondsLeft - elapsed).clamp(0, _secondsLeft);
          if (_secondsLeft <= 0) _timer?.cancel();
        });
      }
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _timer?.cancel();
    super.dispose();
  }

  void _syncCooldown() {
    final controller = widget.controller;
    final code = widget.errorCode ?? controller?.errorCode;
    if (controller == null || code != 'resend_too_soon') {
      _timer?.cancel();
      _secondsLeft = 0;
      return;
    }
    if (controller.resendEpoch == _seenEpoch) return;
    _seenEpoch = controller.resendEpoch;
    final fromServer = controller.resendAvailableIn ?? 0;
    if (fromServer <= 0) {
      _timer?.cancel();
      _secondsLeft = 0;
      return;
    }
    _secondsLeft = fromServer;
    _timer?.cancel();
    _timer = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (!mounted) {
        timer.cancel();
        return;
      }
      setState(() {
        _secondsLeft--;
        if (_secondsLeft <= 0) timer.cancel();
      });
    });
  }

  @override
  Widget build(BuildContext context) {
    final l10n = L10n.of(context);
    final theme = Theme.of(context);
    // Запрос не удался — код не заказан, и ждать больше нечего. Показываем
    // отказ здесь же: перевод на экран ввода кода означал бы, что код
    // отправлен, хотя его не отправляли (LABA-2531).
    final error = widget.error ?? widget.controller?.error;
    final code = widget.errorCode ?? widget.controller?.errorCode;
    final hasError = error != null;
    final changeNumber = widget.onChangeNumber ?? widget.controller?.back;
    final retry = widget.onRetry ?? widget.controller?.retryStart;
    final canRetry =
        hasError &&
        retry != null &&
        (code == null || !_nonRetryableStartErrors.contains(code));
    final waitingCooldown =
        hasError && code == 'resend_too_soon' && _secondsLeft > 0;

    return DemoAuthScaffold(
      title: hasError
          ? l10n.demoAuthStartingErrorTitle
          : l10n.demoAuthStartingTitle,
      // При ошибке текст причины стоит сразу под заголовком (над кнопками),
      // а поле `error` у каркаса не дублируем — иначе ошибка и кнопка
      // поддержки рисовались бы повторно под действиями.
      subtitle: hasError ? error : l10n.demoAuthStartingHint,
      icon: hasError
          ? Icon(Icons.error_outline, size: 56, color: theme.colorScheme.error)
          : const SizedBox(
              width: 56,
              height: 56,
              child: Center(child: CircularProgressIndicator()),
            ),
      onBack: changeNumber,
      errorCode: code,
      ticket: widget.controller?.ticket,
      step: 'starting',
      // Пока запрос идёт, жаловаться не на что — выход в поддержку появляется
      // только вместе с ошибкой, одной кнопкой внизу.
      showBottomSupport: hasError,
      child: hasError
          ? Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (waitingCooldown) ...[
                  Text(
                    l10n.demoAuthResendIn(formatResendCountdown(_secondsLeft)),
                    textAlign: TextAlign.center,
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                  if (changeNumber != null) const SizedBox(height: 16),
                ] else if (canRetry) ...[
                  ElevatedButton.icon(
                    style: ElevatedButton.styleFrom(
                      backgroundColor: theme.colorScheme.primary,
                      foregroundColor: theme.colorScheme.onPrimary,
                      padding: const EdgeInsets.symmetric(vertical: 14),
                      shape: const StadiumBorder(),
                    ),
                    onPressed: retry,
                    icon: const Icon(Icons.refresh, size: 18),
                    label: Text(l10n.retry),
                  ),
                  if (changeNumber != null) const SizedBox(height: 12),
                ],
                if (changeNumber != null)
                  OutlinedButton.icon(
                    style: OutlinedButton.styleFrom(
                      padding: const EdgeInsets.symmetric(vertical: 14),
                      shape: const StadiumBorder(),
                    ),
                    onPressed: changeNumber,
                    icon: const Icon(Icons.edit_outlined, size: 18),
                    label: Text(l10n.demoAuthChangeNumber),
                  ),
              ],
            )
          : const SizedBox.shrink(),
    );
  }
}

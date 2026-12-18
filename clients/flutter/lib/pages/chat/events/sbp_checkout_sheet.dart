import 'dart:async';

import 'package:flutter/material.dart';
import 'package:pf2_recurrent_flutter/pf2_recurrent_flutter.dart' as pf2;

import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/settings_email/sbp_attach_dialog.dart';
import 'package:liza/pages/settings_email/sbp_methods.dart';
import 'package:liza/pages/settings_email/sbp_sdk_adapter.dart';

/// Лист оплаты заказа бота сохранённым счётом СБП (LABA-3192).
///
/// Сумму берём у сервера (заказ), не из карточки. Списание всегда идёт через
/// сервер с его ключом идемпотентности: повторный тап, повтор после ошибки и
/// проверка «проверяем оплату» не создают второго списания.
Future<void> showSbpCheckoutSheet({
  required BuildContext context,
  required SbpMethodsApi api,
  required String orderRef,
  required String Function(int minor, String currency) formatAmount,
  Future<bool> Function(String url)? openLink,
}) => showModalBottomSheet<void>(
  context: context,
  isScrollControlled: true,
  showDragHandle: true,
  builder: (_) => SbpCheckoutSheet(
    api: api,
    orderRef: orderRef,
    formatAmount: formatAmount,
    openLink: openLink,
  ),
);

enum SbpCheckoutPhase { loading, ready, checking, paid, failed, error }

class SbpCheckoutSheet extends StatefulWidget {
  const SbpCheckoutSheet({
    required this.api,
    required this.orderRef,
    required this.formatAmount,
    this.openLink,
    super.key,
  });

  final SbpMethodsApi api;
  final String orderRef;
  final String Function(int minor, String currency) formatAmount;
  final Future<bool> Function(String url)? openLink;

  static const pollInterval = Duration(seconds: 3);

  /// Потолок проверки: 100 × 3 с = 5 минут, дальше — кнопка «Проверить».
  static const maxPolls = 100;

  @override
  State<SbpCheckoutSheet> createState() => _SbpCheckoutSheetState();
}

class _SbpCheckoutSheetState extends State<SbpCheckoutSheet> {
  SbpOrder? _order;
  List<SbpMethod> _methods = const [];
  String? _selected;
  SbpCheckoutPhase _phase = SbpCheckoutPhase.loading;
  String? _error;
  bool _busy = false;
  Timer? _timer;
  int _polls = 0;
  bool _pollInFlight = false;

  List<SbpMethod> get _active =>
      _methods.where((m) => m.chargeable).toList(growable: false);

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Future<void> _load() async {
    setState(() {
      _phase = SbpCheckoutPhase.loading;
      _error = null;
    });
    try {
      final order = await widget.api.getOrder(widget.orderRef);
      final methods = await widget.api.list();
      if (!mounted) return;
      _methods = methods;
      _pickDefault(order.bindingId);
      _applyOrder(order);
    } on SbpMethodsException catch (err) {
      _fail(err.code);
    } catch (_) {
      _fail('network_error');
    }
  }

  void _pickDefault(String? preferred) {
    final active = _active;
    _selected = active.any((m) => m.bindingId == preferred)
        ? preferred
        : (active.where((m) => m.isDefault).firstOrNull ?? active.firstOrNull)
              ?.bindingId;
  }

  void _applyOrder(SbpOrder order) {
    if (!mounted) return;
    // Оплата необратима: запоздавший ответ (опрос, ушедший раньше) не
    // возвращает экран из «Оплачено» в «проверяем».
    if (_phase == SbpCheckoutPhase.paid && !order.paid) return;
    final SbpCheckoutPhase phase;
    if (order.paid) {
      phase = SbpCheckoutPhase.paid;
    } else if (order.isFailed) {
      phase = SbpCheckoutPhase.failed;
    } else if (order.state == 'conflict') {
      phase = SbpCheckoutPhase.error;
      _error = 'payment_conflict';
    } else if (!order.isOpen && order.needsStatusCheck) {
      phase = SbpCheckoutPhase.checking;
    } else {
      phase = SbpCheckoutPhase.ready;
    }
    final wasChecking = _phase == SbpCheckoutPhase.checking;
    setState(() {
      _order = order;
      _phase = phase;
      if (phase != SbpCheckoutPhase.error) _error = null;
    });
    if (phase == SbpCheckoutPhase.checking) {
      // Уже проверяем — таймер ведёт сам себя (и свой потолок).
      if (!wasChecking) _startPolling();
    } else {
      _timer?.cancel();
    }
  }

  void _fail(String code) {
    if (!mounted) return;
    setState(() {
      _error = code;
      _phase = _order == null ? SbpCheckoutPhase.error : SbpCheckoutPhase.ready;
    });
  }

  void _startPolling() {
    if (_timer?.isActive ?? false) return;
    _polls = 0;
    _timer = Timer.periodic(SbpCheckoutSheet.pollInterval, (_) {
      _polls += 1;
      if (_polls >= SbpCheckoutSheet.maxPolls) {
        _timer?.cancel();
        if (mounted) setState(() {});
      }
      _poll();
    });
  }

  Future<void> _poll() async {
    // Сервер на проверке сам ходит в банк: запросы не накладываем.
    if (_pollInFlight) return;
    _pollInFlight = true;
    try {
      final order = await widget.api.getOrder(widget.orderRef);
      _applyOrder(order);
    } catch (_) {
      // Проверка повторится на следующем тике — исход списания у сервера.
    } finally {
      _pollInFlight = false;
    }
  }

  void _checkNow() {
    _poll();
    _startPolling();
    setState(() {});
  }

  Future<void> _pay() async {
    final binding = _selected;
    if (_busy || binding == null) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final order = await widget.api.charge(widget.orderRef, binding);
      _applyOrder(order);
    } on SbpMethodsException catch (err) {
      _onChargeError(err.code);
    } catch (_) {
      // Ответ потерян: списание могло уйти. Не «ошибка», а проверка статуса.
      _onChargeError('network_error');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _onChargeError(String code) {
    if (!mounted) return;
    switch (code) {
      case 'payment_in_flight':
      case 'payment_unknown':
      case 'payments_unavailable':
      case 'provider_unavailable':
      case 'network_error':
        setState(() => _phase = SbpCheckoutPhase.checking);
        _startPolling();
      case 'payment_conflict':
        setState(() {
          _phase = SbpCheckoutPhase.error;
          _error = code;
        });
      default:
        setState(() => _error = code);
        if (code.startsWith('binding_') || code == 'provider_rejected') {
          unawaited(_reloadMethods());
        }
    }
  }

  Future<void> _reloadMethods({String? select}) async {
    try {
      final methods = await widget.api.list(refresh: true);
      if (!mounted) return;
      setState(() {
        _methods = methods;
        _pickDefault(select ?? _selected);
      });
    } catch (_) {}
  }

  Future<void> _addMethod() async {
    final bound = await showSbpAttachDialog(
      context: context,
      api: widget.api,
      openLink: widget.openLink,
    );
    if (!mounted) return;
    await _reloadMethods(select: bound?.bindingId);
  }

  String _errorText(L10n l10n, String code) {
    if (code.startsWith('binding_') || code == 'provider_rejected') {
      return l10n.sbpCheckoutMethodUnavailable;
    }
    return switch (code) {
      'order_not_found' => l10n.sbpCheckoutOrderNotFound,
      'identity_not_linked' => l10n.sbpCheckoutNotLinked,
      'payment_conflict' => l10n.sbpCheckoutConflict,
      'payments_unavailable' ||
      'payments_disabled' => l10n.settingsSbpUnavailable,
      _ => l10n.settingsSbpError,
    };
  }

  @override
  Widget build(BuildContext context) {
    final l10n = L10n.of(context);
    final theme = Theme.of(context);
    final muted = theme.textTheme.bodyMedium?.copyWith(
      color: theme.colorScheme.onSurfaceVariant,
    );
    final order = _order;
    final amount = order == null
        ? ''
        : widget.formatAmount(order.amountMinor, order.currency);
    final active = _active;
    final canPay =
        !_busy &&
        _selected != null &&
        (_phase == SbpCheckoutPhase.ready || _phase == SbpCheckoutPhase.failed);

    final children = <Widget>[
      Text(
        order?.title?.isNotEmpty == true
            ? order!.title!
            : l10n.sbpCheckoutTitle,
        textAlign: TextAlign.center,
        style: theme.textTheme.titleMedium,
      ),
      if (order != null) ...[
        const SizedBox(height: 8),
        Text(
          amount,
          textAlign: TextAlign.center,
          style: theme.textTheme.headlineSmall?.copyWith(
            fontWeight: FontWeight.bold,
          ),
        ),
      ],
      const SizedBox(height: 16),
    ];

    switch (_phase) {
      case SbpCheckoutPhase.loading:
        children.add(const Center(child: CircularProgressIndicator()));
      case SbpCheckoutPhase.paid:
        children.addAll([
          Icon(Icons.check_circle, size: 48, color: theme.colorScheme.primary),
          const SizedBox(height: 8),
          Text(
            l10n.sbpCheckoutPaid,
            textAlign: TextAlign.center,
            style: theme.textTheme.titleMedium,
          ),
          const SizedBox(height: 16),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(),
            child: Text(l10n.sbpAttachDone),
          ),
        ]);
      case SbpCheckoutPhase.checking:
        children.addAll([
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(
                Icons.hourglass_top,
                size: 18,
                color: theme.colorScheme.onSurfaceVariant,
              ),
              const SizedBox(width: 8),
              Text(l10n.sbpCheckoutChecking, style: muted),
            ],
          ),
          if (!(_timer?.isActive ?? false))
            TextButton(
              onPressed: _checkNow,
              child: Text(l10n.settingsSbpCheck),
            ),
        ]);
      case SbpCheckoutPhase.error:
        children.add(
          Text(
            _errorText(l10n, _error ?? 'network_error'),
            textAlign: TextAlign.center,
            style: TextStyle(color: theme.colorScheme.error),
          ),
        );
        if (_error != 'payment_conflict' && _error != 'order_not_found') {
          children.add(TextButton(onPressed: _load, child: Text(l10n.retry)));
        }
      case SbpCheckoutPhase.ready:
      case SbpCheckoutPhase.failed:
        if (_phase == SbpCheckoutPhase.failed) {
          children.addAll([
            Text(
              l10n.sbpCheckoutDeclined,
              textAlign: TextAlign.center,
              style: TextStyle(color: theme.colorScheme.error),
            ),
            const SizedBox(height: 12),
          ]);
        }
        if (active.isEmpty) {
          children.add(
            Text(
              l10n.sbpCheckoutNoMethods,
              textAlign: TextAlign.center,
              style: muted,
            ),
          );
        } else {
          final choose = active.length > 1;
          final labels = sbpMethodLabels(l10n, active);
          if (choose) {
            children.add(Text(l10n.sbpCheckoutChooseMethod, style: muted));
          }
          void select(String? value) {
            if (!_busy && value != null) setState(() => _selected = value);
          }

          children.add(
            RadioGroup<String>(
              groupValue: _selected,
              onChanged: select,
              child: Column(
                children: [
                  for (final (index, method) in active.indexed)
                    pf2.Pf2SavedPaymentMethodTile(
                      display: sbpMethodDisplay(method),
                      label: labels[index],
                      isDefault: method.isDefault,
                      defaultLabel:
                          Localizations.localeOf(context).languageCode == 'ru'
                          ? 'Основной'
                          : 'Default',
                      selected: method.bindingId == _selected,
                      onTap: choose && !_busy
                          ? () => select(method.bindingId)
                          : null,
                      trailing: choose
                          ? Radio<String>(
                              value: method.bindingId,
                              enabled: !_busy,
                            )
                          : null,
                    ),
                ],
              ),
            ),
          );
        }
        children.add(
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton.icon(
              onPressed: _busy ? null : _addMethod,
              icon: const Icon(Icons.add_card_outlined, size: 18),
              label: Text(l10n.sbpCheckoutAddMethod),
            ),
          ),
        );
        if (_error != null) {
          children.addAll([
            Text(
              _errorText(l10n, _error!),
              textAlign: TextAlign.center,
              style: TextStyle(color: theme.colorScheme.error),
            ),
            const SizedBox(height: 8),
          ]);
        }
        children.addAll([
          const SizedBox(height: 8),
          FilledButton(
            onPressed: canPay ? _pay : null,
            style: FilledButton.styleFrom(
              minimumSize: const Size.fromHeight(44),
            ),
            child: _busy
                ? const SizedBox.square(
                    dimension: 20,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : Text(l10n.sbpCheckoutPay(amount)),
          ),
        ]);
    }

    return Padding(
      padding: EdgeInsets.only(
        left: 20,
        right: 20,
        top: 4,
        bottom: 20 + MediaQuery.of(context).viewInsets.bottom,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: children,
      ),
    );
  }
}

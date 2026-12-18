// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import 'checkout_api.dart';
import 'checkout_widgets.dart';
import 'payment_method_display.dart';
import 'payment_methods_style.dart';
import 'saved_payment_method_tile.dart';

/// The complete payment methods section for account settings.
///
/// The app supplies its authenticated API and saved methods. The panel owns
/// layout, loading and error presentation, binding and removal confirmation.
class Pf2PaymentMethodsPanel extends StatelessWidget {
  const Pf2PaymentMethodsPanel({
    super.key,
    required this.api,
    required this.orderRef,
    required this.methods,
    required this.enabledTypes,
    this.unavailableTypes = const {},
    this.loading = false,
    this.error,
    this.onRefresh,
    this.onBindingClosed,
    this.onRemove,
    this.onCancelPending,
    this.onSetDefault,
    this.labelBuilder,
    this.openBankUrl,
    this.preferQr,
    this.strings = const Pf2CheckoutStrings(
      addPaymentMethod: 'Добавить способ оплаты',
    ),
  });

  final PaymentMethodBindingApi api;
  final String orderRef;
  final List<SavedPaymentMethod> methods;
  final Set<SavedPaymentMethodType> enabledTypes;
  final Map<SavedPaymentMethodType, String> unavailableTypes;
  final bool loading;
  final String? error;
  final VoidCallback? onRefresh;
  final VoidCallback? onBindingClosed;
  final ValueChanged<SavedPaymentMethod>? onRemove;

  /// Retained for compatibility. Pending methods have no row in this panel.
  final ValueChanged<SavedPaymentMethod>? onCancelPending;

  /// Called with the active method the customer wants to make the default.
  final ValueChanged<SavedPaymentMethod>? onSetDefault;

  /// Fallback heading for older records and label in the removal dialog.
  final String? Function(SavedPaymentMethod)? labelBuilder;
  final BankUrlOpener? openBankUrl;
  final bool? preferQr;
  final Pf2CheckoutStrings strings;

  String _copy(String ru, String en) => strings.englishBinding ? en : ru;

  Future<void> _remove(BuildContext context, SavedPaymentMethod method) async {
    final label = labelBuilder?.call(method) ?? method.display.label;
    final confirmed = await confirmPf2SavedPaymentMethodRemoval(
      context,
      label: label,
      title: _copy('Отвязать способ оплаты?', 'Remove payment method?'),
      cancel: _copy('Оставить', 'Keep'),
      confirm: _copy('Отвязать', 'Remove'),
      description: _copy(
        '$label будет удален и больше не будет доступен для оплаты.',
        '$label will be removed and will no longer be available for payment.',
      ),
    );
    if (confirmed && context.mounted) onRemove?.call(method);
  }

  Widget _row(BuildContext context, SavedPaymentMethod method) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final display = method.display;
    final fallback = labelBuilder?.call(method);
    final digits = display.last4;
    final hasName = display.bankName != null;
    final hasFallback = !hasName && digits == null && fallback != null;
    final type = display.isSbp
        ? _copy('Счёт СБП', 'SBP account')
        : _copy('Банковская карта', 'Bank card');
    final mask = digits == null
        ? null
        : display.isSbp
            ? "${_copy('Тел. •••• ', 'Phone •••• ')}"
                '${digits.substring(0, 2)}-${digits.substring(2)}'
            : '•••• $digits';
    final details = [
      if (hasName) type,
      if (mask != null) mask,
    ].join(' · ');
    return ListTile(
      contentPadding: EdgeInsets.zero,
      minVerticalPadding: 8,
      leading: PaymentMethodMark(
        icon:
            display.isSbp ? Icons.account_balance_outlined : Icons.credit_card,
        bankMemberId: display.bankMemberId,
        accent: display.isSbp,
      ),
      title: PaymentMethodTitle(
        display.bankName ?? (hasFallback ? fallback : type),
        style:
            theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600),
        defaultLabel: method.isDefault ? _copy('Основной', 'Default') : null,
      ),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (details.isNotEmpty) Text(details),
          if (!method.isDefault && onSetDefault != null)
            TextButton(
              style: TextButton.styleFrom(
                minimumSize: const Size(0, 36),
                padding: const EdgeInsets.symmetric(horizontal: 4),
                alignment: AlignmentDirectional.centerStart,
              ),
              onPressed: loading ? null : () => onSetDefault!(method),
              child: Text(_copy('Сделать основным', 'Set as default')),
            ),
        ],
      ),
      subtitleTextStyle: theme.textTheme.bodySmall?.copyWith(
        color: colors.onSurfaceVariant,
      ),
      trailing: onRemove == null
          ? null
          : IconButton(
              tooltip: _copy('Отвязать', 'Remove'),
              onPressed: loading ? null : () => _remove(context, method),
              icon: const Icon(Icons.link_off),
            ),
    );
  }

  @override
  Widget build(BuildContext context) => Theme(
        data: paymentMethodsTheme(Theme.of(context)),
        child: Builder(builder: (context) {
          final theme = Theme.of(context);
          final colors = theme.colorScheme;
          final visible = methods
              .where((method) => method.isActive)
              .toList(growable: false);
          final button = Pf2AddPaymentMethodButton(
            api: api,
            orderRef: orderRef,
            methods: enabledTypes,
            unavailableMethods: unavailableTypes,
            openBankUrl: openBankUrl,
            onClosed: onBindingClosed,
            preferQr: preferQr,
            strings: strings,
            enabled: !loading,
          );
          return Align(
            alignment: AlignmentDirectional.topStart,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 720),
              child: LayoutBuilder(builder: (context, constraints) {
                final narrow = constraints.maxWidth < 580 ||
                    MediaQuery.textScalerOf(context).scale(14) >= 20;
                return Padding(
                  padding: const EdgeInsets.only(top: 24),
                  child: Material(
                    color: colors.surface,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(12),
                      side: BorderSide(color: colors.outlineVariant),
                    ),
                    child: Padding(
                      padding: EdgeInsets.all(narrow ? 16 : 20),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Semantics(
                            header: true,
                            child: Text(
                              _copy('Способы оплаты', 'Payment methods'),
                              style: theme.textTheme.titleMedium?.copyWith(
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ),
                          if (loading) ...[
                            const SizedBox(height: 12),
                            const LinearProgressIndicator(),
                          ],
                          if (visible.isNotEmpty) ...[
                            const SizedBox(height: 8),
                            for (final (index, method) in visible.indexed) ...[
                              if (index > 0)
                                Divider(
                                    height: 1, color: colors.outlineVariant),
                              _row(context, method),
                            ],
                          ],
                          if (visible.isEmpty && !loading && error == null) ...[
                            const SizedBox(height: 16),
                            Row(
                              children: [
                                const PaymentMethodMark(
                                  icon: Icons.account_balance_outlined,
                                ),
                                const SizedBox(width: 12),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        _copy('Нет сохранённых способов',
                                            'No saved payment methods'),
                                        style: theme.textTheme.titleSmall
                                            ?.copyWith(
                                          fontWeight: FontWeight.w600,
                                        ),
                                      ),
                                      Text(
                                        _copy(
                                            'Добавьте способ для следующих оплат.',
                                            'Add a method for future payments.'),
                                        style:
                                            theme.textTheme.bodySmall?.copyWith(
                                          color: colors.onSurfaceVariant,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          ],
                          if (error case final message?) ...[
                            const SizedBox(height: 12),
                            Semantics(
                              liveRegion: true,
                              child: Text(message,
                                  style: TextStyle(color: colors.error)),
                            ),
                            if (onRefresh != null)
                              Align(
                                alignment: AlignmentDirectional.centerStart,
                                child: TextButton(
                                  onPressed: loading ? null : onRefresh,
                                  child: Text(_copy('Повторить', 'Try again')),
                                ),
                              ),
                          ],
                          const SizedBox(height: 16),
                          Align(
                            alignment: AlignmentDirectional.centerStart,
                            child: SizedBox(
                              width: narrow ? double.infinity : null,
                              child: button,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                );
              }),
            ),
          );
        }),
      );
}

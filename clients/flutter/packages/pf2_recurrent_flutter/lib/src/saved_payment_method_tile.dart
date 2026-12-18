// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import 'payment_method_display.dart';
import 'payment_methods_style.dart';

/// The same saved-method row can be used in a profile and at checkout.
class Pf2SavedPaymentMethodTile extends StatelessWidget {
  const Pf2SavedPaymentMethodTile({
    super.key,
    required this.display,
    this.trailing,
    this.onTap,
    this.detail,
    this.label,
    this.selected = false,
    this.isDefault = false,
    this.defaultLabel = 'Основной',
  });

  final PaymentMethodDisplay display;
  final Widget? trailing;
  final VoidCallback? onTap;
  final String? detail;
  final String? label;
  final bool selected;
  final bool isDefault;
  final String defaultLabel;

  @override
  Widget build(BuildContext context) {
    final subtitle = [display.maskHint, detail].whereType<String>().join('\n');
    final action = trailing;
    Widget tile({bool stackAction = false}) => ListTile(
          leading: PaymentMethodMark(
            icon: display.isSbp
                ? Icons.account_balance_outlined
                : Icons.credit_card,
            bankMemberId: display.bankMemberId,
            accent: display.isSbp,
          ),
          title: PaymentMethodTitle(label ?? display.label,
              defaultLabel: isDefault ? defaultLabel : null),
          subtitle: stackAction
              ? Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (subtitle.isNotEmpty) Text(subtitle),
                    action!,
                  ],
                )
              : subtitle.isEmpty
                  ? null
                  : Text(subtitle),
          selected: selected,
          trailing: stackAction ? null : action,
          onTap: onTap,
        );
    return Theme(
      data: paymentMethodsTheme(Theme.of(context)),
      child: action == null
          ? tile()
          : LayoutBuilder(
              builder: (context, constraints) => tile(
                stackAction: constraints.maxWidth < 400 ||
                    MediaQuery.textScalerOf(context).scale(14) >= 20,
              ),
            ),
    );
  }
}

/// A reusable list for an account screen or a choice at checkout.
class Pf2SavedPaymentMethods extends StatelessWidget {
  const Pf2SavedPaymentMethods({
    super.key,
    required this.methods,
    this.onSelect,
    this.selectedBindingId,
    this.trailingBuilder,
    this.labelBuilder,
    this.detailBuilder,
    this.emptyText = 'Сохранённых способов оплаты пока нет.',
    this.defaultLabel = 'Основной',
  });

  final List<SavedPaymentMethod> methods;
  final ValueChanged<SavedPaymentMethod>? onSelect;
  final String? selectedBindingId;
  final Widget? Function(SavedPaymentMethod)? trailingBuilder;
  final String? Function(SavedPaymentMethod)? labelBuilder;
  final String? Function(SavedPaymentMethod)? detailBuilder;
  final String emptyText;
  final String defaultLabel;

  @override
  Widget build(BuildContext context) {
    final saved = methods.where((method) => method.isActive).toList();
    if (saved.isEmpty) {
      return Text(emptyText);
    }
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final method in saved)
          Pf2SavedPaymentMethodTile(
            key: ValueKey(method.bindingId),
            display: method.display,
            isDefault: method.isDefault,
            defaultLabel: defaultLabel,
            label: labelBuilder?.call(method),
            detail: detailBuilder?.call(method),
            selected: method.bindingId == selectedBindingId,
            trailing: trailingBuilder?.call(method),
            onTap: onSelect == null ? null : () => onSelect!(method),
          ),
      ],
    );
  }
}

/// Confirms removal from an account's saved methods.
Future<bool> confirmPf2SavedPaymentMethodRemoval(
  BuildContext context, {
  required String label,
  String title = 'Отвязать способ оплаты?',
  String cancel = 'Оставить',
  String confirm = 'Отвязать',
  String? description,
}) async =>
    await showDialog<bool>(
      context: context,
      builder: (context) => Theme(
        data: paymentMethodsTheme(Theme.of(context)),
        child: AlertDialog(
          title: Text(title),
          content: Text(description ??
              '$label будет удален и больше не будет доступен для оплаты.'),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: Text(cancel),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: Text(confirm),
            ),
          ],
        ),
      ),
    ) ??
    false;

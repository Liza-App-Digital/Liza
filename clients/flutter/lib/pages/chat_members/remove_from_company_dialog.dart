import 'package:flutter/material.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat_members/company_dossier_filter.dart';

/// Диалог удаления участника из компании с выбором одного из двух режимов:
/// полное удаление (компания + все её чаты) или удаление только из компании
/// с сохранением текущих чатов.
Future<CompanyRemovalMode?> showRemoveFromCompanyDialog(
  BuildContext context, {
  required String userName,
  required String companyName,
}) => showDialog<CompanyRemovalMode>(
  context: context,
  builder: (context) => _RemoveFromCompanyDialog(
    userName: userName,
    companyName: companyName,
  ),
);

class _RemoveFromCompanyDialog extends StatefulWidget {
  const _RemoveFromCompanyDialog({
    required this.userName,
    required this.companyName,
  });

  final String userName;
  final String companyName;

  @override
  State<_RemoveFromCompanyDialog> createState() =>
      _RemoveFromCompanyDialogState();
}

class _RemoveFromCompanyDialogState extends State<_RemoveFromCompanyDialog> {
  CompanyRemovalMode _selected = CompanyRemovalMode.full;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final l10n = L10n.of(context);

    Widget optionTile({
      required CompanyRemovalMode value,
      required String title,
      required String subtitle,
    }) {
      final selected = _selected == value;
      return InkWell(
        key: ValueKey('company_remove_option_${value.name}'),
        borderRadius: BorderRadius.circular(12),
        onTap: () => setState(() => _selected = value),
        child: Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(12),
            border: Border.all(
              color: selected
                  ? theme.colorScheme.primary
                  : theme.colorScheme.outlineVariant,
              width: selected ? 1.5 : 1,
            ),
            color: selected
                ? theme.colorScheme.primaryContainer.withValues(alpha: 0.28)
                : null,
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(
                selected
                    ? Icons.radio_button_checked
                    : Icons.radio_button_unchecked,
                size: 20,
                color: selected
                    ? theme.colorScheme.primary
                    : theme.colorScheme.onSurfaceVariant,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      title,
                      style: theme.textTheme.titleSmall?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      subtitle,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      );
    }

    return AlertDialog(
      title: Text(l10n.accessRemoveFromCompany),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 420),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                l10n.accessRemoveFromCompanyMessage(
                  widget.userName,
                  widget.companyName,
                ),
                style: theme.textTheme.bodyMedium,
              ),
              const SizedBox(height: 12),
              optionTile(
                value: CompanyRemovalMode.full,
                title: l10n.accessRemoveFromCompanyFullTitle,
                subtitle: l10n.accessRemoveFromCompanyFullSubtitle,
              ),
              const SizedBox(height: 8),
              optionTile(
                value: CompanyRemovalMode.companyOnly,
                title: l10n.accessRemoveFromCompanyOnlyTitle,
                subtitle: l10n.accessRemoveFromCompanyOnlySubtitle,
              ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(l10n.cancel),
        ),
        FilledButton(
          style: FilledButton.styleFrom(
            backgroundColor: theme.colorScheme.error,
            foregroundColor: theme.colorScheme.onError,
          ),
          onPressed: () => Navigator.of(context).pop(_selected),
          child: Text(l10n.accessRemoveFromCompanyConfirm),
        ),
      ],
    );
  }
}

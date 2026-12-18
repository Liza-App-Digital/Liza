import 'package:flutter/material.dart';

import 'package:liza/l10n/l10n.dart';

class HistoryImportHelpDialog extends StatelessWidget {
  const HistoryImportHelpDialog({super.key});

  static Future<void> open(BuildContext context) => showAdaptiveDialog<void>(
    context: context,
    builder: (context) => const HistoryImportHelpDialog(),
  );

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final l10n = L10n.of(context);

    return AlertDialog(
      semanticLabel: l10n.historyImportHelpTitle,
      constraints: const BoxConstraints(maxWidth: 440),
      insetPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 16),
      backgroundColor: colors.surface,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
      titlePadding: const EdgeInsets.fromLTRB(24, 24, 24, 0),
      title: Text(
        l10n.historyImportHelpTitle,
        style: theme.textTheme.titleLarge?.copyWith(
          fontWeight: FontWeight.w700,
        ),
      ),
      contentPadding: const EdgeInsets.fromLTRB(24, 12, 24, 8),
      contentTextStyle: theme.textTheme.bodyMedium?.copyWith(
        color: colors.onSurfaceVariant,
      ),
      scrollable: true,
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(l10n.historyImportHelpDescription),
          const SizedBox(height: 20),
          _HelpSection(
            icon: Icons.groups_outlined,
            title: l10n.historyImportHelpGroupsTitle,
            description: l10n.historyImportHelpGroupsDescription,
          ),
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 14),
            child: Divider(height: 1, color: colors.outlineVariant),
          ),
          _HelpSection(
            icon: Icons.admin_panel_settings_outlined,
            title: l10n.historyImportHelpPermissionsTitle,
            description: l10n.historyImportHelpPermissionsDescription,
          ),
        ],
      ),
      actionsPadding: const EdgeInsets.fromLTRB(24, 8, 24, 20),
      actions: [
        FilledButton(
          autofocus: true,
          onPressed: () => Navigator.of(context).pop(),
          child: Text(l10n.close),
        ),
      ],
    );
  }
}

class _HelpSection extends StatelessWidget {
  const _HelpSection({
    required this.icon,
    required this.title,
    required this.description,
  });

  final IconData icon;
  final String title;
  final String description;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;

    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: 12,
      children: [
        ExcludeSemantics(
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: colors.primaryContainer,
              borderRadius: BorderRadius.circular(10),
            ),
            child: SizedBox.square(
              dimension: 36,
              child: Icon(icon, size: 20, color: colors.onPrimaryContainer),
            ),
          ),
        ),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: 4,
            children: [
              Text(
                title,
                style: theme.textTheme.titleSmall?.copyWith(
                  fontWeight: FontWeight.w600,
                  color: colors.onSurface,
                ),
              ),
              Text(description),
            ],
          ),
        ),
      ],
    );
  }
}

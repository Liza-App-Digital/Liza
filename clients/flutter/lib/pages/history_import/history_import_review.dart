import 'package:flutter/material.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/history_import/history_import_options.dart';
import 'package:liza/utils/history_import.dart';

class HistoryImportReview extends StatelessWidget {
  const HistoryImportReview({super.key, required this.plan});

  final HistoryImportPlan plan;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final l10n = L10n.of(context);
    final first = plan.oldestVisible;
    final last = plan.newestVisible;
    final visibleDates = first == null || last == null
        ? null
        : historyImportDateSpan(context, first.toLocal(), last.toLocal());
    final range = plan.range;
    final selectedDates = range.startDate == null && range.endDate == null
        ? null
        : historyImportRangeLabel(context, range);
    final authors = [
      if (plan.preserved > 0)
        '${plan.preserved} ${l10n.historyImportOriginalAuthors}',
      if (plan.service > 0)
        '${plan.service} ${l10n.historyImportServiceAuthors}',
    ];
    final notes = <(String, int)>[
      if (!plan.includeAbsent) (l10n.historyImportAbsentSkipped, plan.absent),
      (l10n.historyImportFormerAuthors, plan.former),
      (l10n.historyImportFederatedAuthors, plan.federated),
      (l10n.historyImportUnsupportedSkipped, plan.unsupported),
      (l10n.historyImportRedactedSkipped, plan.redacted),
      (l10n.historyImportRelationsSkipped, plan.relationSkipped),
      (l10n.historyImportRepliesWithoutParent, plan.fallbackReplies),
    ];
    final secondary = theme.textTheme.bodySmall?.copyWith(
      color: theme.colorScheme.onSurfaceVariant,
    );
    final errorStyle = theme.textTheme.bodySmall?.copyWith(
      color: theme.colorScheme.error,
    );

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 10,
      children: [
        if (selectedDates != null || visibleDates != null || plan.mayBePartial)
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: 3,
            children: [
              if (selectedDates != null)
                Text(
                  l10n.historyImportSelectedDates(selectedDates),
                  style: secondary,
                ),
              if (visibleDates != null && visibleDates != selectedDates)
                Text(
                  l10n.historyImportVisibleDates(visibleDates),
                  style: secondary,
                ),
              if (plan.mayBePartial)
                Text(l10n.historyImportPartial, style: secondary),
            ],
          ),
        DecoratedBox(
          decoration: BoxDecoration(
            color: theme.colorScheme.surfaceContainerLow,
            borderRadius: BorderRadius.circular(12),
          ),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: 4,
              children: [
                Row(
                  spacing: 8,
                  children: [
                    Expanded(
                      child: Text(
                        l10n.historyImportToCopy,
                        style: theme.textTheme.titleSmall,
                      ),
                    ),
                    Text('${plan.total}', style: theme.textTheme.titleLarge),
                  ],
                ),
                if (authors.isNotEmpty)
                  Wrap(
                    spacing: 12,
                    runSpacing: 2,
                    children: [
                      for (final author in authors)
                        Text(author, style: secondary),
                    ],
                  ),
                if (plan.total > 0)
                  Text(l10n.historyImportTimelineMode, style: secondary),
              ],
            ),
          ),
        ),
        if (notes.any((note) => note.$2 > 0))
          Column(
            spacing: 4,
            children: [
              for (final (label, count) in notes)
                if (count > 0) _count(label, count, secondary),
            ],
          ),
        if (plan.truncated)
          Text(l10n.historyImportErrorLimit, style: errorStyle),
        if (plan.missingKeys > 0 || plan.missingFiles > 0)
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (plan.missingKeys > 0)
                _details(
                  l10n.historyImportMissingKeys,
                  plan.missingKeys,
                  plan.canSkipMissingKeys
                      ? theme.textTheme.bodyMedium
                      : errorStyle,
                  [
                    for (final id in plan.missingKeyEventIds)
                      SelectableText(id),
                  ],
                ),
              if (plan.missingFiles > 0)
                _details(
                  l10n.historyImportMissingFiles,
                  plan.missingFiles,
                  errorStyle,
                  [
                    for (final id in plan.missingFileEventIds)
                      SelectableText(id),
                  ],
                ),
              if (plan.canSkipMissingKeys)
                Text(l10n.historyImportSkipKeysHint, style: secondary)
              else if (plan.canSkipUnavailable)
                Text(l10n.historyImportSkipUnavailableHint, style: secondary)
              else
                Text(l10n.historyImportBlocked, style: errorStyle),
            ],
          )
        else if (plan.total == 0 && !plan.truncated)
          Text(l10n.historyImportNothingToCopy, style: secondary),
        _details(
          l10n.historyImportAudience,
          plan.check.audience.length,
          theme.textTheme.bodyMedium,
          [
            for (final member in plan.check.audience)
              _audienceMember(member, secondary),
          ],
        ),
      ],
    );
  }

  Widget _audienceMember(HistoryImportAudienceMember member, TextStyle? style) {
    final name = member.displayName.trim();
    final displayNameIsDistinct =
        name.isNotEmpty &&
        name != member.userId &&
        !member.userId.startsWith('@$name:');
    return Padding(
      padding: const EdgeInsetsDirectional.only(bottom: 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (displayNameIsDistinct) Text(name),
          Text(member.userId, style: style),
        ],
      ),
    );
  }

  Widget _count(String label, int count, TextStyle? style) => Row(
    crossAxisAlignment: CrossAxisAlignment.start,
    spacing: 8,
    children: [
      Expanded(child: Text(label, style: style)),
      Text('$count', style: style),
    ],
  );

  Widget _details(
    String label,
    int count,
    TextStyle? style,
    List<Widget> children,
  ) => ExpansionTile(
    tilePadding: EdgeInsets.zero,
    minTileHeight: 44,
    shape: const Border(),
    collapsedShape: const Border(),
    expandedCrossAxisAlignment: CrossAxisAlignment.stretch,
    title: _count(label, count, style),
    children: children,
  );
}

import 'package:flutter/material.dart';

import 'package:liza/l10n/l10n.dart';

class HistoryImportAuthorLabel extends StatelessWidget {
  const HistoryImportAuthorLabel({
    super.key,
    required this.name,
    required this.outsideGroup,
  });

  final String name;
  final bool outsideGroup;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final style = theme.textTheme.labelSmall;
    final l10n = L10n.of(context);

    return SelectionContainer.disabled(
      child: Wrap(
        spacing: 6,
        runSpacing: 2,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Text(
            l10n.historyImportAuthor(name),
            style: style?.copyWith(color: colors.primary),
          ),
          if (outsideGroup)
            Row(
              mainAxisSize: MainAxisSize.min,
              spacing: 3,
              children: [
                ExcludeSemantics(
                  child: Icon(
                    Icons.person_off_outlined,
                    size: 12,
                    color: colors.onSurfaceVariant,
                  ),
                ),
                Flexible(
                  child: Text(
                    l10n.historyImportAuthorOutsideGroup,
                    style: style?.copyWith(color: colors.onSurfaceVariant),
                  ),
                ),
              ],
            ),
        ],
      ),
    );
  }
}

import 'package:flutter/material.dart';

import 'package:liza/l10n/l10n.dart';

/// Дозагрузка затрагивает все доступные переносы и подтверждается отдельно.
Future<bool> confirmHistoryMemory(
  BuildContext context, {
  required String room,
  required int previousImports,
}) async {
  final l10n = L10n.of(context);
  return await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          scrollable: true,
          title: Text(l10n.historyMemoryTitle),
          content: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            spacing: 12,
            children: [
              Text(l10n.historyMemoryAll(room, previousImports)),
              Text(l10n.historyMemoryDisclosure),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: Text(l10n.cancel),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: Text(l10n.historyMemoryConfirm),
            ),
          ],
        ),
      ) ??
      false;
}

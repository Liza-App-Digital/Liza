import 'package:flutter/material.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/widgets/adaptive_dialogs/show_ok_cancel_alert_dialog.dart';

/// Повторяет ту же операцию: callback хранит ID, MXC и подтверждённые элементы.
Future<bool> retryScheduledMedia(
  BuildContext context,
  Future<void> Function() operation,
) async {
  while (context.mounted) {
    try {
      await operation();
      return true;
    } catch (_) {
      if (!context.mounted) return false;
      final result = await showOkCancelAlertDialog(
        context: context,
        title: L10n.of(context).scheduledMessageError,
        okLabel: L10n.of(context).retry,
        cancelLabel: L10n.of(context).cancel,
      );
      if (result != OkCancelResult.ok) return false;
    }
  }
  return false;
}

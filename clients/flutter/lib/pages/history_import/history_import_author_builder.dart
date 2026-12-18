import 'package:flutter/material.dart';
import 'package:matrix/matrix.dart';

import 'package:liza/utils/matrix_sdk_extensions/history_import_event.dart';

class HistoryImportAuthorBuilder extends StatelessWidget {
  const HistoryImportAuthorBuilder({
    super.key,
    required this.event,
    required this.builder,
  });

  final Event event;
  final Widget Function(BuildContext) builder;

  @override
  Widget build(BuildContext context) {
    final history = event.historyImport;
    if (history == null ||
        history.isMarker ||
        history.author != null ||
        event.redacted) {
      return builder(context);
    }

    return FutureBuilder<void>(
      future: event.loadHistoryImportAuthor(),
      builder: (context, _) => builder(context),
    );
  }
}

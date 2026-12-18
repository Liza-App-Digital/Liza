import 'package:flutter/material.dart';

import 'package:matrix/matrix.dart';

import 'package:liza/config/setting_keys.dart';
import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/history_import/history_import_author_builder.dart';
import 'package:liza/utils/forced_list_artifact.dart';
import 'package:liza/utils/matrix_sdk_extensions/history_import_event.dart';
import 'package:liza/utils/matrix_sdk_extensions/matrix_locals.dart';
import '../../../config/app_config.dart';
import 'package:liza/utils/liza_body_with_sender.dart';

class ReplyContent extends StatelessWidget {
  final Event replyEvent;
  final bool ownMessage;
  final Timeline? timeline;

  const ReplyContent(
    this.replyEvent, {
    this.ownMessage = false,
    super.key,
    this.timeline,
  });

  static const BorderRadius borderRadius = BorderRadius.only(
    topRight: Radius.circular(AppConfig.borderRadius / 2),
    bottomRight: Radius.circular(AppConfig.borderRadius / 2),
  );

  @override
  Widget build(BuildContext context) => replyEvent.historyImport == null
      ? _buildContent(context)
      : HistoryImportAuthorBuilder(event: replyEvent, builder: _buildContent);

  Widget _buildContent(BuildContext context) {
    final theme = Theme.of(context);

    final timeline = this.timeline;
    final displayEvent = timeline != null
        ? replyEvent.getDisplayEvent(timeline)
        : replyEvent;
    final historyAuthor = replyEvent.historyAuthorLabel;
    final fontSize =
        AppConfig.messageFontSize * AppSettings.fontSizeFactor.value;
    final color = theme.brightness == Brightness.dark
        ? theme.colorScheme.onTertiaryContainer
        : ownMessage
        ? theme.colorScheme.tertiaryContainer
        : theme.colorScheme.tertiary;
    final authorStyle = TextStyle(
      fontWeight: FontWeight.bold,
      color: color,
      fontSize: fontSize,
    );

    return Material(
      color: Colors.transparent,
      borderRadius: borderRadius,
      child: Row(
        mainAxisSize: .min,
        children: <Widget>[
          Container(
            width: 5,
            height: fontSize * 2 + 16,
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(AppConfig.borderRadius),
              color: color,
            ),
          ),
          const SizedBox(width: 6),
          Flexible(
            child: Column(
              crossAxisAlignment: .start,
              mainAxisAlignment: .center,
              children: <Widget>[
                if (historyAuthor != null)
                  Text(
                    L10n.of(context).historyImportAuthor(historyAuthor),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: authorStyle,
                  )
                else
                  FutureBuilder<User?>(
                    initialData: replyEvent.displayAuthorFromMemory,
                    future: replyEvent.fetchDisplayAuthor(),
                    builder: (context, snapshot) {
                      return Text(
                        '${snapshot.data?.calcDisplayname() ?? replyEvent.displayAuthorFromMemory.calcDisplayname()}:',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: authorStyle,
                      );
                    },
                  ),
                Text(
                  lizaBodyWithSender(
                    displayEvent,
                    MatrixLocals(L10n.of(context)),
                    withSenderNamePrefix: false,
                    hideReply: true,
                    plaintextBody: !displayEvent.isForcedListArtifactBody,
                  ),
                  overflow: TextOverflow.ellipsis,
                  maxLines: 1,
                  style: TextStyle(
                    color: theme.brightness == Brightness.dark
                        ? theme.colorScheme.onSurface
                        : ownMessage
                        ? theme.colorScheme.onTertiary
                        : theme.colorScheme.onSurface,
                    fontSize: fontSize,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 6),
        ],
      ),
    );
  }
}

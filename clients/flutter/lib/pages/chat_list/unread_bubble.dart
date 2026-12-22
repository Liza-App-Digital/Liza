import 'package:liza/utils/push_contract_frame.dart';
import 'package:liza/utils/confirmed_read_state.dart';
import 'package:flutter/material.dart';

import 'package:matrix/matrix.dart';

import 'package:liza/config/themes.dart';
import 'package:liza/l10n/l10n.dart';
import 'package:liza/utils/unread_dot.dart';

class UnreadBubble extends StatelessWidget {
  final Room room;
  final String surface;
  const UnreadBubble({
    required this.room,
    this.surface = 'room_list',
    super.key,
  });

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: ConfirmedReadState.forClient(room.client).revision,
    builder: (context, _) => _build(context),
  );

  Widget _build(BuildContext context) {
    final theme = Theme.of(context);
    // Единый предикат с иконкой приложения и датчиком `unread_dot` Эталона
    // (utils/unread_dot.dart): яркое — ровно то, что в числе на иконке.
    final dot = UnreadDotState.of(room);
    if (dot.hasNewMessages && dot.exact == null) {
      UnreadDotState.requestExactCount(room);
    }
    final bright = dot.unread;
    final label = dot.displayLabel;
    final unreadBubbleSize = label != null
        ? 20.0
        : dot.shown
        ? 14.0
        : 0.0;
    final mention = bright && room.highlightCount > 0;
    // Цифру скринридер читает сам; подпись — только для точки без числа.
    final l10n = dot.shown && label == null
        ? Localizations.of<L10n>(context, L10n)
        : null;
    return PushContractFrame.row(
      room,
      surface,
      dot.count ?? 0,
      unreadBubbleSize > 0,
      Semantics(
        label: dot.hasNewMessages
            ? l10n?.roomUnreadAtLeastOne
            : l10n?.roomManualUnread,
        excludeSemantics: l10n != null,
        child: AnimatedContainer(
          duration: LizaThemes.animationDuration,
          curve: LizaThemes.animationCurve,
          padding: EdgeInsets.symmetric(horizontal: label == null ? 0 : 5),
          constraints: BoxConstraints(
            minWidth: unreadBubbleSize,
            minHeight: unreadBubbleSize,
          ),
          decoration: BoxDecoration(
            color: mention
                ? theme.colorScheme.error
                : bright
                ? theme.colorScheme.primary
                : theme.colorScheme.primaryContainer,
            borderRadius: BorderRadius.circular(7),
          ),
          child: label != null
              ? Center(
                  widthFactor: 1,
                  heightFactor: 1,
                  child: Text(
                    label,
                    style: TextStyle(
                      color: mention
                          ? theme.colorScheme.onError
                          : bright
                          ? theme.colorScheme.onPrimary
                          : theme.colorScheme.onPrimaryContainer,
                      fontSize: 13,
                      fontWeight: FontWeight.w500,
                    ),
                    textAlign: TextAlign.center,
                  ),
                )
              : const SizedBox.shrink(),
        ),
      ),
    );
  }
}

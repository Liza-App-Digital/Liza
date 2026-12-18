import 'package:flutter/material.dart';

import 'package:liza/pages/chat_list/create_menu_sections.dart';
import 'package:liza/widgets/developer_mark.dart';
import 'package:liza/widgets/hexagon_clipper.dart';

/// В меню «+» все подписи начинаются на одной линии. У «Нового запроса»
/// сохранены шестиугольник и жирный текст из списка чатов.
/// ledger:RL-create-menu-order-agent-entry
class CreateMenuItemLabel extends StatelessWidget {
  final String label;
  final CreateMenuAction action;
  final bool developerMark;

  const CreateMenuItemLabel({
    super.key,
    required this.label,
    required this.action,
    this.developerMark = false,
  });

  static const iconSize = 24.0;

  static const _highlightedStyle = TextStyle(fontWeight: FontWeight.bold);

  IconData get _icon => switch (action) {
    CreateMenuAction.newRequest => Icons.add,
    CreateMenuAction.group => Icons.people_outlined,
    CreateMenuAction.invite => Icons.adaptive.share_outlined,
    CreateMenuAction.developers => Icons.code_rounded,
    CreateMenuAction.channel => Icons.campaign_outlined,
  };

  /// Ширина пробела в [style] с учётом масштаба текста — межсловный зазор.
  static double wordGap(BuildContext context, TextStyle style) {
    final painter = TextPainter(
      text: TextSpan(text: ' ', style: style),
      textDirection: Directionality.of(context),
      textScaler: MediaQuery.textScalerOf(context),
    )..layout();
    final width = painter.width;
    painter.dispose();
    return width;
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final highlighted = highlightedActions.contains(action);
    final gap = wordGap(
      context,
      DefaultTextStyle.of(context).style.merge(_highlightedStyle),
    );
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        ExcludeSemantics(
          child: SizedBox.square(
            key: highlighted
                ? const ValueKey('create_menu_new_request_icon')
                : null,
            dimension: iconSize,
            child: highlighted
                ? DecoratedBox(
                    decoration: ShapeDecoration(
                      color: colorScheme.primary,
                      shape: const HexagonBorder(),
                    ),
                    child: Center(
                      child: Icon(
                        _icon,
                        size: 16,
                        color: colorScheme.onPrimary,
                      ),
                    ),
                  )
                : Icon(_icon, size: 21, color: colorScheme.onSurfaceVariant),
          ),
        ),
        SizedBox(width: gap),
        Flexible(
          child: Text(label, style: highlighted ? _highlightedStyle : null),
        ),
        if (developerMark) ...[const SizedBox(width: 8), const DeveloperMark()],
      ],
    );
  }
}

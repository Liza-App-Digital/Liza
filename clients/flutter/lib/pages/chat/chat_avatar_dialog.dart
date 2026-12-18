import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:matrix/matrix.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/widgets/future_loading_dialog.dart';

String? avatarRestriction(Room room, L10n l10n) {
  if (room.isDirectChat) return l10n.chatAvatarGroupOnly;
  if (!room.canChangeStateEvent(EventTypes.RoomAvatar)) {
    return l10n.chatAvatarDenied;
  }
  return null;
}

// Берём только название и описание. Для выбора значка чтение переписки не нужно.
const _icons = {
  'школ|обуч|курс|уч[её]б|студен|school|learn': Icons.school_outlined,
  'код|разработ|програм|dev|code|frontend|backend': Icons.code,
  'дизайн|рисов|design|art': Icons.palette_outlined,
  'спор[т]|футбол|sport': Icons.sports_soccer,
  'поезд|туризм|путеше|trip|travel': Icons.flight_takeoff,
  'проект|задач|project|task': Icons.task_alt,
  'деньг|финанс|бюджет|оплат|budget|finance':
      Icons.account_balance_wallet_outlined,
  'команд|коллег|team|работ|work': Icons.groups_outlined,
  'иде[ия]|idea': Icons.lightbulb_outline,
  '': Icons.auto_awesome_outlined,
};
const _colors = [
  Color(0xFFEEF5B8),
  Color(0xFFCDE8C0),
  Color(0xFFC4D6F2),
  Color(0xFFDCCBEA),
  Color(0xFFF6D5BF),
];

Future<void> showChatAvatarDialog(BuildContext context, Room room) async {
  final l10n = L10n.of(context);
  final restriction = avatarRestriction(room, l10n);
  if (restriction != null) {
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(restriction)));
    return;
  }
  final topic = '${room.topic} ${room.name}'.toLowerCase();
  final index = _icons.keys.toList().indexWhere(
    (key) => RegExp(key).hasMatch(topic),
  );
  var step = 0;
  final preview = GlobalKey();
  // Снимаем PNG с того же виджета, который пользователь подтвердил.
  final image = await showDialog<ui.Image>(
    context: context,
    builder: (context) {
      final compact = MediaQuery.sizeOf(context).height < 380;
      final largeText = MediaQuery.textScalerOf(context).scale(14) > 17;
      final theme = Theme.of(context);
      final actionStyle = FilledButton.styleFrom(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 12),
      );
      final actions = [
        FilledButton.tonal(
          style: actionStyle,
          onPressed: () => Navigator.pop(context),
          child: Text(l10n.cancel),
        ),
        FilledButton(
          style: actionStyle,
          onPressed: () {
            final boundary =
                preview.currentContext!.findRenderObject()!
                    as RenderRepaintBoundary;
            Navigator.pop(context, boundary.toImageSync(pixelRatio: 4));
          },
          child: Text(l10n.chatAvatarApply),
        ),
      ];
      return StatefulBuilder(
        builder: (context, update) => AlertDialog(
          constraints: const BoxConstraints(minWidth: 320, maxWidth: 360),
          insetPadding: EdgeInsets.symmetric(
            horizontal: 16,
            vertical: compact ? 8 : 16,
          ),
          backgroundColor: theme.colorScheme.surfaceContainerHigh,
          scrollable: true,
          titlePadding: EdgeInsets.fromLTRB(20, compact ? 12 : 20, 20, 0),
          title: Text(
            l10n.chatAvatarTitle,
            textAlign: TextAlign.center,
            style: theme.textTheme.titleLarge?.copyWith(
              fontSize: 20,
              fontWeight: FontWeight.w600,
            ),
          ),
          contentPadding: EdgeInsets.fromLTRB(20, compact ? 12 : 24, 20, 0),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ClipOval(
                child: RepaintBoundary(
                  key: preview,
                  child: SizedBox.square(
                    dimension: 128,
                    child: ColoredBox(
                      color: _colors[step % _colors.length],
                      child: Icon(
                        _icons.values.elementAt((index + step) % _icons.length),
                        size: 76,
                        color: const Color(0xff303349),
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 16),
              TextButton.icon(
                style: TextButton.styleFrom(
                  minimumSize: const Size(0, 44),
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  visualDensity: VisualDensity.standard,
                ),
                onPressed: () => update(() => step++),
                icon: const Icon(Icons.refresh_rounded, size: 20),
                label: Text(l10n.chatAvatarNext),
              ),
            ],
          ),
          actionsPadding: EdgeInsets.symmetric(
            horizontal: 20,
            vertical: compact ? 10 : 18,
          ),
          actions: [
            if (largeText)
              Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: 8,
                children: actions,
              )
            else
              Row(
                spacing: 12,
                children: [
                  for (final action in actions) Expanded(child: action),
                ],
              ),
          ],
        ),
      );
    },
  );
  if (image == null) return;
  try {
    if (!context.mounted) return;
    await showFutureLoadingDialog(
      context: context,
      future: () async {
        final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
        final denied = avatarRestriction(room, l10n);
        if (denied != null) throw Exception(denied);
        await room.setAvatar(
          MatrixFile(
            bytes: bytes!.buffer.asUint8List(),
            name: 'avatar.png',
            mimeType: 'image/png',
          ),
        );
      },
    );
  } finally {
    image.dispose();
  }
}

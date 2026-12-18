import 'package:flutter/material.dart';
import 'package:matrix/matrix.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/utils/chat_topology.dart';

/// Бейдж роли в строке участника: «Владелец» (100) / «Администратор» (99) /
/// «Модератор» (50) / пусто. Пустая строка — бейдж не рисуется.
String memberRoleLabel(L10n l10n, int powerLevel) => isOwnerLevel(powerLevel)
    ? l10n.roomOwner
    : powerLevel >= adminPowerLevel
    ? l10n.admin
    : powerLevel >= moderatorPowerLevel
    ? l10n.moderator
    : '';

class MemberRoomRole extends StatelessWidget {
  final Room room;
  final String userId;
  const MemberRoomRole({required this.room, required this.userId, super.key});

  @override
  Widget build(BuildContext context) {
    if (room.isDirectChat) return const SizedBox.shrink();
    final role = memberRoleLabel(
      L10n.of(context),
      room.getPowerLevelByUserId(userId).level,
    );
    if (role.isEmpty) return const SizedBox.shrink();
    return Text(
      role,
      style: Theme.of(context).textTheme.labelSmall?.copyWith(
        color: Theme.of(context).colorScheme.onSurfaceVariant,
      ),
    );
  }
}

import 'package:flutter/material.dart';

import 'package:go_router/go_router.dart';
import 'package:matrix/matrix.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat_members/company_dossier_filter.dart';
import 'package:liza/utils/access_admin_service.dart';
import 'package:liza/utils/chat_topology.dart';
import 'package:liza/widgets/avatar.dart';
import 'package:liza/widgets/matrix.dart';
import 'package:liza/widgets/member_power_level_actions.dart';

/// Раскрывающаяся панель управления доступами под строкой участника.
///
/// Получает готовое досье и колбэки действий — сетевые запросы живут в
/// контроллере экрана. Показывает сервер, сгруппированные сущности компании
/// с выпадашками ролей и кнопкой исключения из чата, а также действия над
/// участием в компании и аккаунтом.
class AccessAdminPanel extends StatelessWidget {
  final AccessDossier dossier;
  final VoidCallback onToggleActive;
  final String? userId;
  final Future<void> Function(DossierEntry entry, int newPowerLevel)?
  onChangeRole;
  final Future<void> Function(DossierEntry entry)? onKickFromRoom;
  final VoidCallback? onRemoveFromCompany;
  final Set<String> busyRoomIds;

  const AccessAdminPanel({
    required this.dossier,
    required this.onToggleActive,
    this.userId,
    this.onChangeRole,
    this.onKickFromRoom,
    this.onRemoveFromCompany,
    this.busyRoomIds = const {},
    super.key,
  });

  String _roleLabelForPower(BuildContext context, int powerLevel) {
    final l10n = L10n.of(context);
    if (isOwnerLevel(powerLevel)) return l10n.roomOwner;
    if (powerLevel >= adminPowerLevel) return l10n.accessLevelAdmin;
    if (powerLevel >= moderatorPowerLevel) return l10n.accessLevelModerator;
    return l10n.accessLevelUser;
  }

  int _effectivePowerLevel(DossierEntry entry, Room? room) {
    if (room != null && userId != null) {
      return room.getPowerLevelByUserId(userId!).level;
    }
    if (entry.powerLevel != null) return entry.powerLevel!;
    return switch (entry.level) {
      AccessLevel.admin => adminPowerLevel,
      AccessLevel.moderator => moderatorPowerLevel,
      AccessLevel.user => 0,
    };
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final l10n = L10n.of(context);
    final hasMemberships =
        dossier.spaces.isNotEmpty ||
        dossier.channels.isNotEmpty ||
        dossier.chats.isNotEmpty ||
        dossier.bots.isNotEmpty;
    final reserveKickColumn = onKickFromRoom != null;

    return Padding(
      padding: const EdgeInsets.fromLTRB(72, 0, 16, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _sectionTitle(theme, l10n.accessDossierServer),
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Flexible(
                  child: Text(
                    dossier.serverName,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                if (dossier.roleLabel != null)
                  Text(
                    dossier.roleLabel!,
                    style: theme.textTheme.labelMedium?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
              ],
            ),
          ),
          if (dossier.spaces.isNotEmpty)
            _group(
              context,
              theme,
              l10n.accessDossierSpaces,
              dossier.spaces,
              isSpaceGroup: true,
              reserveKickColumn: reserveKickColumn,
            ),
          if (dossier.channels.isNotEmpty)
            _group(
              context,
              theme,
              l10n.accessDossierChannels,
              dossier.channels,
              isSpaceGroup: false,
              reserveKickColumn: reserveKickColumn,
            ),
          if (dossier.bots.isNotEmpty)
            _group(
              context,
              theme,
              l10n.accessDossierBots,
              dossier.bots,
              isSpaceGroup: false,
              reserveKickColumn: reserveKickColumn,
            ),
          if (dossier.chats.isNotEmpty)
            _group(
              context,
              theme,
              l10n.accessDossierChats,
              dossier.chats,
              isSpaceGroup: false,
              reserveKickColumn: reserveKickColumn,
            ),
          if (!hasMemberships)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: Text(
                l10n.accessDossierEmpty,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ),
          const SizedBox(height: 12),
          if (onRemoveFromCompany != null) ...[
            _removeFromCompanyButton(theme, l10n),
            const SizedBox(height: 8),
          ],
          if (!dossier.isLocal)
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: Text(
                l10n.accessForeignServerAccount,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ),
          _toggleButton(context, theme, l10n),
        ],
      ),
    );
  }

  Widget _removeFromCompanyButton(ThemeData theme, L10n l10n) {
    final color = theme.colorScheme.error;
    return OutlinedButton(
      key: const ValueKey('access_remove_from_company_button'),
      onPressed: onRemoveFromCompany,
      style: OutlinedButton.styleFrom(
        foregroundColor: color,
        side: BorderSide(color: color),
      ),
      child: Text(l10n.accessRemoveFromCompany),
    );
  }

  Widget _toggleButton(BuildContext context, ThemeData theme, L10n l10n) {
    final enabled = dossier.isLocal;
    final label = dossier.deactivated
        ? l10n.accessReactivateAccount
        : l10n.accessDeactivateAccount;
    final color = dossier.deactivated
        ? theme.colorScheme.primary
        : theme.colorScheme.error;

    return OutlinedButton(
      onPressed: enabled ? onToggleActive : null,
      style: OutlinedButton.styleFrom(
        foregroundColor: color,
        side: BorderSide(color: enabled ? color : theme.disabledColor),
      ),
      child: Text(label),
    );
  }

  Widget _sectionTitle(ThemeData theme, String title) => Padding(
    padding: const EdgeInsets.only(top: 8, bottom: 2),
    child: Text(
      title,
      style: theme.textTheme.labelMedium?.copyWith(
        color: theme.colorScheme.primary,
        fontWeight: FontWeight.w600,
      ),
    ),
  );

  Widget _group(
    BuildContext context,
    ThemeData theme,
    String title,
    List<DossierEntry> entries, {
    required bool isSpaceGroup,
    required bool reserveKickColumn,
  }) {
    final client = Matrix.of(context).client;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _sectionTitle(theme, title),
        ...entries.map((entry) {
          final room = client.getRoomById(entry.roomId);
          final reachable = room != null && room.membership == Membership.join;
          final tappable = reachable && !isSpaceGroup;
          final name = reachable && entry.name == null
              ? room.getLocalizedDisplayname()
              : entry.name;
          return _entryRow(
            context,
            theme,
            client,
            entry,
            room,
            name,
            tappable: tappable,
            isSpaceGroup: isSpaceGroup,
            reserveKickColumn: reserveKickColumn,
          );
        }),
      ],
    );
  }

  Widget _buildRoleControl(
    BuildContext context,
    ThemeData theme,
    DossierEntry entry, {
    required int targetPower,
    required bool canEditRole,
    required List<int> allowedLevels,
    required bool isBusy,
  }) {
    final currentLabel = _roleLabelForPower(context, targetPower);
    if (isBusy) {
      return const SizedBox(
        width: 20,
        height: 20,
        child: CircularProgressIndicator(strokeWidth: 2),
      );
    }

    if (!canEditRole || allowedLevels.isEmpty) {
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
        child: Text(
          currentLabel,
          style: theme.textTheme.labelSmall?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
      );
    }

    final normalizedCurrent = normalizedDossierRoleLevel(targetPower);
    return PopupMenuButton<int>(
      key: ValueKey('dossier_role_dropdown_${entry.roomId}'),
      tooltip: L10n.of(context).chatPermissions,
      padding: EdgeInsets.zero,
      onSelected: (level) {
        if (level != normalizedCurrent) {
          onChangeRole?.call(entry, level);
        }
      },
      itemBuilder: (context) => [
        for (final level in allowedLevels)
          PopupMenuItem<int>(
            value: level,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                SizedBox(
                  width: 20,
                  child: level == normalizedCurrent
                      ? Icon(
                          Icons.check,
                          size: 16,
                          color: theme.colorScheme.primary,
                        )
                      : null,
                ),
                const SizedBox(width: 4),
                Text(_roleLabelForPower(context, level)),
              ],
            ),
          ),
      ],
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(6),
          border: Border.all(
            color: theme.colorScheme.outlineVariant.withValues(alpha: 0.8),
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              currentLabel,
              style: theme.textTheme.labelSmall?.copyWith(
                color: theme.colorScheme.onSurface,
              ),
            ),
            const SizedBox(width: 2),
            Icon(
              Icons.arrow_drop_down,
              size: 16,
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ],
        ),
      ),
    );
  }

  Widget _entryRow(
    BuildContext context,
    ThemeData theme,
    Client client,
    DossierEntry entry,
    Room? room,
    String? name, {
    required bool tappable,
    required bool isSpaceGroup,
    required bool reserveKickColumn,
  }) {
    final l10n = L10n.of(context);
    final avatar = Avatar(
      mxContent: entry.avatar == null ? null : Uri.tryParse(entry.avatar!),
      name: name,
      size: 24,
    );

    final targetPower = _effectivePowerLevel(entry, room);
    final myId = client.userID ?? '';
    final ownLevel = room?.ownPowerLevel.level ?? 0;
    final joinedRoom = room != null && room.membership == Membership.join;
    final canEditRole =
        onChangeRole != null &&
        joinedRoom &&
        userId != null &&
        canChangeMemberPowerLevel(
          callerId: myId,
          targetId: userId!,
          sdkAllows: room.canChangePowerLevel && targetPower < ownLevel,
        );
    final allowedLevels = canEditRole
        ? assignableDossierRoleLevels(ownLevel)
        : const <int>[];
    final canKick =
        !isSpaceGroup &&
        onKickFromRoom != null &&
        joinedRoom &&
        userId != null &&
        userId != myId &&
        room.canKick &&
        targetPower < ownLevel;
    final isBusy = busyRoomIds.contains(entry.roomId);

    final roleControl = _buildRoleControl(
      context,
      theme,
      entry,
      targetPower: targetPower,
      canEditRole: canEditRole,
      allowedLevels: allowedLevels,
      isBusy: isBusy,
    );

    final trailing = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        roleControl,
        if (reserveKickColumn)
          SizedBox(
            width: 36,
            height: 36,
            child: canKick && !isBusy
                ? IconButton(
                    key: ValueKey('dossier_kick_${entry.roomId}'),
                    padding: EdgeInsets.zero,
                    visualDensity: VisualDensity.compact,
                    iconSize: 18,
                    tooltip: l10n.accessKickAction,
                    icon: Icon(
                      Icons.delete_outline,
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                    onPressed: () => onKickFromRoom?.call(entry),
                  )
                : const SizedBox.shrink(),
          ),
      ],
    );

    if (tappable) {
      return ListTile(
        contentPadding: EdgeInsets.zero,
        minVerticalPadding: 0,
        dense: true,
        visualDensity: VisualDensity.compact,
        leading: avatar,
        title: Text(
          name ?? l10n.unnamedRoom,
          overflow: TextOverflow.ellipsis,
          maxLines: 1,
        ),
        trailing: trailing,
        onTap: () => context.push('/rooms/${entry.roomId}'),
      );
    }

    // Недостижимая (или пространство) — видима, но не кликабельна, приглушена.
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        children: [
          avatar,
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              name ?? l10n.unnamedRoom,
              overflow: TextOverflow.ellipsis,
              maxLines: 1,
              style: theme.textTheme.bodyMedium?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ),
          const SizedBox(width: 8),
          trailing,
        ],
      ),
    );
  }
}

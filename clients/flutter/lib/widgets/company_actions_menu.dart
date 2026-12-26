import 'package:flutter/material.dart';

import 'package:go_router/go_router.dart';
import 'package:matrix/matrix.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat_list/space_view.dart';
import 'package:liza/utils/chat_topology.dart';
import 'package:liza/utils/company_deletion.dart';
import 'package:liza/utils/company_invite_gate.dart';
import 'package:liza/utils/company_membership.dart';
import 'package:liza/utils/owner_leave.dart';
import 'package:liza/widgets/adaptive_dialogs/show_ok_cancel_alert_dialog.dart';
import 'package:liza/widgets/adaptive_dialogs/show_text_input_dialog.dart';
import 'package:liza/widgets/app_toast.dart';
import 'package:liza/widgets/future_loading_dialog.dart';

/// Есть ли у текущего пользователя право менять описание компании согласно
/// «Правам в компании» (`m.room.topic`, fallback `state_default`).
bool canEditCompanyDescription(Room space) {
  if (space.membership != Membership.join) return false;
  final hasPowerLevels =
      space.getState(EventTypes.RoomPowerLevels)?.content != null;
  if (!hasPowerLevels) return space.ownPowerLevel.level >= moderatorPowerLevel;
  return space.canChangeStateEvent(EventTypes.RoomTopic);
}

/// Есть ли у текущего пользователя права управления участниками компании
/// согласно «Правам в компании» (`kick`, `ban` или `m.room.power_levels`).
bool canManageCompanyMembers(Room space) {
  if (space.membership != Membership.join) return false;
  final hasPowerLevels =
      space.getState(EventTypes.RoomPowerLevels)?.content != null;
  if (!hasPowerLevels) return space.ownPowerLevel.level >= moderatorPowerLevel;
  return space.canKick || space.canBan || space.canChangePowerLevel;
}

/// Есть ли у текущего пользователя право менять настройки раздела
/// «Доступность и видимость» согласно «Правам в компании» (`m.room.join_rules`,
/// `m.room.history_visibility`, `m.room.canonical_alias`, `m.room.guest_access`
/// с учётом `state_default`).
bool canEditCompanyAccess(Room space) {
  if (space.membership != Membership.join) return false;
  final hasPowerLevels =
      space.getState(EventTypes.RoomPowerLevels)?.content != null;
  if (!hasPowerLevels) return space.ownPowerLevel.level >= adminPowerLevel;
  return space.canChangeJoinRules ||
      space.canChangeHistoryVisibility ||
      space.canChangeStateEvent(EventTypes.RoomCanonicalAlias) ||
      space.canChangeStateEvent(EventTypes.GuestAccess);
}

/// Есть ли у текущего пользователя право менять «Права в компании»
/// (`m.room.power_levels`).
bool canEditCompanyPermissions(Room space) {
  if (space.membership != Membership.join) return false;
  final hasPowerLevels =
      space.getState(EventTypes.RoomPowerLevels)?.content != null;
  if (!hasPowerLevels) return space.ownPowerLevel.level >= adminPowerLevel;
  return space.canChangePowerLevel;
}

/// Есть ли у текущего пользователя доступ хотя бы к одному разделу экрана
/// «Настройки» компании («Доступность и видимость» или «Права в компании»).
bool canOpenCompanySettings(Room space) =>
    canEditCompanyAccess(space) || canEditCompanyPermissions(space);

/// Единый расчёт доступных действий меню компании «⋮» по фактическим
/// настройкам «Права в компании» (`m.room.power_levels`).
///
/// Используется во всех точках входа компании: левая контекстная панель
/// ([CompanyContextBar]), экран «Детали компании» ([ChatDetailsView]) и
/// [SpaceView]. Флаги [hideDetails] и [hideSettings] убирают дубль уже
/// открытого экрана.
List<SpaceActions> companyMenuActionsFor(
  BuildContext context,
  Room space, {
  bool hideDetails = false,
  bool hideSettings = false,
}) {
  final leaveKind = leaveActionKindFor(context, space);
  final canEditDescription = canEditCompanyDescription(space);
  final canManageMembers = canManageCompanyMembers(space);
  final canInviteEntry = companyInviteEntryVisible(
    context,
    companyRootOf(space),
    legacyVisible: canManageMembers,
  );
  final canOpenSettings = canOpenCompanySettings(space);

  return [
    if (!hideDetails) SpaceActions.details,
    if (canEditDescription) SpaceActions.editDescription,
    if (canManageMembers) SpaceActions.members,
    if (canInviteEntry) SpaceActions.invite,
    if (!hideSettings && canOpenSettings) SpaceActions.settings,
    if (leaveKind == LeaveActionKind.deleteCompanyViaSupport)
      SpaceActions.deleteCompanyViaSupport
    else if (leaveKind != LeaveActionKind.hidden)
      SpaceActions.leave,
  ];
}

/// Маршрут к экрану участников комнаты/компании.
String membersRouteForRoom(Room room) {
  final isCompanyRoot =
      room.isSpace && isCompanySpace(space: room, allRooms: room.client.rooms);
  return '/rooms/${room.id}/details/members${isCompanyRoot ? '?company=1' : ''}';
}

/// Общий диалог редактирования описания комнаты/канала/компании.
Future<void> editRoomTopicDialog(BuildContext context, Room room) async {
  final l10n = L10n.of(context);
  final input = await showTextInputDialog(
    context: context,
    title: room.isChannel
        ? l10n.setChannelDescription
        : room.isSpace
        ? l10n.setCompanyDescription
        : l10n.setChatDescription,
    okLabel: l10n.ok,
    cancelLabel: l10n.cancel,
    hintText: room.isChannel
        ? l10n.noChannelDescriptionYet
        : room.isSpace
        ? l10n.noCompanyDescriptionYet
        : l10n.noChatDescriptionYet,
    initialText: room.topic,
    minLines: 4,
    maxLines: 8,
  );
  if (input == null || !context.mounted) return;
  final success = await showFutureLoadingDialog(
    context: context,
    future: () => room.setDescription(input),
  );
  if (success.error == null && context.mounted) {
    showAppToast(
      context,
      room.isChannel
          ? l10n.channelDescriptionHasBeenChanged
          : room.isSpace
          ? l10n.companyDescriptionHasBeenChanged
          : l10n.chatDescriptionHasBeenChanged,
      tone: AppToastTone.success,
    );
  }
}

/// Единый обработчик действий меню «⋮» для экрана «Детали компании» и общих
/// точек входа.
Future<void> executeCompanyMenuAction(
  BuildContext context,
  Room space,
  SpaceActions action, {
  VoidCallback? onEditDescription,
  VoidCallback? onLeft,
}) async {
  switch (action) {
    case SpaceActions.details:
      await space.postLoad();
      if (context.mounted) context.push('/rooms/${space.id}/details/info');
      return;
    case SpaceActions.editDescription:
      if (onEditDescription != null) {
        onEditDescription();
      } else {
        await editRoomTopicDialog(context, space);
      }
      return;
    case SpaceActions.members:
      await space.postLoad();
      if (context.mounted) context.push(membersRouteForRoom(space));
      return;
    case SpaceActions.invite:
      final root = companyRootOf(space);
      await root.postLoad();
      if (!context.mounted) return;
      if (!ensureCanInviteToSpace(context, root)) return;
      context.push('/rooms/${root.id}/invite');
      return;
    case SpaceActions.settings:
      await space.postLoad();
      if (context.mounted) context.push('/rooms/${space.id}/details');
      return;
    case SpaceActions.deleteCompanyViaSupport:
      await requestCompanyDeletion(context, space);
      return;
    case SpaceActions.leave:
      final router = GoRouter.of(context);
      final ownerOutcome = await handleSoleOwnerLeave(context, space);
      if (!context.mounted) return;
      if (ownerOutcome == OwnerLeaveOutcome.left) {
        if (onLeft != null) {
          onLeft();
        } else {
          router.go('/rooms');
        }
      }
      if (ownerOutcome != OwnerLeaveOutcome.notHandled) return;
      final leaveKind = leaveActionKindFor(context, space);
      final leaveLabel = leaveActionLabel(L10n.of(context), leaveKind);
      final confirmed = await showOkCancelAlertDialog(
        context: context,
        title: leaveLabel,
        message: leaveActionMessage(L10n.of(context), leaveKind),
        okLabel: leaveLabel,
        cancelLabel: L10n.of(context).cancel,
        isDestructive: true,
      );
      if (!context.mounted || confirmed != OkCancelResult.ok) return;
      final success = await showFutureLoadingDialog(
        context: context,
        future: () => space.leave(),
      );
      if (!context.mounted || success.error != null) return;
      if (onLeft != null) {
        onLeft();
      } else {
        router.go('/rooms');
      }
      return;
    case SpaceActions.newSubspace:
      return;
  }
}

/// Единая кнопка меню «⋮» компании.
///
/// Если доступных действий нет (например, у обычного участника на уже открытом
/// экране «Детали компании» своей компании), кнопка не отображается.
class CompanyActionsPopupMenu extends StatelessWidget {
  const CompanyActionsPopupMenu({
    super.key,
    required this.space,
    required this.onAction,
    this.hideDetails = false,
    this.hideSettings = false,
    this.useRootNavigator = false,
    this.buttonKey,
    this.iconSize,
  });

  final Room space;
  final ValueChanged<SpaceActions> onAction;
  final bool hideDetails;
  final bool hideSettings;
  final bool useRootNavigator;
  final Key? buttonKey;
  final double? iconSize;

  @override
  Widget build(BuildContext context) {
    final actions = companyMenuActionsFor(
      context,
      space,
      hideDetails: hideDetails,
      hideSettings: hideSettings,
    );
    if (actions.isEmpty) return const SizedBox.shrink();

    final theme = Theme.of(context);
    final l10n = L10n.of(context);
    final leaveKind = leaveActionKindFor(context, space);

    return PopupMenuButton<SpaceActions>(
      key: buttonKey,
      useRootNavigator: useRootNavigator,
      tooltip: l10n.more,
      icon: Icon(Icons.more_vert_outlined, size: iconSize),
      onSelected: onAction,
      itemBuilder: (context) => [
        for (final action in actions)
          switch (action) {
            SpaceActions.details => PopupMenuItem(
              value: SpaceActions.details,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(Icons.info_outlined),
                  const SizedBox(width: 12),
                  Flexible(child: Text(l10n.details)),
                ],
              ),
            ),
            SpaceActions.editDescription => PopupMenuItem(
              value: SpaceActions.editDescription,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(Icons.notes_rounded),
                  const SizedBox(width: 12),
                  Flexible(child: Text(l10n.editChatDescription)),
                ],
              ),
            ),
            SpaceActions.members => PopupMenuItem(
              value: SpaceActions.members,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(Icons.people_outlined),
                  const SizedBox(width: 12),
                  Flexible(child: Text(l10n.manageMembers)),
                ],
              ),
            ),
            SpaceActions.invite => PopupMenuItem(
              value: SpaceActions.invite,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(Icons.person_add_outlined),
                  const SizedBox(width: 12),
                  Flexible(child: Text(l10n.inviteToCompany)),
                ],
              ),
            ),
            SpaceActions.settings => PopupMenuItem(
              value: SpaceActions.settings,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(Icons.settings_outlined),
                  const SizedBox(width: 12),
                  Flexible(child: Text(l10n.settings)),
                ],
              ),
            ),
            SpaceActions.deleteCompanyViaSupport => PopupMenuItem(
              value: SpaceActions.deleteCompanyViaSupport,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(Icons.support_agent_outlined),
                  const SizedBox(width: 12),
                  Flexible(child: Text(leaveActionLabel(l10n, leaveKind))),
                ],
              ),
            ),
            SpaceActions.leave => PopupMenuItem(
              value: SpaceActions.leave,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    leaveKind == LeaveActionKind.declineInvite
                        ? Icons.delete_outlined
                        : Icons.logout_outlined,
                    color: theme.colorScheme.error,
                  ),
                  const SizedBox(width: 12),
                  Flexible(
                    child: Text(
                      leaveActionLabel(l10n, leaveKind),
                      style: TextStyle(color: theme.colorScheme.error),
                    ),
                  ),
                ],
              ),
            ),
            SpaceActions.newSubspace => PopupMenuItem(
              value: SpaceActions.newSubspace,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(Icons.create_new_folder_outlined),
                  const SizedBox(width: 12),
                  Flexible(child: Text(l10n.newSubSpace)),
                ],
              ),
            ),
          },
      ],
    );
  }
}

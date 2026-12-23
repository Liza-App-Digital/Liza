import 'dart:async';

import 'package:flutter/material.dart';

import 'package:badges/badges.dart' as b;
import 'package:go_router/go_router.dart';
import 'package:matrix/matrix.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/history_import/history_import_dialog.dart';
import 'package:liza/pages/history_import/history_import_help_dialog.dart';
import 'package:liza/utils/chat_topology.dart';
import 'package:liza/utils/company_deletion.dart';
import 'package:liza/utils/company_membership.dart';
import 'package:liza/utils/history_import.dart';
import 'package:liza/utils/matrix_sdk_extensions/history_import_event.dart';
import 'package:liza/utils/platform_infos.dart';
import 'package:liza/utils/update_policy.dart';
import 'package:liza/widgets/adaptive_dialogs/show_ok_cancel_alert_dialog.dart';
import 'package:liza/widgets/developer_mark.dart';
import 'package:liza/widgets/future_loading_dialog.dart';
import 'package:liza/utils/owner_leave.dart';
import 'package:liza/utils/leave_room.dart';
import 'matrix.dart';

enum ChatPopupMenuActions {
  details,
  editDescription,
  mute,
  unmute,
  leave,
  deleteCompanyViaSupport,
  search,
  encryption,
  block,
  unblock,
  historyImport,
  historyImportHelp,
}

class ChatSettingsPopupMenu extends StatefulWidget {
  final Room room;
  final bool displayChatDetails;
  final VoidCallback? onEditDescription;

  const ChatSettingsPopupMenu(
    this.room,
    this.displayChatDetails, {
    this.onEditDescription,
    super.key,
  });

  @override
  ChatSettingsPopupMenuState createState() => ChatSettingsPopupMenuState();
}

class ChatSettingsPopupMenuState extends State<ChatSettingsPopupMenu> {
  StreamSubscription? notificationChangeSub;
  bool _menuOpen = false;

  @override
  void dispose() {
    notificationChangeSub?.cancel();
    super.dispose();
  }

  /// Что на самом деле произойдёт по пункту выхода — из этого берутся ПОДПИСЬ
  /// пункта, заголовок диалога, его тело и надпись кнопки (LABA-2540: раньше
  /// они расходились между собой — «Удалить чат» → «переместится в архив» →
  /// «Покинуть» → `leave()`).
  LeaveActionKind _leaveKind(BuildContext context) =>
      leaveActionKindFor(context, widget.room);

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    notificationChangeSub ??= Matrix.of(context).client.onSync.stream
        .where(
          (syncUpdate) =>
              syncUpdate.accountData?.any(
                (accountData) => accountData.type == 'm.push_rules',
              ) ??
              false,
        )
        .listen((u) => setState(() {}));
    return Semantics(
      child: IconButton(
        key: StandardComponentType.moreButton.key,
        icon: Semantics(expanded: _menuOpen, child: Icon(Icons.adaptive.more)),
        iconSize: PopupMenuTheme.of(context).iconSize,
        color: PopupMenuTheme.of(context).iconColor,
        tooltip: MaterialLocalizations.of(context).showMenuTooltip,
        style: _menuOpen && !widget.displayChatDetails
            ? IconButton.styleFrom(
                backgroundColor: colors.primaryContainer,
                foregroundColor: colors.onPrimaryContainer,
              )
            : null,
        padding: PlatformInfos.isMobile
            ? EdgeInsets.zero
            : const EdgeInsets.all(8),
        onPressed: _openMenu,
      ),
    );
  }

  Future<void> _openMenu() async {
    if (_menuOpen) return;
    final room = widget.room;
    ChatPopupMenuActions? selected;
    setState(() => _menuOpen = true);
    try {
      final history = await _getHistoryImportMenu(room);
      if (!mounted || !identical(room, widget.room)) return;

      final button = context.findRenderObject();
      final overlay = Navigator.of(
        context,
        rootNavigator: true,
      ).overlay?.context.findRenderObject();
      if (button is! RenderBox || overlay is! RenderBox) return;
      final anchor =
          button.localToGlobal(
            widget.displayChatDetails
                ? Offset.zero
                : Offset(0, button.size.height + 8),
            ancestor: overlay,
          ) &
          button.size;
      selected = await showMenu<ChatPopupMenuActions>(
        context: context,
        useRootNavigator: true,
        position: RelativeRect.fromRect(anchor, Offset.zero & overlay.size),
        items: _menuItems(history),
      );
    } finally {
      if (mounted) setState(() => _menuOpen = false);
    }
    if (selected != null && mounted && identical(room, widget.room)) {
      await _onSelected(selected);
    }
  }

  Future<HistoryImportMenu?> _getHistoryImportMenu(Room room) async {
    if (!room.isHistoryImportGroupCandidate) return null;
    try {
      return await HistoryImportService(
        room.client,
      ).getMenu(room).timeout(const Duration(seconds: 2));
    } catch (_) {
      return null;
    }
  }

  Future<void> _onSelected(ChatPopupMenuActions choice) async {
    switch (choice) {
      case ChatPopupMenuActions.leave:
        final router = GoRouter.of(context);
        // Уходит единственный владелец канала, группы или
        // пространства — передать владение (или удалить канал
        // единственного участника). Остальное — обычный выход ниже.
        final ownerOutcome = await handleSoleOwnerLeave(context, widget.room);
        if (ownerOutcome == OwnerLeaveOutcome.left) {
          router.go('/rooms');
        }
        if (ownerOutcome != OwnerLeaveOutcome.notHandled) break;
        if (!mounted) return;
        final leaveKind = _leaveKind(context);
        final leaveLabel = leaveActionLabel(L10n.of(context), leaveKind);
        final confirmed = await showOkCancelAlertDialog(
          context: context,
          title: leaveLabel,
          message: leaveActionMessage(L10n.of(context), leaveKind),
          okLabel: leaveLabel,
          cancelLabel: L10n.of(context).cancel,
          isDestructive: true,
        );
        if (confirmed != OkCancelResult.ok) return;
        final result = await showFutureLoadingDialog(
          context: context,
          future: () => leaveRoomTolerant(widget.room),
        );
        if (result.error == null) {
          router.go('/rooms');
        }

        break;
      case ChatPopupMenuActions.deleteCompanyViaSupport:
        await requestCompanyDeletion(context, widget.room);
        break;
      case ChatPopupMenuActions.block:
        final userId = widget.room.directChatMatrixID;
        if (userId == null) break;
        final confirmed = await showOkCancelAlertDialog(
          context: context,
          title: L10n.of(context).chatBlockUser,
          message: L10n.of(context).chatBlockUserWarning,
          okLabel: L10n.of(context).chatBlockUser,
          cancelLabel: L10n.of(context).cancel,
          isDestructive: true,
        );
        if (confirmed == OkCancelResult.ok) {
          await showFutureLoadingDialog(
            context: context,
            future: () => Matrix.of(context).client.ignoreUser(userId),
          );
        }
        break;
      case ChatPopupMenuActions.unblock:
        final userId = widget.room.directChatMatrixID;
        if (userId == null) break;
        await showFutureLoadingDialog(
          context: context,
          future: () => Matrix.of(context).client.unignoreUser(userId),
        );
        break;
      case ChatPopupMenuActions.mute:
        await showFutureLoadingDialog(
          context: context,
          future: () =>
              widget.room.setPushRuleState(PushRuleState.mentionsOnly),
        );
        break;
      case ChatPopupMenuActions.unmute:
        await showFutureLoadingDialog(
          context: context,
          future: () => widget.room.setPushRuleState(PushRuleState.notify),
        );
        break;
      case ChatPopupMenuActions.details:
        _showChatDetails();
        break;
      case ChatPopupMenuActions.editDescription:
        widget.onEditDescription?.call();
        break;
      case ChatPopupMenuActions.search:
        context.go('/rooms/${widget.room.id}/search');
        break;
      case ChatPopupMenuActions.encryption:
        context.go('/rooms/${widget.room.id}/encryption');
        break;
      case ChatPopupMenuActions.historyImport:
        await HistoryImportDialog.open(context, widget.room);
        break;
      case ChatPopupMenuActions.historyImportHelp:
        await HistoryImportHelpDialog.open(context);
        break;
    }
  }

  PopupMenuItem<ChatPopupMenuActions> _action(
    ChatPopupMenuActions value,
    Icon icon,
    String label,
  ) => PopupMenuItem(
    value: value,
    child: Row(
      children: [
        icon,
        const SizedBox(width: 12),
        Flexible(child: Text(label)),
      ],
    ),
  );

  PopupMenuItem<ChatPopupMenuActions> _encryptionMenuItem(
    ThemeData theme,
    L10n l10n,
  ) {
    final room = widget.room;
    final shouldBeEncrypted = room.joinRules != JoinRules.public;
    final warnUnencrypted = shouldBeEncrypted && !room.encrypted;
    final iconColor = warnUnencrypted ? theme.colorScheme.error : null;
    final healthFuture = room.encrypted
        ? room.calcEncryptionHealthState()
        : Future.value(EncryptionHealthState.allVerified);
    return PopupMenuItem<ChatPopupMenuActions>(
      key: const ValueKey('chat_settings_encryption'),
      value: ChatPopupMenuActions.encryption,
      child: FutureBuilder<EncryptionHealthState>(
        future: healthFuture,
        builder: (context, snapshot) {
          final unverified =
              snapshot.data == EncryptionHealthState.unverifiedDevices;
          return Row(
            children: [
              b.Badge(
                badgeAnimation: const b.BadgeAnimation.fade(),
                showBadge: unverified,
                badgeStyle: b.BadgeStyle(
                  badgeColor: theme.colorScheme.error,
                  elevation: 2,
                  padding: const EdgeInsets.all(3),
                ),
                badgeContent: Text(
                  '!',
                  style: TextStyle(
                    fontSize: 9,
                    color: theme.colorScheme.onError,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                child: Icon(
                  room.encrypted
                      ? Icons.lock_outlined
                      : Icons.no_encryption_outlined,
                  color: iconColor,
                ),
              ),
              const SizedBox(width: 12),
              Flexible(
                child: Text(
                  room.encrypted ? l10n.encrypted : l10n.encryptionNotEnabled,
                  style: warnUnencrypted
                      ? TextStyle(color: theme.colorScheme.error)
                      : null,
                ),
              ),
              const SizedBox(width: 8),
              const DeveloperMark(),
            ],
          );
        },
      ),
    );
  }

  List<PopupMenuEntry<ChatPopupMenuActions>> _menuItems(
    HistoryImportMenu? history,
  ) {
    final l10n = L10n.of(context);
    final leaveKind = _leaveKind(context);
    final separateLeave =
        !widget.displayChatDetails &&
        (leaveKind == LeaveActionKind.leaveChat ||
            leaveKind == LeaveActionKind.leaveChannel);
    final theme = Theme.of(context);
    final leaveColor = separateLeave ? theme.colorScheme.error : null;
    return [
      if (widget.onEditDescription != null) ...[
        _action(
          ChatPopupMenuActions.editDescription,
          const Icon(Icons.notes_rounded),
          l10n.editChatDescription,
        ),
        const PopupMenuDivider(),
      ],
      if (widget.displayChatDetails)
        PopupMenuItem<ChatPopupMenuActions>(
          value: ChatPopupMenuActions.details,
          child: Row(
            children: [
              const Icon(Icons.info_outline_rounded),
              const SizedBox(width: 12),
              Text(
                widget.room.isChannel
                    ? L10n.of(context).channelDetails
                    : widget.room.isSpace
                    ? L10n.of(context).companyDetails
                    : L10n.of(context).chatDetails,
              ),
            ],
          ),
        ),
      if (widget.room.pushRuleState == PushRuleState.notify)
        _action(
          ChatPopupMenuActions.mute,
          const Icon(Icons.notifications_off_outlined),
          l10n.muteChat,
        )
      else
        _action(
          ChatPopupMenuActions.unmute,
          const Icon(Icons.notifications_on_outlined),
          l10n.unmuteChat,
        ),
      _action(
        ChatPopupMenuActions.search,
        const Icon(Icons.search_outlined),
        l10n.search,
      ),
      if (Matrix.of(context).isCurrentUserDeveloper)
        _encryptionMenuItem(theme, l10n),
      if (history?.canImport == true && !UpdatePolicyController.readOnly)
        const _HistoryImportMenuEntry(),
      // Только в DM с ЖИВЫМ ассистентом Лизой. Гейт по полному mxid, а не
      // по `isAiUser`: роль `ai` носят и @botfather,
      // @liza-news, @cup — пункт «MCP-подключения» всплыл бы у них всех.
      // `MatrixState.lizaMxid` — геттер, а не литерал: на локальном
      // стенде (`liza.local`) mxid другой. Витрина MCP — только для
      // developer (Надежда, В5 18.10): у остальных пункт вёл бы в раздел,
      // которого им не показывают ни в «+», ни в настройках.
      // `hidden` — своё главное пространство: `single_space_guard`
      // отвечает на leave 403, поэтому кнопки быть не должно. Гейт есть
      // в chat_list и space_view, а здесь был потерян — при этом именно
      // сюда ведёт «Настройки» пространства (chat_details_view).
      // Админу своей компании вместо пустоты — заявка в поддержку
      // (LABA-2533): не корзина, ничего не удаляется на месте.
      if (separateLeave) const PopupMenuDivider(),
      if (leaveKind == LeaveActionKind.deleteCompanyViaSupport)
        _action(
          ChatPopupMenuActions.deleteCompanyViaSupport,
          const Icon(Icons.support_agent_outlined),
          leaveActionLabel(l10n, leaveKind),
        )
      else if (leaveKind != LeaveActionKind.hidden)
        PopupMenuItem<ChatPopupMenuActions>(
          value: ChatPopupMenuActions.leave,
          labelTextStyle: separateLeave
              ? WidgetStatePropertyAll(
                  theme.textTheme.labelLarge?.copyWith(color: leaveColor),
                )
              : null,
          child: Row(
            children: [
              Icon(
                leaveKind == LeaveActionKind.declineInvite
                    ? Icons.delete_outlined
                    : Icons.logout_outlined,
                color: leaveColor,
              ),
              const SizedBox(width: 12),
              Flexible(
                child: Text(leaveActionLabel(L10n.of(context), leaveKind)),
              ),
            ],
          ),
        ),
      if (widget.room.directChatMatrixID case final userId?)
        if (Matrix.of(context).client.ignoredUsers.contains(userId))
          PopupMenuItem<ChatPopupMenuActions>(
            value: ChatPopupMenuActions.unblock,
            child: Row(
              children: [
                const Icon(Icons.block_outlined),
                const SizedBox(width: 12),
                Text(L10n.of(context).chatUnblockUser),
              ],
            ),
          )
        else
          PopupMenuItem<ChatPopupMenuActions>(
            value: ChatPopupMenuActions.block,
            child: Row(
              children: [
                const Icon(Icons.block_outlined),
                const SizedBox(width: 12),
                Text(L10n.of(context).chatBlockUser),
              ],
            ),
          ),
    ];
  }

  void _showChatDetails() {
    if (GoRouterState.of(context).uri.path.endsWith('/details')) {
      context.go('/rooms/${widget.room.id}');
    } else {
      context.go('/rooms/${widget.room.id}/details');
    }
  }
}

class _HistoryImportMenuEntry extends PopupMenuEntry<ChatPopupMenuActions> {
  const _HistoryImportMenuEntry();

  @override
  double get height => kMinInteractiveDimension;

  @override
  bool represents(ChatPopupMenuActions? value) =>
      value == ChatPopupMenuActions.historyImport ||
      value == ChatPopupMenuActions.historyImportHelp;

  @override
  State<_HistoryImportMenuEntry> createState() =>
      _HistoryImportMenuEntryState();
}

class _HistoryImportMenuEntryState extends State<_HistoryImportMenuEntry> {
  @override
  Widget build(BuildContext context) {
    final l10n = L10n.of(context);
    return Row(
      children: [
        Expanded(
          child: PopupMenuItem<ChatPopupMenuActions>(
            value: ChatPopupMenuActions.historyImport,
            child: Row(
              children: [
                const Icon(Icons.history_outlined),
                const SizedBox(width: 12),
                Flexible(child: Text(l10n.historyImportMenu)),
              ],
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsetsDirectional.only(end: 8),
          child: IconButton(
            icon: const Icon(Icons.help_outline),
            iconSize: 20,
            tooltip: l10n.historyImportHelpTitle,
            onPressed: () =>
                Navigator.pop(context, ChatPopupMenuActions.historyImportHelp),
          ),
        ),
      ],
    );
  }
}

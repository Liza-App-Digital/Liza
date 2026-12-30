import 'package:flutter/material.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/utils/invitation_preview.dart';
import 'package:liza/widgets/adaptive_dialogs/show_ok_cancel_alert_dialog.dart';

/// Одна разметка для перехода по ссылке, экрана до входа и диалога в чате.
class InvitationPanel extends StatelessWidget {
  const InvitationPanel({
    required this.title,
    required this.icon,
    required this.onClose,
    required this.children,
    super.key,
  });

  final String title;
  final IconData icon;
  final VoidCallback? onClose;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return SafeArea(
      child: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(12),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 460),
            child: Material(
              color: colors.surface,
              borderRadius: BorderRadius.circular(24),
              clipBehavior: Clip.antiAlias,
              child: Padding(
                padding: EdgeInsets.all(
                  MediaQuery.sizeOf(context).width < 380 ? 16 : 24,
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        CircleAvatar(
                          radius: 24,
                          backgroundColor: colors.primaryContainer,
                          foregroundColor: colors.onPrimaryContainer,
                          child: Icon(icon),
                        ),
                        const Spacer(),
                        IconButton(
                          tooltip: L10n.of(context).close,
                          onPressed: onClose,
                          icon: const Icon(Icons.close_rounded),
                        ),
                      ],
                    ),
                    const SizedBox(height: 16),
                    Text(
                      title,
                      style: theme.textTheme.headlineSmall?.copyWith(
                        fontWeight: FontWeight.w600,
                        height: 1.2,
                      ),
                    ),
                    const SizedBox(height: 20),
                    ...children,
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class InvitationFact extends StatelessWidget {
  const InvitationFact(
    this.icon,
    this.label,
    this.value, {
    this.detail,
    this.onEdit,
    super.key,
  });

  final IconData icon;
  final String label;
  final String value;
  final String? detail;
  final VoidCallback? onEdit;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final muted = theme.colorScheme.onSurfaceVariant;
    return Padding(
      padding: const EdgeInsets.only(bottom: 16),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 2, right: 12),
            child: Icon(icon, size: 21, color: muted),
          ),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  label,
                  style: theme.textTheme.bodySmall?.copyWith(color: muted),
                ),
                const SizedBox(height: 2),
                Text(
                  value,
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
                if (detail != null)
                  Text(
                    detail!,
                    textDirection: TextDirection.ltr,
                    style: theme.textTheme.bodyMedium?.copyWith(color: muted),
                  ),
              ],
            ),
          ),
          if (onEdit != null)
            IconButton(
              tooltip: L10n.of(context).inviteChangeAccount,
              onPressed: onEdit,
              icon: Icon(
                Icons.swap_horiz_rounded,
                color: theme.colorScheme.primary,
              ),
            ),
        ],
      ),
    );
  }
}

class InvitationNote extends StatelessWidget {
  const InvitationNote(this.message, {this.warning = false, super.key});

  final String message;
  final bool warning;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final ink = warning ? colors.onErrorContainer : colors.onSurface;
    return Container(
      padding: const EdgeInsets.all(14),
      margin: const EdgeInsets.only(bottom: 18),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(16),
        color: warning ? colors.errorContainer : colors.surfaceContainer,
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(
            warning ? Icons.lock_outline : Icons.info_outline,
            size: 20,
            color: warning ? ink : colors.primary,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              message,
              style: theme.textTheme.bodyMedium?.copyWith(color: ink),
            ),
          ),
        ],
      ),
    );
  }
}

class InvitationButton extends StatelessWidget {
  const InvitationButton(
    this.label,
    this.onPressed, {
    this.busy = false,
    super.key,
  });

  final String label;
  final VoidCallback? onPressed;
  final bool busy;

  @override
  Widget build(BuildContext context) => FilledButton(
    onPressed: busy ? null : onPressed,
    style: FilledButton.styleFrom(
      padding: const EdgeInsets.symmetric(vertical: 15, horizontal: 18),
    ),
    child: busy
        ? const SizedBox.square(
            dimension: 20,
            child: CircularProgressIndicator(strokeWidth: 2),
          )
        : Text(label, textAlign: TextAlign.center),
  );
}

Future<bool> confirmRequestWithdrawal(BuildContext context) async {
  final l = L10n.of(context);
  return await showOkCancelAlertDialog(
        context: context,
        title: l.withdrawJoinRequestTitle,
        message: l.withdrawJoinRequestHint,
        okLabel: l.withdrawJoinRequest,
        cancelLabel: l.cancel,
      ) ==
      OkCancelResult.ok;
}

class RequestWithdrawnPanel extends StatelessWidget {
  const RequestWithdrawnPanel({required this.onClose, super.key});
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final l = L10n.of(context);
    return InvitationPanel(
      icon: Icons.check_rounded,
      title: l.joinRequestWithdrawn,
      onClose: onClose,
      children: [
        InvitationNote(l.joinRequestWithdrawnHint),
        InvitationButton(l.close, onClose),
      ],
    );
  }
}

class InvitationCard extends StatelessWidget {
  const InvitationCard({
    required this.preview,
    required this.onConfirm,
    required this.onClose,
    this.displayName,
    this.onSwitch,
    this.onWithdraw,
    this.busy = false,
    this.notice,
    super.key,
  });

  final InvitationPreview preview;
  final String? displayName;
  final VoidCallback onConfirm;
  final VoidCallback onClose;
  final VoidCallback? onSwitch;
  final VoidCallback? onWithdraw;
  final bool busy;
  final String? notice;

  @override
  Widget build(BuildContext context) {
    final p = preview;
    final l = L10n.of(context);
    final chatRequest =
        (p.action == InvitationAction.request ||
            p.status == InvitationState.requested) &&
        !p.isDirect &&
        !p.isSpace &&
        !p.isChannel;
    final title = chatRequest
        ? l.inviteRequestChatTitle
        : p.isDirect
        ? l.inviteDirect
        : p.isSpace
        ? l.inviteToCompanyTitle(p.roomName)
        : p.isChannel
        ? l.inviteToChannelTitle(p.roomName)
        : l.inviteToGroupTitle(p.roomName);
    final account = p.personalAccount
        ? l.invitePersonalId
        : l.inviteAccountCompany(
            p.accountCompany ?? p.account.split(':').skip(1).join(':'),
          );
    final blocked = p.status == InvitationState.personalOnly;
    final joined = p.status == InvitationState.joined;
    final requested = p.status == InvitationState.requested;
    final effect = switch (p.status) {
      InvitationState.personalOnly => l.invitePersonalOnly,
      InvitationState.joined =>
        p.isSpace ? l.inviteCurrentSpace : l.inviteCurrentMember,
      InvitationState.requested => l.inviteWaitRequest,
      InvitationState.ready => switch (p.action) {
        InvitationAction.company => l.inviteSpaceEffect,
        InvitationAction.request => l.inviteRequestEffect,
        InvitationAction.subscribe => l.inviteChannelEffect,
        InvitationAction.chat when p.isDirect => l.inviteDirectEffect,
        InvitationAction.chat when p.personalGroup => l.inviteChatEffect,
        InvitationAction.chat when p.personalAccount => l.inviteGuestOnly,
        InvitationAction.chat when p.otherCompany => l.inviteNoSubscription,
        InvitationAction.chat => l.inviteChatEffect,
      },
    };
    final primary = switch (p.status) {
      InvitationState.personalOnly => l.inviteSelectPersonal,
      InvitationState.joined => p.isSpace ? l.open : l.openChat,
      InvitationState.requested => l.close,
      InvitationState.ready => switch (p.action) {
        InvitationAction.chat => l.joinInviteChat,
        InvitationAction.company => l.joinInviteCompany,
        InvitationAction.subscribe => l.channelSubscribe,
        InvitationAction.request => l.joinInviteRequest,
      },
    };
    return InvitationPanel(
      icon: p.isSpace
          ? Icons.business_outlined
          : p.isChannel
          ? Icons.campaign_outlined
          : Icons.forum_outlined,
      title: requested ? l.inviteSentRequest : title,
      onClose: busy ? null : onClose,
      children: [
        if (notice != null) InvitationNote(notice!, warning: true),
        if (chatRequest)
          InvitationFact(Icons.forum_outlined, l.chat, p.roomName)
        else if (requested)
          Text(title, style: Theme.of(context).textTheme.titleMedium),
        if (!p.isDirect && (!p.isSpace || p.roomName != p.companyName))
          InvitationFact(
            p.personalGroup ? Icons.people_outline : Icons.business_outlined,
            p.isChannel
                ? l.inviteChannelCompany
                : p.isSpace
                ? l.company
                : l.inviteCompanyLabel,
            p.companyName ?? l.invitePersonalGroup,
          ),
        InvitationFact(
          Icons.person_outline,
          l.inviteAs,
          [
            if (displayName?.trim().isNotEmpty == true) displayName,
            account,
          ].join(' · '),
          detail: p.account,
          onEdit: busy || blocked ? null : onSwitch,
        ),
        if (p.inviter != null)
          InvitationFact(
            Icons.person_add_alt_outlined,
            l.inviteByUser,
            p.inviter!,
          ),
        InvitationNote(effect, warning: blocked),
        InvitationButton(
          primary,
          blocked
              ? onSwitch
              : requested
              ? onClose
              : onConfirm,
          busy: busy,
        ),
        if (requested && onWithdraw != null) ...[
          const SizedBox(height: 10),
          OutlinedButton(
            onPressed: busy ? null : onWithdraw,
            child: Text(l.withdrawJoinRequest, textAlign: TextAlign.center),
          ),
        ] else if (!requested) ...[
          const SizedBox(height: 4),
          TextButton(
            onPressed: busy ? null : onClose,
            child: Text(
              blocked || joined ? l.close : l.inviteGiveUp,
              textAlign: TextAlign.center,
            ),
          ),
        ],
      ],
    );
  }
}

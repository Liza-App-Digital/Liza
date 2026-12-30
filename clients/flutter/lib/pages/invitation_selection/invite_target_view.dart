import 'package:flutter/material.dart';

import 'package:matrix/matrix.dart';

import 'package:liza/l10n/l10n.dart';

class InviteDestination extends StatelessWidget {
  const InviteDestination({
    super.key,
    required this.companyName,
    this.roomName,
    this.channel = false,
  });

  final String? companyName;
  final String? roomName;
  final bool channel;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final l10n = L10n.of(context);
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Icon(
          companyName == null ? Icons.people_outline : Icons.domain_outlined,
          color: theme.colorScheme.primary,
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (roomName != null) ...[
                Text(roomName!, style: theme.textTheme.titleLarge),
                const SizedBox(height: 4),
              ],
              Text(
                companyName != null
                    ? l10n.contactInviteDestination
                    : channel
                    ? l10n.contactInvitePersonalChannel
                    : l10n.contactInvitePersonalGroup,
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
              if (companyName != null)
                Text(companyName!, style: theme.textTheme.titleMedium),
            ],
          ),
        ),
      ],
    );
  }
}

class InviteSearchHeader extends StatelessWidget {
  const InviteSearchHeader({
    super.key,
    required this.roomName,
    required this.companyName,
    required this.controller,
    required this.onChanged,
    this.loading = false,
    this.exactOnly = false,
    this.showDestination = true,
    this.companyInvite = false,
    this.channel = false,
  });

  final String roomName;
  final String? companyName;
  final TextEditingController controller;
  final ValueChanged<String> onChanged;
  final bool loading;
  final bool exactOnly;
  final bool showDestination;
  final bool companyInvite;
  final bool channel;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final l10n = L10n.of(context);
    return Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (showDestination) ...[
            if (companyInvite && companyName != null)
              Text(
                l10n.companyScopeInviteHint(companyName!),
                key: const ValueKey('invite_company_scope_chip'),
              )
            else
              InviteDestination(
                key: const ValueKey('invite_company_scope_chip'),
                roomName: roomName,
                companyName: companyName,
                channel: channel,
              ),
            const SizedBox(height: 16),
          ],
          TextField(
            controller: controller,
            textInputAction: TextInputAction.search,
            keyboardType: TextInputType.text,
            autocorrect: false,
            enableSuggestions: false,
            maxLines: 3,
            minLines: 1,
            decoration: InputDecoration(
              filled: true,
              fillColor: theme.colorScheme.surfaceContainerHigh,
              border: OutlineInputBorder(
                borderSide: BorderSide.none,
                borderRadius: BorderRadius.circular(20),
              ),
              hintText: exactOnly
                  ? l10n.contactInviteExactHint
                  : companyName != null && !companyInvite
                  ? l10n.contactInviteSearchHint
                  : l10n.inviteContactToGroup(roomName),
              hintMaxLines: 3,
              prefixIcon: loading
                  ? const Padding(
                      padding: EdgeInsets.all(14),
                      child: SizedBox.square(
                        dimension: 20,
                        child: CircularProgressIndicator.adaptive(
                          strokeWidth: 2,
                        ),
                      ),
                    )
                  : const Icon(Icons.search_outlined),
            ),
            onChanged: onChanged,
          ),
        ],
      ),
    );
  }
}

class VerifiedInviteeCard extends StatelessWidget {
  const VerifiedInviteeCard({
    super.key,
    required this.userId,
    required this.displayName,
    required this.external,
    required this.personal,
    required this.onInvite,
    this.accountCompanyName,
    this.employeeCompanyChanged = false,
    this.membership,
    this.companyInvite = false,
  });

  final String userId;
  final String? displayName;
  final String? accountCompanyName;
  final bool employeeCompanyChanged;
  final bool external;
  final bool personal;
  final VoidCallback? onInvite;
  final Membership? membership;
  final bool companyInvite;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final l10n = L10n.of(context);
    final name = displayName?.trim();
    final status = switch (membership) {
      Membership.join => l10n.contactInviteJoined,
      Membership.invite => l10n.contactInviteSent,
      Membership.knock => l10n.knocking,
      _ => null,
    };
    return Card.outlined(
      margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                CircleAvatar(
                  backgroundColor: theme.colorScheme.primaryContainer,
                  foregroundColor: theme.colorScheme.onPrimaryContainer,
                  child: name == null || name.isEmpty
                      ? const Icon(Icons.person_outline)
                      : FittedBox(
                          child: Text(name.characters.first.toUpperCase()),
                        ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      if (name != null && name.isNotEmpty)
                        Text(name, style: theme.textTheme.titleLarge),
                      Text(
                        userId,
                        style: theme.textTheme.bodyMedium?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                        textDirection: TextDirection.ltr,
                      ),
                    ],
                  ),
                ),
              ],
            ),
            if (external || personal) ...[
              const SizedBox(height: 12),
              Text(
                [
                  if (external) l10n.contactInviteExternal,
                  if (personal) l10n.contactInvitePersonal,
                ].join(' · '),
                style: theme.textTheme.labelLarge?.copyWith(
                  color: theme.colorScheme.primary,
                ),
              ),
            ],
            if (!personal) ...[
              const SizedBox(height: 12),
              Text(
                accountCompanyName == null
                    ? l10n.contactInviteEmployeeServer
                    : l10n.contactInviteEmployeeCompany,
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
              Text(
                accountCompanyName ?? userId.domain!,
                style: theme.textTheme.titleMedium,
              ),
            ],
            if (employeeCompanyChanged && status == null) ...[
              const SizedBox(height: 8),
              Semantics(
                liveRegion: true,
                child: Text(
                  l10n.contactInviteEmployeeChanged,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: theme.colorScheme.primary,
                  ),
                ),
              ),
            ],
            const SizedBox(height: 16),
            FilledButton(
              onPressed: status == null ? onInvite : null,
              // Это итог операции. Стандартный полупрозрачный текст
              // неактивной кнопки затрудняет чтение статуса в обеих темах.
              style: status == null
                  ? null
                  : FilledButton.styleFrom(
                      disabledBackgroundColor:
                          theme.colorScheme.surfaceContainerHigh,
                      disabledForegroundColor: theme.colorScheme.onSurface,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 14,
                        vertical: 12,
                      ),
                    ),
              child: status == null
                  ? Text(
                      companyInvite
                          ? l10n.inviteToCompany
                          : l10n.contactInviteAction,
                      textAlign: TextAlign.center,
                    )
                  : Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Icon(switch (membership) {
                          Membership.join => Icons.person_outline,
                          Membership.knock => Icons.schedule_outlined,
                          _ => Icons.check_circle_outline,
                        }, size: 20),
                        const SizedBox(width: 8),
                        Flexible(
                          child: Text(status, textAlign: TextAlign.center),
                        ),
                      ],
                    ),
            ),
          ],
        ),
      ),
    );
  }
}

class InviteAccessError extends StatelessWidget {
  const InviteAccessError({
    super.key,
    required this.onRetry,
    this.permissionsChanged = false,
  });

  final VoidCallback onRetry;
  final bool permissionsChanged;

  @override
  Widget build(BuildContext context) {
    final l10n = L10n.of(context);
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.all(20),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            permissionsChanged ? Icons.lock_outline : Icons.cloud_off_outlined,
            size: 32,
            color: theme.colorScheme.error,
          ),
          const SizedBox(height: 12),
          Text(
            permissionsChanged
                ? l10n.contactInvitePermissionsChanged
                : l10n.contactInviteCheckFailed,
            textAlign: TextAlign.center,
            style: theme.textTheme.titleMedium,
          ),
          const SizedBox(height: 12),
          FilledButton.icon(
            key: const ValueKey('invite_company_scope_retry'),
            onPressed: onRetry,
            icon: const Icon(Icons.refresh_outlined),
            label: Text(l10n.retryAction),
          ),
        ],
      ),
    );
  }
}

import 'package:flutter/material.dart';

import 'package:matrix/matrix.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/invitation_selection/invitation_selection.dart';
import 'package:liza/utils/company_scope.dart';
import 'package:liza/utils/matrix_sdk_extensions/matrix_locals.dart';
import 'package:liza/widgets/avatar.dart';
import 'package:liza/widgets/layouts/max_width_body.dart';
import 'package:liza/widgets/matrix.dart';
import 'package:liza/widgets/search_people_bots_sections.dart';
import 'package:liza/widgets/user_identifier.dart';
import 'package:liza/utils/user_role_service.dart';
import 'package:liza/widgets/user_role_badge.dart';
import '../../widgets/adaptive_dialogs/user_dialog.dart';

class InvitationSelectionView extends StatelessWidget {
  final InvitationSelectionController controller;

  const InvitationSelectionView(this.controller, {super.key});

  @override
  Widget build(BuildContext context) {
    final room = Matrix.of(
      context,
    ).client.getRoomById(controller.widget.roomId);
    if (room == null ||
        room.membership != Membership.join ||
        room.isDirectChat) {
      return Scaffold(
        appBar: AppBar(title: Text(L10n.of(context).oopsSomethingWentWrong)),
        body: Center(
          child: Text(
            room == null || room.membership != Membership.join
                ? L10n.of(context).youAreNoLongerParticipatingInThisChat
                : L10n.of(context).noPermission,
          ),
        ),
      );
    }

    final groupName = room.name.isEmpty ? L10n.of(context).group : room.name;
    final l10n = L10n.of(context);
    final companyRoom = controller.companySpaceRoom;
    final companyName = companyRoom?.getLocalizedDisplayname(
      MatrixLocals(l10n),
    );
    final theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(
        leading: const Center(child: BackButton()),
        titleSpacing: 0,
        title: Text(
          controller.inviteMode == CompanyInviteMode.toCompany
              ? l10n.inviteToCompany
              : l10n.inviteContact,
        ),
      ),
      body: MaxWidthBody(
        innerPadding: const EdgeInsets.symmetric(vertical: 8),
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.all(16.0),
              child: TextField(
                controller: controller.controller,
                textInputAction: TextInputAction.search,
                decoration: InputDecoration(
                  filled: true,
                  fillColor: theme.colorScheme.secondaryContainer,
                  border: OutlineInputBorder(
                    borderSide: BorderSide.none,
                    borderRadius: BorderRadius.circular(99),
                  ),
                  hintStyle: TextStyle(
                    color: theme.colorScheme.onPrimaryContainer,
                    fontWeight: FontWeight.normal,
                  ),
                  hintText: l10n.inviteContactToGroup(groupName),
                  prefixIcon: controller.loading || controller.scopeLoading
                      ? const Padding(
                          padding: EdgeInsets.symmetric(
                            vertical: 10.0,
                            horizontal: 12,
                          ),
                          child: SizedBox.square(
                            dimension: 24,
                            child: CircularProgressIndicator.adaptive(
                              strokeWidth: 2,
                            ),
                          ),
                        )
                      : const Icon(Icons.search_outlined),
                ),
                onChanged: controller.searchUserWithCoolDown,
              ),
            ),
            if (controller.companySpaceId != null)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                child: Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: Chip(
                    key: const ValueKey('invite_company_scope_chip'),
                    visualDensity: VisualDensity.compact,
                    avatar: const Icon(Icons.domain_outlined, size: 16),
                    label: Text(
                      companyName == null
                          ? l10n.company
                          : controller.inviteMode == CompanyInviteMode.toCompany
                          ? l10n.companyScopeInviteHint(companyName)
                          : l10n.companyScopeMembersHint(companyName),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ),
              ),
            if (controller.scopeError)
              Padding(
                padding: const EdgeInsets.all(24.0),
                child: Column(
                  key: const ValueKey('invite_company_scope_error'),
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      Icons.cloud_off_outlined,
                      size: 36,
                      color: theme.colorScheme.error,
                    ),
                    const SizedBox(height: 12),
                    Text(
                      controller.scopeFailure!.label(l10n),
                      textAlign: TextAlign.center,
                      style: theme.textTheme.titleMedium,
                    ),
                    const SizedBox(height: 12),
                    FilledButton.icon(
                      key: const ValueKey('invite_company_scope_retry'),
                      onPressed: controller.reloadScope,
                      icon: const Icon(Icons.refresh_outlined),
                      label: Text(l10n.retryAction),
                    ),
                  ],
                ),
              )
            else if (!controller.scopeLoading)
              ValueListenableBuilder<int>(
                valueListenable: Matrix.of(
                  context,
                ).userRoleService.rolesVersion,
                builder: (context, _, _) => StreamBuilder<Object>(
                  stream: room.client.onRoomState.stream.where(
                    (update) => update.roomId == room.id,
                  ),
                  builder: (context, snapshot) {
                    final memberships = {
                      ...controller.knownRoomMemberships,
                      for (final user in room.getParticipants())
                        user.id: user.membership,
                    };
                    if (controller.currentSearchTerm.isNotEmpty) {
                      final results = controller.foundProfiles;
                      if (results.isEmpty && !controller.loading) {
                        return Padding(
                          padding: const EdgeInsets.all(24.0),
                          child: Text(
                            companyName != null &&
                                    controller.inviteMode ==
                                        CompanyInviteMode.toCompanyChat
                                ? l10n.companyScopeNoMatches(companyName)
                                : l10n.noContactsToShow,
                            key: const ValueKey('invite_search_empty'),
                            textAlign: TextAlign.center,
                            style: theme.textTheme.bodyMedium?.copyWith(
                              color: theme.colorScheme.secondary,
                            ),
                          ),
                        );
                      }
                      return Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: peopleAndBotsSections(
                          context,
                          results,
                          buildBody: (profiles) => Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              for (final profile in profiles)
                                _InviteContactListTile(
                                  key: ValueKey(profile.userId),
                                  profile: profile,
                                  membership: memberships[profile.userId],
                                  onTap: controller.inviting
                                      ? null
                                      : () => controller.inviteAction(
                                          profile.userId,
                                        ),
                                ),
                            ],
                          ),
                        ),
                      );
                    }
                    return Builder(
                      builder: (context) {
                        final contacts = controller.getContacts();
                        return ListView.builder(
                          physics: const NeverScrollableScrollPhysics(),
                          shrinkWrap: true,
                          itemCount: contacts.length,
                          itemBuilder: (BuildContext context, int i) {
                            final contact = contacts[i];
                            final name =
                                contact.displayName ??
                                contact.userId.localpart ??
                                l10n.user;
                            return _InviteContactListTile(
                              key: ValueKey(contact.userId),
                              profile: Profile(
                                avatarUrl: contact.avatarUrl,
                                displayName: name,
                                userId: contact.userId,
                              ),
                              membership: memberships[contact.userId],
                              onTap: controller.inviting
                                  ? null
                                  : () =>
                                        controller.inviteAction(contact.userId),
                            );
                          },
                        );
                      },
                    );
                  },
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _InviteContactListTile extends StatelessWidget {
  final Profile profile;
  final Membership? membership;
  final VoidCallback? onTap;

  const _InviteContactListTile({
    required this.profile,
    required this.membership,
    required this.onTap,
    super.key,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final l10n = L10n.of(context);
    final handles = Matrix.of(context).userHandleService;
    final (action, icon) = switch (membership) {
      Membership.join => (l10n.participant, Icons.check),
      Membership.invite => (l10n.invited, Icons.schedule),
      Membership.knock => (l10n.knocking, Icons.schedule),
      _ => (l10n.invite, Icons.add),
    };
    // Имя → @ник → localpart: находка по нику без подтянувшегося профиля
    // показывается ником, а не техническим user_<hex8> (LABA-2552).
    final label = searchResultLabel(
      profile,
      handles: handles,
      unknown: l10n.user,
    );

    return ListTile(
      leading: Avatar(
        mxContent: profile.avatarUrl,
        name: label.avatarName,
        presenceUserId: profile.userId,
        isHexagonal: Matrix.of(context).isAiUser(profile.userId),
        onTap: () => UserDialog.show(context: context, profile: profile),
      ),
      title: Wrap(
        spacing: 6,
        runSpacing: 2,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Text(label.title, maxLines: 1, overflow: TextOverflow.ellipsis),
          UserRoleBadge(
            userId: profile.userId,
            hideRoleCodes: const {
              UserRoleService.adminRole,
              UserRoleService.moderatorRole,
            },
          ),
        ],
      ),
      subtitle: Text(
        userIdentifier(profile.userId, handles: handles),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(color: theme.colorScheme.secondary),
      ),
      trailing: TextButton.icon(
        onPressed: membership == null ? onTap : null,
        label: Text(action),
        icon: Icon(icon),
      ),
    );
  }
}

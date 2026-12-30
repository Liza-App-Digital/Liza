import 'package:flutter/material.dart';

import 'package:matrix/matrix.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/invitation_selection/invitation_selection.dart';
import 'package:liza/utils/company_scope.dart';
import 'package:liza/pages/invitation_selection/invite_target_view.dart';
import 'package:liza/utils/chat_topology.dart';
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
    final companyName = controller.target?.companyName;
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
            InviteSearchHeader(
              roomName: groupName,
              companyName: companyName,
              controller: controller.controller,
              onChanged: controller.searchUserWithCoolDown,
              loading: controller.loading || controller.scopeLoading,
              exactOnly: controller.target?.canSearchPeople == false,
              companyInvite:
                  controller.inviteMode == CompanyInviteMode.toCompany,
              showDestination: controller.target != null,
              channel: room.isChannel,
            ),
            if (controller.scopeError)
              InviteAccessError(
                key: const ValueKey('invite_company_scope_error'),
                permissionsChanged:
                    controller.scopeFailure == CompanyLoadFailure.forbidden,
                onRetry: controller.reloadScope,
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
                      for (final user in room.getParticipants())
                        user.id: user.membership,
                      ...controller.knownRoomMemberships,
                    };
                    if (controller.currentSearchTerm.isNotEmpty) {
                      final invitee = controller.verifiedInvitee;
                      if (invitee != null) {
                        return VerifiedInviteeCard(
                          key: ValueKey(invitee.userId),
                          userId: invitee.userId,
                          displayName: invitee.displayName,
                          accountCompanyName: invitee.accountCompanyName,
                          employeeCompanyChanged:
                              controller.employeeCompanyChanged,
                          external: invitee.external,
                          personal: invitee.personal,
                          membership:
                              invitee.membership ?? memberships[invitee.userId],
                          companyInvite:
                              controller.inviteMode ==
                              CompanyInviteMode.toCompany,
                          onInvite: controller.inviting
                              ? null
                              : () => controller.inviteAction(invitee.userId),
                        );
                      }
                      final results = controller.foundProfiles;
                      if (results.isEmpty && !controller.loading) {
                        return Padding(
                          padding: const EdgeInsets.all(24.0),
                          child: Text(
                            companyName != null &&
                                    controller.target?.canSearchPeople ==
                                        true &&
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
    final bot = Matrix.of(context).isBotOrAiUser(profile.userId);
    final (action, icon) = switch (membership) {
      Membership.join => (
        bot ? l10n.participant : l10n.contactInviteJoined,
        Icons.check,
      ),
      Membership.invite => (
        bot ? l10n.invited : l10n.contactInviteSent,
        Icons.schedule,
      ),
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

    final compact =
        MediaQuery.sizeOf(context).width < 490 ||
        MediaQuery.textScalerOf(context).scale(14) > 18;
    final button = TextButton.icon(
      onPressed: membership == null ? onTap : null,
      label: Text(action, textAlign: TextAlign.center),
      icon: Icon(icon),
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
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            userIdentifier(profile.userId, handles: handles),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(color: theme.colorScheme.secondary),
          ),
          if (compact) button,
        ],
      ),
      trailing: compact ? null : button,
    );
  }
}

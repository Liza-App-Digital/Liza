import 'package:flutter/material.dart';

import 'package:matrix/matrix.dart';

import 'package:liza/config/app_config.dart';
import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat_list/space_view.dart';
import 'package:liza/utils/chat_topology.dart';
import 'package:liza/utils/company_deletion.dart';
import 'package:liza/utils/company_invite_gate.dart';
import 'package:liza/utils/company_membership.dart';
import 'package:liza/utils/matrix_sdk_extensions/matrix_locals.dart';
import 'package:liza/widgets/avatar.dart';

/// Компактная строка контекста выбранной компании над полосой аватарок (Зона ③).
///
/// Не заменяет полосу аватарок людей/ИИ и не перегружает верхнюю панель:
/// показывает мини-аватар, название компании (тап открывает карточку описания)
/// и меню «⋮» со всеми действиями пространства ([SpaceActions]).
class CompanyContextBar extends StatelessWidget {
  const CompanyContextBar({
    super.key,
    required this.space,
    required this.showBackButton,
    required this.onBack,
    required this.onAction,
    this.memberCount,
  });

  final Room space;
  final bool showBackButton;
  final VoidCallback onBack;
  final ValueChanged<SpaceActions> onAction;
  final int? memberCount;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final l10n = L10n.of(context);
    final name = space.getLocalizedDisplayname(MatrixLocals(l10n));
    final leaveKind = leaveActionKindFor(context, space);
    // Пункт приглашает в главное пространство, а не в открытое подпространство.
    final canInviteEntry = companyInviteEntryVisible(
      context,
      companyRootOf(space),
      legacyVisible: space.canInvite,
    );
    final canSeeMembers = space.ownPowerLevel.level >= 50;
    final isAdmin = space.ownPowerLevel.level >= adminPowerLevel;

    return Container(
      key: ValueKey('company_context_bar_${space.id}'),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      decoration: BoxDecoration(
        border: Border(
          bottom: BorderSide(color: theme.dividerColor.withValues(alpha: 0.5)),
        ),
      ),
      child: Row(
        children: [
          if (showBackButton)
            IconButton(
              key: const ValueKey('company_context_back'),
              tooltip: l10n.chats,
              visualDensity: VisualDensity.compact,
              icon: const Icon(Icons.arrow_back_outlined, size: 20),
              onPressed: onBack,
            ),
          Expanded(
            child: InkWell(
              borderRadius: BorderRadius.circular(8),
              onTap: () => onAction(SpaceActions.details),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                child: Row(
                  children: [
                    Avatar(
                      mxContent: space.avatar,
                      name: name,
                      size: 28,
                      borderRadius: BorderRadius.circular(
                        AppConfig.borderRadius / 3,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.titleSmall?.copyWith(
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          if (memberCount != null && memberCount! > 0)
                            Text(
                              l10n.countParticipants(memberCount!),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.bodySmall?.copyWith(
                                color: theme.colorScheme.secondary,
                              ),
                            ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
          PopupMenuButton<SpaceActions>(
            key: const ValueKey('company_context_menu'),
            tooltip: l10n.more,
            icon: const Icon(Icons.more_vert_outlined, size: 20),
            onSelected: onAction,
            itemBuilder: (context) => [
              PopupMenuItem(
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
              if (canSeeMembers)
                PopupMenuItem(
                  value: SpaceActions.members,
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(Icons.people_outlined),
                      const SizedBox(width: 12),
                      Flexible(
                        child: Text(
                          memberCount == null
                              ? l10n.companyRosterTitle
                              : l10n.countParticipants(memberCount!),
                        ),
                      ),
                    ],
                  ),
                ),
              if (canInviteEntry)
                PopupMenuItem(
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
              if (isAdmin)
                PopupMenuItem(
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
              if (leaveKind == LeaveActionKind.deleteCompanyViaSupport)
                PopupMenuItem(
                  value: SpaceActions.deleteCompanyViaSupport,
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(Icons.support_agent_outlined),
                      const SizedBox(width: 12),
                      Flexible(child: Text(leaveActionLabel(l10n, leaveKind))),
                    ],
                  ),
                )
              else if (leaveKind != LeaveActionKind.hidden)
                PopupMenuItem(
                  value: SpaceActions.leave,
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        Icons.logout_outlined,
                        color: theme.colorScheme.onErrorContainer,
                      ),
                      const SizedBox(width: 12),
                      Flexible(
                        child: Text(
                          leaveActionLabel(l10n, leaveKind),
                          style: TextStyle(
                            color: theme.colorScheme.onErrorContainer,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
            ],
          ),
        ],
      ),
    );
  }
}

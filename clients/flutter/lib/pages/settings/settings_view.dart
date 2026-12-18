import 'package:flutter/material.dart';

import 'package:go_router/go_router.dart';
import 'package:matrix/matrix.dart';
import 'package:url_launcher/url_launcher_string.dart';

import 'package:liza/config/themes.dart';
import 'package:liza/l10n/l10n.dart';
import 'package:liza/utils/liza_share.dart';
import 'package:liza/widgets/avatar.dart';
import 'package:liza/widgets/compact_profile_header.dart';
import 'package:liza/widgets/developer_mark.dart';
import 'package:liza/widgets/matrix.dart';
import 'package:liza/widgets/navigation_rail.dart';
import 'package:liza/widgets/user_identifier.dart';
import '../../widgets/mxc_image_viewer.dart';
import 'settings.dart';

class SettingsView extends StatelessWidget {
  final SettingsController controller;

  const SettingsView(this.controller, {super.key});

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<int>(
    valueListenable: Matrix.of(context).userRoleService.rolesVersion,
    builder: (context, _, _) => _buildSettings(context),
  );

  Widget _profileHeader(BuildContext context, Profile? profile) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final l10n = L10n.of(context);
    final matrix = Matrix.of(context);
    final mxid = matrix.client.userID ?? l10n.user;
    final name = profile?.displayName ?? mxid.localpart ?? mxid;
    final identifier = userIdentifier(
      mxid,
      handles: matrix.userHandleService,
      handle: controller.ownHandle,
    );
    final avatar = profile?.avatarUrl;

    Widget profileLine({
      required String value,
      required String hint,
      required IconData icon,
      required TextStyle? style,
      required VoidCallback onTap,
      required EdgeInsetsGeometry padding,
    }) => Tooltip(
      message: value,
      excludeFromSemantics: true,
      child: Semantics(
        button: true,
        hint: hint,
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(12),
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 44),
            child: Padding(
              padding: padding,
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      value,
                      style: style,
                      maxLines: 1,
                      softWrap: false,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Icon(icon, size: 18, color: colors.onSurfaceVariant),
                ],
              ),
            ),
          ),
        ),
      ),
    );

    return CompactProfileHeader(
      avatarBuilder: (size) => Avatar(
        mxContent: avatar,
        name: name,
        size: size,
        onTap: avatar == null
            ? null
            : () => showDialog(
                context: context,
                builder: (_) => MxcImageViewer(avatar),
              ),
      ),
      avatarTooltip: l10n.changeYourAvatar,
      onEditAvatar: profile == null ? null : controller.setAvatarAction,
      title: profileLine(
        value: name,
        hint: l10n.edit,
        icon: Icons.edit_outlined,
        style: theme.textTheme.titleMedium?.copyWith(
          fontSize: 18,
          fontWeight: FontWeight.w600,
          letterSpacing: 0,
        ),
        padding: const EdgeInsetsDirectional.fromSTEB(6, 8, 12, 0),
        onTap: controller.setDisplaynameAction,
      ),
      subtitle: profileLine(
        value: identifier,
        hint: l10n.copyToClipboard,
        icon: Icons.copy_outlined,
        style: theme.textTheme.bodyMedium?.copyWith(
          color: colors.onSurfaceVariant,
          letterSpacing: 0,
        ),
        padding: const EdgeInsetsDirectional.fromSTEB(6, 0, 12, 8),
        onTap: () => LizaShare.share(identifier, context, copyOnly: true),
      ),
    );
  }

  Widget _buildSettings(BuildContext context) {
    final l10n = L10n.of(context);
    final matrix = Matrix.of(context);
    final server = l10n.aboutHomeserver(
      matrix.client.userID?.domain ?? 'homeserver',
    );
    final theme = Theme.of(context);
    final showChatBackupBanner = controller.showChatBackupBanner;
    final activeRoute = GoRouter.of(
      context,
    ).routeInformationProvider.value.uri.path;
    final accountManageUrl = controller.accountManageUrl;

    Widget heading(String text) => Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
      child: Text(
        text,
        style: theme.textTheme.titleSmall?.copyWith(
          color: theme.colorScheme.primary,
        ),
      ),
    );
    return Row(
      children: [
        if (LizaThemes.isColumnMode(context)) ...[
          SpacesNavigationRail(
            activeSpaceId: null,
            onGoToChats: () => context.go('/rooms'),
            onGoToSpaceId: (spaceId) => context.go('/rooms?spaceId=$spaceId'),
          ),
          Container(color: Theme.of(context).dividerColor, width: 1),
        ],
        Expanded(
          child: Scaffold(
            appBar: LizaThemes.isColumnMode(context)
                ? null
                : AppBar(
                    title: Text(L10n.of(context).settings),
                    leading: Center(
                      child: BackButton(onPressed: () => context.go('/rooms')),
                    ),
                  ),
            body: ListTileTheme(
              iconColor: theme.colorScheme.onSurface,
              child: ListView(
                key: const Key('SettingsListViewContent'),
                children: <Widget>[
                  heading(l10n.settingsProfile),
                  FutureBuilder<Profile>(
                    future: controller.profileFuture,
                    builder: (context, snapshot) =>
                        _profileHeader(context, snapshot.data),
                  ),
                  if (accountManageUrl != null)
                    ListTile(
                      leading: const Icon(Icons.account_circle_outlined),
                      title: Text(L10n.of(context).manageAccount),
                      trailing: const Icon(Icons.open_in_new_outlined),
                      onTap: () => launchUrlString(
                        accountManageUrl,
                        mode: LaunchMode.inAppBrowserView,
                      ),
                    ),
                  // Подпись «Ваш ID», а не «Почта»: это вход в Prodamus ID, но
                  // имя стороннего сервиса не пишем из-за модерации Apple
                  // (Надежда, В5 18.10). Экран почты не меняется.
                  ListTile(
                    leading: const Icon(Icons.person_outline),
                    title: Text(L10n.of(context).settingsYourId),
                    onTap: () => context.go('/rooms/settings/email'),
                  ),
                  if (controller.handleGateAvailable)
                    ListTile(
                      leading: const Icon(Icons.badge_outlined),
                      title: Text(L10n.of(context).handleSettingsTitle),
                      onTap: () => context.go('/rooms/settings/handle'),
                    ),
                  Divider(color: theme.dividerColor),
                  heading(l10n.settings),
                  if (showChatBackupBanner == null)
                    ListTile(
                      leading: const Icon(Icons.backup_outlined),
                      title: Text(L10n.of(context).chatBackup),
                      trailing: const CircularProgressIndicator.adaptive(),
                    )
                  else
                    SwitchListTile.adaptive(
                      controlAffinity: ListTileControlAffinity.trailing,
                      value: controller.showChatBackupBanner == false,
                      secondary: const Icon(Icons.backup_outlined),
                      title: Text(L10n.of(context).chatBackup),
                      onChanged: controller.firstRunBootstrapAction,
                    ),
                  ListTile(
                    leading: const Icon(Icons.format_paint_outlined),
                    title: Text(L10n.of(context).changeTheme),
                    tileColor: activeRoute.startsWith('/rooms/settings/style')
                        ? theme.colorScheme.surfaceContainerHigh
                        : null,
                    onTap: () => context.go('/rooms/settings/style'),
                  ),
                  ListTile(
                    leading: const Icon(Icons.notifications_outlined),
                    title: Text(L10n.of(context).notifications),
                    tileColor:
                        activeRoute.startsWith('/rooms/settings/notifications')
                        ? theme.colorScheme.surfaceContainerHigh
                        : null,
                    onTap: () => context.go('/rooms/settings/notifications'),
                  ),
                  // «Приватность» — перед «Сеансами» (Надежда, В5 18.10). Без
                  // этого пункта «Удалить аккаунт» недоступен из интерфейса —
                  // отказ App Store по Guideline 5.1.1(v).
                  ListTile(
                    leading: const Icon(Icons.shield_outlined),
                    title: Text(L10n.of(context).privacy),
                    onTap: () => context.go('/rooms/settings/security'),
                    tileColor:
                        activeRoute.startsWith('/rooms/settings/security')
                        ? theme.colorScheme.surfaceContainerHigh
                        : null,
                  ),
                  ListTile(
                    leading: const Icon(Icons.devices_outlined),
                    title: Text(L10n.of(context).devices),
                    onTap: () => context.go('/rooms/settings/devices'),
                    tileColor: activeRoute.startsWith('/rooms/settings/devices')
                        ? theme.colorScheme.surfaceContainerHigh
                        : null,
                  ),
                  Divider(color: theme.dividerColor),
                  heading(l10n.settingsInformation),
                  // «О проекте» доступен всем (снят IfDeveloper) и ведёт на
                  // собственный экран, а не в системный showAboutDialog: тот
                  // навязывает кнопку «Посмотреть лицензии».
                  ListTile(
                    leading: const Icon(Icons.info_outline_rounded),
                    title: Text(L10n.of(context).about),
                    onTap: () => context.go('/rooms/settings/about'),
                    tileColor: activeRoute.startsWith('/rooms/settings/about')
                        ? theme.colorScheme.surfaceContainerHigh
                        : null,
                  ),
                  if (matrix.isCurrentUserDeveloper)
                    ListTile(
                      leading: const Icon(Icons.dns_outlined),
                      title: _developerTitle(server),
                      onTap: () => context.go('/rooms/settings/homeserver'),
                      tileColor:
                          activeRoute.startsWith('/rooms/settings/homeserver')
                          ? theme.colorScheme.surfaceContainerHigh
                          : null,
                    ),
                  ListTile(
                    leading: const Icon(Icons.bug_report_outlined),
                    title: Text(L10n.of(context).appLogs),
                    onTap: () => controller.logsMenuAction(context),
                  ),
                  Divider(color: theme.dividerColor),
                  ListTile(
                    textColor: theme.colorScheme.error,
                    iconColor: theme.colorScheme.error,
                    leading: const Icon(Icons.logout_outlined),
                    title: Text(L10n.of(context).logout),
                    onTap: controller.logoutAction,
                  ),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// Подпись developer-пункта с меткой «Р» в заголовке: у `SwitchListTile`
/// слот `trailing` занят переключателем.
Widget _developerTitle(String text) => Row(
  children: [
    Flexible(child: Text(text)),
    const SizedBox(width: 6),
    const DeveloperMark(),
  ],
);

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'package:matrix/matrix.dart' hide Visibility;

import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat_permissions_settings/permission_list_tile.dart';
import 'package:liza/utils/chat_topology.dart';
import 'package:liza/utils/localized_exception_extension.dart';

/// Показываем пороги из той же комнаты, включая переопределения отдельных событий.
/// При назначении админа сохраняется нормализация старых порогов 100 → 99.
Set<String> _permissions(
  BuildContext context,
  Map<String, Object?> rules,
  int level, {
  required bool isChannel,
  required bool isSpace,
  required bool encrypted,
}) {
  final events =
      rules.tryGetMap<String, Object?>('events') ?? const <String, Object?>{};
  final state = rules.tryGet<int>('state_default') ?? 50;
  final message = encrypted ? EventTypes.Encrypted : EventTypes.Message;
  final result = <String>{};
  void add(String key, int threshold, [String? category]) {
    if (level >= threshold) {
      result.add(
        key == 'redact' && !isChannel
            ? L10n.of(context).roleDeleteOthers
            : permissionLabel(
                context,
                key,
                category: category,
                isChannel: isChannel,
                isCompany: isSpace,
              ),
      );
    }
  }

  for (final action in ['invite', 'kick', 'ban', 'redact']) {
    add(action, rules.tryGet<int>(action) ?? (action == 'invite' ? 0 : 50));
  }
  if (!isSpace) {
    add(
      'events_default',
      events.tryGet<int>(message) ?? rules.tryGet<int>('events_default') ?? 0,
    );
    final notifications = rules.tryGetMap<String, Object?>('notifications');
    add(
      'rooms',
      notifications?.tryGet<int>('room') ??
          notifications?.tryGet<int>('rooms') ??
          50,
      'notifications',
    );
  }
  for (final event in [
    EventTypes.RoomName,
    EventTypes.RoomTopic,
    EventTypes.RoomAvatar,
    if (!isSpace) EventTypes.RoomPinnedEvents,
    EventTypes.RoomPowerLevels,
    EventTypes.HistoryVisibility,
    EventTypes.RoomCanonicalAlias,
    if (isSpace) ...[EventTypes.SpaceChild, EventTypes.SpaceParent],
    if (isSpace && events.containsKey(companyCreateChatKey))
      companyCreateChatKey,
    if (isSpace && events.containsKey(companyCreateChannelKey))
      companyCreateChannelKey,
  ]) {
    add(event, events.tryGet<int>(event) ?? state, 'events');
  }
  return result;
}

Future<int?> showPermissionChooser(
  BuildContext context, {
  int currentLevel = 0,
  int maxLevel = ownerPowerLevel,
  bool isChannel = false,
  bool forMember = true,
  bool isSpace = false,
  bool encrypted = false,
  Map<String, Object?>? powerLevels,
  Future<void> Function(int)? onSave,
}) {
  int? pending;
  _RoleRights? inspecting;
  var saving = false;
  String? failure;
  return showDialog<int>(
    context: context,
    builder: (_) => StatefulBuilder(
      builder: (context, update) {
        final l10n = L10n.of(context);
        final theme = Theme.of(context);
        final colors = theme.colorScheme;
        // Произвольные пороги действий не округляем до ближайшей роли.
        final current = !forMember
            ? currentLevel
            : switch (currentLevel) {
                >= ownerPowerLevel => ownerPowerLevel,
                >= adminPowerLevel => adminPowerLevel,
                >= moderatorPowerLevel => moderatorPowerLevel,
                _ => 0,
              };
        final roles = [
          (level: adminPowerLevel, label: l10n.admin),
          (level: moderatorPowerLevel, label: l10n.moderator),
          (level: 0, label: l10n.normalUser),
        ];

        void cancel() {
          if (!saving) Navigator.of(context).pop();
        }

        Future<void> save() async {
          final level = pending;
          if (level == null || saving) return;
          update(() {
            saving = true;
            failure = null;
          });
          try {
            await onSave?.call(level);
            if (context.mounted) Navigator.of(context).pop(level);
          } catch (e) {
            if (!context.mounted) return;
            update(() {
              saving = false;
              failure = e.toLocalizedString(context);
            });
          }
        }

        void back() => update(() => inspecting = null);

        void inspect(int level, String label, Map<String, Object?> rules) {
          Set<String> allowed(Map<String, Object?> content, int power) =>
              _permissions(
                context,
                content,
                power,
                isChannel: isChannel,
                isSpace: isSpace,
                encrypted: encrypted,
              );
          final before = allowed(rules, currentLevel);
          final after = level == current
              ? before
              : allowed(
                  level == adminPowerLevel
                      ? normalizeOwnerModelThresholds(rules)
                      : rules,
                  level,
                );
          update(() => inspecting = _RoleRights(level, label, before, after));
        }

        Widget option(int level, String label) {
          final active = level == current;
          final selected = level == (pending ?? current);
          final locked = level > maxLevel;
          final canAssign = !locked && (!active || pending != null) && !saving;
          final reason = active
              ? l10n.currentRole
              : locked
              ? l10n.roleAboveLimit
              : null;
          return ListTile(
            enabled: canAssign,
            selected: selected,
            minTileHeight: 48,
            minVerticalPadding: 6,
            minLeadingWidth: 22,
            horizontalTitleGap: 10,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(14),
            ),
            contentPadding: forMember
                ? const EdgeInsetsDirectional.only(start: 14, end: 4)
                : const EdgeInsets.symmetric(horizontal: 20),
            selectedTileColor: colors.primaryContainer,
            selectedColor: colors.onPrimaryContainer,
            leading: !forMember
                ? null
                : locked
                ? const Icon(Icons.lock_outline, size: 20)
                : selected
                ? CircleAvatar(
                    radius: 10,
                    backgroundColor: colors.primary,
                    child: Icon(Icons.check, color: colors.onPrimary, size: 15),
                  )
                : Icon(
                    Icons.radio_button_unchecked,
                    size: 20,
                    color: colors.outline,
                  ),
            title: Text(
              label,
              style: TextStyle(
                color: active ? colors.onSurface : null,
                fontWeight: FontWeight.w500,
              ),
            ),
            subtitle: reason == null
                ? null
                : Text(
                    reason,
                    style: theme.textTheme.labelMedium?.copyWith(
                      color: active ? colors.primary : colors.onSurfaceVariant,
                    ),
                  ),
            trailing: forMember && powerLevels != null && (!locked || active)
                ? IconButton(
                    tooltip: l10n.roleInfo(label),
                    onPressed: saving
                        ? null
                        : () => inspect(level, label, powerLevels),
                    icon: const Icon(Icons.info_outline, size: 20),
                    color: selected ? colors.primary : colors.onSurfaceVariant,
                  )
                : null,
            onTap: !canAssign
                ? null
                : () {
                    if (!forMember) {
                      Navigator.of(context).pop(level);
                      return;
                    }
                    update(() {
                      pending = active ? null : level;
                      failure = null;
                    });
                  },
          );
        }

        final compact = MediaQuery.sizeOf(context).height < 500;
        final title = Row(
          children: [
            Expanded(
              child: Text(
                isChannel
                    ? L10n.of(context).channelPermissions
                    : isSpace
                    ? L10n.of(context).companyPermissions
                    : L10n.of(context).chatPermissions,
                style: theme.textTheme.titleMedium?.copyWith(
                  fontSize: forMember ? 19 : null,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            IconButton(
              tooltip: MaterialLocalizations.of(context).closeButtonTooltip,
              icon: const Icon(Icons.close),
              onPressed: saving ? null : cancel,
            ),
          ],
        );
        if (!forMember) {
          return AlertDialog(
            scrollable: true,
            title: title,
            constraints: const BoxConstraints(minWidth: 320, maxWidth: 420),
            insetPadding: const EdgeInsets.symmetric(
              horizontal: 20,
              vertical: 24,
            ),
            actionsPadding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
            actionsAlignment: MainAxisAlignment.spaceEvenly,
            contentPadding: EdgeInsets.zero,
            titlePadding: const EdgeInsets.fromLTRB(20, 8, 8, 4),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (final role in roles)
                  if (role.level <= maxLevel && role.level != current) ...[
                    const Divider(height: 1),
                    option(role.level, role.label),
                  ],
              ],
            ),
            actions: [
              FilledButton.tonal(onPressed: cancel, child: Text(l10n.cancel)),
            ],
          );
        }

        final info = inspecting;
        final actionStyle = FilledButton.styleFrom(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 12),
        );
        final route = ModalRoute.of(context);
        final scope = FocusScope.of(context, createDependency: false);
        return PopScope<int>(
          canPop: !saving && info == null,
          onPopInvokedWithResult: (popped, _) {
            if (!popped && info != null) back();
          },
          child: Focus(
            autofocus: true,
            onFocusChange: (focused) {
              // При смене числа колонок навигатор за диалогом может забрать
              // фокус. Возвращаем его, только пока этот диалог сверху.
              if (!focused && route?.isCurrent == true && !scope.hasFocus) {
                scope.requestFocus();
              }
            },
            onKeyEvent: (_, event) {
              const escape = SingleActivator(
                LogicalKeyboardKey.escape,
                includeRepeats: false,
              );
              if (!escape.accepts(event, HardwareKeyboard.instance)) {
                return KeyEventResult.ignored;
              }
              if (info == null) {
                cancel();
              } else {
                back();
              }
              return KeyEventResult.handled;
            },
            child: Dialog(
              constraints: const BoxConstraints(maxWidth: 400),
              insetPadding: EdgeInsets.symmetric(
                horizontal: 14,
                vertical: compact ? 8 : 16,
              ),
              clipBehavior: Clip.antiAlias,
              backgroundColor: colors.surface,
              child: Stack(
                children: [
                  // Список сохраняет прокрутку и минимальную высоту окна.
                  // Более длинная справка увеличивает его до границ диалога.
                  Visibility(
                    visible: info == null,
                    maintainSize: true,
                    maintainAnimation: true,
                    maintainState: true,
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Padding(
                          padding: EdgeInsetsDirectional.fromSTEB(
                            22,
                            compact ? 4 : 10,
                            10,
                            compact ? 0 : 6,
                          ),
                          child: title,
                        ),
                        Flexible(
                          child: _RoleScrollView(
                            padding: const EdgeInsets.symmetric(horizontal: 12),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                for (final role in roles)
                                  option(role.level, role.label),
                                if (failure != null)
                                  Padding(
                                    padding: const EdgeInsets.fromLTRB(
                                      10,
                                      8,
                                      10,
                                      0,
                                    ),
                                    child: Text(
                                      failure!,
                                      style: TextStyle(color: colors.error),
                                    ),
                                  ),
                              ],
                            ),
                          ),
                        ),
                        Padding(
                          padding: EdgeInsets.fromLTRB(
                            18,
                            compact ? 6 : 14,
                            18,
                            compact ? 8 : 18,
                          ),
                          child: Row(
                            children: [
                              Expanded(
                                child: FilledButton.tonal(
                                  style: actionStyle,
                                  onPressed: saving ? null : cancel,
                                  child: Text(l10n.cancel),
                                ),
                              ),
                              const SizedBox(width: 12),
                              Expanded(
                                child: FilledButton(
                                  style: actionStyle,
                                  onPressed: pending == null || saving
                                      ? null
                                      : save,
                                  child: saving
                                      ? const SizedBox.square(
                                          dimension: 18,
                                          child: CircularProgressIndicator(
                                            strokeWidth: 2,
                                          ),
                                        )
                                      : Text(l10n.roleConfirmSave),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (info != null)
                    Material(
                      color: colors.surface,
                      child: _RoleInfo(
                        rights: info,
                        current: info.level == current,
                        onBack: back,
                      ),
                    ),
                ],
              ),
            ),
          ),
        );
      },
    ),
  );
}

class _RoleRights {
  _RoleRights(this.level, this.label, Set<String> current, Set<String> next)
    : added = next.difference(current),
      removed = current.difference(next),
      kept = next.intersection(current);

  final int level;
  final String label;
  final Set<String> added;
  final Set<String> removed;
  final Set<String> kept;
}

class _RoleScrollView extends StatefulWidget {
  const _RoleScrollView({required this.padding, required this.child});

  final EdgeInsetsGeometry padding;
  final Widget child;

  @override
  State<_RoleScrollView> createState() => _RoleScrollViewState();
}

class _RoleScrollViewState extends State<_RoleScrollView> {
  final _controller = ScrollController();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ScrollConfiguration(
    behavior: ScrollConfiguration.of(context).copyWith(scrollbars: false),
    child: ScrollbarTheme(
      data: ScrollbarTheme.of(context).copyWith(
        thumbColor: WidgetStatePropertyAll(
          Theme.of(context).colorScheme.outline,
        ),
      ),
      child: Scrollbar(
        controller: _controller,
        thumbVisibility: true,
        thickness: 5,
        radius: const Radius.circular(4),
        child: SingleChildScrollView(
          controller: _controller,
          primary: false,
          padding: widget.padding,
          child: widget.child,
        ),
      ),
    ),
  );
}

class _RoleInfo extends StatelessWidget {
  const _RoleInfo({
    required this.rights,
    required this.current,
    required this.onBack,
  });

  final _RoleRights rights;
  final bool current;
  final VoidCallback onBack;

  @override
  Widget build(BuildContext context) {
    final l10n = L10n.of(context);
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    Widget group(
      String key,
      String title,
      Set<String> actions,
      IconData icon,
      Color color,
    ) => Column(
      key: ValueKey(key),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.only(top: 12, bottom: 6),
          child: Text(
            '$title · ${actions.length}',
            style: theme.textTheme.titleSmall?.copyWith(color: color),
          ),
        ),
        for (final action in actions)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 5),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(icon, size: 18, color: color),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(action, style: theme.textTheme.bodyMedium),
                ),
              ],
            ),
          ),
      ],
    );
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsetsDirectional.fromSTEB(8, 8, 20, 4),
          child: Row(
            children: [
              IconButton(
                autofocus: true,
                tooltip: l10n.back,
                icon: const Icon(Icons.arrow_back),
                onPressed: onBack,
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Semantics(
                  header: true,
                  child: Text(
                    rights.label,
                    style: theme.textTheme.titleMedium?.copyWith(
                      fontSize: 19,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
        const Divider(height: 1),
        Flexible(
          child: _RoleScrollView(
            padding: const EdgeInsets.fromLTRB(22, 0, 22, 20),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (!current && rights.level == adminPowerLevel)
                  Padding(
                    padding: const EdgeInsets.only(top: 12),
                    child: Text(
                      l10n.roleAdminWarning,
                      style: theme.textTheme.bodyMedium,
                    ),
                  ),
                if (rights.removed.isNotEmpty)
                  group(
                    'removed',
                    l10n.roleRevokes,
                    rights.removed,
                    Icons.remove,
                    colors.error,
                  ),
                if (rights.added.isNotEmpty)
                  group(
                    'added',
                    l10n.roleGrants,
                    rights.added,
                    Icons.add,
                    colors.primary,
                  ),
                if (rights.kept.isNotEmpty)
                  group(
                    'kept',
                    current ? l10n.roleAvailable : l10n.roleKept,
                    rights.kept,
                    Icons.done,
                    colors.onSurfaceVariant,
                  ),
                if (rights.kept.isEmpty && rights.added.isEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 12),
                    child: Text(l10n.roleNoActions),
                  ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

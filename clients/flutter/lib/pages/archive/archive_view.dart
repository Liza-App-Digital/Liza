import 'package:flutter/material.dart';

import 'package:go_router/go_router.dart';
import 'package:matrix/matrix.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/archive/archive.dart';
import 'package:liza/pages/chat_list/chat_list_item.dart';
import 'package:liza/widgets/layouts/max_width_body.dart';

class ArchiveView extends StatelessWidget {
  final ArchiveController controller;

  const ArchiveView(this.controller, {super.key});

  @override
  Widget build(BuildContext context) {
    final l10n = L10n.of(context);
    final archived = controller.personallyArchived;
    return FutureBuilder<List<Room>>(
      future: controller.leftRooms,
      builder: (BuildContext context, snapshot) {
        final loading = snapshot.connectionState != ConnectionState.done;
        final left = snapshot.hasData ? controller.archive : const <Room>[];
        return Scaffold(
          appBar: AppBar(
            leading: const Center(child: BackButton()),
            title: Text(l10n.archive),
            actions: [
              if (left.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.all(8.0),
                  child: TextButton.icon(
                    onPressed: controller.forgetAllAction,
                    label: Text(l10n.clearArchive),
                    icon: const Icon(Icons.cleaning_services_outlined),
                  ),
                ),
            ],
          ),
          body: MaxWidthBody(
            withScrolling: false,
            child: Builder(
              builder: (context) {
                if (!loading &&
                    !snapshot.hasError &&
                    archived.isEmpty &&
                    left.isEmpty) {
                  return const Center(
                    key: ValueKey('archive-empty'),
                    child: Icon(Icons.archive_outlined, size: 80),
                  );
                }
                return ListView(
                  children: [
                    if (archived.isNotEmpty) ...[
                      _SectionHeader(l10n.archivedChatsSection),
                      for (final room in archived)
                        ChatListItem(
                          room,
                          key: ValueKey('archived-${room.id}'),
                          onTap: () => context.go('/rooms/${room.id}'),
                          onLongPress: (_) => controller.archivedRoomMenu(room),
                        ),
                    ],
                    if (left.isNotEmpty || loading || snapshot.hasError)
                      _SectionHeader(l10n.leftChatsSection),
                    if (loading)
                      ListTile(
                        key: const ValueKey('archive-left-loading'),
                        leading: const SizedBox.square(
                          dimension: 24,
                          child: CircularProgressIndicator.adaptive(
                            strokeWidth: 2,
                          ),
                        ),
                        title: Text(l10n.leftChatsLoading),
                      )
                    else if (snapshot.hasError)
                      ListTile(
                        key: const ValueKey('archive-left-error'),
                        leading: const Icon(Icons.error_outline),
                        title: Text(l10n.leftChatsLoadFailed),
                        trailing: TextButton(
                          onPressed: controller.retryLeftRooms,
                          child: Text(l10n.retry),
                        ),
                      )
                    else
                      for (final room in left)
                        ChatListItem(
                          room,
                          key: ValueKey('left-${room.id}'),
                          onForget: () => controller.forgetRoomAction(room),
                          onTap: () => context.go('/rooms/archive/${room.id}'),
                        ),
                  ],
                );
              },
            ),
          ),
        );
      },
    );
  }
}

class _SectionHeader extends StatelessWidget {
  final String text;
  const _SectionHeader(this.text);

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 4),
      child: Text(
        text,
        style: theme.textTheme.labelLarge?.copyWith(
          color: theme.colorScheme.primary,
        ),
      ),
    );
  }
}

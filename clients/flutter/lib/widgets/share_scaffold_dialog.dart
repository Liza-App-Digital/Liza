import 'dart:async';

import 'package:flutter/material.dart';

import 'package:cross_file/cross_file.dart';
import 'package:go_router/go_router.dart';
import 'package:matrix/matrix.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat/attachment_composer.dart';
import 'package:liza/pages/chat/send_file_dialog.dart';
import 'package:liza/utils/chat_topology.dart';
import 'package:liza/utils/matrix_sdk_extensions/matrix_locals.dart';
import 'package:liza/utils/miniapp_room.dart';
import 'package:liza/utils/other_party_can_receive.dart';
import 'package:liza/utils/size_string.dart';
import 'package:liza/widgets/avatar.dart';
import 'package:liza/widgets/matrix.dart';

abstract class ShareItem {}

class TextShareItem extends ShareItem {
  final String value;
  TextShareItem(this.value);
}

class ContentShareItem extends ShareItem {
  final Map<String, Object?> value;
  ContentShareItem(this.value);
}

class FileShareItem extends ShareItem {
  final XFile value;
  FileShareItem(this.value);
}

/// Подпись к пересылаемым извне файлам (прокидывается в `SendFileDialog`).
class CaptionShareItem extends ShareItem {
  final String value;
  CaptionShareItem(this.value);
}

/// Подтверждённый пакет отправки из `ShareScaffoldDialog`: чат открывается
/// сразу и отправляет содержимое один раз без промежуточного окна
/// «Проверить и отправить».
class ConfirmedShareSubmission extends ShareItem {
  final List<XFile> files;
  final List<String> texts;
  final List<Map<String, Object?>> contents;
  final String caption;
  final bool compress;
  final bool groupMedia;

  ConfirmedShareSubmission({
    required this.files,
    required this.texts,
    required this.contents,
    required this.caption,
    required this.compress,
    this.groupMedia = true,
  });
}

/// Собирает доступные для отправки чаты: отфильтровывает пространства,
/// скрытые чаты, каналы без права писать, удалённых ботов и недоступных
/// собеседников; сортирует по последней активности и закрепляет живой DM
/// ассистента Лизы на индексе 0 (`RL-liza-assistant-pinned-first`).
List<Room> collectShareTargetRooms(Client client, {required String lizaMxid}) {
  final rooms = client.rooms
      .where(
        (room) =>
            room.canSendDefaultMessages &&
            !room.isSpace &&
            !room.isHiddenChat &&
            room.membership == Membership.join &&
            !isDeletedBotDm(room) &&
            room.otherPartyCanReceiveMessages,
      )
      .toList();

  rooms.sort((a, b) {
    final tsA = a.lastEvent?.originServerTs.millisecondsSinceEpoch ?? 0;
    final tsB = b.lastEvent?.originServerTs.millisecondsSinceEpoch ?? 0;
    return tsB.compareTo(tsA);
  });

  final lizaIdx = rooms.indexWhere((r) => isLizaAssistantRoom(r, lizaMxid));
  if (lizaIdx > 0) {
    rooms.insert(0, rooms.removeAt(lizaIdx));
  }
  return rooms;
}

String _normalizeDisplayName(String name) => name.trim().toLowerCase();

String? _mxidLocalpartHandle(String? mxid) {
  if (mxid == null || mxid.isEmpty) return null;
  final colon = mxid.indexOf(':');
  if (colon <= 1) return mxid;
  return mxid.substring(0, colon);
}

/// Вычисляет различающий идентификатор комнаты (для тёзок и DM-подзаголовков).
String? roomDisambiguationId(Room room, {bool preferFullMxid = false}) {
  final dmId = room.directChatMatrixID;
  if (dmId != null && dmId.isNotEmpty) {
    if (preferFullMxid) return dmId;
    return _mxidLocalpartHandle(dmId) ?? dmId;
  }
  if (room.canonicalAlias.isNotEmpty) return room.canonicalAlias;
  return room.id;
}

/// Множество нормализованных отображаемых имён, встречающихся более одного раза.
Set<String> duplicateRoomDisplayNames(
  Iterable<Room> rooms,
  MatrixLocals locals,
) {
  final counts = <String, int>{};
  for (final room in rooms) {
    final key = _normalizeDisplayName(room.getLocalizedDisplayname(locals));
    if (key.isEmpty) continue;
    counts[key] = (counts[key] ?? 0) + 1;
  }
  return {
    for (final entry in counts.entries)
      if (entry.value > 1) entry.key,
  };
}

/// Множество localpart-хэндлов DM, встречающихся более одного раза на разных
/// серверах — для них показываем полный Matrix ID.
Set<String> duplicateDmLocalparts(Iterable<Room> rooms) {
  final counts = <String, int>{};
  for (final room in rooms) {
    final handle = _mxidLocalpartHandle(room.directChatMatrixID)?.toLowerCase();
    if (handle == null) continue;
    counts[handle] = (counts[handle] ?? 0) + 1;
  }
  return {
    for (final entry in counts.entries)
      if (entry.value > 1) entry.key,
  };
}

/// Одношаговый пикер чата-получателя («Выбрать чат») для пересылки сообщений
/// и входящего «Поделиться».
///
/// Промежуточный шаг «Проверить и отправить» намеренно убран: при пересылке
/// выбор чата сразу отправляет сообщение и открывает чат (без зацикливания на
/// кнопке «Назад»), а при передаче файлов сразу открывает выбранный чат с
/// единым окном `SendFileDialog` (мозаика, подпись, сжатие, удаление, добор).
class ShareScaffoldDialog extends StatefulWidget {
  final List<ShareItem> items;
  final String? initialCaption;
  final bool initialCompress;

  /// Перехват отправки (для виджет-тестов и кастомных хостов).
  @visibleForTesting
  final Future<void> Function(Room room, ConfirmedShareSubmission submission)?
  onSubmit;

  const ShareScaffoldDialog({
    required this.items,
    this.initialCaption,
    this.initialCompress = true,
    this.onSubmit,
    super.key,
  });

  @override
  State<ShareScaffoldDialog> createState() => _ShareScaffoldDialogState();
}

class _ShareScaffoldDialogState extends State<ShareScaffoldDialog> {
  final TextEditingController _filterController = TextEditingController();

  late final List<XFile> _files;
  late final List<String> _texts;
  late final List<Map<String, Object?>> _contents;
  late final String _initialCaption;
  bool _sending = false;

  final Map<XFile, Future<int>> _fileSizes = Map.identity();
  Future<String>? _combinedSizeFuture;

  bool get _hasSendableContent =>
      _files.isNotEmpty || _texts.isNotEmpty || _contents.isNotEmpty;

  Future<int> _fileSizeOf(XFile file) =>
      _fileSizes.putIfAbsent(file, file.length);

  @override
  void initState() {
    super.initState();
    _files = widget.items
        .whereType<FileShareItem>()
        .map((e) => e.value)
        .toList();
    _texts = widget.items
        .whereType<TextShareItem>()
        .map((e) => e.value)
        .toList();
    _contents = widget.items
        .whereType<ContentShareItem>()
        .map((e) => e.value)
        .toList();
    _initialCaption = widget.initialCaption?.trim() ?? '';
    _refreshCombinedSize();
  }

  @override
  void dispose() {
    _filterController.dispose();
    super.dispose();
  }

  void _refreshCombinedSize() {
    if (_files.isEmpty) {
      _combinedSizeFuture = Future.value('');
      return;
    }
    _combinedSizeFuture = Future.wait(_files.map(_fileSizeOf)).then(
      (lengths) =>
          lengths.fold<double>(0, (p, length) => p + length).sizeString,
    );
  }

  void _closeDialog() {
    if (_sending) return;
    Navigator.of(context).maybePop();
  }

  Future<void> _selectRoom(Room room) async {
    if (_sending || !_hasSendableContent) return;
    setState(() => _sending = true);

    final submission = ConfirmedShareSubmission(
      files: List<XFile>.from(_files),
      texts: List<String>.from(_texts),
      contents: List<Map<String, Object?>>.from(_contents),
      caption: _initialCaption,
      compress: widget.initialCompress,
    );

    try {
      if (widget.onSubmit != null) {
        await widget.onSubmit!(room, submission);
        if (mounted && Navigator.of(context).canPop()) {
          Navigator.of(context).pop();
        }
        return;
      }

      final router = GoRouter.maybeOf(context);
      if (router != null) {
        while (context.canPop()) {
          context.pop();
        }
        // Файлы (из системного «Поделиться» или логов) открывают единый
        // SendFileDialog прямо в выбранном чате — без второго дублирующего
        // экрана предпросмотра. Пересылка сообщений и текста уходит сразу.
        final extra = _files.isNotEmpty
            ? <ShareItem>[
                ..._files.map(FileShareItem.new),
                ..._texts.map(TextShareItem.new),
                ..._contents.map(ContentShareItem.new),
                if (_initialCaption.isNotEmpty)
                  CaptionShareItem(_initialCaption),
              ]
            : <ShareItem>[submission];
        router.go('/rooms/${room.id}', extra: extra);
        return;
      }

      // Автономный режим (вне GoRouter, например, в виджет-тестах): отправляем
      // напрямую в выбранный чат один раз.
      final scaffoldMessenger = ScaffoldMessenger.maybeOf(context);
      final toastOverlay = Overlay.maybeOf(context, rootOverlay: true);
      final l10n = L10n.of(context);
      final theme = Theme.of(context);
      for (final text in submission.texts) {
        await room.sendTextEvent(text);
      }
      for (final content in submission.contents) {
        await room.sendEvent(content);
      }
      if (submission.files.isNotEmpty && scaffoldMessenger != null) {
        if (mounted && Navigator.of(context).canPop()) {
          Navigator.of(context).pop();
        }
        await executeAttachmentSend(
          room: room,
          files: submission.files,
          compress: submission.compress,
          groupMedia: submission.groupMedia,
          captionText: submission.caption,
          scaffoldMessenger: scaffoldMessenger,
          overlay: toastOverlay,
          l10n: l10n,
          theme: theme,
        );
        return;
      }
      if (submission.files.isEmpty && submission.caption.isNotEmpty) {
        await room.sendTextEvent(
          submission.caption,
          parseCommands: false,
          parseMarkdown: false,
        );
      }
      if (mounted && Navigator.of(context).canPop()) {
        Navigator.of(context).pop();
      }
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final client = Matrix.of(context).client;
    final theme = Theme.of(context);
    final l10n = L10n.of(context);
    final locals = MatrixLocals(l10n);
    final rooms = collectShareTargetRooms(
      client,
      lizaMxid: MatrixState.lizaMxid,
    );
    final duplicateNames = duplicateRoomDisplayNames(rooms, locals);
    final duplicateLocalparts = duplicateDmLocalparts(rooms);
    final filter = _filterController.text.trim().toLowerCase();

    final visibleRooms = rooms.where((room) {
      if (filter.isEmpty) return true;
      final name = room.getLocalizedDisplayname(locals).toLowerCase();
      final dmId = room.directChatMatrixID?.toLowerCase() ?? '';
      final alias = room.canonicalAlias.toLowerCase();
      final id = room.id.toLowerCase();
      return name.contains(filter) ||
          dmId.contains(filter) ||
          alias.contains(filter) ||
          id.contains(filter);
    }).toList();

    return Scaffold(
      appBar: AppBar(
        leading: Center(
          child: CloseButton(
            key: const Key('share-close-button'),
            onPressed: _sending ? null : _closeDialog,
          ),
        ),
        title: Text(l10n.shareSelectChat),
        titleTextStyle: theme.textTheme.titleMedium?.copyWith(
          fontSize: 18,
          fontWeight: FontWeight.w600,
        ),
      ),
      body: Column(
        children: [
          if (_hasSendableContent) _buildItemsSummaryBanner(theme, l10n),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
            child: TextField(
              key: const Key('share-search-field'),
              controller: _filterController,
              onChanged: (_) => setState(() {}),
              textInputAction: TextInputAction.search,
              decoration: InputDecoration(
                filled: true,
                fillColor: theme.colorScheme.surfaceContainerHighest.withAlpha(
                  150,
                ),
                border: OutlineInputBorder(
                  borderSide: BorderSide.none,
                  borderRadius: BorderRadius.circular(14),
                ),
                isDense: true,
                contentPadding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 11,
                ),
                hintText: l10n.shareSearchChatsHint,
                hintStyle: TextStyle(
                  color: theme.colorScheme.onSurfaceVariant,
                  fontWeight: FontWeight.normal,
                ),
                prefixIcon: Icon(
                  Icons.search_outlined,
                  color: theme.colorScheme.onSurfaceVariant,
                ),
                suffixIcon: filter.isEmpty
                    ? null
                    : IconButton(
                        onPressed: () {
                          _filterController.clear();
                          setState(() {});
                        },
                        icon: Icon(
                          Icons.close_rounded,
                          size: 18,
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
              ),
            ),
          ),
          if (visibleRooms.isNotEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 4, 16, 4),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  filter.isEmpty
                      ? l10n.shareRecentChats
                      : l10n.shareSearchResults,
                  style: theme.textTheme.labelMedium?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ),
          Expanded(
            child: visibleRooms.isEmpty
                ? Center(
                    child: Padding(
                      padding: const EdgeInsets.all(24),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            filter.isEmpty
                                ? Icons.chat_bubble_outline_rounded
                                : Icons.search_off_rounded,
                            size: 40,
                            color: theme.colorScheme.onSurfaceVariant,
                          ),
                          const SizedBox(height: 10),
                          Text(
                            filter.isEmpty
                                ? l10n.shareNoChatsAvailable
                                : l10n.nothingFound,
                            style: theme.textTheme.bodyMedium?.copyWith(
                              color: theme.colorScheme.onSurfaceVariant,
                            ),
                            textAlign: TextAlign.center,
                          ),
                        ],
                      ),
                    ),
                  )
                : ListView.builder(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 4,
                    ),
                    itemCount: visibleRooms.length,
                    itemBuilder: (context, i) {
                      final room = visibleRooms[i];
                      final displayname = room.getLocalizedDisplayname(locals);
                      final normName = _normalizeDisplayName(displayname);
                      final isDuplicateName = duplicateNames.contains(normName);
                      final localpart = _mxidLocalpartHandle(
                        room.directChatMatrixID,
                      )?.toLowerCase();
                      final isDuplicateLocalpart =
                          localpart != null &&
                          duplicateLocalparts.contains(localpart);
                      final subtitle = _buildRoomSubtitle(
                        room: room,
                        isDuplicateName: isDuplicateName,
                        isDuplicateLocalpart: isDuplicateLocalpart,
                        l10n: l10n,
                      );

                      return Padding(
                        padding: const EdgeInsets.symmetric(vertical: 1.5),
                        child: ListTile(
                          key: ValueKey('share-room-tile-${room.id}'),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(14),
                          ),
                          leading: Avatar(
                            mxContent: room.avatar,
                            name: displayname,
                            size: Avatar.defaultSize * 0.78,
                          ),
                          title: Text(
                            displayname,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.bodyLarge?.copyWith(
                              fontWeight: FontWeight.w500,
                            ),
                          ),
                          subtitle: subtitle == null
                              ? null
                              : Text(
                                  subtitle,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: theme.textTheme.bodySmall?.copyWith(
                                    color: isDuplicateName
                                        ? theme.colorScheme.primary
                                        : theme.colorScheme.onSurfaceVariant,
                                  ),
                                ),
                          trailing: Icon(
                            Icons.chevron_right_rounded,
                            size: 20,
                            color: theme.colorScheme.onSurfaceVariant,
                          ),
                          onTap: _sending ? null : () => _selectRoom(room),
                        ),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }

  Widget _buildItemsSummaryBanner(ThemeData theme, L10n l10n) {
    final totalCount = _files.length + _texts.length + _contents.length;
    final IconData icon;
    final String title;
    if (_files.isNotEmpty) {
      final kinds = _files.map(classifyAttachmentVisual).toSet();
      if (kinds.length == 1 && kinds.single == AttachmentVisualKind.image) {
        icon = Icons.photo_library_outlined;
      } else if (kinds.length == 1 &&
          kinds.single == AttachmentVisualKind.video) {
        icon = Icons.video_library_outlined;
      } else {
        icon = Icons.attach_file_rounded;
      }
      title = _files.length == 1
          ? _files.single.name
          : l10n.shareSummaryItems(totalCount);
    } else if (_contents.isNotEmpty) {
      icon = Icons.forward_rounded;
      title = l10n.shareForwardedMessagesCount(_contents.length);
    } else {
      icon = Icons.notes_rounded;
      title = _texts.first.trim().isEmpty
          ? l10n.shareSharedTextTitle
          : _texts.first.trim();
    }

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 6, 16, 2),
      child: Container(
        key: const Key('share-items-summary'),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        decoration: BoxDecoration(
          color: theme.colorScheme.surfaceContainerLow,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
            color: theme.colorScheme.outlineVariant.withAlpha(110),
          ),
        ),
        child: Row(
          children: [
            Icon(icon, size: 18, color: theme.colorScheme.primary),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodySmall?.copyWith(
                  fontWeight: FontWeight.w500,
                ),
              ),
            ),
            if (_files.isNotEmpty)
              FutureBuilder<String>(
                future: _combinedSizeFuture,
                builder: (context, snapshot) {
                  final size = snapshot.data;
                  if (size == null || size.isEmpty) {
                    return const SizedBox.shrink();
                  }
                  return Padding(
                    padding: const EdgeInsets.only(left: 8),
                    child: Text(
                      size,
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                  );
                },
              ),
          ],
        ),
      ),
    );
  }

  String? _buildRoomSubtitle({
    required Room room,
    required bool isDuplicateName,
    required bool isDuplicateLocalpart,
    required L10n l10n,
  }) {
    final dmId = room.directChatMatrixID;
    if (dmId != null && dmId.isNotEmpty) {
      return roomDisambiguationId(room, preferFullMxid: isDuplicateLocalpart);
    }
    final countText = l10n.countParticipants(
      (room.summary.mJoinedMemberCount ?? 0) +
          (room.summary.mInvitedMemberCount ?? 0),
    );
    if (isDuplicateName) {
      final id = roomDisambiguationId(room);
      if (id != null && id.isNotEmpty) return '$countText · $id';
    }
    return countText;
  }
}

import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/material.dart';

import 'package:cross_file/cross_file.dart';
import 'package:go_router/go_router.dart';
import 'package:matrix/matrix.dart';

import 'package:liza/config/app_config.dart';
import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat/attachment_composer.dart';
import 'package:liza/pages/chat/send_file_dialog.dart';
import 'package:liza/utils/chat_topology.dart';
import 'package:liza/utils/clipboard_paste.dart';
import 'package:liza/utils/file_selector.dart';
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

/// Подтверждённый пользователем пакет отправки после Шага 2
/// (`ShareScaffoldDialog`): чат открывается сразу и отправляет вложения один
/// раз без повторного окна подтверждения.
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

enum _ShareStep { pickRecipient, reviewAndSend }

class ShareScaffoldDialog extends StatefulWidget {
  final List<ShareItem> items;
  final String? initialCaption;
  final bool initialCompress;

  /// Опциональный предвыбранный чат (используется в тестах и сценариях
  /// прямого предпросмотра Шага 2).
  final String? initialSelectedRoomId;

  /// Пикер добора изображений для плитки «+»; подменяется в тестах.
  @visibleForTesting
  final Future<List<XFile>> Function(BuildContext context, int limit)
  moreImagesPicker;

  /// Пикер добора произвольных файлов; подменяется в тестах.
  @visibleForTesting
  final Future<List<XFile>> Function(BuildContext context, int limit)
  moreFilesPicker;

  /// Перехват подтверждённой отправки (для виджет-тестов и кастомных хостов).
  @visibleForTesting
  final Future<void> Function(Room room, ConfirmedShareSubmission submission)?
  onSubmit;

  const ShareScaffoldDialog({
    required this.items,
    this.initialCaption,
    this.initialCompress = true,
    this.initialSelectedRoomId,
    this.moreImagesPicker = selectMoreImages,
    this.moreFilesPicker = selectMoreAnyFiles,
    this.onSubmit,
    super.key,
  });

  @override
  State<ShareScaffoldDialog> createState() => _ShareScaffoldDialogState();
}

class _ShareScaffoldDialogState extends State<ShareScaffoldDialog> {
  final TextEditingController _filterController = TextEditingController();
  final TextEditingController _captionController = TextEditingController();

  late _ShareStep _step;
  String? _selectedRoomId;
  late List<XFile> _files;
  late List<String> _texts;
  late List<Map<String, Object?>> _contents;
  late bool _compress;
  bool _groupMedia = true;
  late int _overflowCount;
  bool _hadInitialFiles = false;
  bool _sending = false;
  bool _addingMore = false;

  final Map<XFile, Future<Uint8List>> _previewBytes = Map.identity();
  final Map<XFile, Future<int>> _fileSizes = Map.identity();
  Future<String>? _combinedSizeFuture;

  bool get _busy => _sending || _addingMore;

  bool get _atLimit => _files.length >= AppConfig.maxAttachmentsPerSend;

  bool get _hasSendableContent =>
      _files.isNotEmpty || _texts.isNotEmpty || _contents.isNotEmpty;

  Future<Uint8List> _previewBytesOf(XFile file) =>
      _previewBytes.putIfAbsent(file, file.readAsBytes);

  Future<int> _fileSizeOf(XFile file) =>
      _fileSizes.putIfAbsent(file, file.length);

  @override
  void initState() {
    super.initState();
    final rawFiles = widget.items
        .whereType<FileShareItem>()
        .map((e) => e.value)
        .toList();
    _hadInitialFiles = rawFiles.isNotEmpty;
    if (rawFiles.length > AppConfig.maxAttachmentsPerSend) {
      _files = rawFiles.sublist(0, AppConfig.maxAttachmentsPerSend);
      _overflowCount = rawFiles.length - AppConfig.maxAttachmentsPerSend;
    } else {
      _files = rawFiles;
      _overflowCount = 0;
    }
    _texts = widget.items
        .whereType<TextShareItem>()
        .map((e) => e.value)
        .toList();
    _contents = widget.items
        .whereType<ContentShareItem>()
        .map((e) => e.value)
        .toList();
    _compress = widget.initialCompress;
    if (widget.initialCaption != null && widget.initialCaption!.isNotEmpty) {
      _captionController.text = widget.initialCaption!;
    }
    _selectedRoomId = widget.initialSelectedRoomId;
    _step = _selectedRoomId != null
        ? _ShareStep.reviewAndSend
        : _ShareStep.pickRecipient;
    _refreshCombinedSize();
  }

  @override
  void dispose() {
    _filterController.dispose();
    _captionController.dispose();
    super.dispose();
  }

  void _refreshCombinedSize() {
    final snapshot = List<XFile>.from(_files);
    if (snapshot.isEmpty) {
      _combinedSizeFuture = Future.value('');
      return;
    }
    _combinedSizeFuture = Future.wait(snapshot.map(_fileSizeOf)).then(
      (lengths) =>
          lengths.fold<double>(0, (p, length) => p + length).sizeString,
    );
  }

  void _selectRoom(Room room) {
    setState(() {
      _selectedRoomId = room.id;
      _step = _ShareStep.reviewAndSend;
    });
  }

  void _closeDialog() {
    Navigator.of(context).maybePop();
  }

  void _openRecipientPicker() {
    if (_busy) return;
    setState(() {
      _step = _ShareStep.pickRecipient;
    });
  }

  void _removeFileAt(int index) {
    if (_busy || index < 0 || index >= _files.length) return;
    setState(() {
      _files.removeAt(index);
      if (!_atLimit) _overflowCount = 0;
      _refreshCombinedSize();
    });
  }

  void _removeTextAt(int index) {
    if (_busy || index < 0 || index >= _texts.length) return;
    setState(() {
      _texts.removeAt(index);
    });
  }

  Future<void> _addMoreImages() async {
    if (_busy || _atLimit) return;
    setState(() => _addingMore = true);
    try {
      final picked = await widget.moreImagesPicker(
        context,
        AppConfig.maxAttachmentsPerSend - _files.length,
      );
      if (!mounted) return;
      if (picked.isEmpty) {
        setState(() => _addingMore = false);
        return;
      }
      await _mergeIncomingFiles(picked);
    } catch (e, s) {
      Logs().w('Share: failed to pick more images', e, s);
      if (mounted) setState(() => _addingMore = false);
    }
  }

  Future<void> _addMoreAnyFiles() async {
    if (_busy || _atLimit) return;
    setState(() => _addingMore = true);
    try {
      final picked = await widget.moreFilesPicker(
        context,
        AppConfig.maxAttachmentsPerSend - _files.length,
      );
      if (!mounted) return;
      if (picked.isEmpty) {
        setState(() => _addingMore = false);
        return;
      }
      await _mergeIncomingFiles(picked);
    } catch (e, s) {
      Logs().w('Share: failed to pick more files', e, s);
      if (mounted) setState(() => _addingMore = false);
    }
  }

  Future<void> _mergeIncomingFiles(List<XFile> incoming) async {
    final merged = await accumulate(_files, incoming);
    if (!mounted) return;
    setState(() {
      if (merged.length > AppConfig.maxAttachmentsPerSend) {
        _files = merged.sublist(0, AppConfig.maxAttachmentsPerSend);
        _overflowCount = merged.length - AppConfig.maxAttachmentsPerSend;
      } else {
        _files = merged;
        _overflowCount = 0;
      }
      _addingMore = false;
      _refreshCombinedSize();
    });
  }

  Future<void> _submit(Room room) async {
    if (_busy || !_hasSendableContent) return;
    setState(() => _sending = true);

    final submission = ConfirmedShareSubmission(
      files: List<XFile>.from(_files),
      texts: List<String>.from(_texts),
      contents: List<Map<String, Object?>>.from(_contents),
      caption: _captionController.text.trim(),
      compress: _compress,
      groupMedia: _groupMedia,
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
        router.go('/rooms/${room.id}', extra: <ShareItem>[submission]);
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
    final l10n = L10n.of(context);
    final locals = MatrixLocals(l10n);
    final rooms = collectShareTargetRooms(
      client,
      lizaMxid: MatrixState.lizaMxid,
    );
    final duplicateNames = duplicateRoomDisplayNames(rooms, locals);
    final duplicateLocalparts = duplicateDmLocalparts(rooms);

    final selectedRoom = _selectedRoomId == null
        ? null
        : rooms.where((r) => r.id == _selectedRoomId).firstOrNull;

    if (_step == _ShareStep.reviewAndSend && selectedRoom != null) {
      return _buildReviewStep(
        context: context,
        room: selectedRoom,
        locals: locals,
        duplicateNames: duplicateNames,
        duplicateLocalparts: duplicateLocalparts,
      );
    }

    return _buildRecipientPickerStep(
      context: context,
      rooms: rooms,
      selectedRoom: selectedRoom,
      locals: locals,
      duplicateNames: duplicateNames,
      duplicateLocalparts: duplicateLocalparts,
    );
  }

  Widget _buildRecipientPickerStep({
    required BuildContext context,
    required List<Room> rooms,
    required Room? selectedRoom,
    required MatrixLocals locals,
    required Set<String> duplicateNames,
    required Set<String> duplicateLocalparts,
  }) {
    final theme = Theme.of(context);
    final l10n = L10n.of(context);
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
        leading: selectedRoom != null
            ? BackButton(
                onPressed: () =>
                    setState(() => _step = _ShareStep.reviewAndSend),
              )
            : Center(child: CloseButton(onPressed: _closeDialog)),
        title: Text(l10n.shareSelectChat),
        titleTextStyle: theme.textTheme.titleMedium?.copyWith(
          fontSize: 18,
          fontWeight: FontWeight.w600,
        ),
        actions: [
          if (selectedRoom != null) CloseButton(onPressed: _closeDialog),
        ],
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
                      final isSelected = room.id == _selectedRoomId;

                      return Padding(
                        padding: const EdgeInsets.symmetric(vertical: 1.5),
                        child: ListTile(
                          key: ValueKey('share-room-tile-${room.id}'),
                          selected: isSelected,
                          selectedTileColor: theme.colorScheme.primaryContainer
                              .withAlpha(110),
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
                            isSelected
                                ? Icons.check_circle_rounded
                                : Icons.chevron_right_rounded,
                            size: 20,
                            color: isSelected
                                ? theme.colorScheme.primary
                                : theme.colorScheme.onSurfaceVariant,
                          ),
                          onTap: () => _selectRoom(room),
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

  Widget _buildReviewStep({
    required BuildContext context,
    required Room room,
    required MatrixLocals locals,
    required Set<String> duplicateNames,
    required Set<String> duplicateLocalparts,
  }) {
    final theme = Theme.of(context);
    final l10n = L10n.of(context);
    final mediaQuery = MediaQuery.of(context);
    final availableHeight =
        mediaQuery.size.height - mediaQuery.viewInsets.bottom;
    final compact = availableHeight < 440;

    final recipientName = room.getLocalizedDisplayname(locals);
    final normName = _normalizeDisplayName(recipientName);
    final isDuplicateName = duplicateNames.contains(normName);
    final localpart = _mxidLocalpartHandle(
      room.directChatMatrixID,
    )?.toLowerCase();
    final isDuplicateLocalpart =
        localpart != null && duplicateLocalparts.contains(localpart);
    final disambiguation = isDuplicateName
        ? roomDisambiguationId(room, preferFullMxid: isDuplicateLocalpart)
        : null;

    final previewHeight = math.max(
      64.0,
      math.min(compact ? 84.0 : 184.0, availableHeight - 280.0),
    );
    final allImages =
        _files.isNotEmpty &&
        _files.every(
          (f) => classifyAttachmentVisual(f) == AttachmentVisualKind.image,
        );
    final canSend = _hasSendableContent && !_busy;

    return PopScope(
      canPop: !_busy,
      child: Scaffold(
        resizeToAvoidBottomInset: true,
        appBar: AppBar(
          toolbarHeight: compact ? 44 : 56,
          leading: BackButton(onPressed: _busy ? null : _openRecipientPicker),
          title: Text(l10n.shareReviewAndSend),
          titleTextStyle: theme.textTheme.titleMedium?.copyWith(
            fontSize: 18,
            fontWeight: FontWeight.w600,
          ),
          actions: [CloseButton(onPressed: _busy ? null : _closeDialog)],
        ),
        body: Column(
          children: [
            // Закреплённая шапка «Кому»: остаётся видимой при открытой
            // клавиатуре и при прокрутке длинного списка файлов.
            Padding(
              padding: EdgeInsets.fromLTRB(
                16,
                compact ? 4 : 8,
                16,
                compact ? 6 : 10,
              ),
              child: Container(
                key: const Key('share-recipient-card'),
                padding: EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: compact ? 6 : 10,
                ),
                decoration: BoxDecoration(
                  color: theme.colorScheme.surfaceContainerLow,
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(
                    color: theme.colorScheme.outlineVariant.withAlpha(130),
                  ),
                ),
                child: Row(
                  children: [
                    Avatar(
                      mxContent: room.avatar,
                      name: recipientName,
                      size: compact ? 32 : 38,
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            l10n.shareRecipientLabel,
                            style: theme.textTheme.labelSmall?.copyWith(
                              color: theme.colorScheme.onSurfaceVariant,
                            ),
                          ),
                          Text(
                            recipientName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.titleSmall?.copyWith(
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          if (disambiguation != null)
                            Text(
                              disambiguation,
                              key: const Key('share-recipient-disambiguation'),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.labelSmall?.copyWith(
                                color: theme.colorScheme.primary,
                              ),
                            ),
                        ],
                      ),
                    ),
                    TextButton(
                      key: const Key('share-change-recipient'),
                      onPressed: _busy ? null : _openRecipientPicker,
                      style: TextButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(horizontal: 10),
                      ),
                      child: Text(l10n.shareChangeRecipient),
                    ),
                  ],
                ),
              ),
            ),
            // Средняя прокручиваемая зона с вложениями/пересылкой.
            Expanded(
              child: FutureBuilder<String>(
                future: _combinedSizeFuture,
                builder: (context, snapshot) {
                  return SingleChildScrollView(
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        if (_files.isNotEmpty || _hadInitialFiles)
                          AttachmentComposer(
                            files: _files,
                            previewBytesOf: _previewBytesOf,
                            fileSizeOf: _fileSizeOf,
                            busy: _busy,
                            compress: _compress,
                            groupMedia: _groupMedia,
                            overflowCount: _overflowCount,
                            previewHeight: previewHeight,
                            compact: compact,
                            combinedSizeText: snapshot.data,
                            onRemoveFile: _removeFileAt,
                            onAddMoreImages: allImages ? _addMoreImages : null,
                            onAddMoreFiles: _addMoreAnyFiles,
                            onCompressChanged: (value) =>
                                setState(() => _compress = value),
                            onGroupMediaChanged: (value) =>
                                setState(() => _groupMedia = value),
                          ),
                        if (_texts.isNotEmpty)
                          _buildTextItemsPreview(theme, l10n),
                        if (_contents.isNotEmpty)
                          _buildForwardedContentPreview(theme, l10n),
                        if (!_hadInitialFiles && !_hasSendableContent)
                          AttachmentComposer(
                            files: const [],
                            previewBytesOf: _previewBytesOf,
                            fileSizeOf: _fileSizeOf,
                            busy: _busy,
                            compress: _compress,
                            overflowCount: 0,
                            previewHeight: previewHeight,
                            compact: compact,
                            onAddMoreFiles: _addMoreAnyFiles,
                          ),
                      ],
                    ),
                  );
                },
              ),
            ),
            // Нижняя закреплённая зона: подпись и кнопки Отменить / Отправить.
            const Divider(height: 1),
            SafeArea(
              top: false,
              child: Padding(
                padding: EdgeInsets.fromLTRB(
                  16,
                  compact ? 6 : 10,
                  16,
                  compact ? 6 : 12,
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (_hasSendableContent) ...[
                      TextField(
                        key: const Key('share-caption-field'),
                        controller: _captionController,
                        enabled: !_busy,
                        minLines: 1,
                        maxLines: compact ? 1 : 3,
                        textCapitalization: TextCapitalization.sentences,
                        decoration: InputDecoration(
                          filled: true,
                          fillColor: theme.colorScheme.surfaceContainerHighest
                              .withAlpha(140),
                          border: OutlineInputBorder(
                            borderSide: BorderSide.none,
                            borderRadius: BorderRadius.circular(14),
                          ),
                          isDense: true,
                          contentPadding: EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: compact ? 8 : 11,
                          ),
                          hintText: l10n.shareAddCaptionHint,
                        ),
                      ),
                      const SizedBox(height: 4),
                      CaptionLimitNote(controller: _captionController),
                      SizedBox(height: compact ? 4 : 8),
                    ],
                    Row(
                      children: [
                        TextButton(
                          key: const Key('share-cancel-button'),
                          onPressed: _busy ? null : _closeDialog,
                          child: Text(l10n.shareCancelAction),
                        ),
                        const Spacer(),
                        FilledButton.icon(
                          key: const Key('share-send-button'),
                          onPressed: canSend ? () => _submit(room) : null,
                          style: FilledButton.styleFrom(
                            padding: EdgeInsets.symmetric(
                              horizontal: 20,
                              vertical: compact ? 8 : 12,
                            ),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(
                                AppConfig.borderRadius,
                              ),
                            ),
                          ),
                          icon: _sending
                              ? const SizedBox(
                                  width: 16,
                                  height: 16,
                                  child: CircularProgressIndicator.adaptive(
                                    strokeWidth: 2,
                                  ),
                                )
                              : const Icon(Icons.send_rounded, size: 18),
                          label: Text(l10n.shareSendAction),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildTextItemsPreview(ThemeData theme, L10n l10n) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (var i = 0; i < _texts.length; i++)
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: Container(
                key: ValueKey('share-text-item-$i'),
                padding: const EdgeInsets.fromLTRB(12, 10, 6, 10),
                decoration: BoxDecoration(
                  color: theme.colorScheme.surfaceContainerLow,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(
                    color: theme.colorScheme.outlineVariant.withAlpha(120),
                  ),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(
                      Icons.notes_rounded,
                      size: 18,
                      color: theme.colorScheme.primary,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            l10n.shareSharedTextTitle,
                            style: theme.textTheme.labelSmall?.copyWith(
                              color: theme.colorScheme.onSurfaceVariant,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            _texts[i],
                            maxLines: 4,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.bodyMedium,
                          ),
                        ],
                      ),
                    ),
                    IconButton(
                      key: ValueKey('remove-text-$i'),
                      tooltip: l10n.removeAttachmentTooltip,
                      visualDensity: VisualDensity.compact,
                      constraints: const BoxConstraints(
                        minWidth: 32,
                        minHeight: 32,
                      ),
                      padding: EdgeInsets.zero,
                      onPressed: _busy ? null : () => _removeTextAt(i),
                      icon: Icon(
                        Icons.close_rounded,
                        size: 18,
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildForwardedContentPreview(ThemeData theme, L10n l10n) {
    final firstBody = _contents.first['body'];
    final snippet = firstBody is String ? firstBody.trim() : '';

    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Container(
        key: const Key('share-forwarded-preview'),
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: theme.colorScheme.surfaceContainerLow,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
            color: theme.colorScheme.outlineVariant.withAlpha(120),
          ),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(
              Icons.forward_rounded,
              size: 20,
              color: theme.colorScheme.primary,
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    l10n.shareForwardedMessagesCount(_contents.length),
                    style: theme.textTheme.labelMedium?.copyWith(
                      fontWeight: FontWeight.w600,
                      color: theme.colorScheme.primary,
                    ),
                  ),
                  if (snippet.isNotEmpty) ...[
                    const SizedBox(height: 2),
                    Text(
                      snippet,
                      maxLines: 3,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodyMedium,
                    ),
                  ],
                ],
              ),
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

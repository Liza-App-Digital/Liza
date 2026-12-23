import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/material.dart';

import 'package:cross_file/cross_file.dart';

import 'package:liza/config/app_config.dart';
import 'package:liza/l10n/l10n.dart';
import 'package:liza/utils/animated_gif.dart';
import 'package:liza/utils/size_string.dart';
import 'package:liza/utils/xfile_mime.dart';

/// Тип вложения для визуальной группировки в композере отправки.
enum AttachmentVisualKind { image, video, audio, document }

AttachmentVisualKind classifyAttachmentVisual(XFile file) {
  final mime = resolveXFileMime(file);
  if (mime != null) {
    if (mime.startsWith('image/')) return AttachmentVisualKind.image;
    if (mime.startsWith('video/')) return AttachmentVisualKind.video;
    if (mime.startsWith('audio/')) return AttachmentVisualKind.audio;
  }
  return AttachmentVisualKind.document;
}

/// Можно ли сжать хотя бы один файл набора (фото или видео, кроме чистых GIF).
bool hasCompressibleMedia(List<XFile> files) => files.any((f) {
  final kind = classifyAttachmentVisual(f);
  if (kind == AttachmentVisualKind.video) return true;
  if (kind == AttachmentVisualKind.image && !isGifXFile(f)) return true;
  return false;
});

/// Короткий бейдж расширения файла (например, `PDF`, `DOCX`, `MP3`, `FILE`).
String fileExtensionBadge(XFile file) {
  final name = file.name.trim();
  final dot = name.lastIndexOf('.');
  if (dot > 0 && dot < name.length - 1) {
    final ext = name.substring(dot + 1).toUpperCase();
    if (ext.length <= 5 && RegExp(r'^[A-Z0-9]+$').hasMatch(ext)) {
      return ext;
    }
  }
  final mime = resolveXFileMime(file);
  if (mime != null) {
    if (mime.startsWith('audio/')) return 'AUDIO';
    if (mime.startsWith('video/')) return 'VIDEO';
    if (mime.startsWith('image/')) return 'IMG';
  }
  return 'FILE';
}

({Color accent, IconData icon}) attachmentBadgeStyle(
  XFile file,
  ColorScheme scheme,
) {
  final kind = classifyAttachmentVisual(file);
  final ext = fileExtensionBadge(file);
  if (kind == AttachmentVisualKind.audio) {
    return (accent: const Color(0xFF00897B), icon: Icons.audio_file_outlined);
  }
  if (kind == AttachmentVisualKind.video) {
    return (accent: const Color(0xFF3949AB), icon: Icons.videocam_outlined);
  }
  if (ext == 'PDF') {
    return (
      accent: const Color(0xFFD32F2F),
      icon: Icons.picture_as_pdf_outlined,
    );
  }
  if (const {'DOC', 'DOCX', 'RTF', 'ODT', 'PAGES'}.contains(ext)) {
    return (accent: const Color(0xFF1976D2), icon: Icons.description_outlined);
  }
  if (const {'XLS', 'XLSX', 'CSV', 'ODS', 'NUMBERS'}.contains(ext)) {
    return (accent: const Color(0xFF2E7D32), icon: Icons.table_chart_outlined);
  }
  if (const {'PPT', 'PPTX', 'KEY', 'ODP'}.contains(ext)) {
    return (accent: const Color(0xFFE65100), icon: Icons.slideshow_outlined);
  }
  if (const {'ZIP', 'RAR', '7Z', 'TAR', 'GZ', 'TGZ'}.contains(ext)) {
    return (accent: const Color(0xFF6D4C41), icon: Icons.folder_zip_outlined);
  }
  if (const {'TXT', 'MD', 'JSON', 'YAML', 'XML', 'LOG'}.contains(ext)) {
    return (accent: const Color(0xFF00838F), icon: Icons.article_outlined);
  }
  return (accent: scheme.primary, icon: Icons.insert_drive_file_outlined);
}

/// Заголовок окна отправки с корректным русским/английским склонением.
String attachmentDialogTitle(L10n l10n, List<XFile> files) {
  if (files.isEmpty) return l10n.sendFile;
  final kinds = files.map(classifyAttachmentVisual).toSet();
  final unique = kinds.length == 1 ? kinds.single : null;
  if (unique == AttachmentVisualKind.image) {
    return files.length == 1 ? l10n.sendImage : l10n.sendImages(files.length);
  }
  if (unique == AttachmentVisualKind.video) {
    return files.length == 1
        ? l10n.sendVideo
        : l10n.sendVideosCount(files.length);
  }
  if (unique == AttachmentVisualKind.audio) {
    return files.length == 1
        ? l10n.sendAudio
        : l10n.sendFilesCount(files.length);
  }
  if (unique == AttachmentVisualKind.document) {
    return files.length == 1
        ? l10n.sendFile
        : l10n.sendFilesCount(files.length);
  }
  return l10n.sendAttachmentsCount(files.length);
}

/// Разбивает список индексов медиа на строки мозаики:
/// 1 → [1], 2 → [2], 3 → [1, 2], 4 → [2, 2], 5 → [2, 3], 6+ → ряды по 3.
List<List<int>> buildMosaicRows(List<int> indices) {
  final n = indices.length;
  if (n == 0) return const [];
  if (n == 1) return [indices];
  if (n == 2) return [indices];
  if (n == 3) {
    return [
      [indices[0]],
      [indices[1], indices[2]],
    ];
  }
  if (n == 4) {
    return [
      [indices[0], indices[1]],
      [indices[2], indices[3]],
    ];
  }
  if (n == 5) {
    return [
      [indices[0], indices[1]],
      [indices[2], indices[3], indices[4]],
    ];
  }
  final rows = <List<int>>[];
  for (var i = 0; i < n; i += 3) {
    rows.add(indices.sublist(i, math.min(i + 3, n)));
  }
  return rows;
}

/// Единый композер вложений для `SendFileDialog` и Шага 2 `ShareScaffoldDialog`.
///
/// Поддерживает любые типы файлов и их комбинации:
/// - фото и видео: наглядная адаптивная мозаика (1 — на всю ширину, 2 — в ряд,
///   3 — крупное сверху + два снизу, 4 — 2×2, 5 — 2+3, 6+ — вертикально
///   прокручиваемая сетка по 3) с крестиком `×` на каждом превью;
/// - документы, аудио, архивы и смешанные файлы: прокручиваемые карточки каждого
///   файла с цветным бейджем формата, полным именем, размером и кнопкой `×`;
/// - опции «Группировать» (для 2+ фото/видео) и «Отправить как файлы» (отключает
///   сжатие, отправляет исходное качество);
/// - всегда видимая строка «+ Добавить» (до `AppConfig.maxAttachmentsPerSend`)
///   со счётчиком и общим размером без создания второго окна.
class AttachmentComposer extends StatelessWidget {
  const AttachmentComposer({
    required this.files,
    required this.previewBytesOf,
    required this.fileSizeOf,
    required this.busy,
    required this.compress,
    required this.overflowCount,
    required this.previewHeight,
    required this.compact,
    this.groupMedia = true,
    this.scrollToEndOnOpen = false,
    this.onRemoveFile,
    this.onAddMoreImages,
    this.onAddMoreFiles,
    this.onCompressChanged,
    this.onGroupMediaChanged,
    this.desktopVideoTileBuilder,
    this.combinedSizeText,
    super.key,
  });

  final List<XFile> files;
  final Future<Uint8List> Function(XFile file) previewBytesOf;
  final Future<int> Function(XFile file) fileSizeOf;
  final bool busy;
  final bool compress;
  final bool groupMedia;
  final int overflowCount;
  final double previewHeight;
  final bool compact;
  final bool scrollToEndOnOpen;
  final ValueChanged<int>? onRemoveFile;
  final VoidCallback? onAddMoreImages;
  final VoidCallback? onAddMoreFiles;
  final ValueChanged<bool>? onCompressChanged;
  final ValueChanged<bool>? onGroupMediaChanged;
  final Widget Function(XFile file, double width, double height)?
  desktopVideoTileBuilder;
  final String? combinedSizeText;

  bool get _atLimit => files.length >= AppConfig.maxAttachmentsPerSend;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final l10n = L10n.of(context);

    if (files.isEmpty) {
      return _EmptyAttachmentsCard(
        busy: busy,
        onAddFiles: onAddMoreFiles ?? onAddMoreImages,
      );
    }

    final kinds = [for (final f in files) classifyAttachmentVisual(f)];
    final allImages = kinds.every((k) => k == AttachmentVisualKind.image);
    final mediaIndices = <int>[];
    final nonMediaIndices = <int>[];
    for (var i = 0; i < files.length; i++) {
      if (kinds[i] == AttachmentVisualKind.image ||
          kinds[i] == AttachmentVisualKind.video) {
        mediaIndices.add(i);
      } else {
        nonMediaIndices.add(i);
      }
    }

    final showGroupToggle =
        onGroupMediaChanged != null && mediaIndices.length >= 2;
    final showCompressToggle =
        onCompressChanged != null && hasCompressibleMedia(files);
    final addMoreCallback = allImages
        ? (onAddMoreImages ?? onAddMoreFiles)
        : (onAddMoreFiles ?? onAddMoreImages);
    final addMoreKey = allImages && onAddMoreImages != null
        ? const Key('add-more-tile')
        : const Key('add-more-files-button');

    final listMaxHeight = compact
        ? 82.0
        : (mediaIndices.isNotEmpty ? 148.0 : 254.0);

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (mediaIndices.isNotEmpty)
          Padding(
            padding: EdgeInsets.only(bottom: compact ? 4.0 : 10.0),
            child: _buildMediaMosaic(
              context: context,
              theme: theme,
              mediaIndices: mediaIndices,
              kinds: kinds,
              hasDocumentsBelow: nonMediaIndices.isNotEmpty,
            ),
          ),
        if (nonMediaIndices.isNotEmpty)
          Padding(
            padding: EdgeInsets.only(bottom: compact ? 6.0 : 10.0),
            child: ConstrainedBox(
              constraints: BoxConstraints(maxHeight: listMaxHeight),
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (var pos = 0; pos < nonMediaIndices.length; pos++) ...[
                      if (pos > 0) const SizedBox(height: 6),
                      _fileCard(context, theme, nonMediaIndices[pos]),
                    ],
                  ],
                ),
              ),
            ),
          ),
        if (showGroupToggle || showCompressToggle)
          Padding(
            padding: EdgeInsets.only(bottom: compact ? 3.0 : 8.0),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (showGroupToggle)
                  _OptionCheckboxRow(
                    rowKey: const Key('group-media-toggle'),
                    value: groupMedia,
                    title: l10n.groupMediaOption,
                    compact: compact,
                    busy: busy,
                    onChanged: onGroupMediaChanged!,
                  ),
                if (showGroupToggle && showCompressToggle)
                  SizedBox(height: compact ? 2 : 4),
                if (showCompressToggle)
                  _OptionCheckboxRow(
                    rowKey: const Key('compress-media-toggle'),
                    value: !compress,
                    title: l10n.sendAsFilesOption,
                    subtitle: !compact && !compress
                        ? l10n.compressMediaHintOff
                        : null,
                    compact: compact,
                    busy: busy,
                    onChanged: (sendAsFiles) =>
                        onCompressChanged!(!sendAsFiles),
                  ),
              ],
            ),
          ),
        if (addMoreCallback != null)
          Padding(
            padding: EdgeInsets.only(bottom: compact ? 3.0 : 8.0),
            child: _AddMoreFilesBar(
              buttonKey: addMoreKey,
              label: l10n.addMoreAction,
              tooltip: allImages ? l10n.addMoreImages : l10n.addMoreFiles,
              count: files.length,
              combinedSizeText: combinedSizeText,
              enabled: !busy && !_atLimit,
              compact: compact,
              onTap: addMoreCallback,
            ),
          ),
        if (_atLimit)
          Padding(
            key: const Key('attach-limit-note'),
            padding: EdgeInsets.only(bottom: compact ? 6.0 : 10.0),
            child: Text(
              [
                l10n.attachLimitReached(AppConfig.maxAttachmentsPerSend),
                if (overflowCount > 0) l10n.attachLimitDropped(overflowCount),
              ].join(' '),
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ),
      ],
    );
  }

  Widget _buildMediaMosaic({
    required BuildContext context,
    required ThemeData theme,
    required List<int> mediaIndices,
    required List<AttachmentVisualKind> kinds,
    required bool hasDocumentsBelow,
  }) {
    final rows = buildMosaicRows(mediaIndices);
    final total = mediaIndices.length;
    final budget = hasDocumentsBelow
        ? math.min(previewHeight, compact ? 92.0 : 172.0)
        : previewHeight;
    final maxMosaicHeight = compact
        ? math.min(budget, 128.0)
        : math.max(116.0, math.min(budget, hasDocumentsBelow ? 184.0 : 284.0));

    double rowHeightFor(int rowIdx, int cols) {
      if (total == 1) {
        return math.max(
          compact ? 52.0 : 120.0,
          math.min(maxMosaicHeight, hasDocumentsBelow ? 132.0 : 210.0),
        );
      }
      if (total == 2) {
        return math.max(
          compact ? 56.0 : 104.0,
          math.min(maxMosaicHeight, hasDocumentsBelow ? 116.0 : 156.0),
        );
      }
      if (total == 3) {
        final pairTotal = math.max(
          compact ? 104.0 : 186.0,
          math.min(maxMosaicHeight, hasDocumentsBelow ? 176.0 : 268.0),
        );
        return rowIdx == 0 ? pairTotal * 0.59 : pairTotal * 0.41 - 4.0;
      }
      if (total == 4) {
        return math.max(
          compact ? 52.0 : 88.0,
          math.min((maxMosaicHeight - 4.0) / 2.0, 122.0),
        );
      }
      if (total == 5) {
        final avail = math.max(compact ? 102.0 : 184.0, maxMosaicHeight - 4.0);
        return rowIdx == 0
            ? math.min(avail * 0.55, 122.0)
            : math.min(avail * 0.45, 96.0);
      }
      return compact ? 54.0 : (cols == 3 ? 90.0 : 104.0);
    }

    final mosaic = ClipRRect(
      key: const Key('media-mosaic-grid'),
      borderRadius: BorderRadius.circular(12),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (var r = 0; r < rows.length; r++) ...[
            if (r > 0) const SizedBox(height: 4),
            SizedBox(
              height: rowHeightFor(r, rows[r].length),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (var c = 0; c < rows[r].length; c++) ...[
                    if (c > 0) const SizedBox(width: 4),
                    Expanded(
                      child: IndexedSemantics(
                        index: rows[r][c],
                        child: kinds[rows[r][c]] == AttachmentVisualKind.image
                            ? _mosaicImageCell(
                                context,
                                theme,
                                rows[r][c],
                                rowHeightFor(r, rows[r].length),
                              )
                            : _mosaicVideoCell(
                                context,
                                theme,
                                rows[r][c],
                                rowHeightFor(r, rows[r].length),
                                compactCell: rows[r].length >= 3 || compact,
                              ),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ],
        ],
      ),
    );

    if (rows.length <= 2) {
      return mosaic;
    }
    return ConstrainedBox(
      constraints: BoxConstraints(maxHeight: maxMosaicHeight),
      child: SingleChildScrollView(child: mosaic),
    );
  }

  Widget _mosaicImageCell(
    BuildContext context,
    ThemeData theme,
    int index,
    double height,
  ) {
    final file = files[index];
    return Material(
      key: ValueKey('attachment-tile-$index'),
      color: theme.colorScheme.surfaceContainerHighest,
      clipBehavior: Clip.hardEdge,
      child: Stack(
        fit: StackFit.expand,
        children: [
          FutureBuilder<Uint8List>(
            future: previewBytesOf(file),
            builder: (context, snapshot) {
              final bytes = snapshot.data;
              if (snapshot.hasError) {
                return const Center(
                  child: Icon(Icons.broken_image_outlined, size: 32),
                );
              }
              if (bytes == null) {
                return const Center(
                  child: SizedBox(
                    width: 22,
                    height: 22,
                    child: CircularProgressIndicator.adaptive(strokeWidth: 2),
                  ),
                );
              }
              return Image.memory(
                bytes,
                fit: BoxFit.cover,
                gaplessPlayback: true,
                errorBuilder: (context, _, _) => const Center(
                  child: Icon(Icons.broken_image_outlined, size: 32),
                ),
              );
            },
          ),
          if (onRemoveFile != null)
            Positioned(
              top: 6,
              right: 6,
              child: _RemovePillButton(
                key: ValueKey('remove-file-$index'),
                tooltip: L10n.of(context).removeAttachmentTooltip,
                enabled: !busy,
                onTap: () => onRemoveFile!(index),
              ),
            ),
        ],
      ),
    );
  }

  Widget _mosaicVideoCell(
    BuildContext context,
    ThemeData theme,
    int index,
    double height, {
    required bool compactCell,
  }) {
    final file = files[index];
    final ext = fileExtensionBadge(file);

    return Material(
      key: ValueKey('attachment-tile-$index'),
      color: const Color(0xFF18222F),
      clipBehavior: Clip.hardEdge,
      child: Stack(
        fit: StackFit.expand,
        children: [
          if (desktopVideoTileBuilder != null)
            desktopVideoTileBuilder!(file, height * 1.4, height)
          else
            const DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  colors: [Color(0xFF1F2D3D), Color(0xFF101822)],
                ),
              ),
            ),
          if (desktopVideoTileBuilder == null)
            Center(
              child: Container(
                width: compactCell ? 32 : 42,
                height: compactCell ? 32 : 42,
                decoration: BoxDecoration(
                  color: Colors.black.withAlpha(110),
                  shape: BoxShape.circle,
                  border: Border.all(
                    color: Colors.white.withAlpha(190),
                    width: 1.5,
                  ),
                ),
                child: Icon(
                  Icons.play_arrow_rounded,
                  color: Colors.white,
                  size: compactCell ? 20 : 26,
                ),
              ),
            ),
          Positioned(
            left: 6,
            right: 6,
            bottom: 6,
            child: Row(
              children: [
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 6,
                    vertical: 2,
                  ),
                  decoration: BoxDecoration(
                    color: Colors.black.withAlpha(155),
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(
                        Icons.videocam_rounded,
                        size: 12,
                        color: Colors.white,
                      ),
                      const SizedBox(width: 4),
                      Text(
                        ext,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 10,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ],
                  ),
                ),
                if (!compactCell) ...[
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      file.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 11,
                        fontWeight: FontWeight.w500,
                        shadows: [Shadow(color: Colors.black54, blurRadius: 4)],
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
          if (onRemoveFile != null)
            Positioned(
              top: 6,
              right: 6,
              child: _RemovePillButton(
                key: ValueKey('remove-file-$index'),
                tooltip: L10n.of(context).removeAttachmentTooltip,
                enabled: !busy,
                onTap: () => onRemoveFile!(index),
              ),
            ),
        ],
      ),
    );
  }

  Widget _fileCard(BuildContext context, ThemeData theme, int index) {
    final file = files[index];
    final ext = fileExtensionBadge(file);
    final style = attachmentBadgeStyle(file, theme.colorScheme);
    final l10n = L10n.of(context);

    return Material(
      key: ValueKey('attachment-file-row-$index'),
      color: theme.colorScheme.surfaceContainerLow,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(
          color: theme.colorScheme.outlineVariant.withAlpha(120),
        ),
      ),
      child: Padding(
        padding: EdgeInsets.symmetric(
          horizontal: 10,
          vertical: compact ? 5 : 7,
        ),
        child: Row(
          children: [
            Container(
              width: compact ? 34 : 40,
              height: compact ? 34 : 40,
              decoration: BoxDecoration(
                color: style.accent.withAlpha(30),
                borderRadius: BorderRadius.circular(10),
              ),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(
                    style.icon,
                    size: compact ? 16 : 18,
                    color: style.accent,
                  ),
                  if (!compact)
                    Text(
                      ext.length > 4 ? ext.substring(0, 4) : ext,
                      style: TextStyle(
                        fontSize: 8.5,
                        fontWeight: FontWeight.w700,
                        letterSpacing: 0.2,
                        color: style.accent,
                        height: 1.0,
                      ),
                    ),
                ],
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    file.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodyMedium?.copyWith(
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                  const SizedBox(height: 1),
                  FutureBuilder<int>(
                    future: fileSizeOf(file),
                    builder: (context, snapshot) {
                      final sizeLabel = snapshot.hasData
                          ? snapshot.data!.toDouble().sizeString
                          : l10n.calculatingFileSize;
                      return Text(
                        '$sizeLabel · $ext',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      );
                    },
                  ),
                ],
              ),
            ),
            if (onRemoveFile != null)
              IconButton(
                key: ValueKey('remove-file-$index'),
                tooltip: l10n.removeAttachmentTooltip,
                visualDensity: VisualDensity.compact,
                constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
                padding: EdgeInsets.zero,
                onPressed: busy ? null : () => onRemoveFile!(index),
                icon: Icon(
                  Icons.close_rounded,
                  size: 18,
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _RemovePillButton extends StatelessWidget {
  const _RemovePillButton({
    required this.tooltip,
    required this.enabled,
    required this.onTap,
    super.key,
  });

  final String tooltip;
  final bool enabled;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tooltip,
      child: Material(
        type: MaterialType.circle,
        color: Colors.black.withAlpha(155),
        child: InkWell(
          customBorder: const CircleBorder(),
          onTap: enabled ? onTap : null,
          child: const SizedBox(
            width: 24,
            height: 24,
            child: Icon(Icons.close_rounded, size: 15, color: Colors.white),
          ),
        ),
      ),
    );
  }
}

class _OptionCheckboxRow extends StatelessWidget {
  const _OptionCheckboxRow({
    required this.rowKey,
    required this.value,
    required this.title,
    required this.compact,
    required this.busy,
    required this.onChanged,
    this.subtitle,
  });

  final Key rowKey;
  final bool value;
  final String title;
  final String? subtitle;
  final bool compact;
  final bool busy;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Material(
      key: rowKey,
      color: theme.colorScheme.surfaceContainerLow,
      borderRadius: BorderRadius.circular(10),
      clipBehavior: Clip.hardEdge,
      child: InkWell(
        onTap: busy ? null : () => onChanged(!value),
        child: Padding(
          padding: EdgeInsets.symmetric(
            horizontal: 8,
            vertical: compact ? 2 : 5,
          ),
          child: Row(
            children: [
              SizedBox(
                width: compact ? 20 : 24,
                height: compact ? 20 : 24,
                child: Checkbox(
                  value: value,
                  visualDensity: VisualDensity.compact,
                  materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  onChanged: busy
                      ? null
                      : (next) {
                          if (next != null) onChanged(next);
                        },
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall?.copyWith(
                        fontWeight: FontWeight.w500,
                        color: theme.colorScheme.onSurface,
                      ),
                    ),
                    if (subtitle != null)
                      Text(
                        subtitle!,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _AddMoreFilesBar extends StatelessWidget {
  const _AddMoreFilesBar({
    required this.buttonKey,
    required this.label,
    required this.tooltip,
    required this.count,
    required this.combinedSizeText,
    required this.enabled,
    required this.compact,
    required this.onTap,
  });

  final Key buttonKey;
  final String label;
  final String tooltip;
  final int count;
  final String? combinedSizeText;
  final bool enabled;
  final bool compact;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final counter = '$count/${AppConfig.maxAttachmentsPerSend}';
    final meta = (combinedSizeText != null && combinedSizeText!.isNotEmpty)
        ? '$counter · $combinedSizeText'
        : counter;

    return Row(
      children: [
        Expanded(
          child: Align(
            alignment: Alignment.centerLeft,
            child: Tooltip(
              message: tooltip,
              child: Material(
                key: buttonKey,
                color: Colors.transparent,
                borderRadius: BorderRadius.circular(10),
                clipBehavior: Clip.hardEdge,
                child: InkWell(
                  onTap: enabled ? onTap : null,
                  borderRadius: BorderRadius.circular(10),
                  child: Padding(
                    padding: EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: compact ? 2 : 6,
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          Icons.add_rounded,
                          size: 18,
                          color: enabled
                              ? theme.colorScheme.primary
                              : theme.disabledColor,
                        ),
                        const SizedBox(width: 4),
                        Flexible(
                          child: Text(
                            label,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.labelLarge?.copyWith(
                              color: enabled
                                  ? theme.colorScheme.primary
                                  : theme.disabledColor,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
        const SizedBox(width: 6),
        Flexible(
          flex: 0,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 124),
            child: Text(
              meta,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.labelSmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _EmptyAttachmentsCard extends StatelessWidget {
  const _EmptyAttachmentsCard({required this.busy, this.onAddFiles});

  final bool busy;
  final VoidCallback? onAddFiles;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final l10n = L10n.of(context);
    return Container(
      key: const Key('empty-attachments-card'),
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 20),
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(
          color: theme.colorScheme.outlineVariant.withAlpha(140),
        ),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            Icons.attach_file_rounded,
            size: 32,
            color: theme.colorScheme.onSurfaceVariant,
          ),
          const SizedBox(height: 8),
          Text(
            l10n.shareEmptyAttachments,
            style: theme.textTheme.titleSmall,
            textAlign: TextAlign.center,
          ),
          const SizedBox(height: 4),
          Text(
            l10n.shareEmptyAttachmentsHint,
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
            textAlign: TextAlign.center,
          ),
          if (onAddFiles != null) ...[
            const SizedBox(height: 12),
            OutlinedButton.icon(
              key: const Key('empty-add-files-button'),
              onPressed: busy ? null : onAddFiles,
              icon: const Icon(Icons.add_rounded, size: 18),
              label: Text(l10n.addMoreFiles),
            ),
          ],
        ],
      ),
    );
  }
}

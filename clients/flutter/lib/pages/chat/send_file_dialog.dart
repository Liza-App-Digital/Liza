import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import 'package:cross_file/cross_file.dart';
import 'package:matrix/matrix.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:path_provider/path_provider.dart';

import 'package:liza/config/app_config.dart';
import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat/attachment_composer.dart';
import 'package:liza/pages/chat/scheduled_media_retry.dart';
import 'package:liza/pages/chat/scheduled_messages.dart';
import 'package:liza/pages/chat/scheduled_messages_page.dart';
import 'package:liza/utils/album_send_series.dart';
import 'package:liza/utils/animated_gif.dart';
import 'package:liza/utils/clipboard_paste.dart';
import 'package:liza/utils/compress_image.dart';
import 'package:liza/utils/file_selector.dart';
import 'package:liza/utils/heic_converter.dart';
import 'package:liza/utils/localized_exception_extension.dart';
import 'package:liza/utils/matrix_sdk_extensions/matrix_file_extension.dart';
import 'package:liza/utils/media_dimensions.dart';
import 'package:liza/utils/miniapp_room.dart';
import 'package:liza/utils/monitoring.dart';
import 'package:liza/utils/mp4_send_prep.dart';
import 'package:liza/utils/mpv_property.dart';
import 'package:liza/utils/other_party_can_receive.dart';
import 'package:liza/utils/pending_send_echo.dart';
import 'package:liza/utils/staged_media_sender.dart';
import 'package:liza/utils/upload_stall_guard.dart';
import 'package:liza/utils/platform_infos.dart';
import 'package:liza/utils/scheduled_media.dart';
import 'package:liza/utils/scheduled_messages.dart';
import 'package:liza/utils/size_string.dart';
import 'package:liza/utils/upload_error_classifier.dart';
import 'package:liza/utils/upload_progress_tracker.dart';
import 'package:liza/utils/video_poster_cache.dart';
import 'package:liza/utils/video_thumbnail.dart';
import 'package:liza/utils/xfile_mime.dart';
import 'package:liza/widgets/adaptive_dialogs/adaptive_dialog_action.dart';
import 'package:liza/widgets/adaptive_dialogs/dialog_text_field.dart';
import 'package:liza/widgets/app_toast.dart';
import '../../utils/resize_video.dart';

/// `extraContent` для одного файла альбома. Вынесено из `_send` чистой функцией
/// ради тестируемости целостности `i`/`n`/`caption` (RL-paste-accumulate-album,
/// RL-gallery-count-cap-defensive): альбом (`galleryId != null`) несёт
/// `com.liza.gallery` с индексом `i`, фактической длиной `n`, подписью только на
/// якоре (`i==0`); одиночный файл — подпись в `body`.
///
/// Подпись — ТОЛЬКО на первом событии и без альбома (LABA-2620): набор, не
/// ставший альбомом (pdf с подписью → «Вставить ещё» картинкой), иначе
/// повторял бы её в каждом файле.
Map<String, dynamic>? buildGalleryExtra({
  required String? galleryId,
  required int index,
  required int total,
  required String caption,
}) {
  final extra = <String, dynamic>{};
  if (galleryId != null) {
    extra['com.liza.gallery'] = {
      'id': galleryId,
      'i': index,
      'n': total,
      if (index == 0 && caption.isNotEmpty) 'caption': caption,
    };
  }
  if (caption.isNotEmpty && index == 0) {
    extra['body'] = caption;
  }
  return extra.isEmpty ? null : extra;
}

/// Делит подпись по `AppConfig.maxCaptionLength` (в графемах): влезает — идёт
/// подписью к файлу; не влезает — подпись пустая, а весь текст уходит после
/// файлов отдельным сообщением, как в популярных мессенджерах (заявка №52).
({String caption, String? trailingText}) splitCaption(String text) =>
    text.characters.length > AppConfig.maxCaptionLength
    ? (caption: '', trailingText: text)
    : (caption: text, trailingText: null);

/// Сколько альбомов нужно под медиа-набор из [total] файлов (LABA-2621).
int albumCountFor(int total) =>
    (total + AppConfig.albumChunkSize - 1) ~/ AppConfig.albumChunkSize;

/// `extraContent` файла [index] набора из [total], нарезанного на альбомы по
/// `AppConfig.albumChunkSize` (LABA-2621).
Map<String, dynamic>? buildAlbumExtra({
  required List<String>? albumIds,
  required int index,
  required int total,
  required String caption,
}) {
  final chunk = index ~/ AppConfig.albumChunkSize;
  final start = chunk * AppConfig.albumChunkSize;
  final size = math.min(AppConfig.albumChunkSize, total - start);
  return buildGalleryExtra(
    galleryId: albumIds == null || size < 2 ? null : albumIds[chunk],
    index: index - start,
    total: size,
    caption: index == 0 ? caption : '',
  );
}

class SendFileDialog extends StatefulWidget {
  final Room room;
  final Event? inReplyTo;
  final List<XFile> files;
  final BuildContext outerContext;
  final String? threadLastEventId, threadRootEventId;

  /// Перекодировать ли медиа перед отправкой:
  /// `true` — фото → 1280px JPEG q80, видео на mobile → 720p;
  /// `false` — оригинал без перекодировки.
  final bool compress;

  /// Подпись, перенесённая при накоплении («+» и Cmd/Ctrl+V пересоздают диалог
  /// с уже введённым текстом — см. `_reopen`).
  final String? initialCaption;

  /// Куда вернуть текст, не ушедший отдельным сообщением, потому что не ушёл
  /// ни один файл (композер чата).
  final ValueChanged<String>? onUnsentText;

  /// Необязательный обработчик повторного выбора файлов при потере доступа
  /// к Blob/временному файлу (LABA-3374 P1-8).
  final VoidCallback? onRePickFiles;

  /// Открыть ленту превью у КОНЦА (плитка «+» видна) — ставит `_addMore`
  /// (LABA-2631).
  final bool scrollToEndOnOpen;

  /// Источник буфера для Cmd/Ctrl+V внутри диалога; подменяется в тестах.
  @visibleForTesting
  final PasteboardReader pasteboardReader;

  /// Выбор изображений для плитки «+» (`limit` — сколько ещё влезает в кап);
  /// подменяется в тестах.
  @visibleForTesting
  final Future<List<XFile>> Function(BuildContext context, int limit)
  moreImagesPicker;

  /// Выбор произвольных файлов любого типа для кнопки «Добавить файлы»;
  /// подменяется в тестах.
  @visibleForTesting
  final Future<List<XFile>> Function(BuildContext context, int limit)
  moreFilesPicker;

  /// Сколько файлов сверх `AppConfig.maxAttachmentsPerSend` отброшено.
  final int overflowCount;

  SendFileDialog({
    required this.room,
    this.inReplyTo,
    required List<XFile> files,
    required this.outerContext,
    required this.threadLastEventId,
    required this.threadRootEventId,
    this.compress = true,
    this.initialCaption,
    this.onUnsentText,
    this.onRePickFiles,
    this.scrollToEndOnOpen = false,
    this.pasteboardReader = const SystemPasteboardReader(),
    this.moreImagesPicker = selectMoreImages,
    this.moreFilesPicker = selectMoreAnyFiles,
    super.key,
  }) : files = files.length > AppConfig.maxAttachmentsPerSend
           ? files.sublist(0, AppConfig.maxAttachmentsPerSend)
           : files,
       overflowCount = math.max(
         0,
         files.length - AppConfig.maxAttachmentsPerSend,
       );

  /// Реестр открытых диалогов отправки по `roomId`: повторный drag-and-drop,
  /// вставка из буфера или выбор файлов из чата докидывают файлы в УЖЕ открытое
  /// окно без создания второго окна поверх первого.
  static final Map<String, SendFileDialogState> _activeDialogs = {};

  /// Добавляет [incoming] в уже открытый `SendFileDialog` для комнаты [roomId].
  /// Возвращает `true`, если окно было открыто и приняло файлы.
  static Future<bool> tryAppendToActive(
    String roomId,
    List<XFile> incoming,
  ) async {
    final active = _activeDialogs[roomId];
    if (active == null || !active.mounted || active._sending) return false;
    await active.appendFiles(incoming);
    return true;
  }

  @override
  SendFileDialogState createState() => SendFileDialogState();
}

class SendFileDialogState extends State<SendFileDialog> {
  /// Видео мельче этого порога перекодировать смысла нет.
  static const int minSizeToCompress = 20 * 1000;

  final TextEditingController _labelTextController = TextEditingController();
  late List<XFile> _files;
  late bool _compress;
  bool _groupMedia = true;
  late int _overflowCount;

  /// Текущий список файлов в открытом диалоге (обновляется на месте без
  /// пересоздания окна).
  List<XFile> get files => List<XFile>.unmodifiable(_files);

  /// Сколько файлов сверх лимита отброшено при открытии или доборе.
  int get overflowCount => _overflowCount;

  /// Актуальный режим сжатия медиа (`false` = «Отправить как файлы»).
  bool get compress => _compress;

  /// Актуальный режим группировки фото/видео в альбом.
  bool get groupMedia => _groupMedia;

  /// Идёт добор файлов (пикер «+» или чтение буфера по Cmd/Ctrl+V).
  bool _addingMore = false;

  /// Сколько раз тело `_send` реально стартовало — считает страж двойного тапа
  /// (`AC:RL-media-send-instant-bubble/18`).
  @visibleForTesting
  static int sendRunsForTest = 0;

  bool get _busy => _sending || _addingMore;

  bool get _atLimit => _files.length >= AppConfig.maxAttachmentsPerSend;

  bool _sending = false;

  /// Кэши байтов превью, размеров и постеров keyed by `XFile` identity, чтобы
  /// удаление элемента из середины списка не путало миниатюры соседних файлов.
  final Map<XFile, Future<Uint8List>> _previewBytes = Map.identity();
  final Map<XFile, Future<int>> _fileSizes = Map.identity();
  final Map<XFile, VideoSendMeta> _videoMetas = Map.identity();
  final Map<XFile, Completer<VideoSendMeta>> _videoMetaCompleters =
      Map.identity();
  Future<String>? _combinedSizeFuture;

  Future<Uint8List> _previewBytesOf(XFile file) =>
      _previewBytes.putIfAbsent(file, file.readAsBytes);

  Future<int> _fileSizeOf(XFile file) =>
      _fileSizes.putIfAbsent(file, file.length);

  bool get _isDesktop => !kIsWeb && !PlatformInfos.isMobile;

  bool get _allDesktopVideos =>
      _isDesktop &&
      _files.isNotEmpty &&
      _files.every((f) => isVideoMime(resolveXFileMime(f)));

  @override
  void initState() {
    super.initState();
    _files = List<XFile>.from(widget.files);
    _compress = widget.compress;
    _overflowCount = widget.overflowCount;
    if (widget.initialCaption != null) {
      _labelTextController.text = widget.initialCaption!;
    }
    SendFileDialog._activeDialogs[widget.room.id] = this;
    _syncVideoCompleters();
    _refreshCombinedSize();
  }

  void _syncVideoCompleters() {
    if (!_allDesktopVideos) return;
    for (final file in _files) {
      _videoMetaCompleters.putIfAbsent(file, Completer<VideoSendMeta>.new);
    }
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

  @override
  void dispose() {
    if (identical(SendFileDialog._activeDialogs[widget.room.id], this)) {
      SendFileDialog._activeDialogs.remove(widget.room.id);
    }
    _labelTextController.dispose();
    super.dispose();
  }

  void _removeFileAt(int index) {
    if (_busy || index < 0 || index >= _files.length) return;
    setState(() {
      final removed = _files.removeAt(index);
      final completer = _videoMetaCompleters.remove(removed);
      if (completer != null && !completer.isCompleted) {
        completer.complete(const VideoSendMeta());
      }
      _videoMetas.remove(removed);
      if (!_atLimit) _overflowCount = 0;
      _refreshCombinedSize();
    });
  }

  /// Добирает [incoming] прямо в текущий открытый диалог без закрытия и
  /// пересоздания окна, сохраняя подпись, сжатие и группировку.
  Future<void> appendFiles(List<XFile> incoming) async {
    if (_sending || incoming.isEmpty) return;
    if (_atLimit) {
      if (mounted) {
        setState(() {
          _overflowCount += incoming.length;
          _addingMore = false;
        });
      }
      return;
    }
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
      _syncVideoCompleters();
      _refreshCombinedSize();
    });
  }

  /// Кнопка «Добавить» на наборе изображений: системный выбор файлов/фото с
  /// добором прямо в текущее окно без создания нового диалога.
  Future<void> _addMore() async {
    if (_busy || _atLimit) return;
    setState(() => _addingMore = true);
    try {
      final picked = await widget.moreImagesPicker(
        widget.outerContext.mounted ? widget.outerContext : context,
        AppConfig.maxAttachmentsPerSend - _files.length,
      );
      if (!mounted) return;
      if (picked.isEmpty) {
        setState(() => _addingMore = false);
        return;
      }
      await appendFiles(picked);
    } catch (e, s) {
      Logs().w('Failed to pick more images', e, s);
      if (mounted) setState(() => _addingMore = false);
    }
  }

  /// Кнопка «Добавить» для документов, видео, аудио, смешанных наборов и
  /// пустого состояния — принимает любые типы файлов прямо в текущее окно.
  Future<void> _addMoreAnyFiles() async {
    if (_busy || _atLimit) return;
    setState(() => _addingMore = true);
    try {
      final picked = await widget.moreFilesPicker(
        widget.outerContext.mounted ? widget.outerContext : context,
        AppConfig.maxAttachmentsPerSend - _files.length,
      );
      if (!mounted) return;
      if (picked.isEmpty) {
        setState(() => _addingMore = false);
        return;
      }
      await appendFiles(picked);
    } catch (e, s) {
      Logs().w('Failed to pick more files', e, s);
      if (mounted) setState(() => _addingMore = false);
    }
  }

  Future<void> _pasteFromClipboard(VoidCallback? textPaste) async {
    if (_busy || _atLimit) {
      textPaste?.call();
      return;
    }
    setState(() => _addingMore = true);
    try {
      final result = await collectPasteXFiles(widget.pasteboardReader);
      if (!mounted) return;
      final incoming = result.handledAsMedia ? result.files : const <XFile>[];
      if (incoming.isEmpty) {
        setState(() => _addingMore = false);
        textPaste?.call();
        return;
      }
      await appendFiles(incoming);
    } catch (e, s) {
      Logs().w('Failed to add more from clipboard', e, s);
      if (mounted) setState(() => _addingMore = false);
    }
  }

  /// Плитка «+» и превью теперь живут в `AttachmentComposer`.
  void _onVideoMeta(XFile file, VideoSendMeta result) {
    _videoMetas[file] = result;
    final completer = _videoMetaCompleters[file];
    if (completer != null && !completer.isCompleted) {
      completer.complete(result);
    }
    if (mounted) setState(() {});
  }

  Future<Map<int, VideoSendMeta>> _prepareVideoMetas() async {
    final metas = <int, VideoSendMeta>{};
    for (var i = 0; i < _files.length; i++) {
      final file = _files[i];
      if (!isVideoMime(resolveXFileMime(file))) continue;
      if (kIsWeb) {
        metas[i] = await extractWebVideoMetadata(file);
      } else if (_isDesktop) {
        final completer = _videoMetaCompleters[file];
        if (completer != null && !completer.isCompleted) {
          try {
            await completer.future.timeout(const Duration(seconds: 40));
          } catch (_) {
            // Отправим без постера, у получателя есть fallback.
          }
        }
        metas[i] = _videoMetas[file] ?? const VideoSendMeta();
      }
    }
    return metas;
  }

  Future<void> _schedule() async {
    if (_busy || _files.isEmpty) return;
    setState(() => _sending = true);
    final room = widget.room;
    final filesSnapshot = List<XFile>.from(_files);
    try {
      final trigger = await showScheduleMessagePicker(context, room);
      if (trigger == null || !mounted) return;
      final split = splitCaption(_labelTextController.text.trim());
      final ids = [
        for (final _ in filesSnapshot) ScheduledMessages.newId(),
        if (split.trailingText != null) ScheduledMessages.newId(),
      ];
      final albumIds = (_groupMedia && isMediaAlbum(filesSnapshot))
          ? [
              for (var i = 0; i < albumCountFor(filesSnapshot.length); i++)
                ScheduledMessages.newId(),
            ]
          : null;
      final uploads = <int, ScheduledMediaUpload>{};
      final contents = <int, Map<String, dynamic>>{};
      final queue = ScheduledMessages(room);
      var accepted = 0;
      List<XFile>? sources;
      var videoMetas = <int, VideoSendMeta>{};
      final saved = await retryScheduledMedia(context, () async {
        if (isDeletedBotDm(room) || !room.otherPartyCanReceiveMessages) {
          throw OtherPartyCanNotReceiveMessages();
        }
        if (sources == null) {
          videoMetas = await _prepareVideoMetas();
          var converted = await convertHeicFiles(filesSnapshot);
          if (_compress) {
            converted = await compressImagesForSending(converted);
          }
          sources = converted;
        }
        final maxSize =
            (await room.client.getConfig()).mUploadSize ?? 100000000;
        for (; accepted < ids.length; accepted++) {
          if (accepted == filesSnapshot.length) {
            contents[accepted] ??= {
              'msgtype': MessageTypes.Text,
              'body': split.trailingText!,
              ...scheduledMediaRelations(
                room,
                inReplyTo: widget.inReplyTo,
                threadRootEventId: widget.threadRootEventId,
                threadLastEventId: widget.threadLastEventId,
              ),
            };
          } else if (!contents.containsKey(accepted)) {
            if (!uploads.containsKey(accepted)) {
              final source = sources![accepted];
              final length = await source.length();
              final mime = resolveXFileMime(source);
              MatrixFile file;
              final videoMeta = videoMetas[accepted];
              var thumbnail = videoMeta?.thumbnail;
              if (isVideoMime(mime) && PlatformInfos.isMobile) {
                if (!_compress && length > maxSize) {
                  throw FileTooBigMatrixException(length, maxSize);
                }
                String? outputPath;
                file = await source.getVideoInfo(
                  compress: _compress && length > minSizeToCompress,
                  onOutputPath: (path) => outputPath = path,
                );
                thumbnail = await source.getVideoThumbnail(
                  sourcePath: outputPath,
                );
              } else {
                if (length > maxSize) {
                  throw FileTooBigMatrixException(length, maxSize);
                }
                final bytes = await source.readAsBytes();
                if (isGifXFile(source)) {
                  final gif = await prepareGifForSending(
                    bytes,
                    name: source.name,
                  );
                  file = gif.file;
                  thumbnail = gif.thumbnail;
                } else {
                  file = MatrixFile(
                    bytes: bytes,
                    name: source.name,
                    mimeType: mime,
                  ).detectFileType;
                  if (file is MatrixVideoFile && videoMeta != null) {
                    file = _applyVideoMeta(file, videoMeta);
                  } else if (file is MatrixImageFile) {
                    file = await MatrixImageFile.create(
                      bytes: bytes,
                      name: source.name,
                      mimeType: mime,
                      nativeImplementations: room.client.nativeImplementations,
                    );
                  }
                }
              }
              if (_isDesktop && file is MatrixVideoFile) {
                final prep = Mp4SendPrep.prepareFast(
                  file.bytes,
                  sendAsFile: false,
                );
                if (!identical(prep.bytes, file.bytes)) {
                  file = MatrixVideoFile(
                    bytes: prep.bytes,
                    name: file.name,
                    mimeType: file.mimeType,
                    width: file.width,
                    height: file.height,
                    duration: file.duration,
                  );
                }
              }
              if (file.bytes.length > maxSize) {
                throw FileTooBigMatrixException(file.bytes.length, maxSize);
              }
              if (file.bytes.isEmpty && length > 0) {
                throw EmptyMediaBytesException(length);
              }
              uploads[accepted] = ScheduledMediaUpload(
                room,
                file,
                thumbnail: thumbnail,
              );
            }
            contents[accepted] = await uploads[accepted]!.prepare(
              extraContent: buildAlbumExtra(
                albumIds: albumIds,
                index: accepted,
                total: filesSnapshot.length,
                caption: split.caption,
              ),
              inReplyTo: widget.inReplyTo,
              threadRootEventId: widget.threadRootEventId,
              threadLastEventId: widget.threadLastEventId,
            );
          }
          await queue.create(
            ids[accepted],
            contents[accepted]!,
            sendAt: trigger.sendAt,
            onlineUserId: trigger.onlineUserId,
          );
        }
      });
      if (!mounted) return;
      Navigator.of(context, rootNavigator: false).pop();
      if (saved) {
        unawaited(openScheduledMessagesForRoom(widget.outerContext, room));
      }
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  Future<void> _send() async {
    if (_busy || _files.isEmpty) return;
    setState(() => _sending = true);
    assert(() {
      sendRunsForTest++;
      return true;
    }());
    final hostCtx = widget.outerContext.mounted ? widget.outerContext : context;
    final scaffoldMessenger = ScaffoldMessenger.of(hostCtx);
    final toastOverlay = Overlay.maybeOf(hostCtx, rootOverlay: true);
    final l10n = L10n.of(context);
    final theme = Theme.of(context);
    final filesSnapshot = List<XFile>.from(_files);
    final captionText = _labelTextController.text.trim();

    try {
      if (isDeletedBotDm(widget.room) ||
          !widget.room.otherPartyCanReceiveMessages) {
        throw OtherPartyCanNotReceiveMessages();
      }
      final videoMetas = await _prepareVideoMetas();
      if (mounted) {
        Navigator.of(context, rootNavigator: false).pop();
      }
      final outerContext = widget.outerContext;
      final room = widget.room;
      final inReplyTo = widget.inReplyTo;
      final threadLastEventId = widget.threadLastEventId;
      final threadRootEventId = widget.threadRootEventId;
      final compress = _compress;
      final onUnsentText = widget.onUnsentText;
      final moreFilesPicker = widget.moreFilesPicker;
      final rePickCallback =
          widget.onRePickFiles ??
          () async {
            if (!outerContext.mounted) return;
            final picked = await moreFilesPicker(
              outerContext,
              AppConfig.maxAttachmentsPerSend,
            );
            if (picked.isEmpty || !outerContext.mounted) return;
            await showAdaptiveDialog(
              context: outerContext,
              builder: (_) => SendFileDialog(
                files: picked,
                room: room,
                inReplyTo: inReplyTo,
                outerContext: outerContext,
                threadLastEventId: threadLastEventId,
                threadRootEventId: threadRootEventId,
                compress: compress,
                initialCaption: captionText.isEmpty ? null : captionText,
                onUnsentText: onUnsentText,
              ),
            );
          };
      await executeAttachmentSend(
        room: widget.room,
        files: filesSnapshot,
        compress: _compress,
        onRePickFiles: rePickCallback,
        groupMedia: _groupMedia,
        captionText: captionText,
        scaffoldMessenger: scaffoldMessenger,
        overlay: toastOverlay,
        l10n: l10n,
        theme: theme,
        inReplyTo: widget.inReplyTo,
        threadRootEventId: widget.threadRootEventId,
        threadLastEventId: widget.threadLastEventId,
        onUnsentText: widget.onUnsentText,
        videoMetas: videoMetas,
      );
    } catch (e) {
      final host = widget.room.client.homeserver?.host;
      final media = Monitoring.mediaTypeOf(filesSnapshot.map(resolveXFileMime));
      Monitoring.reportMediaSendFailure(
        reason: 'dialog',
        kind: classifySendErrorCause(e).name,
        media: media,
        host: host,
        error: e,
      );
      final fullCaption = captionText.trim();
      if (fullCaption.isNotEmpty) widget.onUnsentText?.call(fullCaption);
      dismissActiveAppToast();
      showAppToastFromHost(
        overlay: toastOverlay,
        fallbackMessenger: scaffoldMessenger,
        message: _isTransientUploadError(e)
            ? l10n.uploadFailedTryFromMessage
            : e.toLocalizedString(scaffoldMessenger.context),
        tone: AppToastTone.error,
        duration: const Duration(seconds: 6),
      );
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: !_busy,
      child: Actions(
        actions: {PasteTextIntent: _DialogPasteAction(this)},
        child: Focus(autofocus: true, child: _buildDialog(context)),
      ),
    );
  }

  Widget _buildDialog(BuildContext context) {
    final l10n = L10n.of(context);
    final sendStr = attachmentDialogTitle(l10n, _files);

    final mediaQuery = MediaQuery.of(context);
    final availableHeight =
        mediaQuery.size.height - mediaQuery.viewInsets.bottom;
    final compact = availableHeight < 440;
    final hasToggle = hasCompressibleMedia(_files);
    final mediaCount = _files
        .where(
          (f) =>
              classifyAttachmentVisual(f) == AttachmentVisualKind.image ||
              classifyAttachmentVisual(f) == AttachmentVisualKind.video,
        )
        .length;
    final hasGroupToggle = mediaCount >= 2;
    // Учитываем заголовок, опции (Группировать / Отправить как файлы),
    // «+ Добавить», поле подписи и 2 кнопки действий, чтобы диалог целиком
    // влезал на 375×667 с клавиатурой 336 dp и в CupertinoAlertDialog 800×600.
    final nonPreviewBudget =
        250.0 + (hasToggle ? 46.0 : 0.0) + (hasGroupToggle ? 36.0 : 0.0);
    final previewHeight = math.max(
      compact ? 52.0 : 64.0,
      math.min(compact ? 88.0 : 276.0, availableHeight - nonPreviewBudget),
    );
    final dialogWidth = mediaQuery.size.width >= 500
        ? 380.0
        : math.min(340.0, math.max(256.0, mediaQuery.size.width - 56.0));
    final allImages =
        _files.isNotEmpty &&
        _files.every(
          (f) => classifyAttachmentVisual(f) == AttachmentVisualKind.image,
        );

    return FutureBuilder<String>(
      future: _combinedSizeFuture,
      builder: (context, snapshot) {
        final sizeString = snapshot.data;

        return AlertDialog.adaptive(
          title: Text(sendStr),
          content: SizedBox(
            width: dialogWidth,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  SizedBox(height: compact ? 2 : 8),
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
                    scrollToEndOnOpen: widget.scrollToEndOnOpen,
                    combinedSizeText: sizeString,
                    onRemoveFile: _removeFileAt,
                    onAddMoreImages: allImages ? _addMore : null,
                    onAddMoreFiles: _addMoreAnyFiles,
                    onCompressChanged: (value) =>
                        setState(() => _compress = value),
                    onGroupMediaChanged: (value) =>
                        setState(() => _groupMedia = value),
                    desktopVideoTileBuilder: _allDesktopVideos
                        ? (file, w, h) => _VideoThumbnailView(
                            key: ValueKey(file.path),
                            file: file,
                            width: w,
                            height: h,
                            onResult: (meta) => _onVideoMeta(file, meta),
                          )
                        : null,
                  ),
                  if (_files.isNotEmpty)
                    Padding(
                      padding: EdgeInsets.only(bottom: compact ? 2.0 : 8.0),
                      child: DialogTextField(
                        controller: _labelTextController,
                        labelText: l10n.optionalMessage,
                        minLines: 1,
                        maxLines: compact ? 2 : 3,
                        textCapitalization: TextCapitalization.sentences,
                      ),
                    ),
                  CaptionLimitNote(controller: _labelTextController),
                ],
              ),
            ),
          ),
          // РОВНО два действия — инвариант (RL-send-dialog-two-actions).
          actions: <Widget>[
            AdaptiveDialogAction(
              onPressed: _busy
                  ? null
                  : () => Navigator.of(context, rootNavigator: false).pop(),
              child: Text(l10n.cancel),
            ),
            AdaptiveDialogAction(
              onPressed: (_busy || _files.isEmpty) ? null : _send,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onLongPress: (_busy || _files.isEmpty) ? null : _schedule,
                onSecondaryTap: (_busy || _files.isEmpty) ? null : _schedule,
                child: Tooltip(
                  triggerMode: TooltipTriggerMode.manual,
                  message: l10n.scheduledMessageAction,
                  child: Text(l10n.send),
                ),
              ),
            ),
          ],
        );
      },
    );
  }
}

MatrixVideoFile _applyVideoMeta(MatrixVideoFile file, VideoSendMeta meta) =>
    MatrixVideoFile(
      bytes: file.bytes,
      name: file.name,
      mimeType: file.mimeType,
      width: file.width ?? meta.width ?? meta.thumbnail?.width,
      height: file.height ?? meta.height ?? meta.thumbnail?.height,
      duration: file.duration ?? meta.durationMs,
    );

/// Единый исполнитель отправки серии файлов для `SendFileDialog` и Шага 2
/// `ShareScaffoldDialog` (через `ConfirmedShareSubmission` в `ChatPage`).
Future<void> executeAttachmentSend({
  required Room room,
  required List<XFile> files,
  required bool compress,
  required String captionText,
  required ScaffoldMessengerState scaffoldMessenger,
  OverlayState? overlay,
  required L10n l10n,
  required ThemeData theme,
  bool groupMedia = true,
  Event? inReplyTo,
  String? threadRootEventId,
  String? threadLastEventId,
  ValueChanged<String>? onUnsentText,
  VoidCallback? onRePickFiles,
  Map<int, MatrixImageFile?> videoThumbnails = const {},
  Map<int, VideoSendMeta> videoMetas = const {},
}) async {
  if (files.isEmpty) return;
  final client = room.client;
  final isDesktop = !kIsWeb && !PlatformInfos.isMobile;
  final media = Monitoring.mediaTypeOf(files.map(resolveXFileMime));
  final host = client.homeserver?.host;
  Monitoring.breadcrumb('send', 'start media=$media n=${files.length}');

  final txids = <String>[];
  final notHandedToSdk = <String>{};
  _PreparationBanner? banner;
  final prepareFailures = <Object>[];
  final uploadFailures = <Object>[];
  String? trailingText;

  try {
    if (isDeletedBotDm(room) || !room.otherPartyCanReceiveMessages) {
      throw OtherPartyCanNotReceiveMessages();
    }

    final split = splitCaption(captionText.trim());
    final caption = split.caption;
    trailingText = split.trailingText;

    final sources = files;
    final albumIds = (groupMedia && isMediaAlbum(sources))
        ? [
            for (var k = 0; k < albumCountFor(sources.length); k++)
              client.generateUniqueTransactionId(),
          ]
        : null;
    final shrinkImageMaxDimension = compress && !imageCompressionSupported
        ? 1600
        : null;

    final preEmitBubbles =
        sources.isNotEmpty &&
        sources.every((f) => isVideoMime(resolveXFileMime(f)));

    if (!preEmitBubbles) {
      banner = _PreparationBanner(
        overlay: overlay,
        fallbackMessenger: scaffoldMessenger,
        initial: l10n.prepareSendingAttachment,
      );
    }

    for (var i = 0; i < sources.length; i++) {
      final xfile = sources[i];
      final txid = client.generateUniqueTransactionId();
      txids.add(txid);
      holdSendingTxid(room, txid);
      final mime = resolveXFileMime(xfile);
      int? sizeBytes;
      try {
        sizeBytes = await xfile.length();
      } catch (_) {}
      UploadProgressTracker.instance.register(
        txid,
        mime: mime,
        sizeBytes: sizeBytes,
        e2ee: room.encrypted,
        album: sources.length > 1,
      );
      UploadPostBudget.resetSession(client.clientName, room.id, txid);
      if (!preEmitBubbles) continue;
      notHandedToSdk.add(txid);
      final preMeta = videoMetas[i];
      final preThumb = preMeta?.thumbnail ?? videoThumbnails[i];
      final preW = preMeta?.width ?? preThumb?.width;
      final preH = preMeta?.height ?? preThumb?.height;
      final preDur = preMeta?.durationMs;
      await emitPendingAttachment(
        room,
        buildPendingAttachmentSync(
          roomId: room.id,
          senderId: client.userID!,
          txid: txid,
          msgtype: MatrixFile.msgTypeFromMime(
            mime ?? 'application/octet-stream',
          ),
          name: xfile.name,
          info: {
            'mimetype': mime,
            'size': await xfile.length(),
            if (preW != null && preW > 0) 'w': preW,
            if (preH != null && preH > 0) 'h': preH,
            if (preDur != null && preDur > 0) 'duration': preDur,
          },
          extraContent: buildAlbumExtra(
            albumIds: albumIds,
            index: i,
            total: sources.length,
            caption: caption,
          ),
          threadRootEventId: threadRootEventId,
          threadLastEventId: threadLastEventId,
        ),
      );
    }

    UploadProgressTracker.instance.claimForSeries(txids);

    // Если `getConfig()` недоступен/упал по таймауту, серверный лимит
    // неизвестен (`null`): не отсекаем локально крупные файлы вроде 146 МБ
    // искусственным порогом 100 МБ — реальный лимит проверит HTTP 413
    // (LABA-3440 AC-43).
    int? maxUploadSize;
    try {
      final clientConfig = await client.getConfig();
      maxUploadSize = clientConfig.mUploadSize;
    } catch (e) {
      Logs().w(
        '[send-file] getConfig недоступен, локальный лимит не ограничиваю: '
        '${e.runtimeType}',
      );
    }

    var preparedSources = await convertHeicFiles(sources);
    if (compress) {
      preparedSources = await compressImagesForSending(preparedSources);
    }
    if (preparedSources.length != txids.length) {
      throw StateError(
        'Подготовка изменила длину списка вложений: '
        '${preparedSources.length} файлов против ${txids.length} txid — '
        'txid и файл разъедутся',
      );
    }

    Future<_PreparedAttachment> prepare(int index) async {
      refreshSendingTxidHolds(room, txids);
      final xfile = preparedSources[index];
      final txid = txids[index];
      MatrixFile file;
      MatrixImageFile? thumbnail;
      late final int length;
      try {
        length = await xfile.length();
      } catch (e) {
        if (!isFileAccessLostError(e)) {
          await Future<void>.delayed(const Duration(milliseconds: 150));
          try {
            length = await xfile.length();
          } catch (e2) {
            throw AttachmentStageException(
              stage: AttachmentSendStage.read,
              cause: e2,
              accessLost: isFileAccessLostError(e2),
            );
          }
        } else {
          throw AttachmentStageException(
            stage: AttachmentSendStage.read,
            cause: e,
            accessLost: true,
          );
        }
      }
      final mimeType = resolveXFileMime(xfile);
      final isVideo = mimeType != null && mimeType.startsWith('video');
      final isGif = !isVideo && isGifXFile(xfile);
      if (preparedSources.length > 1) {
        banner?.update(
          l10n.sendingAttachmentCountOfCount(index + 1, preparedSources.length),
        );
      }

      VideoSendMeta? resolvedVideoMeta;
      if (isVideo && !PlatformInfos.isMobile) {
        resolvedVideoMeta = videoMetas[index];
        // Не повторяем `extractWebVideoMetadata`, если метаданные для этого
        // индекса уже пробовали извлечь при предпросмотре (даже если файл
        // без видеодорожки/постера вернул пустой VideoSendMeta).
        if (kIsWeb && !videoMetas.containsKey(index)) {
          resolvedVideoMeta = await extractWebVideoMetadata(xfile);
          videoMetas[index] = resolvedVideoMeta;
        }
        thumbnail = resolvedVideoMeta?.thumbnail ?? videoThumbnails[index];
      }

      if (PlatformInfos.isMobile && isVideo) {
        if (!compress && maxUploadSize != null && length > maxUploadSize) {
          throw FileTooBigMatrixException(length, maxUploadSize);
        }
        final willCompress =
            compress && length > SendFileDialogState.minSizeToCompress;
        String? compressedPath;
        if (willCompress) {
          UploadProgressTracker.instance.reportPhase(
            txid,
            UploadPhase.compressing,
          );
        }
        file = await xfile.getVideoInfo(
          compress: willCompress,
          onProgress: willCompress
              ? (double percent) {
                  UploadProgressTracker.instance.reportCompressProgress(
                    txid,
                    percent,
                  );
                  banner?.update(
                    '${l10n.compressVideo} '
                    '${percent.clamp(0, 100).round()}%',
                  );
                }
              : null,
          onOutputPath: (path) => compressedPath = path,
        );
        UploadProgressTracker.instance.reportPhase(txid, UploadPhase.preparing);
        banner?.update(l10n.generatingVideoThumbnail);
        thumbnail = await xfile.getVideoThumbnail(sourcePath: compressedPath);
      } else {
        if (maxUploadSize != null && length > maxUploadSize) {
          throw FileTooBigMatrixException(length, maxUploadSize);
        }
        late final Uint8List bytes;
        try {
          bytes = await xfile.readAsBytes();
        } catch (e) {
          if (!isFileAccessLostError(e)) {
            await Future<void>.delayed(const Duration(milliseconds: 150));
            try {
              bytes = await xfile.readAsBytes();
            } catch (e2) {
              throw AttachmentStageException(
                stage: AttachmentSendStage.read,
                cause: e2,
                accessLost: isFileAccessLostError(e2),
              );
            }
          } else {
            throw AttachmentStageException(
              stage: AttachmentSendStage.read,
              cause: e,
              accessLost: true,
            );
          }
        }
        if (bytes.isEmpty && length > 0) {
          throw AttachmentStageException(
            stage: AttachmentSendStage.read,
            cause: EmptyMediaBytesException(length),
            accessLost: true,
          );
        }
        // Запечатываем свежепрочитанный буфер без копирования (исключительное
        // владение: 0 байт доп. памяти и невозможность мутации на Web — AC-40).
        final sealedBytes = sealOwnedMediaBytes(bytes);
        if (isGif) {
          final gif = await prepareGifForSending(sealedBytes, name: xfile.name);
          file = gif.file;
          thumbnail = gif.thumbnail;
        } else {
          file = MatrixFile(
            bytes: sealedBytes,
            name: xfile.name,
            mimeType: mimeType,
          ).detectFileType;
          if (file is MatrixVideoFile && resolvedVideoMeta != null) {
            file = _applyVideoMeta(file, resolvedVideoMeta);
          } else if (file is MatrixVideoFile && thumbnail != null) {
            file = _applyVideoMeta(file, VideoSendMeta(thumbnail: thumbnail));
          }
        }
      }

      final dimension = shrinkImageMaxDimensionFor(
        isGif: isGif,
        batch: shrinkImageMaxDimension,
      );
      if (file is MatrixImageFile && dimension != null) {
        file = await prepareImageForUpload(client, file, dimension);
      }
      if (maxUploadSize != null && file.bytes.length > maxUploadSize) {
        throw FileTooBigMatrixException(length, maxUploadSize);
      }
      if (file.bytes.isEmpty && length > 0) {
        throw EmptyMediaBytesException(length);
      }

      if (isDesktop && file is MatrixVideoFile) {
        final prep = Mp4SendPrep.prepareFast(file.bytes, sendAsFile: false);
        if (!identical(prep.bytes, file.bytes)) {
          Logs().i(
            'Mp4SendPrep: faststart moov перенесён в начало для ${file.name} '
            '(${file.bytes.length} байт, codec=${prep.inspection.videoCodecFourcc}, '
            'hdr=${prep.inspection.isHighBitDepthOrHdr}, rot=${prep.inspection.rotationDegrees})',
          );
          file = MatrixVideoFile(
            bytes: prep.bytes,
            name: file.name,
            mimeType: file.mimeType,
            width: file.width,
            height: file.height,
            duration: file.duration,
          );
        }
      }

      if (isVideo && thumbnail != null) {
        await VideoPosterCache.instance.storeBytesForIdBestEffort(
          txid,
          thumbnail.bytes,
        );
      }

      return _PreparedAttachment(
        file: file,
        thumbnail: thumbnail,
        extraContent: buildAlbumExtra(
          albumIds: albumIds,
          index: index,
          total: preparedSources.length,
          caption: caption,
        ),
      );
    }

    Future<void> upload(int index, _PreparedAttachment p, int attempt) async {
      refreshSendingTxidHolds(room, txids);
      final txid = txids[index];
      if (isSendCanceled(txid)) {
        throw const SendCancelledAfterUploadException();
      }
      var currentAttemptId = UploadProgressTracker.instance.beginAttempt(txid);
      UploadProgressTracker.instance.reportPhase(
        txid,
        UploadPhase.uploading,
        attemptId: currentAttemptId,
      );
      UploadProgressTracker.instance.markActive(txid);

      Future<String?> sendOnce() {
        notHandedToSdk.remove(txid);
        return sendFileEventWithPendingBytes(
          room,
          p.file,
          txid: txid,
          attemptId: currentAttemptId,
          thumbnail: p.thumbnail,
          extraContent: p.extraContent,
          inReplyTo: inReplyTo,
          threadRootEventId: threadRootEventId,
          threadLastEventId: threadLastEventId,
        );
      }

      String? eventId;
      try {
        eventId = await sendOnce();
      } on MatrixException catch (e) {
        final retryAfterMs = e.retryAfterMs;
        if (e.error != MatrixError.M_LIMIT_EXCEEDED || retryAfterMs == null) {
          rethrow;
        }
        if (isSendCanceled(txid)) {
          throw const SendCancelledAfterUploadException();
        }
        final retryAfter = Duration(milliseconds: retryAfterMs + 1000);
        showAppToastFromHost(
          overlay: overlay,
          fallbackMessenger: scaffoldMessenger,
          message: l10n.serverLimitReached(retryAfter.inSeconds),
          tone: AppToastTone.info,
        );
        final completed = await _cancelableDelay(txid, retryAfter);
        if (!completed || isSendCanceled(txid)) {
          throw const SendCancelledAfterUploadException();
        }
        currentAttemptId = UploadProgressTracker.instance.beginAttempt(txid);
        UploadProgressTracker.instance.reportPhase(
          txid,
          UploadPhase.uploading,
          attemptId: currentAttemptId,
        );
        eventId = await sendOnce();
      }
      if (eventId == null) {
        if (UploadProgressTracker.instance.isCancelled(txid) ||
            isSendCanceled(txid)) {
          throw const SendCancelledAfterUploadException();
        }
        room.pendingSendFiles[txid] = p.file;
        final thumbnail = p.thumbnail;
        if (thumbnail != null) {
          room.pendingSendThumbnails[txid] = thumbnail;
        }
        throw const SendEventDroppedException();
      }
      UploadProgressTracker.instance.qoe.identified(
        txid,
        roomId: room.id,
        eventId: eventId,
      );
      if (revokeIfCancelledAfterSend(room, txid, eventId)) {
        throw const SendCancelledAfterUploadException();
      }
    }

    final settledIndices = <int>{};
    final result = await AlbumSendSeries<_PreparedAttachment>(
      count: preparedSources.length,
      prepare: prepare,
      upload: upload,
      sizeOf: (p) => p.file.bytes.length,
      isCancelled: (i) => UploadProgressTracker.instance.isCancelled(txids[i]),
      isSyncHealthy: () => !UploadStallGuard.syncDown,
      waitForReconnect: () => _waitForReconnect(
        client,
        // Проверяем отмену только среди НЕзавершённых элементов альбома, чтобы
        // уже отправленные файлы не удерживали ожидание на 5 минут (LABA-3374 P2).
        allCancelled: () => Iterable<int>.generate(txids.length)
            .where((i) => !settledIndices.contains(i))
            .every((i) => UploadProgressTracker.instance.isCancelled(txids[i])),
      ),
      onSent: (i) {
        settledIndices.add(i);
        UploadProgressTracker.instance
          ..reportSent(txids[i])
          ..unregister(txids[i]);
      },
      onPrepareFailed: (i, e) {
        settledIndices.add(i);
        prepareFailures.add(e);
        final stage = e is AttachmentStageException
            ? e.stage.name
            : 'prepare';
        Monitoring.breadcrumb(
          'send',
          '$stage-fail kind=${classifySendErrorCause(e).name}',
        );
        UploadProgressTracker.instance
          ..reportFailed(txids[i], stage)
          ..unregister(txids[i]);
      },
      onUploadFailed: (i, e, kind) {
        UploadProgressTracker.instance
          ..reportError(txids[i], _uploadErrorReason(e, l10n))
          ..reportErrorKind(txids[i], kind);
        uploadFailures.add(e);
        Monitoring.breadcrumb(
          'send',
          'upload-fail kind=${classifySendErrorCause(e).name}',
        );
      },
      onUploadFinalFailed: (i, e, kind) {
        settledIndices.add(i);
        UploadProgressTracker.instance.reportFailed(txids[i], kind.name);
      },
      onWaiting: (indices) {
        for (final i in indices) {
          UploadProgressTracker.instance.reportPhase(
            txids[i],
            UploadPhase.waitingNetwork,
          );
        }
        banner?.update(l10n.uploadWaitingForNetwork);
      },
      onCancelled: (i) async {
        settledIndices.add(i);
        final txid = txids[i];
        if (!notHandedToSdk.contains(txid)) {
          final pending = await room.getEventById(txid);
          try {
            await pending?.cancelSend();
          } catch (_) {}
        }
      },
    ).run();
    banner?.dismiss();

    final anySent = result.outcomes.contains(SeriesItemOutcome.sent);
    final text = trailingText;
    if (text != null) {
      if (anySent) {
        await room.sendTextEvent(
          text,
          parseCommands: false,
          parseMarkdown: false,
          threadRootEventId: threadRootEventId,
          threadLastEventId: threadLastEventId,
        );
      } else {
        onUnsentText?.call(text);
      }
      trailingText = null;
    } else if (!anySent && caption.isNotEmpty && result.notSent > 0) {
      // Если ни один файл не ушёл (например, утрачен доступ к файлу при чтении
      // в Web/iPhone), возвращаем полную подпись в композер (LABA-3374 AC #2).
      onUnsentText?.call(caption);
    }

    if (result.notSent > 0) {
      final firstError = uploadFailures.isNotEmpty
          ? uploadFailures.first
          : prepareFailures.isNotEmpty
          ? prepareFailures.first
          : null;
      final failureReason = uploadFailures.isNotEmpty
          ? 'upload'
          : (firstError is AttachmentStageException
                ? firstError.stage.name
                : 'prepare');
      Monitoring.reportMediaSendFailure(
        reason: failureReason,
        kind: firstError == null
            ? 'unknown'
            : classifySendErrorCause(firstError).name,
        media: media,
        host: host,
        error: firstError,
        notSent: result.notSent,
        total: result.total,
      );
      final String message;
      if (result.total == 1 && firstError != null) {
        message = _isTransientUploadError(firstError)
            ? l10n.uploadFailedTryFromMessage
            : firstError.toLocalizedString(scaffoldMessenger.context);
      } else {
        final reason =
            firstError != null && !_isTransientUploadError(firstError)
            ? '\n${_uploadErrorReason(firstError, l10n)}'
            : '';
        message =
            '${l10n.albumNotSentCount(result.notSent, result.total)}'
            '${result.retryable > 0 ? ' ${l10n.albumNotSentRetryHint}' : ''}'
            '$reason';
      }
      final hasAccessLost = prepareFailures.any(
        (e) => e is AttachmentStageException && e.accessLost,
      );
      showAppToastFromHost(
        overlay: overlay,
        fallbackMessenger: scaffoldMessenger,
        message: message,
        tone: AppToastTone.error,
        duration: const Duration(seconds: 6),
        actionLabel: hasAccessLost && onRePickFiles != null ? l10n.retry : null,
        onAction: hasAccessLost ? onRePickFiles : null,
      );
    }
  } catch (e) {
    Monitoring.reportMediaSendFailure(
      reason: 'dialog',
      kind: classifySendErrorCause(e).name,
      media: media,
      host: host,
      error: e,
    );
    final restoredCaption = trailingText ?? captionText.trim();
    if (restoredCaption.isNotEmpty) onUnsentText?.call(restoredCaption);
    banner?.dismiss();
    showAppToastFromHost(
      overlay: overlay,
      fallbackMessenger: scaffoldMessenger,
      message: _isTransientUploadError(e)
          ? l10n.uploadFailedTryFromMessage
          : e.toLocalizedString(scaffoldMessenger.context),
      tone: AppToastTone.error,
      duration: const Duration(seconds: 6),
    );
  } finally {
    banner?.dismiss();
    for (final txid in notHandedToSdk) {
      UploadProgressTracker.instance.unregister(txid);
      await withdrawPendingAttachment(room, txid);
    }
    for (final txid in txids) {
      UploadProgressTracker.instance.unregister(txid);
      releaseSendingTxid(room, txid);
    }
    UploadProgressTracker.instance.releaseFromSeries(txids);
  }
}

/// Счётчик подписи (с `AppConfig.captionCounterFrom` графем) и предупреждение о
/// выносе сверх `AppConfig.maxCaptionLength` отдельным сообщением.
class CaptionLimitNote extends StatelessWidget {
  const CaptionLimitNote({required this.controller, super.key});

  final TextEditingController controller;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<TextEditingValue>(
      valueListenable: controller,
      builder: (context, value, _) {
        final length = value.text.trim().characters.length;
        if (length < AppConfig.captionCounterFrom) {
          return const SizedBox.shrink();
        }
        final theme = Theme.of(context);
        final over = length > AppConfig.maxCaptionLength;
        final color = over
            ? theme.colorScheme.error
            : theme.colorScheme.onSurfaceVariant;
        return Padding(
          key: const Key('caption-limit-note'),
          padding: const EdgeInsets.only(bottom: 8.0),
          child: Text(
            [
              '$length/${AppConfig.maxCaptionLength}',
              if (over)
                L10n.of(
                  context,
                ).captionSentSeparately(AppConfig.maxCaptionLength),
            ].join(' · '),
            style: theme.textTheme.bodySmall?.copyWith(color: color),
          ),
        );
      },
    );
  }
}

/// Cmd/Ctrl+V внутри `SendFileDialog` — см. `_pasteFromClipboard`.
class _DialogPasteAction extends ContextAction<PasteTextIntent> {
  _DialogPasteAction(this.state);

  final SendFileDialogState state;

  @override
  void invoke(PasteTextIntent intent, [BuildContext? context]) {
    final textPaste = callingAction;
    state._pasteFromClipboard(
      textPaste == null ? null : () => textPaste.invoke(intent),
    );
  }
}

Future<String> _mediaKitSafePath(String original) async {
  final isSafe = RegExp(r'^[A-Za-z0-9._/-]+$').hasMatch(original);
  if (isSafe) return original;
  try {
    final tmp = await getTemporaryDirectory();
    final dir = Directory('${tmp.path}/liza_mediakit_links');
    if (!await dir.exists()) await dir.create(recursive: true);
    final dot = original.lastIndexOf('.');
    final rawExt = (dot >= 0 && original.length - dot <= 6)
        ? original.substring(dot).toLowerCase()
        : '';
    final ext = RegExp(r'^\.[a-z0-9]+$').hasMatch(rawExt) ? rawExt : '';
    final linkPath =
        '${dir.path}/${original.hashCode.toUnsigned(32).toRadixString(16)}$ext';
    final link = Link(linkPath);
    if (await link.exists()) await link.delete();
    if (await File(linkPath).exists()) await File(linkPath).delete();
    await link.create(File(original).absolute.path);
    return linkPath;
  } catch (e) {
    Logs().w('_mediaKitSafePath: symlink failed, using original path: $e');
    return original;
  }
}

class _VideoThumbnailView extends StatefulWidget {
  final XFile file;
  final double width;
  final double height;
  final void Function(VideoSendMeta) onResult;

  const _VideoThumbnailView({
    required this.file,
    required this.width,
    required this.height,
    required this.onResult,
    super.key,
  });

  @override
  State<_VideoThumbnailView> createState() => _VideoThumbnailViewState();
}

class _VideoThumbnailViewState extends State<_VideoThumbnailView> {
  Player? _player;
  VideoController? _controller;
  Uint8List? _captured;
  bool _failed = false;
  bool _disposed = false;

  @override
  void initState() {
    super.initState();
    _extract();
  }

  Future<void> _waitDecodeSettled(Player player) async {
    await Future.delayed(const Duration(milliseconds: 200));
    final deadline = DateTime.now().add(const Duration(seconds: 12));
    while (!_disposed && DateTime.now().isBefore(deadline)) {
      if (!player.state.buffering) break;
      await Future.delayed(const Duration(milliseconds: 100));
    }
    await Future.delayed(const Duration(milliseconds: 600));
  }

  Future<void> _extract() async {
    Player? player;
    Uint8List? captured;
    try {
      player = Player(
        configuration: const PlayerConfiguration(
          logLevel: MPVLogLevel.error,
          muted: true,
        ),
      );
      final controller = VideoController(
        player,
        configuration: const VideoControllerConfiguration(
          hwdec: 'no',
          enableHardwareAcceleration: false,
        ),
      );
      if (mounted) {
        setState(() {
          _player = player;
          _controller = controller;
        });
      }
      await controller.platform.future.timeout(const Duration(seconds: 8));
      final safePath = await _mediaKitSafePath(widget.file.path);
      if (_disposed) return;
      await player.open(Media(safePath), play: true);
      await controller.waitUntilFirstFrameRendered.timeout(
        const Duration(seconds: 25),
      );
      if (_disposed) return;
      await player.pause();
      await setMpvProperty(player, 'hr-seek', 'no');
      final duration = player.state.duration;
      if (duration > const Duration(seconds: 3)) {
        var target = duration * 0.1;
        if (target < const Duration(seconds: 3)) {
          target = const Duration(seconds: 3);
        } else if (target > const Duration(seconds: 10)) {
          target = const Duration(seconds: 10);
        }
        await player.seek(target);
      }
      await _waitDecodeSettled(player);
      if (_disposed) return;
      var bytes = await player.screenshot(format: 'image/jpeg');
      if (bytes == null || bytes.length < 8192) {
        await Future.delayed(const Duration(milliseconds: 700));
        if (_disposed) return;
        bytes = await player.screenshot(format: 'image/jpeg');
      }
      final durationMs = duration.inMilliseconds > 0
          ? duration.inMilliseconds
          : null;
      if (bytes != null && bytes.length >= 8192) {
        captured = bytes;
        final shotDims = parseImageDimensions(bytes);
        final w = shotDims?.width ?? player.state.width;
        final h = shotDims?.height ?? player.state.height;
        widget.onResult(
          VideoSendMeta(
            thumbnail: MatrixImageFile(
              bytes: bytes,
              name: 'thumbnail.jpg',
              mimeType: 'image/jpeg',
              width: w,
              height: h,
            ),
            width: w,
            height: h,
            durationMs: durationMs,
          ),
        );
      } else {
        Logs().w(
          'Send video thumbnail: suspicious screenshot '
          '(${bytes?.length} bytes) for ${widget.file.name}',
        );
        widget.onResult(
          VideoSendMeta(
            width: player.state.width,
            height: player.state.height,
            durationMs: durationMs,
          ),
        );
      }
    } catch (e, s) {
      Logs().w('Send video thumbnail extraction failed', e, s);
      if (!_disposed) widget.onResult(const VideoSendMeta());
    } finally {
      if (!_disposed) {
        _player = null;
        _controller = null;
        if (mounted) {
          setState(() {
            _captured = captured;
            _failed = captured == null;
          });
        }
        await player?.dispose();
      }
    }
  }

  @override
  void dispose() {
    _disposed = true;
    final player = _player;
    _player = null;
    _controller = null;
    player?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final captured = _captured;
    if (captured != null) {
      return Image.memory(
        captured,
        width: widget.width,
        height: widget.height,
        fit: BoxFit.cover,
      );
    }
    final controller = _controller;
    return SizedBox(
      width: widget.width,
      height: widget.height,
      child: ColoredBox(
        color: const Color(0xFF18222F),
        child: Stack(
          fit: StackFit.expand,
          children: [
            if (controller != null)
              Video(
                controller: controller,
                controls: NoVideoControls,
                fit: BoxFit.cover,
              ),
            Center(
              child: _failed
                  ? const Icon(
                      Icons.play_circle_outline_rounded,
                      size: 44,
                      color: Colors.white70,
                    )
                  : const CircularProgressIndicator.adaptive(),
            ),
          ],
        ),
      ),
    );
  }
}

class _PreparationBanner {
  AppToastHandle? _handle;

  _PreparationBanner({
    required OverlayState? overlay,
    required ScaffoldMessengerState fallbackMessenger,
    required String initial,
  }) : _handle = showAppProgressToast(
         overlay: overlay,
         fallbackMessenger: fallbackMessenger,
         initialMessage: initial,
       );

  void update(String label) => _handle?.update(label);

  void dismiss() {
    final handle = _handle;
    if (handle == null) return;
    _handle = null;
    handle.dismiss();
  }
}

bool _isTransientUploadError(Object e) =>
    classifyUploadError(e) == UploadErrorKind.transient;

class _PreparedAttachment {
  final MatrixFile file;
  final MatrixImageFile? thumbnail;
  final Map<String, dynamic>? extraContent;

  const _PreparedAttachment({
    required this.file,
    required this.thumbnail,
    required this.extraContent,
  });
}

Future<bool> _waitForReconnect(
  Client client, {
  bool Function()? allCancelled,
  Duration maxWait = const Duration(minutes: 5),
}) async {
  if (!client.isLogged()) return false;
  if (allCancelled?.call() ?? false) return false;
  final result = Completer<bool>();
  final deadline = Timer(maxWait, () {
    if (!result.isCompleted) result.complete(false);
  });
  final cancelPoll = allCancelled == null
      ? null
      : Timer.periodic(const Duration(seconds: 2), (_) {
          if (allCancelled() && !result.isCompleted) {
            result.complete(false);
          }
        });
  final syncSub = client.onSyncStatus.stream.listen((update) {
    if (update.status == SyncStatus.finished && !result.isCompleted) {
      result.complete(!(allCancelled?.call() ?? false));
    }
  });
  final loginSub = client.onLoginStateChanged.stream.listen((state) {
    if (state != LoginState.loggedIn && !result.isCompleted) {
      result.complete(false);
    }
  });
  try {
    return await result.future;
  } finally {
    deadline.cancel();
    cancelPoll?.cancel();
    await syncSub.cancel();
    await loginSub.cancel();
  }
}

String _uploadErrorReason(Object e, L10n l10n) {
  final inner = e is AttachmentStageException ? e.cause : e;
  if (inner is EmptyMediaBytesException) {
    return l10n.couldNotReadFileTooLargeForBrowser;
  }
  if (inner is FileTooBigMatrixException) {
    return l10n.uploadFileTooLargeForServer;
  }
  if (inner is MatrixException) {
    if (inner.error == MatrixError.M_TOO_LARGE) {
      return l10n.uploadFileTooLargeForServer;
    }
    final message = inner.errorMessage;
    return message.isNotEmpty ? message : l10n.couldNotSendMessage;
  }
  return l10n.couldNotSendMessage;
}

/// Прерываемая по отмене [txid] задержка (например, 429 `M_LIMIT_EXCEEDED`
/// backoff): возвращает `false` немедленно, если пользователь нажал отмену
/// во время ожидания (LABA-3440 P0-4 / AC-27).
Future<bool> _cancelableDelay(String txid, Duration duration) {
  if (isSendCanceled(txid)) return Future.value(false);
  if (duration <= Duration.zero) return Future.value(true);
  final completer = Completer<bool>();
  late Timer timer;
  void onCancel() {
    timer.cancel();
    if (!completer.isCompleted) completer.complete(false);
  }

  timer = Timer(duration, () {
    UploadProgressTracker.instance.unregisterCancelHandler(txid, onCancel);
    if (!completer.isCompleted) completer.complete(!isSendCanceled(txid));
  });
  final registered = UploadProgressTracker.instance.registerCancelHandler(
    txid,
    onCancel,
  );
  if (!registered) {
    timer.cancel();
    if (!completer.isCompleted) completer.complete(false);
  }
  return completer.future;
}

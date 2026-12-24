import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:flutter/material.dart';

import 'package:matrix/matrix.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

import 'package:liza/config/app_config.dart';
import 'package:liza/config/setting_keys.dart';
import 'package:liza/config/themes.dart';
import 'package:liza/utils/chat_topology.dart';
import 'package:liza/utils/matrix_sdk_extensions/event_extension.dart';
import 'package:liza/utils/media_dimensions.dart';
import 'package:liza/utils/monitoring.dart';
import 'package:liza/utils/mpv_property.dart';
import 'package:liza/utils/pending_send_echo.dart';
import 'package:liza/utils/platform_infos.dart';
import 'package:liza/utils/size_string.dart';
import 'package:liza/utils/video_poster_cache.dart';
import 'package:liza/widgets/blur_hash.dart';
import 'package:liza/widgets/mxc_image.dart';
import '../../image_viewer/image_viewer.dart';
import 'upload_overlays.dart';
import 'inline_bot_video.dart';

/// Inline-превью видео в ленте без серверного thumbnail-а
/// (`info.thumbnail_url` отсутствует — типично для отправок с desktop/Web,
/// где `VideoCompress.getByteThumbnail()` не работает).
///
/// Виджет САМ владеет `Player + VideoController` и **монтирует `Video`
/// в дерево** под BlurHash. Это критично: media_kit `Player.screenshot()`
/// в headless-режиме (без `Video`-виджета в дереве) на macOS отдаёт
/// канонический пустой буфер — Flutter compositor не тикает mpv
/// render-callback → VO mpv не заполняется реальным кадром →
/// `screenshot-raw video` возвращает «чёрный JPEG 42614 байт» на каждом
/// видео независимо от настроек. С Video в дереве (даже скрытым под
/// BlurHash) compositor рендерит текстуру, mpv VO получает кадры,
/// screenshot отдаёт настоящий первый кадр.
///
/// Кеш ([VideoPosterCache]) теперь только disk-файл, concurrency
/// semaphore (1 экстракция за раз) и negative cache на сессию.
class _VideoPosterImage extends StatefulWidget {
  final Event event;
  final double width;
  final double height;
  final String blurHash;
  final ValueChanged<MediaDimensions>? onPosterDimensions;

  const _VideoPosterImage({
    required this.event,
    required this.width,
    required this.height,
    required this.blurHash,
    this.onPosterDimensions,
  });

  @override
  State<_VideoPosterImage> createState() => _VideoPosterImageState();
}

class _VideoPosterImageState extends State<_VideoPosterImage> {
  File? _poster;
  Player? _player;
  VideoController? _controller;
  bool _disposed = false;
  // Единый владелец dispose извлекающего Player: и dispose() виджета, и finally
  // _bootstrap хотят освободить один и тот же Player. При смерти виджета во время
  // 20s-ожидания первого кадра оба срабатывали → ДВОЙНОЙ dispose (лишний
  // dispose-стек в логе, #19). Флаг гарантирует ровно один dispose, без утечки.
  bool _posterPlayerDisposed = false;

  Future<void> _disposePosterPlayer(Player? p) async {
    if (p == null || _posterPlayerDisposed) return;
    _posterPlayerDisposed = true;
    await p.dispose();
  }

  bool _bootstrapStarted = false;

  /// Экстракция постера упала терминально (таймаут/ошибка/чёрный кадр) — вместо
  /// НЕМОГО BlurHash показываем видимый значок + разовый retry. Раньше сбой был
  /// молчаливым (`markNegative` без UI/сигнала) — «то не подгружает» без следа.
  bool _posterFailed = false;
  // Лимит 1 ручная попытка: retry упрётся в те же 20с/8 MiB — ценность в
  // ВИДИМОСТИ и телеметрии, не в бесконечных ретраях (RISK-6).
  bool _retried = false;

  /// Единая точка терминального провала постера: разовая телеметрия
  /// `[video-fail] reason=poster-extract-fail` (ДО `markNegative` — после него
  /// `isNegative` уже true), negative-метка, видимый error-state. Секретов в
  /// сигнал НЕ кладём (пин `RL-mediadiag-no-secret`): только префикс/reason/host.
  void _markPosterFailed(Event event) {
    if (!VideoPosterCache.instance.isNegative(event)) {
      Monitoring.reportVideoIssue(
        prefix: Monitoring.videoFailurePrefix,
        reason: 'poster-extract-fail',
        host: event.room.client.homeserver?.host,
      );
    }
    VideoPosterCache.instance.markNegative(event);
    if (mounted) setState(() => _posterFailed = true);
  }

  /// Ручной retry постера (тап по значку). Сбрасывает negative-метку и
  /// `_bootstrapStarted` ПЕРЕД повторным `_bootstrap` — иначе тот вернулся бы
  /// сразу по guard'у. Один раз (`_retried`).
  void _retryPoster() {
    if (_retried) return;
    _retried = true;
    VideoPosterCache.instance.clearNegative(widget.event);
    setState(() {
      _posterFailed = false;
      _bootstrapStarted = false;
    });
    _bootstrap();
  }

  @override
  void initState() {
    super.initState();
    _bootstrap();
  }

  @override
  void didUpdateWidget(_VideoPosterImage old) {
    super.didUpdateWidget(old);
    // Родитель пересобрал виджет с обновлённым Event (sending → synced).
    // Постера ещё нет, libmpv не запускали — пробуем сейчас.
    if (_poster == null && !_bootstrapStarted) {
      _bootstrap();
    }
  }

  Future<void> _bootstrap() async {
    if (_bootstrapStarted) return;
    _bootstrapStarted = true;
    final event = widget.event;
    final eventId = event.eventId;

    // 1. Disk-cache hit?
    final cached = await VideoPosterCache.instance.getCached(event);
    if (!mounted) return;
    if (cached != null) {
      try {
        final dims = parseImageDimensions(await cached.readAsBytes());
        if (dims != null && mounted) widget.onPosterDimensions?.call(dims);
      } catch (_) {}
      if (!mounted) return;
      setState(() => _poster = cached);
      return;
    }

    if (!VideoPosterCache.instance.isSupported(event)) {
      // E2EE / Web / sending. Без negative cache, при пересборке попробуем
      // снова (sending → synced).
      _bootstrapStarted = false;
      return;
    }
    if (VideoPosterCache.instance.isNegative(event)) return;

    // 2. URL получаем ДО слота — это пустяковая операция, semaphore
    //    держать рано.
    final url = await event.getAttachmentUri();
    if (!mounted || _disposed) return;
    if (url == null) {
      Logs().w('Video poster[$eventId]: getAttachmentUri null');
      return;
    }
    final token = event.room.client.accessToken;
    final headers = <String, String>{
      if (token != null) 'Authorization': 'Bearer $token',
    };

    // 3. Ждём свой слот в semaphore (одна экстракция глобально за раз).
    Logs().i('Video poster[$eventId]: awaiting slot');
    final slot = await VideoPosterCache.instance.acquireSlot();
    if (_disposed) {
      slot.release();
      return;
    }
    Logs().i('Video poster[$eventId]: slot acquired');

    final player = Player(
      configuration: const PlayerConfiguration(
        logLevel: MPVLogLevel.error,
        muted: true,
      ),
    );
    final controller = VideoController(player);

    // setState ДО открытия Media: build() поставит `Video`-виджет в дерево,
    // Flutter compositor начнёт рендерить текстуру, mpv render-callback
    // будет тикать, VO заполнится настоящим кадром. Только после этого
    // `Player.screenshot()` вернёт что-то осмысленное (а не пустой буфер
    // 42614 байт прошлой headless-реализации).
    if (mounted) {
      setState(() {
        _player = player;
        _controller = controller;
      });
    }

    try {
      await controller.platform.future.timeout(const Duration(seconds: 5));
      Logs().i('Video poster[$eventId]: controller platform ready');

      // Постеру нужен лишь первый кадр: ограничиваем демуксер 8 MiB
      // (заведомо хватает для типичных битрейтов), не тянем весь файл.
      // После MMR-cutover сервер отдаёт Range нативно, но постер-путь всё
      // равно читает только голову — дальний seek тут не нужен.
      await setMpvProperty(player, 'cache', 'yes');
      await setMpvProperty(player, 'demuxer-max-bytes', '8388608');
      await setMpvProperty(player, 'demuxer-max-back-bytes', '0');

      Logs().i('Video poster[$eventId]: opening $url');
      await player.open(
        Media(url.toString(), httpHeaders: headers),
        play: true,
      );

      Logs().i('Video poster[$eventId]: awaiting first frame rendered');
      await controller.waitUntilFirstFrameRendered.timeout(
        const Duration(seconds: 20),
      );

      // `waitUntilFirstFrameRendered` срабатывает на Resize-event от
      // native side (libmpv узнал размеры через демуксер). Но реально
      // декодированный кадр в VO mpv может появиться чуть позже,
      // плюс у видео часто 1-2 чёрных кадра fade-in. 500 мс настоящего
      // playback гарантируют, что в VO лежит честная картинка.
      await Future.delayed(const Duration(milliseconds: 500));
      if (_disposed) return;

      final bytes = await player.screenshot(format: 'image/jpeg');
      // Защита от регрессии прошлой версии: «канонический чёрный буфер»
      // в headless-режиме был ровно 42614 байт. Настоящий 1920x800
      // first-frame JPEG идёт в десятки-сотни KB. Меньше 8 KB —
      // подозрительно (либо чёрный, либо ошибка), на диск не пишем,
      // negative cache, BlurHash остаётся.
      if (bytes == null || bytes.length < 8192) {
        Logs().w(
          'Video poster[$eventId]: suspicious screenshot '
          '(bytes=${bytes?.length}), marking negative',
        );
        _markPosterFailed(event);
        return;
      }

      final file = await VideoPosterCache.instance.storeBytes(event, bytes);
      Logs().i(
        'Video poster[$eventId]: saved ${bytes.length} bytes '
        'to ${file.path}',
      );
      if (!mounted) return;
      final dims = parseImageDimensions(bytes);
      if (dims != null) widget.onPosterDimensions?.call(dims);
      setState(() => _poster = file);
    } catch (e, s) {
      Logs().w('Video poster[$eventId]: extraction failed: $e', e, s);
      _markPosterFailed(event);
    } finally {
      // Снимаем `Video`-виджет ДО dispose-а Player, иначе VideoController
      // может ругаться на использование уже мёртвой текстуры.
      if (mounted) {
        setState(() {
          _player = null;
          _controller = null;
        });
      }
      await _disposePosterPlayer(player);
      slot.release();
      Logs().i('Video poster[$eventId]: slot released');
    }
  }

  @override
  void dispose() {
    _disposed = true;
    // Если виджет умер посередине экстракции, _bootstrap dispose-нет
    // Player в finally, но у нас уже не будет setState — нормально.
    // А если виджет умер ПОСЛЕ setState(_player=...), но ДО finally,
    // надо вручную dispose-нуть, иначе libmpv продолжит тянуть stream.
    final p = _player;
    _player = null;
    _controller = null;
    // Через единый владелец: если finally _bootstrap уже освободил этот Player —
    // повторно не трогаем (флаг), иначе освобождаем сейчас (fire-and-forget:
    // dispose() виджета синхронный, ждать нельзя).
    unawaited(_disposePosterPlayer(p));
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final poster = _poster;
    if (poster != null) {
      return Image.file(
        poster,
        width: widget.width,
        height: widget.height,
        fit: BoxFit.cover,
        // Если файл удалят между read и build — откатываемся к BlurHash,
        // а не показываем сломанную картинку.
        errorBuilder: (_, _, _) => BlurHash(
          blurhash: widget.blurHash,
          width: widget.width,
          height: widget.height,
          fit: BoxFit.cover,
        ),
      );
    }

    // Идёт экстракция (есть VideoController) или ещё не стартовала.
    // Если есть controller — монтируем Video под BlurHash: compositor
    // рендерит текстуру, mpv VO заполняется, screenshot отдаст
    // настоящий кадр. BlurHash полноразмерный сверху прячет «голый»
    // Video-виджет от пользователя.
    final ctrl = _controller;
    return SizedBox(
      width: widget.width,
      height: widget.height,
      child: Stack(
        fit: StackFit.expand,
        children: [
          if (ctrl != null)
            Video(
              controller: ctrl,
              fit: BoxFit.cover,
              controls: NoVideoControls,
            ),
          BlurHash(
            blurhash: widget.blurHash,
            width: widget.width,
            height: widget.height,
            fit: BoxFit.cover,
          ),
          // Терминальный провал экстракции постера: видимый значок в углу
          // вместо немого BlurHash. Тап по значку — разовый retry (свой
          // GestureDetector перехватывает тап, не открывая плеер). После
          // исчерпания — неинтерактивный «broken image». Плитка целиком
          // по-прежнему тапается для воспроизведения (play-кнопка в центре).
          if (_posterFailed && ctrl == null)
            Positioned(
              right: 6,
              bottom: 6,
              child: GestureDetector(
                onTap: _retried ? null : _retryPoster,
                child: Container(
                  padding: const EdgeInsets.all(4),
                  decoration: BoxDecoration(
                    color: Colors.black.withValues(alpha: 0.45),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Icon(
                    _retried ? Icons.broken_image_outlined : Icons.refresh,
                    size: 16,
                    color: Colors.white,
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class EventVideoPlayer extends StatefulWidget {
  final Event event;
  final Timeline? timeline;
  final Color? textColor;
  final Color? linkColor;
  final BorderRadius? borderRadius;

  /// Плашка времени (Liza-стиль) — в правом нижнем углу поверх превью.
  final Widget? timeOverlay;

  const EventVideoPlayer(
    this.event, {
    this.timeline,
    this.textColor,
    this.linkColor,
    this.borderRadius,
    this.timeOverlay,
    super.key,
  });

  static const String fallbackBlurHash = 'L5H2EC=PM+yV0g-mq.wG9c010J}I';

  @override
  State<EventVideoPlayer> createState() => _EventVideoPlayerState();
}

class _EventVideoPlayerState extends State<EventVideoPlayer> {
  MediaDimensions? _detectedPosterSize;

  @override
  void didUpdateWidget(covariant EventVideoPlayer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.event.eventId != widget.event.eventId ||
        oldWidget.event.content['url'] != widget.event.content['url']) {
      _detectedPosterSize = null;
    }
  }

  void _onPosterDimensions(MediaDimensions dims) {
    rememberVideoDimensions(widget.event.eventId, dims);
    if (!mounted || dims == _detectedPosterSize) return;
    setState(() => _detectedPosterSize = dims);
  }

  MediaDimensions? _resolveDimensions(Event event) {
    final fromContent = extractVideoDimensionsFromContent(event.content);
    if (fromContent != null) return fromContent;

    final pendingThumb = event.room.pendingSendThumbnails[event.eventId];
    if (pendingThumb != null) {
      final pw = pendingThumb.width;
      final ph = pendingThumb.height;
      if (pw != null && ph != null && pw > 0 && ph > 0) {
        return (width: pw, height: ph);
      }
      final parsed = parseImageDimensions(pendingThumb.bytes);
      if (parsed != null) return parsed;
    }

    return _detectedPosterSize ?? cachedVideoDimensions(event.eventId);
  }

  Widget _buildInfoBadge({
    required Duration? duration,
    required int? sizeBytes,
    required bool compactTile,
  }) {
    final parts = <String>[
      if (duration != null) formatVideoDuration(duration),
      if (!compactTile && sizeBytes != null && sizeBytes > 0)
        sizeBytes.toDouble().sizeString,
    ];
    final showIcon = parts.isEmpty || (duration == null && !compactTile);
    if (compactTile && parts.isEmpty) {
      return const SizedBox.shrink();
    }
    return DecoratedBox(
      key: const Key('video-preview-info-badge'),
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.56),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Padding(
        padding: EdgeInsets.symmetric(
          horizontal: compactTile ? 5 : 7,
          vertical: compactTile ? 2 : 3,
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (showIcon) ...[
              Icon(
                Icons.videocam_rounded,
                size: compactTile ? 11 : 13,
                color: Colors.white,
              ),
              if (parts.isNotEmpty) const SizedBox(width: 4),
            ],
            if (parts.isNotEmpty)
              Text(
                parts.join(' · '),
                style: TextStyle(
                  color: Colors.white,
                  fontSize: compactTile ? 10 : 11,
                  fontWeight: FontWeight.w600,
                  height: 1.15,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildPlayButton({
    required bool supportsVideoPlayer,
    required bool compactTile,
  }) {
    final diameter = compactTile ? 36.0 : 48.0;
    return Container(
      key: const Key('video-preview-play-button'),
      width: diameter,
      height: diameter,
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.52),
        shape: BoxShape.circle,
        border: Border.all(
          color: Colors.white.withValues(alpha: 0.28),
          width: 1.2,
        ),
      ),
      child: Icon(
        supportsVideoPlayer
            ? Icons.play_arrow_rounded
            : Icons.file_download_rounded,
        color: Colors.white,
        size: compactTile ? 22 : 30,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final event = widget.event;
    final theme = Theme.of(context);
    final supportsVideoPlayer = PlatformInfos.supportsVideoPlayer;

    final blurHash =
        (event.infoMap as Map<String, dynamic>).tryGet<String>(
          'xyz.amorgan.blurhash',
        ) ??
        EventVideoPlayer.fallbackBlurHash;
    final infoMap = event.content.tryGetMap<String, Object?>('info');
    final dims = _resolveDimensions(event);
    final durationInt = infoMap?.tryGet<int>('duration');
    final duration = durationInt == null || durationInt <= 0
        ? null
        : Duration(milliseconds: durationInt);
    final sizeBytes = infoMap?.tryGet<int>('size');

    final isInlineBotVideo =
        supportsVideoPlayer &&
        (infoMap?['fi.mau.loop'] == true ||
            infoMap?['fi.mau.autoplay'] == true);

    return LayoutBuilder(
      builder: (context, constraints) {
        final isTightTile =
            constraints.hasTightWidth && constraints.hasTightHeight;
        final double width;
        final double height;
        if (isTightTile) {
          width = constraints.maxWidth;
          height = constraints.maxHeight;
        } else {
          final maxW = constraints.maxWidth.isFinite
              ? min(288.0, constraints.maxWidth)
              : 288.0;
          final box = videoBubbleBox(
            w: dims?.width,
            h: dims?.height,
            maxWidth: maxW,
            maxHeight: 340.0,
          );
          width = box.width;
          height = box.height;
        }

        if (isInlineBotVideo) {
          return InlineBotVideo(
            event: event,
            autoplay:
                infoMap?['fi.mau.autoplay'] == true &&
                AppSettings.autoplayImages.value,
            loop: infoMap?['fi.mau.loop'] == true,
            label: 'GIF',
            width: width,
            height: height,
            timeOverlay: widget.timeOverlay,
            poster: event.hasThumbnail
                ? MxcImage(
                    event: event,
                    width: width,
                    height: height,
                    fit: BoxFit.cover,
                    onImageDimensions: _onPosterDimensions,
                  )
                : BlurHash(
                    blurhash: blurHash,
                    width: width,
                    height: height,
                    fit: BoxFit.cover,
                  ),
          );
        }

        final compactTile = isTightTile || width < 150 || height < 120;
        final resolvedRadius =
            widget.borderRadius ?? BorderRadius.circular(AppConfig.borderRadius);
        final pendingThumb = event.status.isSending
            ? event.room.pendingSendThumbnails[event.eventId]
            : null;

        final Widget posterWidget;
        if (pendingThumb != null) {
          posterWidget = Image.memory(
            pendingThumb.bytes,
            width: width,
            height: height,
            fit: BoxFit.cover,
            gaplessPlayback: true,
            errorBuilder: (_, _, _) => BlurHash(
              blurhash: blurHash,
              width: width,
              height: height,
              fit: BoxFit.cover,
            ),
          );
        } else if (event.hasThumbnail) {
          posterWidget = MxcImage(
            event: event,
            isThumbnail: true,
            width: width,
            height: height,
            fit: BoxFit.cover,
            onImageDimensions: _onPosterDimensions,
            placeholder: (context) => BlurHash(
              blurhash: blurHash,
              width: width,
              height: height,
              fit: BoxFit.cover,
            ),
          );
        } else {
          posterWidget = _VideoPosterImage(
            event: event,
            width: width,
            height: height,
            blurHash: blurHash,
            onPosterDimensions: _onPosterDimensions,
          );
        }

        final bubble = Material(
          color: Colors.black,
          clipBehavior: Clip.hardEdge,
          shape: RoundedRectangleBorder(
            borderRadius: resolvedRadius,
            side: isTightTile
                ? BorderSide.none
                : BorderSide(color: theme.dividerColor),
          ),
          child: InkWell(
            // Если плеер поддерживается — тап только ВОСПРОИЗВОДИТ видео во
            // встроенном просмотрщике (не гейтится). Fallback-ветка (плеер не
            // поддерживается платформой) — это явное сохранение файла на
            // устройство, и в защищённом канале мы его не даём.
            onTap: () {
              if (supportsVideoPlayer) {
                showDialog<void>(
                  context: context,
                  builder: (_) => ImageViewer(
                    event,
                    timeline: widget.timeline,
                    outerContext: context,
                  ),
                );
              } else if (!event.room.isContentProtected) {
                event.saveFile(context);
              }
            },
            borderRadius: resolvedRadius,
            child: SizedBox(
              key: const Key('video-preview-frame'),
              width: width,
              height: height,
              child: Hero(
                tag: event.eventId,
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    posterWidget,
                    Positioned.fill(
                      child: UploadStatusOverlay(
                        event: event,
                        compact: compactTile,
                        fallback: Center(
                          child: _buildPlayButton(
                            supportsVideoPlayer: supportsVideoPlayer,
                            compactTile: compactTile,
                          ),
                        ),
                      ),
                    ),
                    Positioned(
                      top: compactTile ? 4 : 8,
                      left: compactTile ? 4 : 8,
                      child: _buildInfoBadge(
                        duration: duration,
                        sizeBytes: sizeBytes,
                        compactTile: compactTile,
                      ),
                    ),
                    if (widget.timeOverlay != null)
                      Positioned(
                        bottom: 6,
                        right: 6,
                        child: widget.timeOverlay!,
                      ),
                  ],
                ),
              ),
            ),
          ),
        );

        if (isTightTile) return bubble;
        return AnimatedSize(
          duration: LizaThemes.animationDuration,
          curve: LizaThemes.animationCurve,
          alignment: Alignment.topLeft,
          child: bubble,
        );
      },
    );
  }
}

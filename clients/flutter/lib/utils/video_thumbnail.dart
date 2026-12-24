import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import 'package:cross_file/cross_file.dart';
import 'package:matrix/matrix.dart';
import 'package:universal_html/html.dart' as html;

/// `true`, если MIME-тип относится к видео.
bool isVideoMime(String? mime) => mime != null && mime.startsWith('video');

/// Результат разбора видео перед отправкой: постер + визуальные размеры +
/// длительность в миллисекундах.
class VideoSendMeta {
  final MatrixImageFile? thumbnail;
  final int? width;
  final int? height;
  final int? durationMs;

  const VideoSendMeta({
    this.thumbnail,
    this.width,
    this.height,
    this.durationMs,
  });

  bool get hasAny =>
      thumbnail != null ||
      (width != null && width! > 0 && height != null && height! > 0) ||
      (durationMs != null && durationMs! > 0);
}

/// Извлекает постер и метаданные видео (`width`, `height`, `durationMs`)
/// **на Web** через HTML5 `VideoElement` + `Canvas`. На нативных платформах
/// возвращает пустой [VideoSendMeta] (там метаданные даёт media_kit на desktop
/// или `video_compress` на mobile).
Future<VideoSendMeta> extractWebVideoMetadata(XFile file) async {
  if (!kIsWeb) return const VideoSendMeta();
  String? objectUrl;
  try {
    final bytes = await file.readAsBytes();
    objectUrl = html.Url.createObjectUrlFromBlob(html.Blob([bytes]));

    final video = html.VideoElement()
      ..src = objectUrl
      ..muted = true
      ..preload = 'auto';
    video.setAttribute('playsinline', 'true');
    video.load();

    await video.onLoadedMetadata.first.timeout(const Duration(seconds: 15));
    // `videoWidth`/`videoHeight` есть только в web-реализации DOM; через
    // `dynamic` обходим ограничение кросс-платформенного типа universal_html
    // (этот код исполняется лишь на Web — выше стоит `kIsWeb`-guard).
    final dynamic dynVideo = video;
    final width = (dynVideo.videoWidth as num?)?.toInt() ?? 0;
    final height = (dynVideo.videoHeight as num?)?.toInt() ?? 0;
    final durationSec = video.duration;
    final durationMs = (durationSec.isFinite && durationSec > 0)
        ? (durationSec * 1000).round()
        : null;
    if (width == 0 || height == 0) {
      Logs().w('Web video thumbnail: zero dimensions for ${file.name}');
      return VideoSendMeta(durationMs: durationMs);
    }

    // Перематываемся на ~0.1с — у первого кадра часто чёрный fade-in.
    video.currentTime = (durationSec.isFinite && durationSec > 0.3) ? 0.1 : 0.0;
    await video.onSeeked.first.timeout(const Duration(seconds: 15));

    final canvas = html.CanvasElement(width: width, height: height);
    canvas.context2D.drawImageScaled(
      video,
      0,
      0,
      width.toDouble(),
      height.toDouble(),
    );

    final dataUrl = canvas.toDataUrl('image/jpeg', 0.85);
    final base64Part = dataUrl.substring(dataUrl.indexOf(',') + 1);
    final jpeg = base64Decode(base64Part);
    if (jpeg.length < 1024) {
      Logs().w('Web video thumbnail: suspicious size ${jpeg.length}');
      return VideoSendMeta(
        width: width,
        height: height,
        durationMs: durationMs,
      );
    }
    return VideoSendMeta(
      thumbnail: MatrixImageFile(
        bytes: Uint8List.fromList(jpeg),
        name: 'thumbnail.jpg',
        mimeType: 'image/jpeg',
        width: width,
        height: height,
      ),
      width: width,
      height: height,
      durationMs: durationMs,
    );
  } catch (e, s) {
    Logs().w('Web video thumbnail generation failed', e, s);
    return const VideoSendMeta();
  } finally {
    if (objectUrl != null) html.Url.revokeObjectUrl(objectUrl);
  }
}

/// Генерирует JPEG-постер (первый кадр) видео **на Web**.
Future<MatrixImageFile?> generateWebVideoThumbnail(XFile file) async =>
    (await extractWebVideoMetadata(file)).thumbnail;

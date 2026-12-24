import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show visibleForTesting;

/// Геометрия медиа в пикселях (ширина × высота).
typedef MediaDimensions = ({int width, int height});

const int _videoDimensionsCacheMax = 256;
final Map<String, MediaDimensions> _videoDimensionsCache =
    <String, MediaDimensions>{};

/// Запоминает декодированные визуальные размеры видео/постера по `eventId`
/// в ограниченном LRU-кэше, чтобы полноэкранный просмотрщик знал пропорции
/// старых видео без `info.w/h` с первого кадра до декодирования постера.
void rememberVideoDimensions(String eventId, MediaDimensions dims) {
  if (eventId.isEmpty || dims.width <= 0 || dims.height <= 0) return;
  _videoDimensionsCache.remove(eventId);
  _videoDimensionsCache[eventId] = dims;
  while (_videoDimensionsCache.length > _videoDimensionsCacheMax) {
    _videoDimensionsCache.remove(_videoDimensionsCache.keys.first);
  }
}

/// Возвращает ранее запомненные визуальные размеры видео/постера для `eventId`.
MediaDimensions? cachedVideoDimensions(String eventId) =>
    _videoDimensionsCache[eventId];

/// Очищает in-memory кэш размеров видео (только для детерминированных тестов).
@visibleForTesting
void clearCachedVideoDimensions() => _videoDimensionsCache.clear();

int? _positiveInt(Object? raw) {
  if (raw is int && raw > 0) return raw;
  if (raw is num && raw.isFinite && raw > 0) return raw.round();
  return null;
}

/// Извлекает визуальные размеры видео из `content` Matrix-события:
/// сначала `info.w`/`info.h`, а при их отсутствии — `info.thumbnail_info.w/h`.
MediaDimensions? extractVideoDimensionsFromContent(
  Map<String, Object?> content,
) {
  final rawInfo = content['info'];
  if (rawInfo is! Map) return null;
  final w = _positiveInt(rawInfo['w']);
  final h = _positiveInt(rawInfo['h']);
  if (w != null && h != null) return (width: w, height: h);

  final rawThumbInfo = rawInfo['thumbnail_info'];
  if (rawThumbInfo is Map) {
    final tw = _positiveInt(rawThumbInfo['w']);
    final th = _positiveInt(rawThumbInfo['h']);
    if (tw != null && th != null) return (width: tw, height: th);
  }
  return null;
}

/// Вычисляет размер пузыря превью видео под реальное соотношение сторон кадра
/// (вертикальные 9:16, альбомные 16:9, квадратные 1:1 и т.д.) без обрезания
/// в квадрат до запуска и с мягкими нижними границами для читаемости оверлеев.
({double width, double height}) videoBubbleBox({
  required int? w,
  required int? h,
  double maxWidth = 288.0,
  double maxHeight = 340.0,
  double minWidth = 160.0,
  double minHeight = 120.0,
}) {
  final safeMaxW = maxWidth > 0 ? maxWidth : 288.0;
  final safeMaxH = maxHeight > 0 ? maxHeight : 340.0;
  final effectiveMinW = math.min(minWidth, safeMaxW);
  final effectiveMinH = math.min(minHeight, safeMaxH);

  // Без геометрии до декодирования постера — нейтральный формат 4:3,
  // а не огромный квадрат 300×300; как только придёт постер, бокс
  // перестроится под его точные пропорции.
  if (w == null || h == null || w <= 0 || h <= 0) {
    final fallbackW = math.min(264.0, safeMaxW);
    final fallbackH = math.min(fallbackW * 0.75, safeMaxH);
    return (
      width: fallbackW.clamp(effectiveMinW, safeMaxW),
      height: fallbackH.clamp(effectiveMinH, safeMaxH),
    );
  }

  final aspect = w / h;
  double width;
  double height;
  if (safeMaxW / aspect <= safeMaxH) {
    width = safeMaxW;
    height = safeMaxW / aspect;
  } else {
    height = safeMaxH;
    width = safeMaxH * aspect;
  }

  return (
    width: width.clamp(effectiveMinW, safeMaxW),
    height: height.clamp(effectiveMinH, safeMaxH),
  );
}

/// Вычисляет размер контейнера видео/заглушки в полноэкранном просмотрщике
/// по принципу `BoxFit.contain` внутри `maxWidth × maxHeight`: сохраняет
/// пропорции кадра и не выходит за границы экрана ни по ширине, ни по высоте.
///
/// При неизвестных `w`/`h` возвращает нейтральный `4:3` контейнер, полностью
/// помещающийся в доступную область (используется для BlurHash до прихода
/// постера).
({double width, double height}) videoViewerBox({
  required int? w,
  required int? h,
  required double maxWidth,
  required double maxHeight,
}) {
  final safeMaxW = maxWidth > 0 && maxWidth.isFinite ? maxWidth : 400.0;
  final safeMaxH = maxHeight > 0 && maxHeight.isFinite ? maxHeight : 300.0;
  final aspect = (w != null && h != null && w > 0 && h > 0)
      ? (w / h)
      : (4.0 / 3.0);
  if (safeMaxW / aspect <= safeMaxH) {
    return (width: safeMaxW, height: safeMaxW / aspect);
  }
  return (width: safeMaxH * aspect, height: safeMaxH);
}

/// Форматирует длительность видео для компактной плашки:
/// `0:07`, `1:23`, `12:05`, `1:04:09`.
String formatVideoDuration(Duration duration) {
  final totalSeconds = duration.inSeconds < 0 ? 0 : duration.inSeconds;
  final hours = totalSeconds ~/ 3600;
  final minutes = (totalSeconds % 3600) ~/ 60;
  final seconds = totalSeconds % 60;
  final secStr = seconds.toString().padLeft(2, '0');
  if (hours > 0) {
    final minStr = minutes.toString().padLeft(2, '0');
    return '$hours:$minStr:$secStr';
  }
  return '$minutes:$secStr';
}

/// Синхронно читает размеры картинки из заголовка байтов (PNG, JPEG + EXIF
/// orientation, WebP, GIF, BMP). Не декодирует пиксели и не бросает исключений.
MediaDimensions? parseImageDimensions(Uint8List bytes) {
  if (bytes.length < 10) return null;

  // PNG: 89 50 4E 47 0D 0A 1A 0A + IHDR (w at 16..19, h at 20..23).
  if (bytes.length >= 24 &&
      bytes[0] == 0x89 &&
      bytes[1] == 0x50 &&
      bytes[2] == 0x4E &&
      bytes[3] == 0x47 &&
      bytes[4] == 0x0D &&
      bytes[5] == 0x0A &&
      bytes[6] == 0x1A &&
      bytes[7] == 0x0A) {
    final w = _readUint32BE(bytes, 16);
    final h = _readUint32BE(bytes, 20);
    if (w > 0 && h > 0) return (width: w, height: h);
    return null;
  }

  // GIF: "GIF87a" / "GIF89a".
  if (bytes[0] == 0x47 &&
      bytes[1] == 0x49 &&
      bytes[2] == 0x46 &&
      bytes[3] == 0x38) {
    final w = _readUint16LE(bytes, 6);
    final h = _readUint16LE(bytes, 8);
    if (w > 0 && h > 0) return (width: w, height: h);
    return null;
  }

  // BMP: "BM".
  if (bytes.length >= 26 && bytes[0] == 0x42 && bytes[1] == 0x4D) {
    final w = _readInt32LE(bytes, 18);
    final h = _readInt32LE(bytes, 22).abs();
    if (w > 0 && h > 0) return (width: w, height: h);
    return null;
  }

  // WebP: "RIFF" <len> "WEBP".
  if (bytes.length >= 30 &&
      bytes[0] == 0x52 &&
      bytes[1] == 0x49 &&
      bytes[2] == 0x46 &&
      bytes[3] == 0x46 &&
      bytes[8] == 0x57 &&
      bytes[9] == 0x45 &&
      bytes[10] == 0x42 &&
      bytes[11] == 0x50) {
    return _parseWebpDimensions(bytes);
  }

  // JPEG: FF D8.
  if (bytes[0] == 0xFF && bytes[1] == 0xD8) {
    return _parseJpegDimensions(bytes);
  }

  return null;
}

MediaDimensions? _parseWebpDimensions(Uint8List bytes) {
  final c0 = bytes[12];
  final c1 = bytes[13];
  final c2 = bytes[14];
  final c3 = bytes[15];
  // VP8X (extended): width-1 at 24..26 (24-bit LE), height-1 at 27..29.
  if (c0 == 0x56 && c1 == 0x50 && c2 == 0x38 && c3 == 0x58) {
    if (bytes.length < 30) return null;
    final w = 1 + (bytes[24] | (bytes[25] << 8) | (bytes[26] << 16));
    final h = 1 + (bytes[27] | (bytes[28] << 8) | (bytes[29] << 16));
    if (w > 0 && h > 0) return (width: w, height: h);
    return null;
  }
  // VP8L (lossless): signature 0x2F at byte 20, packed 14-bit w-1 / h-1.
  if (c0 == 0x56 && c1 == 0x50 && c2 == 0x38 && c3 == 0x4C) {
    if (bytes.length < 25 || bytes[20] != 0x2F) return null;
    final b0 = bytes[21];
    final b1 = bytes[22];
    final b2 = bytes[23];
    final b3 = bytes[24];
    final w = 1 + (((b1 & 0x3F) << 8) | b0);
    final h = 1 + (((b3 & 0x0F) << 10) | (b2 << 2) | ((b1 & 0xC0) >> 6));
    if (w > 0 && h > 0) return (width: w, height: h);
    return null;
  }
  // VP8  (lossy): frame tag + start code 9D 01 2A at 23..25.
  if (c0 == 0x56 && c1 == 0x50 && c2 == 0x38 && c3 == 0x20) {
    if (bytes.length < 30) return null;
    if (bytes[23] != 0x9D || bytes[24] != 0x01 || bytes[25] != 0x2A) {
      return null;
    }
    final w = _readUint16LE(bytes, 26) & 0x3FFF;
    final h = _readUint16LE(bytes, 28) & 0x3FFF;
    if (w > 0 && h > 0) return (width: w, height: h);
    return null;
  }
  return null;
}

MediaDimensions? _parseJpegDimensions(Uint8List bytes) {
  var i = 2;
  var swapExif = false;

  while (i + 3 < bytes.length) {
    if (bytes[i] != 0xFF) {
      i++;
      continue;
    }
    while (i < bytes.length && bytes[i] == 0xFF) {
      i++;
    }
    if (i >= bytes.length) break;
    final marker = bytes[i++];

    // Standalone markers without payload length.
    if (marker == 0xD8 || marker == 0x01 || (marker >= 0xD0 && marker <= 0xD7)) {
      continue;
    }
    // EOI or SOS (scan data follows).
    if (marker == 0xD9 || marker == 0xDA) break;

    if (i + 1 >= bytes.length) break;
    final segLen = _readUint16BE(bytes, i);
    if (segLen < 2 || i + segLen > bytes.length) break;

    // APP1 EXIF orientation check.
    if (marker == 0xE1 && segLen >= 16) {
      final orientation = _readExifOrientation(bytes, i + 2, segLen - 2);
      if (orientation != null && orientation >= 5 && orientation <= 8) {
        swapExif = true;
      }
    }

    // SOF0..SOF3, SOF5..SOF7, SOF9..SOF11, SOF13..SOF15.
    final isSof =
        (marker >= 0xC0 && marker <= 0xC3) ||
        (marker >= 0xC5 && marker <= 0xC7) ||
        (marker >= 0xC9 && marker <= 0xCB) ||
        (marker >= 0xCD && marker <= 0xCF);
    if (isSof && segLen >= 7) {
      final h = _readUint16BE(bytes, i + 3);
      final w = _readUint16BE(bytes, i + 5);
      if (w > 0 && h > 0) {
        return swapExif ? (width: h, height: w) : (width: w, height: h);
      }
      return null;
    }

    i += segLen;
  }
  return null;
}

int? _readExifOrientation(Uint8List bytes, int start, int length) {
  if (length < 14) return null;
  // "Exif\0\0"
  if (bytes[start] != 0x45 ||
      bytes[start + 1] != 0x78 ||
      bytes[start + 2] != 0x69 ||
      bytes[start + 3] != 0x66 ||
      bytes[start + 4] != 0x00 ||
      bytes[start + 5] != 0x00) {
    return null;
  }
  final tiff = start + 6;
  final end = start + length;
  if (tiff + 8 > end) return null;

  final littleEndian = bytes[tiff] == 0x49 && bytes[tiff + 1] == 0x49;
  final bigEndian = bytes[tiff] == 0x4D && bytes[tiff + 1] == 0x4D;
  if (!littleEndian && !bigEndian) return null;

  int u16(int off) =>
      littleEndian ? _readUint16LE(bytes, off) : _readUint16BE(bytes, off);
  int u32(int off) =>
      littleEndian ? _readUint32LE(bytes, off) : _readUint32BE(bytes, off);

  if (u16(tiff + 2) != 0x002A) return null;
  final ifdOffset = u32(tiff + 4);
  final ifd = tiff + ifdOffset;
  if (ifd + 2 > end) return null;
  final entries = u16(ifd);
  for (var idx = 0; idx < entries; idx++) {
    final entry = ifd + 2 + idx * 12;
    if (entry + 12 > end) break;
    if (u16(entry) == 0x0112) {
      return u16(entry + 8);
    }
  }
  return null;
}

int _readUint16BE(Uint8List b, int o) => (b[o] << 8) | b[o + 1];
int _readUint16LE(Uint8List b, int o) => b[o] | (b[o + 1] << 8);
int _readUint32BE(Uint8List b, int o) =>
    (b[o] << 24) | (b[o + 1] << 16) | (b[o + 2] << 8) | b[o + 3];
int _readUint32LE(Uint8List b, int o) =>
    b[o] | (b[o + 1] << 8) | (b[o + 2] << 16) | (b[o + 3] << 24);
int _readInt32LE(Uint8List b, int o) {
  final v = _readUint32LE(b, o);
  return v >= 0x80000000 ? v - 0x100000000 : v;
}

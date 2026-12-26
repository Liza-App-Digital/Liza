import 'dart:typed_data';

import 'package:liza/utils/mp4_faststart.dart';

/// Решение пилотной клиентской подготовки MP4 при отправке (Этап 4 / P1).
enum Mp4PrepAction {
  /// Исходник уже H.264 8-bit с `moov` в начале — повторное кодирование не нужно.
  passThrough,

  /// Исходник совместим, но `moov` в хвосте — достаточно быстрого faststart-ремукса.
  remuxFaststartOnly,

  /// Требуется перекодирование в совместимый H.264 8-bit `yuv420p` (напр. HEVC/HDR).
  transcodeCompatible,

  /// Отправка «как файл» — оригинал всегда сохраняется без изменений.
  preserveOriginal,
}

/// Результат инспекции заголовков MP4-контейнера без внешнего ffmpeg.
class Mp4Inspection {
  final bool isMp4Container;
  final bool hasFaststart;
  final String? videoCodecFourcc; // 'avc1' | 'hvc1' | 'hev1' | 'av01' | ...
  final bool isHighBitDepthOrHdr;
  final int rotationDegrees;

  const Mp4Inspection({
    required this.isMp4Container,
    required this.hasFaststart,
    this.videoCodecFourcc,
    this.isHighBitDepthOrHdr = false,
    this.rotationDegrees = 0,
  });

  bool get isCompatibleH264 =>
      videoCodecFourcc == 'avc1' && !isHighBitDepthOrHdr;
}

/// Пилотный анализатор и подготовитель MP4 при отправке:
/// - Избегает повторного перекодирования уже совместимого H.264 8-bit;
/// - Сохраняет оригинал при отправке «как файл»;
/// - Определяет расположение `moov` vs `mdat`, кодек (`avc1`/`hvc1`/`hev1`) и
///   признаки 10-bit/HDR (бокс `colr` с BT.2020 / PQ / HLG) + поворот (`tkhd`).
abstract final class Mp4SendPrep {
  static Mp4Inspection inspect(Uint8List bytes) {
    if (bytes.length < 16) {
      return const Mp4Inspection(isMp4Container: false, hasFaststart: false);
    }
    final bd = ByteData.sublistView(bytes);
    var offset = 0;
    var hasFtyp = false;
    int? moovOffset;
    int? mdatOffset;
    int? moovStart;
    int? moovEnd;

    while (offset + 8 <= bytes.length) {
      var size = bd.getUint32(offset);
      final type = _fourcc(bytes, offset + 4);
      var headerLen = 8;
      if (size == 1) {
        if (offset + 16 > bytes.length) break;
        size = bd.getUint64(offset + 8);
        headerLen = 16;
      } else if (size == 0) {
        size = bytes.length - offset;
      }
      if (size < headerLen || offset + size > bytes.length) break;

      if (type == 'ftyp') hasFtyp = true;
      if (type == 'moov' && moovOffset == null) {
        moovOffset = offset;
        moovStart = offset + headerLen;
        moovEnd = offset + size;
      }
      if (type == 'mdat' && mdatOffset == null) mdatOffset = offset;
      offset += size;
    }

    if (!hasFtyp) {
      return const Mp4Inspection(isMp4Container: false, hasFaststart: false);
    }

    String? codec;
    var isHdr = false;
    var rotation = 0;
    if (moovStart != null && moovEnd != null) {
      final moovSlice = Uint8List.sublistView(bytes, moovStart, moovEnd);
      codec = _findVideoCodec(moovSlice);
      isHdr = _containsHdrSignaling(moovSlice);
      rotation = _extractRotationDegrees(moovSlice);
    }

    final hasFaststart =
        moovOffset != null && (mdatOffset == null || moovOffset < mdatOffset);

    return Mp4Inspection(
      isMp4Container: true,
      hasFaststart: hasFaststart,
      videoCodecFourcc: codec,
      isHighBitDepthOrHdr: isHdr,
      rotationDegrees: rotation,
    );
  }

  /// Выбрать действие подготовки для отправки.
  static Mp4PrepAction decide(
    Mp4Inspection info, {
    required bool sendAsFile,
    bool enableTranscodePilot = false,
  }) {
    if (sendAsFile) return Mp4PrepAction.preserveOriginal;
    if (!info.isMp4Container) {
      return enableTranscodePilot
          ? Mp4PrepAction.transcodeCompatible
          : Mp4PrepAction.passThrough;
    }
    if (info.isCompatibleH264) {
      return info.hasFaststart
          ? Mp4PrepAction.passThrough
          : Mp4PrepAction.remuxFaststartOnly;
    }
    if (enableTranscodePilot) return Mp4PrepAction.transcodeCompatible;
    return info.hasFaststart
        ? Mp4PrepAction.passThrough
        : Mp4PrepAction.remuxFaststartOnly;
  }

  /// Выполнить быструю клиентскую подготовку (без перекодирования: faststart-ремукс
  /// при необходимости). Возвращает исходные байты при `passThrough`/`preserveOriginal`.
  static ({Uint8List bytes, Mp4PrepAction action, Mp4Inspection inspection})
  prepareFast(Uint8List input, {required bool sendAsFile}) {
    final inspection = inspect(input);
    final action = decide(inspection, sendAsFile: sendAsFile);
    if (action == Mp4PrepAction.remuxFaststartOnly) {
      final remuxed = Mp4Faststart.process(input);
      if (remuxed != null) {
        return (bytes: remuxed, action: action, inspection: inspection);
      }
    }
    return (bytes: input, action: action, inspection: inspection);
  }

  static String _fourcc(Uint8List b, int off) =>
      String.fromCharCodes(b.sublist(off, off + 4));

  static String? _findVideoCodec(Uint8List moov) {
    for (final tag in const ['avc1', 'hvc1', 'hev1', 'av01', 'vp09']) {
      if (_containsAscii(moov, tag)) return tag;
    }
    return null;
  }

  /// Поиск признаков HDR/10-bit (Dolby Vision `dvcC`/`dvvC` или HLG/PQ в `colr`).
  static bool _containsHdrSignaling(Uint8List moov) {
    if (_containsAscii(moov, 'dvcC') || _containsAscii(moov, 'dvvC')) {
      return true;
    }
    // В `colr` с `nclx`: primaries=9 (BT.2020) или transfer=16 (PQ) / 18 (HLG).
    final nclxIdx = _indexOfAscii(moov, 'nclx');
    if (nclxIdx >= 0 && nclxIdx + 10 <= moov.length) {
      final bd = ByteData.sublistView(moov);
      final primaries = bd.getUint16(nclxIdx + 4);
      final transfer = bd.getUint16(nclxIdx + 6);
      if (primaries == 9 || transfer == 16 || transfer == 18) return true;
    }
    return false;
  }

  static int _extractRotationDegrees(Uint8List moov) {
    final idx = _indexOfAscii(moov, 'tkhd');
    if (idx < 0 || idx + 76 > moov.length) return 0;
    final version = moov[idx + 4];
    final matrixOff = idx + 4 + (version == 1 ? 52 : 40);
    if (matrixOff + 16 > moov.length) return 0;
    final bd = ByteData.sublistView(moov);
    final a = bd.getInt32(matrixOff);
    final b = bd.getInt32(matrixOff + 4);
    if (a == 0 && b == 0x00010000) return 90;
    if (a == -0x00010000 && b == 0) return 180;
    if (a == 0 && b == -0x00010000) return 270;
    return 0;
  }

  static bool _containsAscii(Uint8List haystack, String needle) =>
      _indexOfAscii(haystack, needle) >= 0;

  static int _indexOfAscii(Uint8List haystack, String needle) {
    final n = needle.codeUnits;
    outer:
    for (var i = 0; i <= haystack.length - n.length; i++) {
      for (var j = 0; j < n.length; j++) {
        if (haystack[i + j] != n[j]) continue outer;
      }
      return i;
    }
    return -1;
  }
}

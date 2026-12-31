import 'dart:typed_data';
import 'dart:ui' as ui;

/// Только для старых m.image с неверным info.size (LABA-3443).
/// Декодер может восстановить первый кадр даже у оборванного файла.
/// Поэтому сначала проверяем конец контейнера, в том числе без Content-Length.
bool _hasCompleteContainer(Uint8List bytes, bool transportSizeVerified) {
  final n = bytes.length;
  if (n < 12) return false;
  final data = ByteData.sublistView(bytes);
  if (data.getUint16(0) == 0xffd8) {
    return data.getUint16(n - 2) == 0xffd9; // JPEG EOI
  }
  if (data.getUint16(0) == 0x424d) {
    return data.getUint32(2, Endian.little) == n; // BMP из буфера Windows
  }
  switch (data.getUint32(0)) {
    case 0x89504e47: // PNG, последний блок IEND с нулевой длиной и CRC
      return data.getUint32(n - 12) == 0 &&
          data.getUint32(n - 8) == 0x49454e44 &&
          data.getUint32(n - 4) == 0xae426082;
    case 0x47494638: // GIF87a / GIF89a
      return bytes.last == 0x3b;
    case 0x52494646: // RIFF WebP
      return data.getUint32(8) == 0x57454250 &&
          data.getUint32(4, Endian.little) + 8 == n;
    default:
      // Иные форматы допускаем только при известной полной длине HTTP.
      return transportSizeVerified;
  }
}

/// Не доверяем имени и MIME. Проверяем декодирование, а сохраняем исходные
/// байты без преобразования, в том числе для анимированных изображений.
Future<bool> isCompleteImageAttachment(
  Uint8List bytes, {
  required bool transportSizeVerified,
}) async {
  if (!_hasCompleteContainer(bytes, transportSizeVerified)) return false;
  try {
    final codec = await ui.instantiateImageCodec(
      bytes,
      targetWidth: 1,
      targetHeight: 1,
    );
    try {
      final frame = await codec.getNextFrame();
      frame.image.dispose();
      return true;
    } finally {
      codec.dispose();
    }
  } catch (_) {
    return false;
  }
}

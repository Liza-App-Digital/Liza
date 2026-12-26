import 'package:flutter/foundation.dart';

import 'package:blurhash_dart/blurhash_dart.dart';
import 'package:image/image.dart' as img;
import 'package:matrix/matrix.dart';
import 'package:mime/mime.dart';

/// Безопасная реализация `Client.customImageResizer` (P-03, GlitchTip #2474).
///
/// В `matrix` 18.0.0 (`MatrixImageFile.resizeImplementation:233-236`) после
/// `decodeImage(arguments.bytes)` выполняется `copyResize(image!, ...)` без
/// проверки `image == null`. Для форматов, которые `package:image` не умеет
/// декодировать (HEIC/AVIF/SVG/повреждённые файлы), isolate падает с
/// `TypeError: Null check operator used on a null value`.
///
/// Здесь декодирование выполняется ровно один раз (без двойной траты CPU/RAM),
/// а при неподдерживаемом/битом изображении возвращается `null` — штатный
/// контракт SDK (`generateThumbnail` вернёт `null`, `MatrixImageFile.shrink`
/// сохранит исходные байты `?? image`, `sendFileEvent` продолжит отправку).
MatrixImageFileResizedResponse? safeResizeImageSync(
  MatrixImageFileResizeArguments arguments,
) {
  try {
    if (arguments.bytes.isEmpty || arguments.maxDimension <= 0) return null;
    final image = img.decodeImage(arguments.bytes);
    if (image == null || image.width <= 0 || image.height <= 0) return null;

    final resized = img.copyResize(
      image,
      height: image.height > image.width ? arguments.maxDimension : null,
      width: image.width >= image.height ? arguments.maxDimension : null,
    );

    final encoded = img.encodeNamedImage(arguments.fileName, resized);
    if (encoded == null) return null;
    final bytes = Uint8List.fromList(encoded);
    return MatrixImageFileResizedResponse(
      bytes: bytes,
      width: resized.width,
      height: resized.height,
      originalHeight: image.height,
      originalWidth: image.width,
      mimeType: lookupMimeType(arguments.fileName),
      blurhash: arguments.calcBlurhash
          ? BlurHash.encode(resized, numCompX: 4, numCompY: 3).hash
          : null,
    );
  } catch (_) {
    return null;
  }
}

/// Запускает [safeResizeImageSync] в фоновом isolate на native и напрямую на Web.
Future<MatrixImageFileResizedResponse?> safeResizeImage(
  MatrixImageFileResizeArguments arguments,
) async {
  if (kIsWeb) return safeResizeImageSync(arguments);
  return compute(safeResizeImageSync, arguments);
}

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:matrix/matrix.dart' show Logs;

/// Подмена для тестов: позволяет имитировать отказ `PlatformException(copy_fail)`.
@visibleForTesting
Future<void> Function(ClipboardData data)? clipboardSetDataOverride;

/// Безопасная запись текста в системный буфер обмена (GT-2507).
///
/// На Web Chrome/Safari `navigator.clipboard.writeText` отклоняется с
/// `PlatformException(copy_fail)`, если документ потерял фокус или истёк
/// user gesture после `await`. Возвращает `true` только при подтверждённой
/// записи, никогда не логирует само содержимое буфера и не пробрасывает
/// `PlatformException` в root zone / GlitchTip.
Future<bool> copyTextToClipboard(String text) async {
  try {
    final writer = clipboardSetDataOverride ?? Clipboard.setData;
    await writer(ClipboardData(text: text));
    return true;
  } on PlatformException catch (e) {
    Logs().w('[Clipboard] setData rejected: code=${e.code}');
    return false;
  } catch (e) {
    Logs().w('[Clipboard] setData failed: ${e.runtimeType}');
    return false;
  }
}

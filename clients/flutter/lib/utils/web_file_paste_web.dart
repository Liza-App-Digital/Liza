import 'dart:js_interop';

import 'package:cross_file/cross_file.dart';
import 'package:web/web.dart' as web;

import 'package:liza/utils/clipboard_paste.dart';

/// Файлы и картинки из события `paste` браузера. `navigator.clipboard` просит
/// разрешение, а отказ обрывал вставку целиком, даже текста (GlitchTip #2386);
/// событие вставки разрешения не требует. Текст не трогаем — его вставляет сам
/// браузер. Возвращает отписку.
void Function() listenWebFilePaste({
  required bool Function() enabled,
  required void Function(List<XFile> files) onFiles,
}) {
  final listener = ((web.ClipboardEvent event) {
    final data = event.clipboardData;
    if (data == null || data.files.length == 0 || !enabled()) return;
    if (isUrlText(data.getData('text/plain'))) return;
    event.preventDefault();
    onFiles([
      for (var i = 0; i < data.files.length; i++)
        _toXFile(data.files.item(i)!, i),
    ]);
  }).toJS;
  final options = web.AddEventListenerOptions(capture: true);
  web.document.addEventListener('paste', listener, options);
  return () => web.document.removeEventListener('paste', listener, options);
}

XFile _toXFile(web.File file, int index) => XFile(
  web.URL.createObjectURL(file),
  name: materializedClipboardName(file.name, file.type, index),
  mimeType: file.type,
  length: file.size,
);

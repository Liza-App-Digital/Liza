import 'dart:js_interop';

import 'package:flutter/services.dart';
import 'package:web/web.dart' as web;

bool _installed = false;

/// `desktop_drop` 0.7.0 на Web ждёт запись файловой системы у КАЖДОГО элемента
/// и падает на `null`, если бросили текст, ссылку или картинку с сайта (у неё
/// рядом с файлом лежат строки): файл терялся, а зона «перетащите» не
/// закрывалась. Такой сброс разбираем сами, обычные файлы и папки — плагин.
/// Обновить плагин нельзя малой ценой: с 0.9 другой API на всех платформах.
void installWebDropGuard() {
  if (_installed) return;
  _installed = true;
  // Capture на window срабатывает раньше `window.ondrop` плагина.
  web.window.addEventListener(
    'drop',
    ((web.DragEvent event) => _onDrop(event)).toJS,
    web.AddEventListenerOptions(capture: true),
  );
}

void _onDrop(web.DragEvent event) {
  final items = event.dataTransfer?.items;
  if (items == null) return;
  final files = <web.File>[];
  var pluginCanHandle = true;
  for (var i = 0; i < items.length; i++) {
    final item = items[i];
    final entry = item.webkitGetAsEntry();
    if (entry == null) pluginCanHandle = false;
    if (item.kind != 'file' || entry?.isDirectory == true) continue;
    final file = item.getAsFile();
    if (file != null) files.add(file);
  }
  if (pluginCanHandle) return;
  event
    ..preventDefault()
    ..stopImmediatePropagation();
  if (files.isEmpty) {
    _send('exited', [event.clientX.toDouble(), event.clientY.toDouble()]);
    return;
  }
  _send('performOperation_web', [
    for (final file in files)
      {
        'uri': web.URL.createObjectURL(file),
        'children': const <Object>[],
        'data': null,
        'name': file.name,
        'type': file.type,
        'size': file.size,
        'relativePath': file.name,
        'lastModified': file.lastModified,
      },
  ]);
}

/// Тот же вызов, каким плагин сообщает о сбросе своему `DropTarget`.
void _send(String method, Object arguments) =>
    ServicesBinding.instance.channelBuffers.push(
      'desktop_drop',
      const StandardMethodCodec().encodeMethodCall(
        MethodCall(method, arguments),
      ),
      (_) {},
    );

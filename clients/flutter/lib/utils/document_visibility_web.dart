import 'dart:js_interop';

import 'package:flutter/foundation.dart';
import 'package:web/web.dart' as web;

/// Web: текущее состояние видимости вкладки браузера (`document.visibilityState`).
bool? currentDocumentHidden() {
  try {
    return web.document.visibilityState == 'hidden';
  } catch (_) {
    return null;
  }
}

/// Web: подписка на `document.visibilitychange`. Возвращает функцию отписки.
VoidCallback? listenDocumentVisibility(void Function(bool hidden) onChange) {
  try {
    final JSFunction listener = ((web.Event _) {
      final hidden = currentDocumentHidden();
      if (hidden != null) onChange(hidden);
    }).toJS;
    web.document.addEventListener('visibilitychange', listener);
    return () {
      try {
        web.document.removeEventListener('visibilitychange', listener);
      } catch (_) {}
    };
  } catch (_) {
    return null;
  }
}

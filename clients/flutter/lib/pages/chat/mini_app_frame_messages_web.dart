import 'dart:js_interop';

import 'package:web/web.dart' as web;

@JS('JSON.stringify')
external JSString _stringify(JSAny? value);

/// Плагин flutter_inappwebview_web присваивает iframe этот id по номеру
/// представления. Отправляем только ему и только на адрес из каталога.
void postMiniAppFrameEvent(String viewId, String origin, String event) {
  final frame = web.document.getElementById('flutter_inappwebview-$viewId');
  if (frame != null && frame.isA<web.HTMLIFrameElement>()) {
    (frame as web.HTMLIFrameElement).contentWindow?.postMessage(
      event.toJS,
      origin.toJS,
    );
  }
}

/// На Web мини-апп живёт в iframe с чужого домена: `__lizaBridge` туда не
/// подложить, и SDK страницы шлёт события `window.parent.postMessage(
/// '{"eventType":…,"eventData":…}')`. Принимаем только сообщения с origin
/// открытого мини-аппа. Возвращает функцию отписки.
void Function() listenMiniAppFrameMessages(
  String origin,
  void Function(String rawMessage) onMessage, {
  String? viewId,
}) {
  void handle(web.MessageEvent event) {
    if (event.origin != origin) return;
    if (viewId != null) {
      final frame = web.document.getElementById('flutter_inappwebview-$viewId');
      // dart2js при != читает служебное поле чужого окна и получает
      // SecurityError. Сравниваем WindowProxy по ссылке через JS ===.
      final source = event.source;
      if (frame == null ||
          !frame.isA<web.HTMLIFrameElement>() ||
          source == null ||
          !source
              .strictEquals((frame as web.HTMLIFrameElement).contentWindow)
              .toDart) {
        return;
      }
    }
    final data = event.data;
    if (data.isA<JSString>()) {
      onMessage((data as JSString).toDart);
    } else if (data != null && data.isA<JSObject>()) {
      onMessage(_stringify(data).toDart);
    }
  }

  final listener = handle.toJS;
  web.window.addEventListener('message', listener);
  return () => web.window.removeEventListener('message', listener);
}

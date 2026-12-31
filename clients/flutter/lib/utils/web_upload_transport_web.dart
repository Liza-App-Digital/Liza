import 'dart:async';
import 'dart:js_interop';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:matrix/matrix.dart';
import 'package:web/web.dart' as web;

import 'package:liza/utils/staged_media_sender.dart';
import 'package:liza/utils/web_upload_transport.dart';

/// Заголовки, которые браузер запрещает выставлять вручную в XHR.
const Set<String> _forbiddenBrowserHeaders = {
  'content-length',
  'host',
  'user-agent',
  'connection',
  'accept-encoding',
  'origin',
  'referer',
};

WebMediaUploadFn? get platformWebMediaUpload => _webUploadWithXhr;

/// Прямая отправка `POST /_matrix/media/.../upload` в Web через
/// `XMLHttpRequest` (`package:web`):
/// - отдаёт реальный `xhr.upload.onprogress` (`loaded`/`total`/`lengthComputable`);
/// - сигнализирует `onBodyDone` при `xhr.upload.onload`;
/// - мгновенно вызывает `xhr.abort()` при пользовательской отмене или
///   срабатывании `UploadStallGuard.abortTrigger`, даже если по сети не пришло
///   ни одного события (LABA-3440).
Future<http.StreamedResponse> _webUploadWithXhr(
  http.BaseRequest request, {
  required WebUploadProgressCallback onProgress,
  required VoidCallback onBodyDone,
  required Future<void> abortTrigger,
  required bool Function() isCanceled,
  void Function(VoidCallback abort)? onRegisterAbort,
}) async {
  if (isCanceled()) {
    throw MatrixException.fromJson({
      'errcode': 'M_UNKNOWN',
      'error': 'Upload canceled by user',
    });
  }

  // Извлекаем байты без лишнего копирования для `http.Request`.
  final Uint8List bodyBytes;
  if (request is http.Request) {
    bodyBytes = request.bodyBytes;
  } else {
    bodyBytes = await request.finalize().toBytes();
  }

  if (isCanceled()) {
    throw MatrixException.fromJson({
      'errcode': 'M_UNKNOWN',
      'error': 'Upload canceled by user',
    });
  }

  final xhr = web.XMLHttpRequest();
  final completer = Completer<http.StreamedResponse>();
  var finished = false;
  var abortedByUser = false;
  var abortedByGuard = false;
  var bodyDoneNotified = false;

  void cleanup() {
    xhr.upload.onprogress = null;
    xhr.upload.onload = null;
    xhr.onload = null;
    xhr.onerror = null;
    xhr.onabort = null;
    xhr.ontimeout = null;
  }

  void completeError(Object error) {
    if (finished) return;
    finished = true;
    cleanup();
    completer.completeError(error);
  }

  void completeResponse(http.StreamedResponse response) {
    if (finished) return;
    finished = true;
    cleanup();
    completer.complete(response);
  }

  void doAbort({required bool byUser}) {
    if (finished) return;
    if (byUser) {
      abortedByUser = true;
    } else {
      abortedByGuard = true;
    }
    try {
      xhr.abort();
    } catch (_) {}
    if (byUser) {
      completeError(
        MatrixException.fromJson({
          'errcode': 'M_UNKNOWN',
          'error': 'Upload canceled by user',
        }),
      );
    } else {
      completeError(http.RequestAbortedException(request.url));
    }
  }

  onRegisterAbort?.call(() => doAbort(byUser: true));
  if (finished || isCanceled()) {
    doAbort(byUser: true);
    return completer.future;
  }

  unawaited(
    abortTrigger.then<void>(
      (_) {
        if (!finished) {
          doAbort(byUser: isCanceled());
        }
      },
      onError: (_) {},
    ),
  );

  xhr.open(request.method, request.url.toString(), true);
  xhr.responseType = 'arraybuffer';
  xhr.withCredentials = false;

  request.headers.forEach((key, value) {
    if (!_forbiddenBrowserHeaders.contains(key.toLowerCase())) {
      try {
        xhr.setRequestHeader(key, value);
      } catch (_) {}
    }
  });

  xhr.upload.onprogress = ((web.ProgressEvent event) {
    if (finished) return;
    final loaded = event.loaded;
    final computable = event.lengthComputable;
    final total = computable && event.total > 0 ? event.total : null;
    onProgress(loaded, total, computable);
  }).toJS;

  xhr.upload.onload = ((web.ProgressEvent _) {
    if (finished || bodyDoneNotified) return;
    bodyDoneNotified = true;
    onBodyDone();
  }).toJS;

  xhr.onload = ((web.ProgressEvent _) {
    if (finished) return;
    if (!bodyDoneNotified) {
      bodyDoneNotified = true;
      onBodyDone();
    }
    final headers = _parseResponseHeaders(xhr.getAllResponseHeaders());
    final rawResponse = xhr.response;
    final Uint8List responseBytes;
    if (rawResponse != null && rawResponse.isA<JSArrayBuffer>()) {
      responseBytes = (rawResponse as JSArrayBuffer).toDart.asUint8List();
    } else {
      responseBytes = Uint8List(0);
    }
    final status = xhr.status;
    if (status == 0) {
      completeError(
        http.ClientException('XMLHttpRequest error (status 0)', request.url),
      );
      return;
    }
    completeResponse(
      http.StreamedResponse(
        Stream.value(responseBytes),
        status,
        contentLength: responseBytes.length,
        request: request,
        headers: headers,
        reasonPhrase: xhr.statusText,
      ),
    );
  }).toJS;

  xhr.onerror = ((web.ProgressEvent _) {
    if (finished) return;
    if (abortedByUser || isCanceled()) {
      completeError(
        MatrixException.fromJson({
          'errcode': 'M_UNKNOWN',
          'error': 'Upload canceled by user',
        }),
      );
      return;
    }
    if (abortedByGuard) {
      completeError(http.RequestAbortedException(request.url));
      return;
    }
    completeError(http.ClientException('XMLHttpRequest error', request.url));
  }).toJS;

  xhr.onabort = ((web.ProgressEvent _) {
    if (finished) return;
    if (abortedByUser || isCanceled()) {
      completeError(
        MatrixException.fromJson({
          'errcode': 'M_UNKNOWN',
          'error': 'Upload canceled by user',
        }),
      );
      return;
    }
    completeError(http.RequestAbortedException(request.url));
  }).toJS;

  xhr.ontimeout = ((web.ProgressEvent _) {
    if (finished) return;
    completeError(
      http.ClientException('XMLHttpRequest timeout', request.url),
    );
  }).toJS;

  // В dart2js/DDC `_UnmodifiableUint8ListView.toJS` бросает TypeError
  // (ожидается `NativeUint8List`). Извлекаем zero-copy backing `NativeUint8List`
  // (0 байт копирования на 49–146 МБ), с fallback-копией для сторонних view.
  final unwrapped = unwrapBytesForWebXhr(bodyBytes);
  JSUint8Array jsPayload;
  try {
    jsPayload = unwrapped.toJS;
  } catch (_) {
    jsPayload = Uint8List.fromList(unwrapped).toJS;
  }
  xhr.send(jsPayload);

  return completer.future;
}

Map<String, String> _parseResponseHeaders(String raw) {
  final headers = <String, String>{};
  if (raw.isEmpty) return headers;
  for (final line in raw.split('\r\n')) {
    if (line.isEmpty) continue;
    final sep = line.indexOf(':');
    if (sep <= 0) continue;
    final name = line.substring(0, sep).trim().toLowerCase();
    final value = line.substring(sep + 1).trim();
    if (name.isEmpty) continue;
    final existing = headers[name];
    headers[name] = existing == null ? value : '$existing, $value';
  }
  return headers;
}

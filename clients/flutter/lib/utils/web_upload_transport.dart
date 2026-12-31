import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import 'package:liza/utils/web_upload_transport_stub.dart'
    if (dart.library.js_interop) 'package:liza/utils/web_upload_transport_web.dart'
    as impl;

/// Колбэк реального прогресса передачи байтов из браузерного XHR.
typedef WebUploadProgressCallback =
    void Function(int loaded, int? total, bool lengthComputable);

/// Сигнатура транспорта загрузки медиа в Web (на проде — `XMLHttpRequest`,
/// в unit-тестах — инжектируемый фейк).
typedef WebMediaUploadFn =
    Future<http.StreamedResponse> Function(
      http.BaseRequest request, {
      required WebUploadProgressCallback onProgress,
      required VoidCallback onBodyDone,
      required Future<void> abortTrigger,
      required bool Function() isCanceled,
      void Function(VoidCallback abort)? onRegisterAbort,
    });

/// Возвращает реализацию Web XHR транспорта на Web и `null` на нативных
/// платформах (где используется `IOClient` + backpressure `_rechunk`).
WebMediaUploadFn? get defaultWebMediaUpload => impl.platformWebMediaUpload;

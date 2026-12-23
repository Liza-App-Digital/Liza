import 'dart:async';
import 'dart:io';

import 'package:cupertino_http/cupertino_http.dart';
import 'package:http/http.dart' as http;
import 'package:flutter/foundation.dart';
import 'package:matrix/matrix.dart';

import 'package:liza/utils/connect_guard_client.dart';

/// NSURLSession-транспорт для iOS/macOS; null на прочих платформах и при
/// сбое создания (тогда вызывающий берёт Dart-стек).
http.Client? createNativeHttpTransport() {
  if (!Platform.isIOS && !Platform.isMacOS) return null;
  try {
    // ephemeral: без дискового кэша и cookie — у Dart-стека их тоже нет, а
    // URLCache мог бы отдать устаревший ответ на GET.
    final config = URLSessionConfiguration.ephemeralSessionConfiguration()
      ..requestCachePolicy =
          NSURLRequestCachePolicy.NSURLRequestReloadIgnoringLocalCacheData
      ..httpShouldSetCookies = false
      // Простой без единого байта. Long-poll sync держит ответ до 30 с, SDK
      // сам бросает ожидание через 40 с — 60 с не мешают ему и убивают
      // повисшее соединение, которое Dart-стек держал бы до TCP-таймаута ОС.
      // Установку соединения ограничивает [ConnectGuardClient].
      ..timeoutIntervalForRequest = const Duration(seconds: 60);
    // Протокол согласован — соединение (TCP + TLS) было. Метрики приходят до
    // ошибки запроса, в том числе при отмене.
    final connected = Expando<bool>();
    return GracefulCloseClient(
      ConnectGuardClient(
        CupertinoClient.fromSessionConfiguration(
          config,
          onMetrics: (request, task, metrics) => connected[request] =
              task.countOfBytesSent > 0 ||
              metrics.transactionMetrics.any(
                (t) => t.networkProtocolName != null,
              ),
        ),
        connected: (request) => connected[request],
      ),
    );
  } catch (e, s) {
    Logs().e('[http-stack] NSURLSession недоступен', e, s);
    return null;
  }
}

/// `close()` как у `IOClient`: начатые запросы доживают, новые отклоняются.
/// `CupertinoClient.close()` при живых запросах бросает `StateError`, а Лиза
/// закрывает клиенты на ходу (`_refreshHttpClients`, выход, dispose сервисов).
class GracefulCloseClient extends http.BaseClient {
  GracefulCloseClient(this._inner);

  final http.Client _inner;
  int _running = 0;
  bool _closing = false;
  bool _closed = false;

  @visibleForTesting
  static Duration retryEvery = const Duration(seconds: 1);

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (_closing) {
      throw http.ClientException(
        'HTTP request failed. Client is already closed.',
        request.url,
      );
    }
    _running++;
    final http.StreamedResponse response;
    try {
      response = await _inner.send(request);
    } catch (_) {
      _finished();
      rethrow;
    }
    var counted = true;
    void finish() {
      if (!counted) return;
      counted = false;
      _finished();
    }

    final body = StreamController<List<int>>(sync: true);
    body.onListen = () {
      final sub = response.stream.listen(
        body.add,
        onError: body.addError,
        onDone: () {
          finish();
          body.close();
        },
      );
      body
        ..onPause = sub.pause
        ..onResume = sub.resume
        ..onCancel = () {
          finish();
          return sub.cancel();
        };
    };
    return http.StreamedResponse(
      body.stream,
      response.statusCode,
      contentLength: response.contentLength,
      request: response.request,
      headers: response.headers,
      isRedirect: response.isRedirect,
      persistentConnection: response.persistentConnection,
      reasonPhrase: response.reasonPhrase,
    );
  }

  void _finished() {
    _running--;
    if (_closing && _running == 0) _closeInner(30);
  }

  @override
  void close() {
    if (_closing) return;
    _closing = true;
    if (_running == 0) _closeInner(30);
  }

  // Задача NSURLSession снимается с учёта чуть позже конца потока ответа:
  // на этом окне `close()` ещё бросает — повторяем несколько раз.
  void _closeInner(int attemptsLeft) {
    if (_closed) return;
    try {
      _inner.close();
      _closed = true;
    } on StateError {
      if (attemptsLeft <= 0) return;
      Future.delayed(retryEvery, () => _closeInner(attemptsLeft - 1));
    }
  }
}

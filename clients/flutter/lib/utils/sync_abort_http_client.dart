import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

class _ActiveSyncEntry {
  _ActiveSyncEntry({
    required this.abort,
    required this.epoch,
    this.clientTag,
  });

  final Completer<void> abort;
  final int epoch;
  final String? clientTag;
  void Function()? onAbortStream;
}

/// Адресная отмена зависшего long-poll `/sync` при смене маршрута, сети,
/// HTTP-стека или пробуждении Mac (LABA-3372 P0-4 / P1-5).
///
/// Не трогает параллельные загрузки/выгрузки файлов и не ломает `_currentSync`
/// внутри Matrix SDK:
/// - отслеживает принадлежность запроса [clientTag] и поколению транспорта
///   [transportEpoch], чтобы отмена для одного аккаунта/поколения не рвала
///   свежий `/sync` другого аккаунта;
/// - удерживает регистрацию запроса до полного завершения или отмены потока
///   тела ответа, поэтому зависание после заголовков тоже адресно отменяется.
class SyncAbortHttpClient extends http.BaseClient {
  SyncAbortHttpClient(this._inner, {this.clientTag, int? transportEpoch})
    : transportEpoch = transportEpoch ?? _currentEpoch;

  final http.Client _inner;
  final String? clientTag;
  final int transportEpoch;

  static int _currentEpoch = 0;
  static final Set<_ActiveSyncEntry> _activeSyncs = {};

  /// Текущее глобальное поколение транспорта.
  static int get currentEpoch => _currentEpoch;

  /// Прервать висящие HTTP-запросы `/sync` (смена сети/стека/wake).
  ///
  /// - Если передан [clientTag], отменяются только `/sync` этого клиента.
  /// - Если передан [maxEpoch], отменяются только `/sync` с `epoch <= maxEpoch`.
  /// - По умолчанию инкрементирует [_currentEpoch] и отменяет только запросы
  ///   предшествующих поколений (не затрагивая запросы, стартовавшие после).
  static int abortStaleSyncs({String? clientTag, int? maxEpoch}) {
    final cutoff = maxEpoch ?? _currentEpoch++;
    var aborted = 0;
    for (final entry in _activeSyncs.toList()) {
      if (clientTag != null && entry.clientTag != clientTag) continue;
      if (entry.epoch > cutoff) continue;
      if (!entry.abort.isCompleted) {
        entry.abort.complete();
        aborted++;
      }
      entry.onAbortStream?.call();
    }
    return aborted;
  }

  /// Отменить активные `/sync` только данного экземпляра клиента.
  int abortOwnedSyncs() =>
      abortStaleSyncs(clientTag: clientTag, maxEpoch: transportEpoch);

  @visibleForTesting
  static int get activeSyncCount => _activeSyncs.length;

  @visibleForTesting
  static void resetForTest() {
    _activeSyncs.clear();
    _currentEpoch = 0;
  }

  @visibleForTesting
  static bool isSyncRequest(http.BaseRequest request) =>
      request.method == 'GET' && request.url.path.endsWith('/sync');

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (!isSyncRequest(request)) {
      return _inner.send(request);
    }
    final abort = Completer<void>();
    final entry = _ActiveSyncEntry(
      abort: abort,
      epoch: transportEpoch,
      clientTag: clientTag,
    );
    if (request case http.Abortable(:final abortTrigger?)) {
      unawaited(
        abortTrigger.whenComplete(() {
          if (!abort.isCompleted) abort.complete();
          entry.onAbortStream?.call();
        }),
      );
    }
    _activeSyncs.add(entry);
    final wrapped = _wrapWithAbort(request, abort.future);
    final http.StreamedResponse response;
    try {
      response = await _inner.send(wrapped);
    } catch (_) {
      _activeSyncs.remove(entry);
      rethrow;
    }

    if (abort.isCompleted) {
      _activeSyncs.remove(entry);
      unawaited(response.stream.drain<void>().catchError((_) {}));
      throw http.RequestAbortedException(request.url);
    }

    // Держим запись активной до полного завершения/отмены потока ответа,
    // чтобы зависание на чтении тела `/sync` также отменялось адресно.
    var finished = false;
    StreamSubscription<List<int>>? sub;
    late final StreamController<List<int>> controller;

    void release() {
      if (finished) return;
      finished = true;
      entry.onAbortStream = null;
      _activeSyncs.remove(entry);
    }

    void abortBody() {
      if (finished) return;
      release();
      unawaited(sub?.cancel());
      if (!controller.isClosed) {
        controller.addError(http.RequestAbortedException(request.url));
        unawaited(controller.close());
      }
    }

    entry.onAbortStream = abortBody;
    controller = StreamController<List<int>>(
      sync: true,
      onListen: () {
        if (abort.isCompleted) {
          abortBody();
          return;
        }
        sub = response.stream.listen(
          controller.add,
          onError: (Object e, StackTrace s) {
            release();
            if (!controller.isClosed) {
              controller.addError(e, s);
              unawaited(controller.close());
            }
          },
          onDone: () {
            release();
            if (!controller.isClosed) {
              unawaited(controller.close());
            }
          },
        );
        controller
          ..onPause = sub!.pause
          ..onResume = sub!.resume;
      },
      onCancel: () {
        release();
        return sub?.cancel();
      },
    );

    return http.StreamedResponse(
      controller.stream,
      response.statusCode,
      contentLength: response.contentLength,
      request: response.request,
      headers: response.headers,
      isRedirect: response.isRedirect,
      persistentConnection: response.persistentConnection,
      reasonPhrase: response.reasonPhrase,
    );
  }

  static http.BaseRequest _wrapWithAbort(
    http.BaseRequest request,
    Future<void> trigger,
  ) {
    final copy = http.AbortableRequest(
      request.method,
      request.url,
      abortTrigger: trigger,
    )
      ..headers.addAll(request.headers)
      ..followRedirects = request.followRedirects
      ..maxRedirects = request.maxRedirects
      ..persistentConnection = request.persistentConnection;
    if (request is http.Request && request.bodyBytes.isNotEmpty) {
      copy.bodyBytes = request.bodyBytes;
    }
    return copy;
  }

  @override
  void close() => _inner.close();
}

import 'dart:async';

import 'package:http/http.dart' as http;

import 'package:liza/utils/net_error_class.dart';

/// Лимит на УСТАНОВКУ соединения для нативного стека iOS/macOS.
///
/// У NSURLSession есть только таймаут простоя (60 с), отдельного лимита на
/// соединение нет: 22.12 на мобильной сети запрос с немым соединением висел
/// минуту и падал `-1001`, после которого переход на запасной адрес запрещён
/// (байты могли уйти). У Dart-стека тот же случай — 15 с и безопасный переход.
///
/// Пока от хоста в этой сессии не пришло ни одного ответа, а запросы ждут
/// дольше [pingAfter], на той же сессии уходит лёгкий `HEAD /`. Он ответил
/// или хотя бы соединился — сеть есть, ждём ответ сервера сколько положено
/// (long-poll, медленный запрос, заливка не страдают). Не соединился за
/// [connectTimeout] — висящие запросы снимаем. Те, что точно не ушли
/// (по метрикам системы) или не меняют состояние, падают
/// [ConnectTimeoutException] — их можно повторить на другом адресе.
class ConnectGuardClient extends http.BaseClient {
  ConnectGuardClient(
    this._inner, {
    required bool? Function(http.BaseRequest request) connected,
    this.pingAfter = const Duration(seconds: 5),
    this.connectTimeout = const Duration(seconds: 15),
  }) : _connected = connected;

  final http.Client _inner;

  /// Было ли у завершённого запроса соединение; null — система не сказала.
  final bool? Function(http.BaseRequest request) _connected;
  final Duration pingAfter;
  final Duration connectTimeout;

  final Map<String, _HostState> _hosts = {};

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final host = _hosts.putIfAbsent(
      '${request.url.scheme}://${request.url.authority}',
      _HostState.new,
    );
    if (host.proven) return _inner.send(request);

    final attempt = _Attempt();
    if (request case http.Abortable(:final abortTrigger?)) {
      unawaited(abortTrigger.whenComplete(attempt.abort));
    }
    final guarded = _abortable(request, attempt.trigger.future);
    host.waiting.add(attempt);
    host.timer ??= Timer(pingAfter, () => _ping(host, request.url));
    try {
      final response = await _inner.send(guarded);
      _prove(host);
      return response;
    } on http.RequestAbortedException {
      if (!attempt.timedOut) rethrow;
      final idempotent = request.method == 'GET' || request.method == 'HEAD';
      if (idempotent || _connected(guarded) == false) {
        throw ConnectTimeoutException(connectTimeout, request.url);
      }
      // Соединение могло быть: повторять нельзя, это обычный таймаут.
      throw http.ClientException('Request timed out', request.url);
    } finally {
      host.waiting.remove(attempt);
      if (host.waiting.isEmpty && !host.pinging) host.stopTimer();
    }
  }

  Future<void> _ping(_HostState host, Uri url) async {
    host.pinging = true;
    final trigger = Completer<void>();
    final limit = Timer(connectTimeout - pingAfter, trigger.complete);
    final ping = http.AbortableRequest(
      'HEAD',
      url.replace(path: '/', query: ''),
      abortTrigger: trigger.future,
    );
    try {
      final response = await _inner.send(ping);
      _prove(host);
      unawaited(response.stream.drain<void>().catchError((_) {}));
    } on http.RequestAbortedException {
      if (_connected(ping) == true) {
        _prove(host);
      } else if (!host.proven) {
        for (final attempt in host.waiting.toList()) {
          attempt.timeOut();
        }
      }
    } catch (_) {
      // Явный отказ соединения: запросы получат его сами.
    } finally {
      limit.cancel();
      host.pinging = false;
      host.stopTimer();
      // Запросы ещё ждут (пинг отказал явно) — сторож продолжает.
      if (!host.proven && host.waiting.any((a) => !a.timedOut)) {
        host.timer = Timer(pingAfter, () => _ping(host, url));
      }
    }
  }

  void _prove(_HostState host) {
    host.proven = true;
    host.stopTimer();
  }

  /// Копия запроса с нашим сигналом отмены. Готовое тело (`Request`) не
  /// превращаем в поток: системе проще отдать его целиком и повторить на
  /// редиректе.
  static http.BaseRequest _abortable(
    http.BaseRequest request,
    Future<void> trigger,
  ) {
    final body = request.finalize();
    final http.BaseRequest copy;
    if (request is http.Request) {
      copy = http.AbortableRequest(
        request.method,
        request.url,
        abortTrigger: trigger,
      )..bodyBytes = request.bodyBytes;
    } else {
      copy = _StreamBodyRequest(request.method, request.url, body, trigger)
        ..contentLength = request.contentLength;
    }
    return copy
      ..headers.addAll(request.headers)
      ..followRedirects = request.followRedirects
      ..maxRedirects = request.maxRedirects
      ..persistentConnection = request.persistentConnection;
  }

  @override
  void close() => _inner.close();
}

class _HostState {
  bool proven = false;
  bool pinging = false;
  Timer? timer;
  final Set<_Attempt> waiting = {};

  void stopTimer() {
    timer?.cancel();
    timer = null;
  }
}

class _Attempt {
  final trigger = Completer<void>();
  bool timedOut = false;

  void abort() {
    if (!trigger.isCompleted) trigger.complete();
  }

  void timeOut() {
    if (trigger.isCompleted) return;
    timedOut = true;
    trigger.complete();
  }
}

class _StreamBodyRequest extends http.BaseRequest implements http.Abortable {
  _StreamBodyRequest(super.method, super.url, this._body, this.abortTrigger);

  final Stream<List<int>> _body;

  @override
  final Future<void>? abortTrigger;

  @override
  http.ByteStream finalize() {
    super.finalize();
    return http.ByteStream(_body);
  }
}

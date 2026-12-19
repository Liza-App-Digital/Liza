import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'package:http/http.dart' as http;
import 'package:matrix/matrix.dart';

import 'package:liza/config/app_config.dart';

/// Откуда брать запасной адрес хоста. Сейчас — статичная таблица
/// [AppConfig.homeserverAliases]; LABA-3213 подменит источник подписанным
/// списком зеркал, не трогая [FailoverRoutingHttpClient].
abstract final class EndpointSource {
  @visibleForTesting
  static Map<String, String>? override;

  static String? aliasFor(String host) =>
      (override ?? AppConfig.homeserverAliases)[host];
}

/// Где сейчас ходят запросы к хосту. Живёт в статике: HTTP-клиенты
/// пересоздаются (`_refreshHttpClients` на смене сети), а липкость должна
/// пережить пересоздание.
abstract final class FailoverState {
  /// Сколько держимся запасного адреса без проверки основного.
  static const stickyFor = Duration(minutes: 10);

  /// Не чаще этого проверяем, ожил ли основной.
  static const probeEvery = Duration(minutes: 1);

  static const probeTimeout = Duration(seconds: 5);

  @visibleForTesting
  static int Function() clock = () => DateTime.now().millisecondsSinceEpoch;

  /// Проба основного хоста; подменяется в тестах.
  @visibleForTesting
  static Future<bool> Function(String host) probePrimary = _probe;

  static final Map<String, int> _stickyUntil = {};
  static final Map<String, int> _lastProbe = {};
  static final Map<String, Future<bool>> _probing = {};

  /// Запросы к [host] сейчас идут на запасной адрес.
  static bool onAlias(String host) {
    final until = _stickyUntil[host];
    if (until == null) return false;
    if (clock() < until) return true;
    _stickyUntil.remove(host);
    return false;
  }

  static void stick(String host) {
    if (!onAlias(host)) {
      Logs().w('[failover] $host недоступен для соединения — запасной адрес');
    }
    _stickyUntil[host] = clock() + stickyFor.inMilliseconds;
  }

  static void unstick(String host) {
    if (_stickyUntil.remove(host) != null) {
      Logs().i('[failover] $host снова доступен — основной адрес');
    }
  }

  /// Пока на запасном — фоновая проба основного, одна за раз и не чаще
  /// [probeEvery]. Успех возвращает запросы на основной.
  static void maybeProbePrimary(String host) {
    final now = clock();
    if (_probing.containsKey(host)) return;
    if (now - (_lastProbe[host] ?? 0) < probeEvery.inMilliseconds) return;
    _lastProbe[host] = now;
    final probe = _probing[host] = probePrimary(host);
    probe
        .then((ok) {
          if (ok) unstick(host);
        }, onError: (_) {})
        .whenComplete(() => _probing.remove(host));
  }

  static Future<bool> _probe(String host) async {
    final client = HttpClient()..connectionTimeout = probeTimeout;
    try {
      final request = await client
          .getUrl(Uri.https(host, '/_matrix/client/versions'))
          .timeout(probeTimeout);
      final response = await request.close().timeout(probeTimeout);
      await response.drain<void>();
      return response.statusCode < 500;
    } catch (_) {
      return false;
    } finally {
      client.close(force: true);
    }
  }

  @visibleForTesting
  static void resetForTest() {
    _stickyUntil.clear();
    _lastProbe.clear();
    _probing.clear();
    clock = () => DateTime.now().millisecondsSinceEpoch;
    probePrimary = _probe;
  }
}

/// Переход на запасной адрес, когда до основного хоста не удаётся даже
/// соединиться (первая ступень LABA-3214; спека
/// `docs/superpowers/specs/2026-12-18-voice-send-resilience-host-failover-design.md`).
///
/// Повторяем ТОЛЬКО запрос, который заведомо не ушёл: транспорт так и не начал
/// читать его тело. `IOClient` читает тело лишь после установленного
/// соединения (DNS + TCP + TLS), поэтому повтор безопасен для любого метода,
/// включая заливку и `PUT /send`. Отказ после первого прочитанного байта,
/// ответ сервера (в т.ч. 503) и таймаут чтения — не наш случай.
///
/// Подменяется только хост на проводе: `client.homeserver`, mxc, БД и токен
/// прежние. Не трогаем Web (браузер сам решает про соединение) и медиа-GET
/// (у запасного имени другая политика медиа-прокси — вне первой версии).
class FailoverRoutingHttpClient extends http.BaseClient {
  FailoverRoutingHttpClient(this._inner, {bool? enabled})
    : _enabled = enabled ?? (AppConfig.hostFailoverEnabled && !kIsWeb);

  final http.Client _inner;
  final bool _enabled;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final host = request.url.host;
    final alias = _enabled ? EndpointSource.aliasFor(host) : null;
    if (alias == null || _isMediaGet(request)) return _inner.send(request);

    var listened = false;
    final source = request.finalize();
    final body = StreamController<List<int>>(sync: true);
    body.onListen = () {
      listened = true;
      body.addStream(source).whenComplete(body.close);
    };

    final viaAlias = FailoverState.onAlias(host);
    if (viaAlias) FailoverState.maybeProbePrimary(host);
    final first = viaAlias ? alias : host;
    try {
      return await _inner.send(_copy(request, first, body.stream));
    } catch (e) {
      if (listened || !isConnectFailure(e)) rethrow;
      // Не ушло ни байта: пробуем другой адрес тем же телом.
      if (viaAlias) {
        FailoverState.unstick(host);
      } else {
        FailoverState.stick(host);
      }
      return _inner.send(_copy(request, viaAlias ? host : alias, body.stream));
    }
  }

  /// Отказ установить соединение: DNS, TCP, TLS-рукопожатие или
  /// `connectionTimeout`. Ответ сервера и отмена пользователем — не сюда.
  static bool isConnectFailure(Object e) =>
      e is! http.RequestAbortedException &&
      (e is SocketException ||
          e is TlsException ||
          e is HttpException ||
          e is TimeoutException ||
          e is http.ClientException);

  static bool _isMediaGet(http.BaseRequest request) {
    if (request.method != 'GET' && request.method != 'HEAD') return false;
    final path = request.url.path;
    return path.startsWith('/_matrix/media/') ||
        path.startsWith('/_matrix/client/v1/media/download') ||
        path.startsWith('/_matrix/client/v1/media/thumbnail');
  }

  static http.BaseRequest _copy(
    http.BaseRequest request,
    String host,
    Stream<List<int>> body,
  ) {
    final copy =
        _BodyRequest(
            request.method,
            request.url.replace(host: host),
            body,
            request is http.Abortable ? request.abortTrigger : null,
          )
          ..headers.addAll(request.headers)
          ..followRedirects = request.followRedirects
          ..maxRedirects = request.maxRedirects
          ..persistentConnection = request.persistentConnection
          ..contentLength = request.contentLength;
    return copy;
  }

  @override
  void close() => _inner.close();
}

/// Запрос с готовым потоком тела (как `_ProxyRequest` прогресса заливки).
/// Отмену исходного запроса ([http.Abortable]) несём дальше.
class _BodyRequest extends http.BaseRequest implements http.Abortable {
  _BodyRequest(super.method, super.url, this._body, this.abortTrigger);

  final Stream<List<int>> _body;

  @override
  final Future<void>? abortTrigger;

  @override
  http.ByteStream finalize() {
    super.finalize();
    return http.ByteStream(_body);
  }
}

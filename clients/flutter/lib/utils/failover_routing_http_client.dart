import 'dart:async';
import 'dart:io' show HttpException, SocketException, TlsException;

import 'package:flutter/foundation.dart';

import 'package:http/http.dart' as http;
import 'package:matrix/matrix.dart';

import 'package:liza/config/app_config.dart';
import 'package:liza/utils/custom_http_client.dart';
import 'package:liza/utils/net_error_class.dart';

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
  static final Set<String> _bothDown = {};

  /// Не ответил ни основной, ни запасной: адрес ни при чём, это сеть. Где
  /// ходят запросы, не меняем; в журнал — один раз на эпизод.
  static void bothDown(String host) {
    if (_bothDown.add(host)) {
      Logs().w('[failover] $host: не соединяются оба адреса');
    }
  }

  static void answered(String host) => _bothDown.remove(host);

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
    // Тем же стеком, что и запросы: на 18.12 Dart-соединения не проходили там,
    // где нативные работали, и наоборот проба ничего бы не доказала.
    final client = CustomHttpClient.probeTransport();
    try {
      final response = await client
          .get(Uri.https(host, '/_matrix/client/versions'))
          .timeout(probeTimeout);
      return response.statusCode < 500;
    } catch (_) {
      return false;
    } finally {
      client.close();
    }
  }

  @visibleForTesting
  static void resetForTest() {
    _stickyUntil.clear();
    _lastProbe.clear();
    _probing.clear();
    _bothDown.clear();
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

    final body = _ReplayableBody(request.finalize());
    final viaAlias = FailoverState.onAlias(host);
    if (viaAlias) FailoverState.maybeProbePrimary(host);
    final first = viaAlias ? alias : host;
    try {
      final response = await _inner.send(_copy(request, first, body.attempt()));
      FailoverState.answered(host);
      return response;
    } catch (e) {
      if (!_safeToRetry(e, body)) {
        body.dispose();
        rethrow;
      }
      // Соединения не было: пробуем другой адрес тем же телом. Остаёмся на
      // нём, только если он ответил: 22.12 при мёртвой сети запросы скакали
      // между адресами, а журнал писал «снова доступен» про неживой.
      try {
        final response = await _inner.send(
          _copy(request, viaAlias ? host : alias, body.attempt()),
        );
        viaAlias ? FailoverState.unstick(host) : FailoverState.stick(host);
        FailoverState.answered(host);
        return response;
      } catch (e) {
        body.dispose();
        if (isConnectFailure(e)) FailoverState.bothDown(host);
        rethrow;
      }
    }
  }

  /// Повтор безопасен, когда запрос заведомо не дошёл до сервера.
  /// `IOClient` читает тело только после соединения, поэтому для Dart-стека
  /// достаточно «тело не трогали». NSURLSession (нативный стек iOS/macOS)
  /// вычитывает до 1 МБ тела ещё до соединения; ему верим по коду ошибки,
  /// который гарантирует, что соединения не было, а прочитанное берём из
  /// буфера [_ReplayableBody].
  static bool _safeToRetry(Object e, _ReplayableBody body) {
    if (!isConnectFailure(e)) return false;
    if (!body.listened) return true;
    return (e is ConnectTimeoutException || isNativeNoConnect(e)) &&
        body.replayable;
  }

  /// Коды NSURLError, при которых соединение с сервером не установлено:
  /// хост не найден, DNS, отказ соединения, TLS-рукопожатие. `-1001`
  /// (таймаут) и `-1005` (обрыв) сюда не входят: байты могли уйти. Немое
  /// соединение даёт [ConnectTimeoutException] (`ConnectGuardClient`).
  static bool isNativeNoConnect(Object e) {
    final code = nsUrlErrorCode(e);
    if (code == null) return false;
    return code == -1003 ||
        code == -1004 ||
        code == -1006 ||
        (code <= -1200 && code >= -1206);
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

/// Тело запроса, которое можно отдать второй попытке. Прочитанное первой
/// попыткой копим, пока его не больше [replayLimit]: этого хватает на
/// упреждающее чтение NSURLSession (1 МБ) и при этом не держит в памяти
/// большую заливку целиком.
class _ReplayableBody {
  _ReplayableBody(this._source);

  static const replayLimit = 2 * 1024 * 1024;

  final Stream<List<int>> _source;
  final List<List<int>> _read = [];
  int _readBytes = 0;
  bool _overflow = false;
  bool _done = false;
  bool listened = false;
  StreamSubscription<List<int>>? _sub;
  StreamController<List<int>>? _current;

  bool get replayable => !_overflow;

  Stream<List<int>> attempt() {
    // Пока новая попытка не подписалась, источник держим: иначе куски уйдут
    // в буфер нового контроллера и повторятся вслед за [_read].
    _hold(true);
    final replay = listened;
    var paused = false;
    late final StreamController<List<int>> c;
    c = StreamController<List<int>>(
      sync: true,
      onListen: () {
        listened = true;
        if (replay) _read.forEach(c.add);
        if (_done) {
          c.close();
        } else if (_sub == null) {
          _sub = _source.listen(
            _onData,
            onError: (Object e, StackTrace st) => _current?.addError(e, st),
            onDone: () {
              _done = true;
              _current?.close();
            },
          );
        } else {
          _hold(false);
        }
      },
      onPause: () {
        paused = true;
        _sub?.pause();
      },
      onResume: () {
        paused = false;
        _sub?.resume();
      },
      // Упавшая попытка отменяет подписку раньше, чем мы решим про повтор:
      // источник не закрываем, а держим; закрывает [dispose].
      // Отмена может прийти и после старта следующей попытки — тогда
      // источник уже её, не трогаем.
      onCancel: () {
        if (identical(_current, c)) _hold(true);
        if (paused) _sub?.resume();
      },
    );
    _current = c;
    return c.stream;
  }

  bool _held = false;

  void _hold(bool hold) {
    final sub = _sub;
    if (sub == null || hold == _held) return;
    _held = hold;
    hold ? sub.pause() : sub.resume();
  }

  void dispose() => _sub?.cancel();

  void _onData(List<int> chunk) {
    if (!_overflow) {
      _readBytes += chunk.length;
      if (_readBytes > replayLimit) {
        _overflow = true;
        _read.clear();
      } else {
        _read.add(chunk);
      }
    }
    _current?.add(chunk);
  }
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

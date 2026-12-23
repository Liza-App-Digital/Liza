import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'package:http/http.dart' as http;

import 'package:liza/utils/custom_http_client.dart';
import 'package:liza/utils/failover_routing_http_client.dart';

/// Двухточечная проба доступности после сетевого отказа (поле `reach`
/// «Эталона»): наш сервер (`/_matrix/client/versions`) и чужая инфраструктура
/// ([external]). Отличает «у человека нет интернета / VPN
/// режет всё» (`all_down`) от «недоступен именно наш сервер» (`home_down`).
///
/// Результат кэшируется на 60 с и одна проба идёт за раз: при шторме отказов
/// трафик пробы не растёт. На Web — `unknown`: браузер не даёт отличить отказ
/// сети от CORS у чужого сайта.
abstract final class ReachProbe {
  static const timeout = Duration(seconds: 5);
  static const cacheFor = Duration(seconds: 60);

  /// Адрес ВНЕ нашей инфраструктуры. Наши имена не годятся: `laba.pro` с
  /// переездом в k8s стоит на тех же двух IP, что и homeserver, и проба
  /// отвечала `all_down` даже при живом интернете (22.12). Нужен адрес,
  /// который открыт и при белых списках мобильных операторов.
  static final Uri external = Uri.parse('https://ya.ru/');

  /// Подмена транспорта в тестах; по умолчанию — тот же стек, что у
  /// Matrix-клиента, но без повторов (проба должна быть быстрой).
  @visibleForTesting
  static http.Client Function()? clientFactory;

  @visibleForTesting
  static bool? webOverride;

  @visibleForTesting
  static int Function() clock = () => DateTime.now().millisecondsSinceEpoch;

  static Future<String>? _inFlight;
  static String? _cachedFor;
  static String? _cached;
  static int _cachedAt = 0;

  /// `both_ok` | `home_down` | `all_down` | `unknown`. Не бросает.
  static Future<String> check(Uri homeserver) {
    if (webOverride ?? kIsWeb) return Future.value('unknown');
    final key = homeserver.origin;
    final cached = _cached;
    if (cached != null &&
        _cachedFor == key &&
        clock() - _cachedAt < cacheFor.inMilliseconds) {
      return Future.value(cached);
    }
    return _inFlight ??= _probe(homeserver)
        .then((value) {
          _cached = value;
          _cachedFor = key;
          _cachedAt = clock();
          return value;
        })
        .whenComplete(() => _inFlight = null);
  }

  static Future<String> _probe(Uri homeserver) async {
    final client = clientFactory?.call() ?? _defaultClient();
    try {
      final results = await Future.wait([
        _ok(
          client.get(homeserver.resolve('/_matrix/client/versions')),
          (s) => s < 500,
        ),
        _ok(client.head(external), (_) => true),
      ]);
      final home = results[0];
      final other = results[1];
      if (home && other) return 'both_ok';
      if (!home && other) return 'home_down';
      if (!home && !other) return 'all_down';
      // Наш отвечает, чужой нет — сеть есть, но вывод о «всём интернете»
      // сделать нельзя (чужой сайт мог лечь или быть заблокирован).
      return 'unknown';
    } catch (_) {
      return 'unknown';
    } finally {
      client.close();
    }
  }

  static Future<bool> _ok(
    Future<http.Response> request,
    bool Function(int status) good,
  ) async {
    try {
      final response = await request.timeout(timeout);
      return good(response.statusCode);
    } catch (_) {
      return false;
    }
  }

  static http.Client _defaultClient() => CustomHttpClient.probeTransport();

  @visibleForTesting
  static void resetForTest() {
    _inFlight = null;
    _cached = null;
    _cachedFor = null;
    _cachedAt = 0;
    clientFactory = null;
    webOverride = null;
    clock = () => DateTime.now().millisecondsSinceEpoch;
  }
}

/// Разбор обрыва до сервера для датчика `msg_send` (17.12: 8 минут каждый
/// запрос к основному хосту падал на соединении за 15 с, а отчёты «Эталона»
/// до bot.tech с теми же IP edge проходили). Отличает:
/// - основной медленный или мёртвый, запасной быстрый — отказ «по имени»
///   (DNS, SNI, правило VPN для хоста);
/// - оба медленные — сеть или IP;
/// - оба не отвечают — IP или линк.
///
/// Основной пробуем с расширенным таймаутом [primaryTimeout]: если он ответил
/// за 16–30 с, корень — «медленный connect», а не «нет пути». Одна проба за
/// раз, итог держится [ReachProbe.cacheFor]. На Web и без запасного адреса —
/// null.
class ConnDiagnosis {
  const ConnDiagnosis({
    required this.connPhase,
    required this.connectMs,
    required this.edgeIp,
    required this.aliasProbe,
    this.aliasMs,
  });

  /// `dns` | `tcp` | `tls` | `http` | `none` (основной ответил).
  final String connPhase;
  final int connectMs;

  /// `known` — все адреса имени из таблицы edge; `unknown` — есть чужой
  /// (DNS подменён или edge переехал); `none` — имя не разрешилось.
  final String edgeIp;

  /// `ok` | `slow` | `fail` | `none`.
  final String aliasProbe;
  final int? aliasMs;

  Map<String, Object> toFields() => {
    'conn_phase': connPhase,
    'connect_ms': connectMs,
    'edge_ip': edgeIp,
    'alias_probe': aliasProbe,
    if (aliasMs != null) 'alias_ms': aliasMs!,
  };
}

abstract final class ConnProbe {
  static const primaryTimeout = Duration(seconds: 30);
  static const aliasTimeout = Duration(seconds: 5);

  /// Запасной ответил медленнее — «slow».
  static const aliasSlowMs = 1500;

  /// Адреса edge прода (`ingress.hc.liza.ru`). Сырого IP в датчике нет —
  /// только «наш / чужой / не разрешилось».
  static const edgeIps = {'45.12.230.196', '136.234.74.214'};

  @visibleForTesting
  static Future<ConnDiagnosis?> Function(String host, String alias)?
  probeOverride;

  @visibleForTesting
  static bool? webOverride;

  static Future<ConnDiagnosis?>? _inFlight;
  static ConnDiagnosis? _cached;
  static int _cachedAt = 0;

  /// Не бросает. null — пробовать нечего (Web, нет запасного адреса).
  static Future<ConnDiagnosis?> check(Uri homeserver) {
    if (webOverride ?? kIsWeb) return Future.value(null);
    final host = homeserver.host;
    final alias = EndpointSource.aliasFor(host);
    if (alias == null) return Future.value(null);
    final cached = _cached;
    if (cached != null &&
        ReachProbe.clock() - _cachedAt < ReachProbe.cacheFor.inMilliseconds) {
      return Future.value(cached);
    }
    return _inFlight ??=
        (probeOverride?.call(host, alias) ?? _probe(host, alias))
            .then((value) {
              _cached = value;
              _cachedAt = ReachProbe.clock();
              return value;
            }, onError: (_) => null)
            .whenComplete(() => _inFlight = null);
  }

  static Future<ConnDiagnosis> _probe(String host, String alias) async {
    final results = await Future.wait([
      _edge(host),
      _timed(host, primaryTimeout),
      _timed(alias, aliasTimeout),
    ]);
    final edge = results[0] as String;
    final primary = results[1] as (String, int);
    final aliasResult = results[2] as (String, int);
    final String aliasProbe;
    if (aliasResult.$1 != 'none') {
      aliasProbe = 'fail';
    } else {
      aliasProbe = aliasResult.$2 > aliasSlowMs ? 'slow' : 'ok';
    }
    return ConnDiagnosis(
      connPhase: edge == 'none' ? 'dns' : primary.$1,
      connectMs: primary.$2,
      edgeIp: edge,
      aliasProbe: aliasProbe,
      aliasMs: aliasResult.$2,
    );
  }

  static Future<String> _edge(String host) async {
    try {
      final addresses = await InternetAddress.lookup(
        host,
      ).timeout(aliasTimeout);
      if (addresses.isEmpty) return 'none';
      return addresses.every((a) => edgeIps.contains(a.address))
          ? 'known'
          : 'unknown';
    } catch (_) {
      return 'none';
    }
  }

  /// (фаза отказа или `none`, мс до ответа/отказа). Свой HttpClient без
  /// перехода на запасной адрес — меряем именно это имя.
  static Future<(String, int)> _timed(String host, Duration limit) async {
    final watch = Stopwatch()..start();
    final client = HttpClient()..connectionTimeout = limit;
    try {
      final request = await client
          .getUrl(Uri.https(host, '/_matrix/client/versions'))
          .timeout(limit);
      final response = await request.close().timeout(limit);
      await response.drain<void>();
      return (
        response.statusCode < 500 ? 'none' : 'http',
        watch.elapsedMilliseconds,
      );
    } catch (e) {
      return (connPhaseOf(e), watch.elapsedMilliseconds);
    } finally {
      client.close(force: true);
    }
  }

  /// Фаза соединения по исключению. Таймаут соединения dart:io не говорит,
  /// встал TCP или TLS, — считаем tcp (TLS-зависание отличит edge/alias).
  @visibleForTesting
  static String connPhaseOf(Object e) {
    final text = e.toString().toLowerCase();
    if (text.contains('failed host lookup')) return 'dns';
    if (e is HandshakeException || e is TlsException) return 'tls';
    if (e is SocketException || e is TimeoutException) return 'tcp';
    if (text.contains('connection timed out')) return 'tcp';
    return 'http';
  }

  @visibleForTesting
  static void resetForTest() {
    _inFlight = null;
    _cached = null;
    _cachedAt = 0;
    probeOverride = null;
    webOverride = null;
  }
}

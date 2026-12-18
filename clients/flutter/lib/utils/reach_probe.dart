import 'dart:async';

import 'package:flutter/foundation.dart';

import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';

import 'package:liza/config/isrg_x1.dart';
import 'package:liza/utils/custom_http_client.dart';
import 'package:liza/utils/platform_infos.dart';

/// Двухточечная проба доступности после сетевого отказа (поле `reach`
/// «Эталона»): наш сервер (`/_matrix/client/versions`) и чужая инфраструктура
/// (`laba.pro` — другой хостинг). Отличает «у человека нет интернета / VPN
/// режет всё» (`all_down`) от «недоступен именно наш сервер» (`home_down`).
///
/// Результат кэшируется на 60 с и одна проба идёт за раз: при шторме отказов
/// трафик пробы не растёт. На Web — `unknown`: браузер не даёт отличить отказ
/// сети от CORS у чужого сайта.
abstract final class ReachProbe {
  static const timeout = Duration(seconds: 5);
  static const cacheFor = Duration(seconds: 60);
  static final Uri external = Uri.parse('https://laba.pro/');

  /// Подмена транспорта в тестах; по умолчанию — клиент с теми же сертификатами,
  /// что у Matrix-клиента, но без повторов (проба должна быть быстрой).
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

  static http.Client _defaultClient() => IOClient(
    CustomHttpClient.customHttpClient(PlatformInfos.isAndroid ? ISRG_X1 : null)
      ..connectionTimeout = timeout,
  );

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

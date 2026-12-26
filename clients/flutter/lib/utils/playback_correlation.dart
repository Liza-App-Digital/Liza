import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:liza/config/app_config.dart';
import 'package:liza/utils/failover_routing_http_client.dart';
import 'package:liza/utils/push_contract_transport.dart';

/// Контракт сквозной корреляции воспроизведения «Клиент ↔ Envoy ↔ MMR/Synapse»
/// (AC-10, P1.2).
///
/// Единая иерархия без дублирующих ID:
/// - `attempt_id` — 32-hex ID пользовательской попытки (из `MediaQoeViewSession`);
/// - `source_generation` (`g`) — смена источника внутри попытки (1 = primary, 2 = fallback);
/// - `request_id` (`r`) — порядковый HTTP-запрос (передаётся там, где клиент
///   управляет каждым запросом: `E2eeMediaProxy`, `downloadWithRangeResume`,
///   `StreamCacheProxy`; в прямом libmpv статический заголовок несёт только `g`).
///
/// Безопасность (AC-10):
/// - Заголовок передаётся ТОЛЬКО на доверенные медиа-origin (allowlist Liza +
///   локальный стенд); на сторонние хосты и при редиректе на чужой origin не шлётся.
/// - На Web выключен до настройки и проверки CORS (`Access-Control-Allow-Headers`
///   + `Access-Control-Max-Age`), чтобы не добавлять лишний preflight RTT.
abstract final class PlaybackCorrelation {
  static const String headerName = 'X-Liza-Playback';

  static final RegExp _attemptRe = RegExp(r'^[0-9a-f]{32}$');

  /// Флаг включения заголовка на Web (по умолчанию выключен до настройки CORS).
  static const bool enableOnWeb = bool.fromEnvironment(
    'LIZA_WEB_PLAYBACK_HEADER',
    defaultValue: false,
  );

  /// Разрешённые HTTPS-origin (из `PushContractEndpoint.origins` + алиасы + media.*).
  static final Set<String> _trustedHosts = {
    for (final origin in PushContractEndpoint.origins) Uri.parse(origin).host.toLowerCase(),
    for (final h in AppConfig.homeserverAliases.values) h.toLowerCase(),
    'media.hc.liza.ru',
    'media.tech.liza.ru',
    // domain-migration-legacy:media-ingress
    'media.liza.prodamus.tech',
  };

  static int _effectivePort(Uri uri) {
    if (uri.hasPort) return uri.port;
    if (uri.scheme == 'https') return 443;
    if (uri.scheme == 'http') return 80;
    return -1;
  }

  static bool _isLoopbackHost(String host) =>
      host == '127.0.0.1' || host == 'localhost' || host == '::1';

  /// Единая строгая проверка доверенного origin (`scheme + host + port`, P1-6)
  /// для отправки `Authorization` и `X-Liza-Playback`.
  static bool isTrustedOrigin(
    Uri? targetUri, {
    Uri? homeserverUri,
    bool allowLoopback = false,
  }) {
    if (targetUri == null) return false;
    final host = targetUri.host.toLowerCase();
    if (host.isEmpty) return false;
    if (homeserverUri != null && homeserverUri.host.isNotEmpty) {
      if (targetUri.scheme == homeserverUri.scheme &&
          host == homeserverUri.host.toLowerCase() &&
          _effectivePort(targetUri) == _effectivePort(homeserverUri)) {
        return true;
      }
    }
    if (allowLoopback &&
        (targetUri.scheme == 'http' || targetUri.scheme == 'https') &&
        _isLoopbackHost(host)) {
      return true;
    }
    // Прод-allowlist: строго HTTPS на стандартном порту 443, включая
    // верифицированные зеркала белого контура (LABA-3210/3215).
    if (targetUri.scheme == 'https' && _effectivePort(targetUri) == 443) {
      if (_trustedHosts.contains(host)) return true;
      if (homeserverUri != null &&
          homeserverUri.host.isNotEmpty &&
          EndpointSource.isVerifiedMirrorOf(host, homeserverUri.host)) {
        return true;
      }
      if (EndpointSource.isKnownMirrorHost(host)) return true;
    }
    return false;
  }

  /// Можно ли отправлять корреляционный заголовок `X-Liza-Playback` на [uri].
  static bool isTrustedMediaUri(
    Uri? uri, {
    Uri? homeserverUri,
    bool allowLoopback = false,
  }) {
    if (kIsWeb && !enableOnWeb) return false;
    return isTrustedOrigin(
      uri,
      homeserverUri: homeserverUri,
      allowLoopback: allowLoopback,
    );
  }

  /// Собрать значение заголовка `X-Liza-Playback`. Возвращает `null`, если
  /// `attemptId` невалиден или [targetUri] не доверенный.
  static String? headerValue({
    required Uri? targetUri,
    required String? attemptId,
    required int sourceGeneration,
    Uri? homeserverUri,
    int? requestSeq,
    bool allowLoopback = false,
  }) {
    if (attemptId == null || !_attemptRe.hasMatch(attemptId)) return null;
    if (sourceGeneration < 1) return null;
    if (!isTrustedMediaUri(
      targetUri,
      homeserverUri: homeserverUri,
      allowLoopback: allowLoopback,
    )) {
      return null;
    }
    if (requestSeq != null && requestSeq > 0) {
      return '$attemptId;g=$sourceGeneration;r=$requestSeq';
    }
    return '$attemptId;g=$sourceGeneration';
  }

  /// Собрать единый набор безопасных заголовков (`Authorization` + `X-Liza-Playback`)
  /// только для доверенного origin (P1-6). При смене origin оба заголовка опускаются.
  static Map<String, String> buildHeaders({
    required Uri? targetUri,
    Uri? homeserverUri,
    String? accessToken,
    String? attemptId,
    int sourceGeneration = 1,
    int? requestSeq,
    bool allowLoopback = false,
  }) {
    if (!isTrustedOrigin(
      targetUri,
      homeserverUri: homeserverUri,
      allowLoopback: allowLoopback,
    )) {
      return const {};
    }
    final out = <String, String>{};
    if (accessToken != null && accessToken.isNotEmpty) {
      out['Authorization'] = 'Bearer $accessToken';
    }
    final corr = headerValue(
      targetUri: targetUri,
      homeserverUri: homeserverUri,
      attemptId: attemptId,
      sourceGeneration: sourceGeneration,
      requestSeq: requestSeq,
      allowLoopback: allowLoopback,
    );
    if (corr != null) {
      out[headerName] = corr;
    }
    return out;
  }
}

import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:http/retry.dart' as retry;
import 'package:matrix/matrix.dart';

import 'package:liza/config/isrg_x1.dart';
import 'package:liza/utils/http_stack.dart';
import 'package:liza/utils/native_http_transport.dart';
import 'package:liza/utils/platform_infos.dart';
import 'package:liza/utils/update_read_only_http_client.dart';
import 'package:liza/utils/failover_routing_http_client.dart';
import 'package:liza/utils/sync_abort_http_client.dart';
import 'package:liza/utils/upload_progress_http_client.dart';

/// Custom Client to add an additional certificate. This is for the isrg X1
/// certificate which is needed for LetsEncrypt certificates. It is shipped
/// on Android since OS version 7.1. As long as we support older versions we
/// still have to ship this certificate by ourself.
class CustomHttpClient {
  static HttpClient customHttpClient(String? cert) {
    final context = SecurityContext.defaultContext;

    try {
      if (cert != null) {
        final bytes = utf8.encode(cert);
        context.setTrustedCertificatesBytes(bytes);
      }
    } on TlsException catch (e) {
      if (e.osError != null &&
          e.osError!.message.contains('CERT_ALREADY_IN_HASH_TABLE')) {
      } else {
        rethrow;
      }
    }

    final httpClient = HttpClient(context: context);
    httpClient.connectionTimeout = const Duration(seconds: 15);
    httpClient.idleTimeout = const Duration(seconds: 15);
    return httpClient;
  }

  /// Логирует метаданные отвергнутого сертификата и возвращает `false` —
  /// доверие НЕ меняется (движок и так рвёт хендшейк на невалидном серте),
  /// только снимаем показания (`subject`/`issuer` — публичные метаданные, не
  /// секрет). Диагностика источника TLS-сбоя (MITM-CA vs обрыв/MTU).
  static bool _logBadCert(X509Certificate cert, String host, int port) {
    Logs().w(
      '[HTTP] Bad certificate for $host:$port — '
      'subject=${cert.subject}, issuer=${cert.issuer}, '
      'valid=${cert.startValidity}..${cert.endValidity}',
    );
    return false;
  }

  static http.Client createHTTPClient({
    int? androidSdkVersion,
    String? clientTag,
  }) {
    final http.Client transport;
    if (PlatformInfos.isAndroid) {
      final httpClient = customHttpClient(ISRG_X1);
      if (androidSdkVersion != null && androidSdkVersion < 25) {
        httpClient.badCertificateCallback = _logBadCert;
      }
      // GracefulCloseClient гарантирует, что закрытие старого клиента при
      // `_refreshHttpClients()` не вызовет `HttpClient.close(force: true)`
      // и не оборвёт параллельные upload/download (LABA-3372 P0-5).
      transport = GracefulCloseClient(IOClient(httpClient));
    } else if (kIsWeb) {
      transport = http.Client();
    } else {
      transport = appleOrDesktopTransport();
    }
    // Порядок обёрток критичен. Счётчик прогресса (`UploadProgressHttpClient`)
    // ставим МЕЖДУ `RetryClient` и транспортом (`IOClient`), а не снаружи:
    // `RetryClient` буферизует тело запроса через `StreamSplitter` (ради
    // возможности повторить запрос) — выкачивает поток в память мгновенно.
    // Будь счётчик НАД `RetryClient`, он считал бы скорость этой
    // буферизации → процент прыгал бы сразу в ~100%. Внизу же, прямо над
    // `IOClient`, счётчик тикает ровно когда байты уходят в сокет
    // (backpressure от `IOSink.addStream`). На Web включаем режим наблюдения
    // (`trackBodyProgress: false`): `BrowserClient` буферизует тело перед
    // `fetch`, поэтому реальный побайтовый прогресс и нативный сторож простоя
    // отключены (остаётся псевдопрогресс), но сохраняются `SendNetStats`,
    // терминальный guard 403/413, пер-txid отмена и трекинг PUT /send
    // (LABA-3374).
    final counted = UploadProgressHttpClient(
      transport,
      trackBodyProgress: !kIsWeb,
    );
    // Адресная отмена зависшего `/sync` при смене сети/стека/пробуждении
    // (LABA-3372 P0-4 / P1-5) — не затрагивает параллельные загрузки/выгрузки.
    final syncAbortable = SyncAbortHttpClient(counted, clientTag: clientTag);
    // Переход на запасной адрес — между `RetryClient` и счётчиком: повтор на
    // другом хосте заново проходит счётчик (прогресс и сторож простоя
    // начинают с нуля), а `RetryClient` про него не знает.
    final routed = FailoverRoutingHttpClient(syncAbortable);
    // Режим чтения обязательного обновления — снаружи всей цепочки: отказ
    // собирается локально, ретраи и сеть не нужны.
    // `POST /_matrix/media/.../upload` направляется в `routed` в обход
    // `RetryClient`: он и так не повторяется на 503/ошибках, но `RetryClient`
    // прогонял каждый 49–146 МБ файл через `StreamSplitter` и лишние буферы
    // (LABA-3440). При этом сохраняются `UpdateReadOnlyHttpClient`,
    // `FailoverRoutingHttpClient`, `SyncAbortHttpClient` и
    // `UploadProgressHttpClient`.
    final retryClient = retry.RetryClient(
      routed,
      retries: 2,
      when: (response) {
        if (response.statusCode != 503) return false;
        final req = response.request;
        if (req != null && UploadProgressHttpClient.isMediaUploadRequest(req)) {
          return false;
        }
        return true;
      },
    );
    return UpdateReadOnlyHttpClient(
      _UploadBypassRetryClient(
        retryClient: retryClient,
        directClient: routed,
      ),
    );
  }

  /// Транспорт без обёрток для iOS/macOS/Linux/Windows. На iOS/macOS — по
  /// [HttpStackState.current]: системный NSURLSession или Dart-стек.
  /// Его же отдаёт `runWithClient` в `main.dart` всем `http.Client()`.
  static http.Client appleOrDesktopTransport() =>
      transportFor(HttpStackState.current);

  static http.Client transportFor(HttpStack stack) {
    if (stack == HttpStack.native) {
      final native = createNativeHttpTransport();
      if (native != null) return native;
    }
    return dartIoTransport();
  }

  /// Голый транспорт текущего стека платформы — для проб доступности: они
  /// должны идти тем же путём, что и настоящие запросы.
  static http.Client probeTransport() => PlatformInfos.isAndroid
      ? IOClient(customHttpClient(ISRG_X1))
      : kIsWeb
      ? http.Client()
      : appleOrDesktopTransport();

  static http.Client dartIoTransport() {
    // macOS/iOS/Linux/Windows: голый http.Client() не задаёт ни
    // connectionTimeout, ни idleTimeout → мёртвый keep-alive сокет (NAT
    // протух, смена Wi-Fi↔LTE, idle > серверного keepalive_timeout 65s)
    // ловится только ОС-таймаутом TCP (~75s). Всё это время `PUT /send`
    // висит спиннером, прежде чем SDK ретраит. idleTimeout=15s закрывает
    // idle-сокет в пуле раньше, чем он успеет протухнуть. cert=null:
    // на Apple системная цепочка доверия, ISRG X1 добавлять не нужно.
    final httpClient = customHttpClient(null);
    if (PlatformInfos.isIOS || PlatformInfos.isMacOS) {
      // Диагностика бага «под VPN отправка картинки падает
      // tlsConnectionFailed» (2026-08-24): Dart/BoringSSL на Apple НЕ читает
      // user-installed/корп CA из системного keychain, поэтому под VPN с
      // TLS-перехватом хендшейк отвергается, хотя ОС этому CA доверяет.
      // Логируем issuer отвергнутого сертификата — отличить MITM-CA
      // (issuer ≠ публичный корень → корень в trust-store) от обрыва/MTU
      // (сюда вообще не доходит → корень транспортный). `return false` —
      // доверие НЕ меняется (дефолт и так отвергает), только снимаем
      // показания. Спека:
      // docs/superpowers/specs/2026-08-24-vpn-media-upload-tls-trust-diagnosis-design.md
      httpClient.badCertificateCallback = _logBadCert;
    }
    // GracefulCloseClient защищает параллельные upload/download от
    // `HttpClient.close(force: true)` при `_refreshHttpClients()` (LABA-3372 P0-5).
    return GracefulCloseClient(IOClient(httpClient));
  }
}

/// Направляет `POST /_matrix/media/.../upload` мимо `RetryClient`
/// (`StreamSplitter`) напрямую в [directClient] (`FailoverRoutingHttpClient`),
/// сохраняя маршрутизацию, read-only защиту и подсчёт прогресса без лишней
/// буферизации крупных видеофайлов (LABA-3440).
class _UploadBypassRetryClient extends http.BaseClient {
  _UploadBypassRetryClient({
    required http.Client retryClient,
    required http.Client directClient,
  }) : _retryClient = retryClient,
       _directClient = directClient;

  final http.Client _retryClient;
  final http.Client _directClient;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    if (UploadProgressHttpClient.isMediaUploadRequest(request)) {
      return _directClient.send(request);
    }
    return _retryClient.send(request);
  }

  @override
  void close() {
    // `_retryClient.close()` закрывает и вложенный `_directClient` (`routed`).
    _retryClient.close();
  }
}

/// Проходит ли до сервера (основного или доверенного зеркала) стек [stack] —
/// независимо от текущего. Проверяет валидный Matrix `/versions` (HTTP 200 +
/// `"versions"`), а не любой ответ `< 500` (LABA-3372 P1-3).
Future<bool> probeHttpStack(HttpStack stack, Uri? homeserver) async {
  if (homeserver == null) return false;
  final client = CustomHttpClient.transportFor(stack);
  try {
    final targets = <Uri>[
      homeserver.resolve('/_matrix/client/versions'),
      for (final candidate in EndpointSource.aliasesFor(homeserver.host))
        Uri.https(candidate.host, '/_matrix/client/versions'),
    ];
    for (final uri in targets) {
      try {
        final response = await client
            .get(uri)
            .timeout(const Duration(seconds: 8));
        if (FailoverState.isValidVersionsResponse(response)) return true;
      } catch (_) {}
    }
    return false;
  } finally {
    client.close();
  }
}

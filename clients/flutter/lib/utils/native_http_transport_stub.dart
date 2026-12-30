import 'package:http/http.dart' as http;

/// Web: нативного транспорта нет.
http.Client? createNativeHttpTransport() => null;

/// На Web `BrowserClient` не режет активные запросы через `HttpClient.close(force: true)`.
class GracefulCloseClient extends http.BaseClient {
  GracefulCloseClient(this._inner);
  final http.Client _inner;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) =>
      _inner.send(request);

  @override
  void close() => _inner.close();
}

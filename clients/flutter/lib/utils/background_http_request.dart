import 'dart:async';

import 'package:http/http.dart' as http;

/// Короткий фоновый HTTP-запрос с физической отменой по таймауту через
/// [http.AbortableRequest].
///
/// В отличие от `client.get(url).timeout(...)`, который оставляет исходный
/// запрос и чтение тела висеть в транспорте, при истечении [timeout] этот
/// helper немедленно завершает `abortTrigger` и, если транспорт всё же вернул
/// поздний [http.StreamedResponse], принудительно дренирует его поток.
Future<http.Response> sendBackgroundHttpRequest({
  required http.Client client,
  required String method,
  required Uri url,
  Map<String, String>? headers,
  String? body,
  required Duration timeout,
}) async {
  final abort = Completer<void>();
  var timedOut = false;

  final request = http.AbortableRequest(
    method,
    url,
    abortTrigger: abort.future,
  );
  if (headers != null && headers.isNotEmpty) {
    request.headers.addAll(headers);
  }
  if (body != null) {
    request.body = body;
  }

  final result = Completer<http.Response>();
  final timer = Timer(timeout, () {
    timedOut = true;
    if (!abort.isCompleted) abort.complete();
    if (!result.isCompleted) {
      result.completeError(
        TimeoutException('Background HTTP $method $url timed out', timeout),
      );
    }
  });

  unawaited(
    (() async {
      http.StreamedResponse? streamed;
      try {
        streamed = await client.send(request);
        if (timedOut || result.isCompleted) {
          // Отменяем подписку сразу вместо бесконечного drain(), чтобы зависший
          // ответ не удерживал сокет и GracefulCloseClient._running вечно.
          final sub = streamed.stream.listen((_) {}, onError: (_) {});
          unawaited(sub.cancel().catchError((_) {}));
          return;
        }
        final response = await http.Response.fromStream(streamed);
        if (!result.isCompleted) {
          result.complete(response);
        }
      } catch (e, st) {
        if (!result.isCompleted) {
          result.completeError(e, st);
        }
      } finally {
        timer.cancel();
      }
    })(),
  );

  return result.future;
}

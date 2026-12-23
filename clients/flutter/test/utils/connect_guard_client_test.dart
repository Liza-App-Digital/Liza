import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import 'package:liza/utils/connect_guard_client.dart';
import 'package:liza/utils/native_http_transport.dart';
import 'package:liza/utils/net_error_class.dart';

/// ledger:RL-sync-stall-native-stack
///
/// 22.12: на мобильной сети немое соединение NSURLSession висело 60 с и падало
/// `-1001`, после которого переход на запасной адрес запрещён.

/// Висит до отмены; HEAD-пинг по [ping] отвечает или тоже висит.
class _Hanging extends http.BaseClient {
  _Hanging({this.pingAnswers = false});

  final bool pingAnswers;
  final methods = <String>[];
  final answer = Completer<http.StreamedResponse>();

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    methods.add(request.method);
    if (request.method == 'HEAD' && pingAnswers) {
      return Future.value(http.StreamedResponse(const Stream.empty(), 404));
    }
    final trigger = (request as http.Abortable).abortTrigger!;
    return Future.any([
      if (request.method != 'HEAD') answer.future,
      trigger.then<http.StreamedResponse>(
        (_) => throw http.RequestAbortedException(request.url),
      ),
    ]);
  }
}

void main() {
  const ping = Duration(milliseconds: 50);
  const limit = Duration(milliseconds: 150);
  final url = Uri.parse('https://hs.example/x');

  ConnectGuardClient guard(_Hanging inner, bool? connected) =>
      ConnectGuardClient(
        inner,
        connected: (_) => connected,
        pingAfter: ping,
        connectTimeout: limit,
      );

  test('AC:RL-sync-stall-native-stack/15 — соединения нет: запрос снят по '
      'лимиту как безопасный к повтору', () async {
    for (final method in ['GET', 'PUT']) {
      await expectLater(
        guard(_Hanging(), false).send(http.Request(method, url)),
        throwsA(isA<ConnectTimeoutException>()),
        reason: method,
      );
    }
  });

  test('AC:RL-sync-stall-native-stack/15 — система не подтвердила, что запрос '
      'не ушёл: PUT падает обычным таймаутом (без повтора и дубля)', () async {
    await expectLater(
      guard(_Hanging(), null).send(http.Request('PUT', url)),
      throwsA(
        isA<http.ClientException>().having(
          (e) => e is ConnectTimeoutException,
          'безопасный повтор',
          isFalse,
        ),
      ),
    );
  });

  test('AC:RL-sync-stall-native-stack/15 — соединение есть, сервер думает '
      '(long-poll): не трогаем', () async {
    for (final inner in [_Hanging(pingAnswers: true), _Hanging()]) {
      final client = guard(inner, true);
      final pending = client.send(http.Request('GET', url));
      await Future<void>.delayed(limit * 3);
      inner.answer.complete(http.StreamedResponse(const Stream.empty(), 200));
      expect((await pending).statusCode, 200);
      // Хост проверен: дальше ни пингов, ни лимита.
      expect(inner.methods, ['GET', 'HEAD']);
    }
  });

  test('отмена вызывающим остаётся отменой', () async {
    final cancel = Completer<void>();
    final pending = guard(
      _Hanging(),
      false,
    ).send(http.AbortableRequest('PUT', url, abortTrigger: cancel.future));
    cancel.complete();
    await expectLater(pending, throwsA(isA<http.RequestAbortedException>()));
  });

  group('настоящий NSURLSession', () {
    test('AC:RL-sync-stall-native-stack/15 — TCP принят, TLS молчит → 15 с, а '
        'не 60, безопасно к повтору (PUT с телом)', () async {
      final silent = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      silent.listen((s) => s.listen((_) {}, onError: (_) {}));
      addTearDown(silent.close);
      final client = createNativeHttpTransport()!;
      final watch = Stopwatch()..start();
      await expectLater(
        client.put(
          Uri.parse('https://127.0.0.1:${silent.port}/send'),
          body: 'x' * 100000,
        ),
        throwsA(isA<ConnectTimeoutException>()),
      );
      expect(watch.elapsed.inSeconds, inInclusiveRange(14, 18));
      client.close();
    });

    test('AC:RL-sync-stall-native-stack/15 — сервер отвечает через 20 с → '
        'запрос доживает', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((r) async {
        await r.drain<void>();
        await Future<void>.delayed(const Duration(seconds: 20));
        r.response.write('ok');
        await r.response.close();
      });
      final client = createNativeHttpTransport()!;
      final response = await client.put(
        Uri.parse('http://127.0.0.1:${server.port}/slow'),
        body: 'body',
      );
      expect(response.body, 'ok');
      client.close();
    });
  }, skip: !Platform.isMacOS);
}

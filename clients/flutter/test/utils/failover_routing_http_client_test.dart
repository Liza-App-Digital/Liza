import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:matrix/matrix.dart' show Logs;

import 'package:liza/utils/custom_http_client.dart';
import 'package:liza/utils/failover_routing_http_client.dart';
import 'package:liza/utils/http_stack.dart';
import 'package:liza/utils/net_error_class.dart';

/// ledger:RL-host-failover-connect-only
///
/// 17.12: 8 минут каждый запрос Новокшонова к synapse.liza.laba.prodamus.tech
/// падал на соединении (15 с), прод при этом был здоров. Переход на запасной
/// адрес повторяет ТОЛЬКО запрос, который заведомо не ушёл (транспорт не начал
/// читать тело), и ничего не меняет, кроме хоста на проводе.

/// Транспорт-заглушка: по хосту решает — отказать до чтения тела, после
/// чтения или ответить.
class _Fake extends http.BaseClient {
  _Fake(this.behaviour);

  final Future<http.StreamedResponse> Function(
    http.BaseRequest request,
    Stream<List<int>> body,
  )
  behaviour;
  final hosts = <String>[];
  final bodies = <String>[];
  final auth = <String?>[];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    hosts.add(request.url.host);
    auth.add(request.headers['Authorization']);
    return behaviour(request, request.finalize());
  }
}

const _primary = 'synapse.example';
const _alias = 'alias.example';

http.StreamedResponse _ok([String text = 'ok']) =>
    http.StreamedResponse(Stream.value(utf8.encode(text)), 200);

http.Request _put([String body = 'voice-bytes']) =>
    http.Request('PUT', Uri.https(_primary, '/_matrix/media/v3/upload'))
      ..headers['Authorization'] = 'Bearer t'
      ..body = body;

void main() {
  setUp(() {
    FailoverState.resetForTest();
    FailoverState.probePrimary = (_) async => false;
    EndpointSource.override = {_primary: _alias};
  });

  tearDown(() {
    FailoverState.resetForTest();
    EndpointSource.override = null;
  });

  test(
    'AC:RL-host-failover-connect-only/1 — отказ соединения до чтения тела '
    '→ тот же запрос с тем же телом и токеном уходит на запасной адрес',
    () async {
      late _Fake fake;
      fake = _Fake((request, body) async {
        if (request.url.host == _primary) {
          throw const SocketException('Connection timed out');
        }
        fake.bodies.add(await utf8.decodeStream(body));
        return _ok();
      });
      final client = FailoverRoutingHttpClient(fake, enabled: true);
      final response = await client.send(_put());
      expect(response.statusCode, 200);
      expect(fake.hosts, [_primary, _alias]);
      expect(fake.bodies, ['voice-bytes']);
      expect(fake.auth, ['Bearer t', 'Bearer t']);
    },
  );

  for (final failure in <String, Object>{
    'dns': const SocketException('Failed host lookup: synapse.example'),
    'tls': const HandshakeException('Connection terminated during handshake'),
    'connect-timeout': const HttpException(
      'HTTP connection timed out after 0:00:15',
    ),
  }.entries) {
    test('AC:RL-host-failover-connect-only/7 — фаза ${failure.key}: переход '
        'есть', () async {
      final fake = _Fake((request, body) async {
        if (request.url.host == _primary) throw failure.value;
        await body.drain<void>();
        return _ok();
      });
      await FailoverRoutingHttpClient(fake, enabled: true).send(_put());
      expect(fake.hosts, [_primary, _alias]);
    });
  }

  test('AC:RL-host-failover-connect-only/7 — отказ ПОСЛЕ начала отдачи тела: '
      'повтора нет (запрос мог дойти)', () async {
    final fake = _Fake((request, body) async {
      await body.first;
      throw const SocketException('Connection reset by peer');
    });
    await expectLater(
      FailoverRoutingHttpClient(fake, enabled: true).send(_put()),
      throwsA(isA<SocketException>()),
    );
    expect(fake.hosts, [_primary]);
    expect(FailoverState.onAlias(_primary), isFalse);
  });

  test('AC:RL-host-failover-connect-only/7 — ответ сервера (503) не повод для '
      'перехода', () async {
    final fake = _Fake((request, body) async {
      await body.drain<void>();
      return http.StreamedResponse(const Stream.empty(), 503);
    });
    final response = await FailoverRoutingHttpClient(
      fake,
      enabled: true,
    ).send(_put());
    expect(response.statusCode, 503);
    expect(fake.hosts, [_primary]);
  });

  test(
    'AC:RL-host-failover-connect-only/10 — липкость переживает новый '
    'экземпляр клиента; успешная проба основного возвращает на него',
    () async {
      final fake = _Fake((request, body) async {
        if (request.url.host == _primary) {
          throw const SocketException('Connection timed out');
        }
        await body.drain<void>();
        return _ok();
      });
      await FailoverRoutingHttpClient(fake, enabled: true).send(_put());
      fake.hosts.clear();
      // Пересоздание клиентов на смене сети: сразу на запасной, без 15 с.
      await FailoverRoutingHttpClient(fake, enabled: true).send(_put());
      expect(fake.hosts, [_alias]);

      final probed = Completer<void>();
      FailoverState.probePrimary = (_) async {
        probed.complete();
        return true;
      };
      var now = DateTime.now().millisecondsSinceEpoch;
      FailoverState.clock = () => now;
      now += FailoverState.probeEvery.inMilliseconds + 1;
      await FailoverRoutingHttpClient(fake, enabled: true).send(_put());
      await probed.future;
      await Future<void>.delayed(Duration.zero);
      expect(FailoverState.onAlias(_primary), isFalse);
    },
  );

  test('AC:RL-host-failover-connect-only/10 — запасной тоже не соединяется → '
      'возврат на основной тем же запросом', () async {
    FailoverState.stick(_primary);
    final fake = _Fake((request, body) async {
      if (request.url.host == _alias) {
        throw const SocketException('Connection refused');
      }
      await body.drain<void>();
      return _ok();
    });
    await FailoverRoutingHttpClient(fake, enabled: true).send(_put());
    expect(fake.hosts, [_alias, _primary]);
    expect(FailoverState.onAlias(_primary), isFalse);
  });

  test('AC:RL-host-failover-connect-only/8 — без записи в таблице и выключено: '
      'поведение прежнее; медиа-GET переводится на зеркало', () async {
    Future<http.StreamedResponse> fail(
      http.BaseRequest r,
      Stream<List<int>> b,
    ) => Future.error(const SocketException('Connection timed out'));

    EndpointSource.override = {};
    final noTable = _Fake(fail);
    await expectLater(
      FailoverRoutingHttpClient(noTable, enabled: true).send(_put()),
      throwsA(isA<SocketException>()),
    );
    expect(noTable.hosts, [_primary]);

    EndpointSource.override = {_primary: _alias};
    final off = _Fake(fail);
    await expectLater(
      FailoverRoutingHttpClient(off, enabled: false).send(_put()),
      throwsA(isA<SocketException>()),
    );
    expect(off.hosts, [_primary]);

    final media = _Fake((request, body) async {
      if (request.url.host == _primary) {
        throw const SocketException('Connection timed out');
      }
      await body.drain<void>();
      return _ok('img-bytes');
    });
    final mediaResp = await FailoverRoutingHttpClient(media, enabled: true)
        .send(
          http.Request(
            'GET',
            Uri.https(_primary, '/_matrix/client/v1/media/download/x/y'),
          ),
        );
    expect(mediaResp.statusCode, 200);
    expect(media.hosts, [_primary, _alias]);
  });

  for (final stack in HttpStack.values) {
    test('AC:RL-host-failover-connect-only/9 AC:RL-sync-stall-native-stack/10 '
        '— боевая цепочка createHTTPClient (стек ${stack.name}) и настоящий '
        'сокет: основной не резолвится, заливка 1 МБ целиком приходит на '
        'запасной, путь и порт прежние', () async {
      HttpStackState.notifier.value = stack;
      addTearDown(HttpStackState.resetForTest);
      // Метка из 64 ASCII-символов превышает предел DNS (63). Резолвер
      // отклоняет её локально, даже если роутер подменяет адреса *.invalid.
      final primaryHost = '${'x' * 64}.invalid';
      await expectLater(
        InternetAddress.lookup(primaryHost),
        throwsA(isA<SocketException>()),
      );
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final received = <int>[];
      final methods = <String>[];
      String? path;
      server.listen((request) async {
        methods.add(request.method);
        path = request.uri.path;
        await request.forEach(received.addAll);
        request.response
          ..statusCode = 200
          ..headers.contentType = ContentType.json
          ..write('{"content_uri":"mxc://synapse.example/upload1"}');
        await request.response.close();
      });
      EndpointSource.override = {primaryHost: '127.0.0.1'};
      final client = CustomHttpClient.createHTTPClient();
      addTearDown(client.close);
      final payload = List<int>.generate(1024 * 1024, (i) => i % 251);
      final response = await client.post(
        Uri.http('$primaryHost:${server.port}', '/_matrix/media/v3/upload'),
        headers: {'Content-Type': 'audio/ogg'},
        body: payload,
      );
      expect(response.statusCode, 200);
      expect(methods, ['POST']);
      expect(path, '/_matrix/media/v3/upload');
      expect(received.length, payload.length);
      expect(received, payload);
      expect(FailoverState.onAlias(primaryHost), isTrue);
    });
  }

  /// Нативный стек (NSURLSession) читает тело до соединения. Повтор — только
  /// по коду «соединения не было», тело второй попытки — без потерь и дублей.
  http.ClientException nsError(int code) => http.ClientException(
    'Нет соединения [domain=NSURLErrorDomain, code=$code]',
    Uri.https(_primary, '/'),
  );

  http.StreamedRequest chunked(List<List<int>> chunks) {
    final r = http.StreamedRequest(
      'PUT',
      Uri.https(_primary, '/_matrix/media/v3/upload'),
    );
    for (final c in chunks) {
      r.sink.add(c);
    }
    unawaited(r.sink.close());
    return r;
  }

  _Fake readsThenFails(int failCode, {int readChunks = 2}) {
    late _Fake fake;
    fake = _Fake((request, body) async {
      if (request.url.host == _primary) {
        await body.take(readChunks).drain<void>();
        throw nsError(failCode);
      }
      fake.bodies.add(await utf8.decodeStream(body));
      return _ok();
    });
    return fake;
  }

  test('AC:RL-sync-stall-native-stack/10 — NSURLSession прочитал часть тела '
      'и не смог соединиться (-1003/-1004/-1200) → запасной адрес получает '
      'тело целиком, без дублей', () async {
    for (final code in [-1003, -1004, -1006, -1200]) {
      FailoverState.resetForTest();
      FailoverState.probePrimary = (_) async => false;
      final fake = readsThenFails(code);
      final client = FailoverRoutingHttpClient(fake, enabled: true);
      final response = await client.send(
        chunked([utf8.encode('aa'), utf8.encode('bb'), utf8.encode('cc')]),
      );
      expect(response.statusCode, 200, reason: 'code $code');
      expect(fake.hosts, [_primary, _alias], reason: 'code $code');
      expect(fake.bodies, ['aabbcc'], reason: 'code $code');
    }
  });

  test('AC:RL-sync-stall-native-stack/10 — после чтения тела таймаут (-1001) '
      'или обрыв (-1005) не повторяем: байты могли дойти', () async {
    for (final code in [-1001, -1005]) {
      FailoverState.resetForTest();
      final fake = readsThenFails(code);
      final client = FailoverRoutingHttpClient(fake, enabled: true);
      await expectLater(
        client.send(chunked([utf8.encode('aa'), utf8.encode('bb')])),
        throwsA(isA<http.ClientException>()),
      );
      expect(fake.hosts, [_primary], reason: 'code $code');
    }
  });

  test('AC:RL-sync-stall-native-stack/10 — прочитано больше лимита буфера '
      '(2 МБ) → без повтора, большую заливку в памяти не держим', () async {
    final big = List<int>.filled(1024 * 1024, 7);
    final fake = readsThenFails(-1003, readChunks: 3);
    final client = FailoverRoutingHttpClient(fake, enabled: true);
    await expectLater(
      client.send(chunked([big, big, big])),
      throwsA(isA<http.ClientException>()),
    );
    expect(fake.hosts, [_primary]);
  });

  test('AC:RL-sync-stall-native-stack/15 — немое соединение (лимит 15 с) после '
      'чтения тела → запасной получает тело целиком', () async {
    final received = <String>[];
    final fake = _Fake((request, body) async {
      if (request.url.host == _primary) {
        await body.toList();
        throw ConnectTimeoutException(const Duration(seconds: 15), request.url);
      }
      received.add(await utf8.decodeStream(body));
      return _ok();
    });
    final client = FailoverRoutingHttpClient(fake, enabled: true);
    await client.send(_put('aabb'));
    expect(fake.hosts, [_primary, _alias]);
    expect(received, ['aabb']);
  });

  for (final startOnAlias in [false, true]) {
    test('AC:RL-host-failover-connect-only/13 — не соединяются оба адреса '
        '(старт на ${startOnAlias ? 'запасном' : 'основном'}) → место '
        'запросов не меняем и «снова доступен» не пишем', () async {
      if (startOnAlias) FailoverState.stick(_primary);
      Logs().outputEvents.clear();
      final fake = _Fake(
        (_, _) async => throw const SocketException('timed out'),
      );
      final client = FailoverRoutingHttpClient(fake, enabled: true);
      for (var i = 0; i < 3; i++) {
        await expectLater(client.send(_put()), throwsA(isA<SocketException>()));
      }
      expect(FailoverState.onAlias(_primary), startOnAlias);
      final log = Logs().outputEvents.map((e) => e.title).toList();
      expect(log.where((l) => l.contains('снова доступен')), isEmpty);
      expect(log.where((l) => l.contains('оба адреса')), hasLength(1));
    });
  }

  test('isConnectFailure: отмена/ответ сервера — не отказ соединения', () {
    expect(
      FailoverRoutingHttpClient.isConnectFailure(StateError('x')),
      isFalse,
    );
    // Отмена (тап по «Ждёт сети», сторож простоя) — не отказ соединения:
    // иначе весь трафик на 10 минут уходит на запасной хост.
    expect(
      FailoverRoutingHttpClient.isConnectFailure(
        http.RequestAbortedException(Uri.parse('https://x.invalid/')),
      ),
      isFalse,
    );
    expect(
      FailoverRoutingHttpClient.isConnectFailure(
        http.ClientException('connect failed'),
      ),
      isTrue,
    );
  });
}

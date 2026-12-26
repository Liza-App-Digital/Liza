// Базовая линия боевой HTTP-цепочки клиента на стенде имитации ТСПУ (LABA-3216).
// Замер к RL-tspu-simulator-whitelist-stand (страж — tests/whitelists/tspu_sim/selftest.py).
//
// Гоняет НАСТОЯЩИЙ `CustomHttpClient.createHTTPClient()` (IOClient +
// UploadProgressHttpClient + RetryClient(retries: 2)) через стенд
// tests/whitelists/tspu_sim против живого локального стека (traefik
// *.liza.local). Адрес подменяется через `HttpClient.connectionFactory`, SNI и
// проверка сертификата остаются по каноническому имени synapse.liza.local.
//
// Без стенда тест пропускается. Запуск — tests/whitelists/README.md, «Базовая
// линия Dart». Сегодня (до EndpointRouter, LABA-3214) он фиксирует, как клиент
// падает в каждом режиме и сколько ждёт. Когда роутер появится, отложенный
// тест в конце станет приёмкой «переход ≤ 8 с».
@Tags(['tspu'])
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import 'package:liza/utils/custom_http_client.dart';
import 'package:liza/utils/failover_routing_http_client.dart';

const _host = 'synapse.liza.local';
final _uri = Uri.parse('https://$_host/_matrix/client/versions');
final _env = Platform.environment;
final _ctlPort = int.tryParse(_env['TSPU_SIM_CTL'] ?? '');

/// Верхняя граница одного замера: заведомо больше connectionTimeout (15 с),
/// чтобы «вечное» ожидание было видно как упор в потолок, а не как таймаут.
const _cap = Duration(seconds: 40);

final HttpClient _ctl = HttpClient();

Future<Map<String, dynamic>> _ctlCall(
  String method,
  String path, [
  Map<String, dynamic>? body,
]) async {
  final req = await _ctl.openUrl(
    method,
    Uri.parse('http://127.0.0.1:$_ctlPort$path'),
  );
  if (body != null) {
    // Без contentLength dart:io шлёт chunked — control API стенда его не читает.
    final bytes = utf8.encode(jsonEncode(body));
    req.headers.contentType = ContentType.json;
    req.contentLength = bytes.length;
    req.add(bytes);
  }
  final resp = await req.close();
  final text = await resp.transform(utf8.decoder).join();
  if (resp.statusCode != 200) {
    throw StateError('tspu control $method $path → ${resp.statusCode}: $text');
  }
  return jsonDecode(text) as Map<String, dynamic>;
}

/// Резолв через стенд вместо DNS: адрес входа, чёрная дыра или отказ.
class _StandOverrides extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) {
    final client = super.createHttpClient(context);
    client.connectionFactory = (uri, proxyHost, proxyPort) async {
      final ans = await _ctlCall(
        'GET',
        '/resolve?host=${Uri.encodeQueryComponent(uri.host)}',
      );
      if (ans['error'] != null) {
        throw SocketException(
          'Failed host lookup: ${uri.host} (tspu: ${ans['error']})',
        );
      }
      if (ans['managed'] == false) {
        return Socket.startConnect(uri.host, uri.port);
      }
      final tcp = await Socket.startConnect(
        ans['ip'] as String,
        ans['port'] as int,
      );
      // С connectionFactory dart:io НЕ поднимает TLS сам — делаем это здесь,
      // с SNI канонического имени. connectionTimeout клиента накрывает этот
      // future целиком (TCP + рукопожатие), как и в боевом
      // SecureSocket.startConnect.
      return ConnectionTask.fromSocket(
        tcp.socket.then(
          (s) => SecureSocket.secure(
            s,
            host: uri.host,
            context: context ?? SecurityContext.defaultContext,
          ),
        ),
        tcp.cancel,
      );
    };
    return client;
  }
}

class _Measure {
  _Measure(this.mode, this.outcome, this.elapsed, {this.status, this.error});
  final String mode;
  final String outcome; // ok | app-error | transport-error | hang
  final Duration elapsed;
  final int? status;
  final String? error;

  Map<String, Object?> toJson() => {
    'mode': mode,
    'outcome': outcome,
    'elapsed_s': elapsed.inMilliseconds / 1000,
    'status': status,
    'error': error,
  };
}

Future<_Measure> _measure(String mode) async {
  await _ctlCall('POST', '/mode', {'entry': 'primary', 'mode': mode});
  final sw = Stopwatch()..start();
  late final http.Client client;
  HttpOverrides.runWithHttpOverrides(() {
    client = CustomHttpClient.createHTTPClient();
  }, _StandOverrides());
  try {
    final resp = await client.get(_uri).timeout(_cap);
    sw.stop();
    return _Measure(
      mode,
      resp.statusCode == 200 ? 'ok' : 'app-error',
      sw.elapsed,
      status: resp.statusCode,
    );
  } on TimeoutException {
    return _Measure(mode, 'hang', sw.elapsed, error: 'упор в потолок $_cap');
  } catch (e) {
    sw.stop();
    return _Measure(
      mode,
      'transport-error',
      sw.elapsed,
      error: '${e.runtimeType}: $e',
    );
  } finally {
    client.close();
  }
}

Future<int> _primaryConnsSince(double since) async {
  final journal = File((await _ctlCall('GET', '/state'))['journal'] as String);
  return journal
      .readAsLinesSync()
      .map((l) => jsonDecode(l) as Map<String, dynamic>)
      .where(
        (e) =>
            e['kind'] == 'conn' &&
            e['entry'] == 'primary' &&
            (e['t_hello'] as num) >= since,
      )
      .length;
}

void main() {
  if (_ctlPort == null) {
    test(
      'стенд ТСПУ не запущен',
      () {},
      skip:
          'нужен TSPU_SIM_CTL=<порт control API> (tests/whitelists/README.md)',
    );
    return;
  }

  final results = <_Measure>[];

  setUpAll(() {
    // mkcert CA локального стека: Dart на Apple не читает пользовательские CA
    // из keychain (см. custom_http_client.dart) — доверяем ему явно, только в тесте.
    final caroot =
        _env['TSPU_CA'] ??
        '${_env['HOME']}/Library/Application Support/mkcert/rootCA.pem';
    SecurityContext.defaultContext.setTrustedCertificates(caroot);
  });

  tearDownAll(() async {
    await _ctlCall('POST', '/mode', {'entry': 'primary', 'mode': 'pass'});
    final out = File(
      _env['TSPU_BASELINE_OUT'] ?? '/tmp/tspu-sim/baseline-dart.json',
    );
    out.parent.createSync(recursive: true);
    out.writeAsStringSync(
      const JsonEncoder.withIndent('  ').convert({
        'measured_at': DateTime.now().toIso8601String(),
        'chain':
            'CustomHttpClient.createHTTPClient() (IOClient+Progress+Retry(2))',
        'results': results.map((m) => m.toJson()).toList(),
      }),
    );
    _ctl.close(force: true);
  });

  test('pass: основной вход отвечает 200 через боевую цепочку', () async {
    final m = await _measure('pass');
    results.add(m);
    expect(m.outcome, 'ok', reason: m.error);
  });

  for (final mode in ['drop', 'dns', 'rst', 'tls-hang']) {
    test('$mode: транспортный отказ, а не HTTP-ответ', () async {
      final m = await _measure(mode);
      results.add(m);
      // Базовая линия: сегодня клиент не переходит никуда, он просто падает.
      // Важно, что падает ТРАНСПОРТНОЙ ошибкой — на этом классе EndpointRouter
      // будет решать «переходить на зеркало».
      expect(m.outcome, 'transport-error', reason: '${m.error}');
    }, timeout: const Timeout(Duration(seconds: 60)));
  }

  test('503: ответ приложения, не транспорт; RetryClient повторяет', () async {
    final since = DateTime.now().millisecondsSinceEpoch / 1000;
    final m = await _measure('503');
    results.add(m);
    expect(m.outcome, 'app-error');
    expect(m.status, 503);
    // package:http RetryClient по умолчанию повторяет 503 (retries: 2) —
    // фиксируем число попыток: оно съедает бюджет 8 с и не должно переводить
    // в резерв (режим 1.5).
    final attempts = await _primaryConnsSince(since);
    results.add(_Measure('503-attempts', '$attempts', Duration.zero));
    expect(attempts, 3);
  });

  test('переход на зеркало ≤ 8 с от первого отказа (drop / rst / dns / tls-hang)', () async {
    const mirrorHost = 'mirror.liza.local';
    FailoverState.resetForTest();
    EndpointSource.override = {_host: mirrorHost};
    addTearDown(() {
      FailoverState.resetForTest();
      EndpointSource.override = null;
    });
    for (final mode in ['drop', 'dns', 'rst', 'tls-hang']) {
      FailoverState.resetForTest();
      EndpointSource.override = {_host: mirrorHost};
      await _ctlCall('POST', '/mode', {'entry': 'primary', 'mode': mode});
      await _ctlCall('POST', '/mode', {'entry': 'mirror', 'mode': 'pass'});
      final sw = Stopwatch()..start();
      await HttpOverrides.runWithHttpOverrides(() async {
        final client = CustomHttpClient.createHTTPClient();
        try {
          final resp = await client.get(_uri).timeout(_cap);
          sw.stop();
          results.add(
            _Measure('failover-$mode', 'ok', sw.elapsed, status: resp.statusCode),
          );
          expect(resp.statusCode, 200, reason: 'mode=$mode');
          expect(
            sw.elapsed,
            lessThanOrEqualTo(const Duration(seconds: 8)),
            reason: 'mode=$mode превысил бюджет 8 с: ${sw.elapsed}',
          );
        } finally {
          client.close();
        }
      }, _StandOverrides());
    }
  }, timeout: const Timeout(Duration(seconds: 60)));
}

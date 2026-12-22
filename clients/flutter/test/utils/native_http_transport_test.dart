import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import 'package:liza/utils/native_http_transport.dart';

/// ledger:RL-sync-stall-native-stack
///
/// `CupertinoClient.close()` при живых запросах бросает `StateError`, а Лиза
/// закрывает клиенты на ходу (`_refreshHttpClients` на смене сети, dispose
/// сервисов). Нативный транспорт обязан закрываться как `IOClient`.
void main() {
  test('AC:RL-sync-stall-native-stack/11 — close() во время запроса не '
      'бросает, запрос дочитывается, новый запрос отклоняется', () async {
    final release = Completer<void>();
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      await release.future;
      request.response.write('long-poll');
      await request.response.close();
    });
    addTearDown(() => server.close(force: true));
    final client = createNativeHttpTransport();
    expect(client, isNotNull, reason: 'хост-тесты гоняются на macOS');

    final url = Uri.http('127.0.0.1:${server.port}', '/sync');
    final pending = client!.get(url);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(client.close, returnsNormally);
    await expectLater(client.get(url), throwsA(isA<http.ClientException>()));
    release.complete();
    final response = await pending;
    expect(response.body, 'long-poll');
  }, skip: !Platform.isMacOS);
}

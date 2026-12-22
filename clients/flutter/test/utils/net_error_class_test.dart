// ledger:RL-upload-stall-guard
//
// Общий классификатор `err_class` (msg_send, transcribe): значения — ровно
// закрытый словарь сервера ERR_CLASS; отказ соединения отделён от обрыва.
import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:matrix/matrix.dart';

import 'package:liza/utils/net_error_class.dart';

void main() {
  test('AC:RL-upload-stall-guard/8 — классы ошибок', () {
    expect(netErrorClass(TimeoutException('x')), 'timeout');
    expect(netErrorClass(const HandshakeException('bad')), 'tls');
    expect(
      netErrorClass(
        const SocketException(
          'Failed host lookup: hs',
          osError: OSError('', 8),
        ),
      ),
      'dns',
    );
    for (final code in [61, 111, 10061]) {
      expect(
        netErrorClass(
          SocketException('Connection failed', osError: OSError('', code)),
        ),
        'refused',
        reason: 'ECONNREFUSED $code',
      );
    }
    expect(
      netErrorClass(http.ClientException('Connection refused')),
      'refused',
    );
    expect(
      netErrorClass(http.ClientException('Connection reset by peer')),
      'closed',
    );
    expect(netErrorClass(const SocketException('Broken pipe')), 'closed');
    expect(netErrorClass(http.RequestAbortedException()), 'aborted');
    expect(netErrorClass(Object(), httpStatus: 413), 'http4xx');
    expect(netErrorClass(Object(), httpStatus: 502), 'http5xx');
    expect(
      netErrorClass(
        MatrixException(http.Response('{"errcode":"M_UNKNOWN"}', 503)),
      ),
      'http5xx',
    );
    expect(netErrorClass(StateError('x')), 'other');
  });

  test('значения — подмножество серверного ERR_CLASS', () {
    final source = File(
      '../../servers/liza-bot-api/adapter/etalon_protocol.py',
    ).readAsStringSync();
    final line = RegExp(
      r'ERR_CLASS = frozenset\(\{([^}]*)\}\)',
    ).firstMatch(source)!.group(1)!;
    final server = {
      for (final m in RegExp(r'"([a-z0-9]+)"').allMatches(line)) m.group(1)!,
    };
    expect(server, netErrorClasses);
  });

  test('isSyncNetworkError: отказ и повисший long-poll — да, 4xx — нет', () {
    SyncStatusUpdate err(Exception e) =>
        SyncStatusUpdate(SyncStatus.error, error: SdkError(exception: e));
    expect(isSyncNetworkError(err(SyncConnectionException('x'))), isTrue);
    expect(isSyncNetworkError(err(TimeoutException('sync'))), isTrue);
    expect(
      isSyncNetworkError(err(Exception('TimeoutException after 0:00:40'))),
      isTrue,
    );
    expect(
      isSyncNetworkError(
        err(MatrixException.fromJson({'errcode': 'M_UNKNOWN_TOKEN'})),
      ),
      isFalse,
    );
  });

  test('AC:RL-sync-stall-native-stack/5 — ошибки NSURLSession по коду', () {
    Object ns(int code, [String text = 'Описание от системы']) => _NsError(
      'NSErrorClientException: $text [domain=NSURLErrorDomain, code=$code]',
    );
    expect(netErrorClass(ns(-1001)), 'timeout');
    expect(netErrorClass(ns(-1003)), 'dns');
    expect(netErrorClass(ns(-1004, 'Не удалось подключиться')), 'refused');
    expect(netErrorClass(ns(-1200)), 'tls');
    expect(netErrorClass(ns(-1202)), 'tls');
    expect(netErrorClass(ns(-1005)), 'closed');
    expect(netErrorClass(ns(-1009)), 'closed');
    expect(netErrorClass(ns(-999)), 'aborted');
  });
}

class _NsError {
  _NsError(this.text);
  final String text;
  @override
  String toString() => text;
}

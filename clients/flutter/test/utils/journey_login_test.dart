// ledger:RL-etalon-client-points
import 'dart:io' show SocketException;

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:matrix/matrix.dart';

import 'package:liza/utils/journey.dart';
import 'package:liza/utils/journey_login.dart';

import 'media_qoe_test_support.dart';

const _loginFields = {
  'attempt_id', 'kind', 'outcome', 'ts_ms', 'net', 'last_stage', //
  'duration_ms', 'duration_ms_total', 'http_status', 'error_kind', 'method',
  'bg_ms', 'bg_during', 'net_start', // общие для всех kind (LABA-3012)
};

void main() {
  late RecordingSink sink;
  var now = 1000;

  setUp(() {
    sink = RecordingSink();
    Journey.sink = sink;
    Journey.resetForTest();
    LoginAttempt.resetForTest();
    now = 1000;
    Journey.clock = () => now;
  });

  tearDown(() {
    Journey.sink = null;
    LoginAttempt.resetForTest();
    Journey.clock = () => DateTime.now().millisecondsSinceEpoch;
  });

  test('успех: ровно один ok с методом и duration_ms_total', () {
    LoginAttempt.begin('password');
    now += 4200;
    LoginAttempt.succeeded();
    LoginAttempt.succeeded();
    LoginAttempt.failed(httpStatus: 403);
    expect(sink.finishes, hasLength(1));
    final e = sink.finishes.single;
    expect(e['kind'], 'login');
    expect(e['outcome'], 'ok');
    expect(e['method'], 'password');
    expect(e['duration_ms_total'], 4200);
    // AC:RL-etalon-client-points/2
    expect(_loginFields.containsAll(e.keys), isTrue, reason: '${e.keys}');
  });

  test('без начатой попытки succeeded молчит (восстановление сессии)', () {
    LoginAttempt.succeeded();
    expect(sink.finishes, isEmpty);
    expect(sink.opens, isEmpty);
  });

  test('новый begin закрывает прежнюю как canceled', () {
    LoginAttempt.begin('sso');
    LoginAttempt.begin('phone_otp');
    LoginAttempt.succeeded();
    expect(sink.finishes.map((e) => e['outcome']), ['canceled', 'ok']);
    expect(sink.finishes.map((e) => e['method']), ['sso', 'phone_otp']);
    expect(
      sink.finishes.first['attempt_id'],
      isNot(sink.finishes.last['attempt_id']),
    );
  });

  test('TTL 10 мин: старая попытка не получает ok, а закрывается canceled', () {
    LoginAttempt.begin('phone_otp');
    now += LoginAttempt.ttl.inMilliseconds + 1;
    LoginAttempt.succeeded();
    expect(sink.finishes.map((e) => e['outcome']), ['canceled']);
  });

  test('ensure после отказа начинает новую попытку, при живой — нет', () {
    LoginAttempt.begin('phone_otp');
    LoginAttempt.ensure('email_otp');
    LoginAttempt.failed(errorKind: 'invalid_code');
    LoginAttempt.ensure('phone_otp');
    LoginAttempt.succeeded();
    expect(sink.finishes.map((e) => e['outcome']), ['failed', 'ok']);
    expect(sink.finishes.first['error_kind'], 'invalid_code');
    expect(sink.finishes.first['method'], 'phone_otp');
  });

  test('refineMethod меняет способ живой попытки', () {
    LoginAttempt.begin('phone_otp');
    LoginAttempt.refineMethod('email_otp');
    LoginAttempt.canceled();
    expect(sink.finishes.single['method'], 'email_otp');
    expect(sink.finishes.single['outcome'], 'canceled');
  });

  // AC:RL-etalon-client-points/7
  test('отказ по исключению: статус и класс без текста сообщения', () {
    LoginAttempt.begin('password');
    LoginAttempt.failedWith(
      MatrixException(
        http.Response(
          '{"errcode":"M_FORBIDDEN","error":"@secret:liza.ru denied"}',
          403,
        ),
      ),
    );
    LoginAttempt.begin('sso');
    LoginAttempt.failedWith(const SocketException('host secret.example'));
    LoginAttempt.begin('sso');
    LoginAttempt.failed(errorKind: 'Текст с пробелами');
    final f = sink.finishes;
    expect(f[0]['http_status'], 403);
    expect(f[0]['error_kind'], 'm_forbidden');
    expect(f[1]['error_kind'], 'network');
    expect(f[1].containsKey('http_status'), isFalse);
    expect(f[2].containsKey('error_kind'), isFalse);
    expect(f.toString(), isNot(contains('secret')));
  });

  // AC:RL-etalon-client-points/10
  test('падающий приёмник не роняет вызывающий код', () {
    Journey.sink = ThrowingSink();
    expect(() {
      LoginAttempt.begin('sso');
      LoginAttempt.failed(httpStatus: 500);
      LoginAttempt.begin('sso');
      LoginAttempt.succeeded();
    }, returnsNormally);
  });
}

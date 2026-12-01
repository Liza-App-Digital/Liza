import 'dart:async';
import 'dart:io' show IOException;

import 'package:flutter/foundation.dart' show visibleForTesting;

import 'package:http/http.dart' as http;
import 'package:matrix/matrix.dart';

import 'package:liza/utils/auth_proxy_service.dart';
import 'package:liza/utils/journey.dart';

/// Попытка входа для «Эталона» (тип `login`).
///
/// Вход проходит через несколько экранов (первый экран → код → выбор
/// сервера), поэтому попытку держит статический слот, а не виджет. Только
/// память: после перезапуска открытая запись уйдёт `abandoned_unknown`.
/// Итог `ok` ставит `handleLoginStateChange` (loggedIn) — без живой попытки
/// он ничего не пишет, так что восстановление сессии при старте не считается.
abstract final class LoginAttempt {
  /// Старше — это уже не та же попытка: человек ушёл и вернулся.
  static const ttl = Duration(minutes: 10);

  static const methods = {'phone_otp', 'email_otp', 'password', 'sso', 'local'};

  static JourneyAttempt? _attempt;
  static String _method = 'phone_otp';
  static int _startedMs = 0;

  @visibleForTesting
  static void resetForTest() => _attempt = null;

  static JourneyAttempt? get _live {
    final a = _attempt;
    if (a == null || a.done) return null;
    if (Journey.clock() - _startedMs > ttl.inMilliseconds) {
      _close('canceled');
      return null;
    }
    return a;
  }

  /// Новая попытка; незавершённая прежняя закрывается как `canceled`.
  static void begin(String method) {
    try {
      _close('canceled');
      _method = methods.contains(method) ? method : 'password';
      _startedMs = Journey.clock();
      _attempt = Journey.start('login', stage: _method);
    } catch (_) {}
  }

  /// Начать, только если живой попытки нет (повтор после отказа).
  static void ensure(String method) {
    try {
      if (_live == null) begin(method);
    } catch (_) {}
  }

  /// Способ выяснился позже начала (сервер увёл код на почту).
  static void refineMethod(String method) {
    try {
      if (_live == null || !methods.contains(method)) return;
      _method = method;
      _attempt?.stage(method);
    } catch (_) {}
  }

  static void failed({int? httpStatus, String? errorKind}) {
    try {
      if (_live == null) return;
      final kind = _errorKind(errorKind);
      _close('failed', {
        'http_status': ?(httpStatus != null && httpStatus > 0
            ? httpStatus
            : null),
        'error_kind': ?kind,
      });
    } catch (_) {}
  }

  /// Отказ по исключению: статус и класс ошибки без текста сообщения.
  static void failedWith(Object error) {
    try {
      failed(httpStatus: _statusOf(error), errorKind: _kindOf(error));
    } catch (_) {}
  }

  static void canceled() {
    try {
      if (_live == null) return;
      _close('canceled');
    } catch (_) {}
  }

  static void succeeded() {
    try {
      final a = _live;
      if (a == null) return;
      _close('ok', {'duration_ms_total': a.elapsedMs});
    } catch (_) {}
  }

  static void _close(String outcome, [Map<String, Object> fields = const {}]) {
    final a = _attempt;
    _attempt = null;
    if (a == null || a.done) return;
    a.finish(outcome, {'method': _method, ...fields});
  }

  static final _errorKindPattern = RegExp(r'^[a-z0-9_]{1,40}$');

  static String? _errorKind(String? raw) {
    if (raw == null) return null;
    final v = raw.toLowerCase();
    return _errorKindPattern.hasMatch(v) ? v : null;
  }

  static int? _statusOf(Object error) => switch (error) {
    MatrixException(:final response) => response?.statusCode,
    AuthProxyException(:final statusCode) => statusCode,
    AuthProxyServerException(:final statusCode) => statusCode,
    _ => null,
  };

  /// Только фиксированные классы: `runtimeType` на Web минифицирован, а
  /// текст исключения может нести адрес или номер.
  static String _kindOf(Object error) => switch (error) {
    MatrixException(:final errcode) => errcode,
    AuthProxyException() || AuthProxyServerException() => 'auth_proxy',
    TimeoutException() => 'timeout',
    http.ClientException() || IOException() => 'network',
    _ => 'other',
  };
}

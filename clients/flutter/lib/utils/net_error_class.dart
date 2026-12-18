import 'dart:async';

import 'dart:io' show HandshakeException, SocketException, TlsException;

import 'package:http/http.dart' show ClientException, RequestAbortedException;
import 'package:matrix/matrix.dart'
    show MatrixException, SyncConnectionException, SyncStatusUpdate;

/// Закрытое перечисление `err_class` сервера «Эталона» (msg_send, transcribe).
const netErrorClasses = {
  'timeout',
  'closed',
  'dns',
  'tls',
  'refused',
  'http4xx',
  'http5xx',
  'aborted',
  'other',
};

/// Сетевые классы: после них имеет смысл проба доступности ([ReachProbe]).
const netTransportErrorClasses = {'timeout', 'closed', 'dns', 'refused', 'tls'};

// ECONNREFUSED: 61 — Darwin, 111 — Linux/Android, 10061 — Windows.
const _refusedCodes = {61, 111, 10061};

// Ошибки резолвера: 8 — Darwin EAI_NONAME, 7 — Android/Linux EAI_NODATA,
// -2 — EAI_NONAME glibc, 11001 — Windows WSAHOST_NOT_FOUND.
const _dnsCodes = {8, 7, -2, 11001};

/// Класс ошибки для `err_class`. [httpStatus] — код ответа, когда вызывающий
/// знает его сам (свой HTTP-запрос, а не исключение SDK).
String netErrorClass(Object e, {int? httpStatus}) {
  final status = httpStatus ?? _statusOf(e);
  if (status != null && status >= 400) {
    return status >= 500 ? 'http5xx' : 'http4xx';
  }
  // До ClientException: отмена — его подкласс, но это наш обрыв, а не сеть.
  if (e is RequestAbortedException) return 'aborted';
  final text = e.toString().toLowerCase();
  if (e is TimeoutException || text.contains('timed out')) return 'timeout';
  if (e is HandshakeException ||
      e is TlsException ||
      text.contains('handshake') ||
      text.contains('certificate')) {
    return 'tls';
  }
  final os = e is SocketException ? e.osError?.errorCode : null;
  if ((os != null && _dnsCodes.contains(os) && text.contains('lookup')) ||
      text.contains('failed host lookup') ||
      text.contains('nodename')) {
    return 'dns';
  }
  if ((os != null && _refusedCodes.contains(os)) ||
      text.contains('connection refused')) {
    return 'refused';
  }
  if (e is SocketException ||
      e is ClientException ||
      text.contains('connection') ||
      text.contains('broken pipe') ||
      text.contains('socket')) {
    return 'closed';
  }
  return 'other';
}

int? _statusOf(Object e) {
  if (e is MatrixException) return e.response?.statusCode;
  return null;
}

/// Sync упал из-за сети: отказ соединения (`SyncConnectionException`) или
/// повисший long-poll — `TimeoutException` своего `syncRequest.timeout` SDK
/// отдаёт не как `SyncConnectionException`, а из общего `catch`.
bool isSyncNetworkError(SyncStatusUpdate update) {
  final e = update.error?.exception;
  return e is SyncConnectionException ||
      e is TimeoutException ||
      (e != null && e.toString().contains('TimeoutException'));
}

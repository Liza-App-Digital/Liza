import 'dart:convert';
import 'dart:typed_data';

import 'app_exit_tracker.dart';

/// Разбор конверта sentry-native с дампом breakpad: только код исключения,
/// модуль и смещение. Память и пути процесса не читаются и никуда не уходят.
/// Любой битый вход даёт `null`, исключений наружу нет.
CrashEvidence? evidenceFromEnvelope(Uint8List envelope) {
  try {
    var pos = _lineEnd(envelope, 0) + 1;
    while (pos > 0 && pos < envelope.length) {
      final end = _lineEnd(envelope, pos);
      final header = jsonDecode(utf8.decode(envelope.sublist(pos, end))) as Map;
      final length = header['length'];
      pos = end + 1;
      if (length is! int || length < 0 || pos + length > envelope.length) {
        return null;
      }
      if (header['attachment_type'] == 'event.minidump') {
        return evidenceFromMinidump(
          Uint8List.sublistView(envelope, pos, pos + length),
        );
      }
      pos += length + 1;
    }
  } catch (_) {}
  return null;
}

int _lineEnd(Uint8List data, int from) {
  final i = data.indexOf(10, from);
  return i < 0 ? data.length : i;
}

const _moduleListStream = 4;
const _exceptionStream = 6;
const _moduleEntrySize = 108;

CrashEvidence? evidenceFromMinidump(Uint8List dump) {
  try {
    final data = ByteData.sublistView(dump);
    int u32(int at) => data.getUint32(at, Endian.little);
    int u64(int at) => data.getUint64(at, Endian.little);
    if (u32(0) != 0x504d444d) return null; // 'MDMP'
    final streams = u32(8);
    final directory = u32(12);
    int? modules;
    int? exception;
    for (var i = 0; i < streams && i < 256; i++) {
      final entry = directory + i * 12;
      final type = u32(entry);
      if (type == _moduleListStream) modules = u32(entry + 8);
      if (type == _exceptionStream) exception = u32(entry + 8);
    }
    if (exception == null) return null;
    final code = u32(exception + 8);
    final address = u64(exception + 24);

    var module = '';
    var offset = 0;
    if (modules != null) {
      final count = u32(modules);
      for (var i = 0; i < count && i < 2048; i++) {
        final at = modules + 4 + i * _moduleEntrySize;
        final base = u64(at);
        final size = u32(at + 8);
        if (address < base || address >= base + size) continue;
        final name = u32(at + 20);
        final bytes = u32(name);
        if (bytes > 1024) break;
        final units = [
          for (var j = 0; j < bytes ~/ 2; j++)
            data.getUint16(name + 4 + j * 2, Endian.little),
        ];
        module = String.fromCharCodes(units).split(RegExp(r'[\\/]')).last;
        offset = address - base;
        break;
      }
    }
    return CrashEvidence(code: code, module: module, offset: offset);
  } catch (_) {
    return null;
  }
}

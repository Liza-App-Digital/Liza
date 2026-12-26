import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show kIsWeb, visibleForTesting;
import 'package:matrix/matrix.dart' show Logs;
import 'package:path_provider/path_provider.dart';

import 'package:liza/utils/media_qoe_session.dart';
import 'package:liza/utils/push_report_outbox.dart';

/// Web: только память — между перезагрузками вкладки маяк не копит.
class MemoryMediaQoeStore implements PushReportStore {
  String? value;
  @override
  Future<String?> read() async => value;
  @override
  Future<void> write(String value) async => this.value = value;
}

/// Нативные платформы: свой файл рядом с push-outbox, атомарная запись
/// (tmp + rename) — та же реализация [FilePushReportStore].
PushReportStore mediaQoeDefaultStore({
  String fileName = 'media_qoe_outbox.json',
}) {
  if (kIsWeb) return MemoryMediaQoeStore();
  return _LazyFileStore(fileName);
}

class _LazyFileStore implements PushReportStore {
  _LazyFileStore(this.fileName);
  final String fileName;
  FilePushReportStore? _inner;
  Future<FilePushReportStore> _store() async => _inner ??= FilePushReportStore(
    file: File('${(await getApplicationSupportDirectory()).path}/$fileName'),
  );
  @override
  Future<String?> read() async => (await _store()).read();
  @override
  Future<void> write(String value) async => (await _store()).write(value);
}

/// Результат одной HTTP-попытки отправки батча (простой статус для совместимости).
typedef MediaQoeSend =
    Future<int> Function(Map<String, Object> client, List<Map> events);

/// Машинно-читаемый ответ сервера для безопасной обработки 400 / 413 (AC-09, AC-18, AC-25, AC-34).
class MediaQoeSendResult {
  final int status;
  final String? scope; // 'envelope' | 'payload_size' | 'event' | null
  final List<int> badIndices;
  final bool malformed;
  final bool isLegacy;

  const MediaQoeSendResult(
    this.status, {
    this.scope,
    this.badIndices = const [],
    this.malformed = false,
    this.isLegacy = false,
  });

  const MediaQoeSendResult.legacy(this.status)
    : scope = null,
      badIndices = const [],
      malformed = false,
      isLegacy = true;

  factory MediaQoeSendResult.fromHttp(int status, String body) {
    if (status != 400 && status != 413) return MediaQoeSendResult(status);
    try {
      final doc = jsonDecode(body);
      if (doc is! Map) {
        return MediaQoeSendResult(status, malformed: true);
      }
      final rawScope = doc['scope'];
      if (rawScope is! String ||
          !const {'envelope', 'payload_size', 'event'}.contains(rawScope)) {
        return MediaQoeSendResult(status, malformed: true);
      }
      if (status == 413) {
        // P1-2: для 413 валиден строго scope == 'payload_size' без мусора в bad_indices.
        if (rawScope != 'payload_size' || doc.containsKey('bad_indices')) {
          return MediaQoeSendResult(status, scope: rawScope, malformed: true);
        }
        return MediaQoeSendResult(status, scope: rawScope);
      }
      if (rawScope == 'event') {
        final rawBad = doc['bad_indices'];
        if (rawBad is! List || rawBad.isEmpty) {
          return MediaQoeSendResult(status, scope: rawScope, malformed: true);
        }
        final parsed = <int>[];
        final seen = <int>{};
        for (final item in rawBad) {
          if (item is! int || item < 0 || !seen.add(item)) {
            return MediaQoeSendResult(status, scope: rawScope, malformed: true);
          }
          parsed.add(item);
        }
        return MediaQoeSendResult(status, scope: rawScope, badIndices: parsed);
      }
      return MediaQoeSendResult(status, scope: rawScope);
    } catch (_) {
      return MediaQoeSendResult(status, malformed: true);
    }
  }
}

typedef MediaQoeSendDetailed =
    Future<MediaQoeSendResult> Function(
      Map<String, Object> client,
      List<Map> events,
    );

/// Ограниченная очередь итогов попыток (спека QoE + QoE v2 2026-12-25).
///
/// Инварианты (AC-09, AC-13, AC-18, AC-25, AC-33, AC-34, AC-35):
/// - Размер батча считается строго в UTF-8 байтах (`utf8.encode`) с полной обёрткой ≤ 30 КБ.
/// - Записи с одинаковым `attempt_id` консолидируются с приоритетом финального исхода.
/// - Слишком большая одиночная запись деградирует Tier 3 → Tier 2 → Tier 1 (`payload_trimmed=true`).
/// - Ответы `400/413` обрабатываются строго по `scope` (`envelope` сохраняет очередь + backoff;
///   `event` изолирует только валидные `bad_indices`; `payload_size` делит батч), общий потолок
///   `maxRequestsPerDrain = 8` и счётчик потерь `droppedEventsCount`.
class MediaQoeOutbox implements MediaQoeSink {
  MediaQoeOutbox({required this.store, int Function()? clock})
    : _now = clock ?? (() => DateTime.now().millisecondsSinceEpoch);

  static const maxRecords = 200;
  static const maxBytes = 256 * 1024;
  static const batchEvents = 50;
  static const batchBytes = 30 * 1024;
  static const maxRequestsPerDrain = 8;
  static const minBackoffMs = 30 * 1000;
  static const maxBackoffMs = 60 * 60 * 1000;

  static const _tier2Keys = <String>{
    'video_codec',
    'audio_codec',
    'pix_fmt',
    'hwdec',
    'vo_backend',
    'video_w',
    'video_h',
    'video_bitrate',
    'dropped_frames',
    'decoder_dropped_frames',
    'mpv_err_class',
    'http_reqs',
    'http_206',
    'http_status_last',
    'http_bytes_rx',
    'upstream_ttfb_p50_ms',
    'upstream_ttfb_max_ms',
    'decrypt_ms',
    're_download_ratio_pct',
    'proxy_phase_end',
    'proxy_err',
    'bw_est_bps',
  };

  final PushReportStore store;
  final int Function() _now;
  final List<Map<String, Object?>> _records = [];
  Future<void> _localTail = Future.value();
  Future<void> _drainTail = Future.value();
  bool _loaded = false;
  int _revCounter = 0;

  /// Резерв под мета-поля конверта (`dropped_events_count`, `surface_opens`).
  static const _metaOverheadBytes = 256;

  /// Счётчик событий, потерянных из-за переполнения/невалидности; сбрасывается
  /// при успешной доставке очередного батча.
  int _droppedEventsCount = 0;
  int get droppedEventsCount => _droppedEventsCount;

  static const disabledForMs = 6 * 60 * 60 * 1000;
  int _disabledUntil = 0;
  bool get disabled => _now() < _disabledUntil;
  int _backoffMs = 0;
  int _notBefore = 0;

  @visibleForTesting
  List<Map<String, Object?>> get records => List.unmodifiable(_records);

  int get pending => _records.where((r) => r['s'] == 'done').length;

  int takeDroppedEventsCount() {
    final c = _droppedEventsCount;
    _droppedEventsCount = 0;
    return c;
  }

  void restoreDroppedEventsCount(int count) {
    if (count > 0) _droppedEventsCount += count;
  }

  Future<T> _localSerial<T>(Future<T> Function() action) {
    final result = _localTail.then((_) => action());
    _localTail = result.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return result;
  }

  Future<T> _drainSerial<T>(Future<T> Function() action) {
    final result = _drainTail.then((_) => action());
    _drainTail = result.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return result;
  }

  Future<void> load() => _localSerial(_loadNow);

  Future<void> _loadNow() async {
    if (_loaded) return;
    _loaded = true;
    try {
      final raw = await store.read();
      final doc = raw == null ? null : jsonDecode(raw);
      final list = doc is Map ? doc['records'] : null;
      if (doc is Map && doc['dropped'] is int && (doc['dropped'] as int) > 0) {
        _droppedEventsCount += doc['dropped'] as int;
      }
      if (list is List) {
        for (final r in list) {
          if (r is! Map || r['e'] is! Map) continue;
          final event = Map<String, Object?>.from(r['e'] as Map);
          // Итог неизвестен: процесс умер между стартом попытки и итогом.
          // Если `startup_sla_breached == true` уже был записан в точке 20 с (AC-35),
          // флаг сохраняется внутри event и сервер классифицирует его как startup_timeout.
          if (r['s'] == 'open') event['outcome'] = 'abandoned_unknown';
          _records.add({'s': 'done', 'e': event, 'rev': ++_revCounter});
        }
      }
      _consolidateDuplicates();
    } catch (_) {
      _records.clear();
    }
    _trim();
    await _persist();
  }

  static bool _isFinalRecord(Map<String, Object?> r) =>
      r['s'] == 'done' && (r['e'] as Map)['outcome'] != 'abandoned_unknown';

  /// Консолидирует записи с одинаковым `attempt_id` с приоритетом финала (AC-33).
  void _consolidateDuplicates() {
    final byId = <String, int>{};
    final out = <Map<String, Object?>>[];
    for (final r in _records) {
      final e = r['e'];
      final id = e is Map ? e['attempt_id'] : null;
      if (id is! String) {
        out.add(r);
        continue;
      }
      final prevIdx = byId[id];
      if (prevIdx == null) {
        byId[id] = out.length;
        out.add(r);
        continue;
      }
      final prev = out[prevIdx];
      final prevFinal = _isFinalRecord(prev);
      final currFinal = _isFinalRecord(r);
      if (currFinal && !prevFinal) {
        out[prevIdx] = r;
      } else if (!prevFinal && !currFinal) {
        // Обновление open-записи (например, фиксация startup_sla_breached на 20-й с).
        out[prevIdx] = r;
      }
    }
    _records
      ..clear()
      ..addAll(out);
  }

  @override
  void opened(Map<String, Object> event) => unawaited(
    _mutate(() {
      final id = event['attempt_id'];
      // Не перезатираем уже завершённый финал открытой записью (AC-33).
      final existingIdx = _records.indexWhere((r) => _id(r) == id);
      if (existingIdx >= 0) {
        if (_isFinalRecord(_records[existingIdx])) return;
        _records[existingIdx] = {
          's': 'open',
          'e': event,
          'rev': ++_revCounter,
        };
      } else {
        _records.add({'s': 'open', 'e': event, 'rev': ++_revCounter});
      }
    }),
  );

  @override
  void finished(Map<String, Object> event) => unawaited(
    _mutate(() {
      final id = event['attempt_id'];
      final incomingFinal = event['outcome'] != 'abandoned_unknown';
      final existingIdx = _records.indexWhere((r) => _id(r) == id);
      // P1-5: поздний abandoned_unknown не может перезаписать уже зафиксированный финал.
      if (existingIdx >= 0 &&
          !incomingFinal &&
          _isFinalRecord(_records[existingIdx])) {
        return;
      }
      _records.removeWhere((r) => _id(r) == id);
      _records.add({'s': 'done', 'e': event, 'rev': ++_revCounter});
    }),
  );

  @override
  void dropped(String attemptId) => unawaited(
    _mutate(() => _records.removeWhere((r) => _id(r) == attemptId)),
  );

  static Object? _id(Map<String, Object?> r) => (r['e'] as Map)['attempt_id'];

  Future<void> _mutate(void Function() change) => _localSerial(() async {
    await _loadNow();
    change();
    _consolidateDuplicates();
    _trim();
    await _persist();
  });

  void _trim() {
    while (_records.length > maxRecords) {
      _records.removeAt(0);
      _droppedEventsCount++;
    }
    while (_records.isNotEmpty &&
        utf8.encode(_encode()).length > maxBytes) {
      _records.removeAt(0);
      _droppedEventsCount++;
    }
  }

  String _encode() => jsonEncode({
    'version': 1,
    if (_droppedEventsCount > 0) 'dropped': _droppedEventsCount,
    'records': [
      for (final r in _records) {'s': r['s'], 'e': r['e']},
    ],
  });

  Future<void> _persist() async {
    try {
      await store.write(_encode());
    } catch (e) {
      Logs().w('MediaQoeOutbox persist failed: $e');
    }
  }

  static int _utf8EnvelopeSize(
    Map<String, Object> client,
    List<Map<String, Object?>> events,
  ) =>
      utf8
          .encode(jsonEncode({'schema': 1, 'client': client, 'events': events}))
          .length +
      _metaOverheadBytes;

  /// Ступенчатая деградация слишком большой одиночной записи: Tier 3 → Tier 2 → Tier 1.
  static Map<String, Object?> _degradeSingleEvent(
    Map<String, Object> client,
    Map<String, Object?> raw,
  ) {
    final copy = Map<String, Object?>.from(raw);
    if (_utf8EnvelopeSize(client, [copy]) <= batchBytes) return copy;
    if (copy.containsKey('flight')) {
      copy.remove('flight');
      copy['payload_trimmed'] = true;
      if (_utf8EnvelopeSize(client, [copy]) <= batchBytes) return copy;
    }
    var removedTier2 = false;
    for (final k in _tier2Keys) {
      if (copy.remove(k) != null) removedTier2 = true;
    }
    if (removedTier2) copy['payload_trimmed'] = true;
    return copy;
  }

  void _applyBackoff() {
    _backoffMs = _backoffMs == 0
        ? minBackoffMs
        : (_backoffMs * 2).clamp(minBackoffMs, maxBackoffMs);
    _notBefore = _now() + _backoffMs;
  }

  /// Совместимая обёртка для тестов и простых вызывающих.
  Future<int> drain(
    Map<String, Object> client,
    MediaQoeSend send, {
    bool Function()? canSend,
  }) => drainDetailed(
    client,
    (c, events) async => MediaQoeSendResult.legacy(await send(c, events)),
    canSend: canSend,
    enforceSingleEventByteCeiling: false,
  );

  /// Отправить накопленное с машинно-читаемой обработкой `400`/`413` (AC-09, AC-18, AC-25, AC-34).
  /// P1-4: сетевой `send()` выполняется ВНЕ `_localSerial`, чтобы локальная запись
  /// нарушения SLA (`opened` / `finished`) не ждала 15-секундный HTTP-таймаут.
  Future<int> drainDetailed(
    Map<String, Object> client,
    MediaQoeSendDetailed send, {
    bool Function()? canSend,
    bool enforceSingleEventByteCeiling = true,
  }) => _drainSerial(() async {
    await _localSerial(() async {
      await _loadNow();
      _consolidateDuplicates();
    });
    var accepted = 0;
    var requests = 0;
    // Рабочий срез attempt_id для деления при 413 `payload_size`.
    List<Object?>? overrideIds;

    while (!disabled &&
        _now() >= _notBefore &&
        requests < maxRequestsPerDrain &&
        (canSend?.call() ?? true)) {
      // 1. Быстро под локальной блокировкой выбираем батч и фиксируем ревизии.
      final prepared = await _localSerial(() async {
        _consolidateDuplicates();
        final List<Map<String, Object?>> batch;
        if (overrideIds != null) {
          final wanted = overrideIds!.toSet();
          batch = _records
              .where((r) => r['s'] == 'done' && wanted.contains(_id(r)))
              .toList();
          overrideIds = null;
        } else {
          batch = _nextBatch(client);
        }
        if (batch.isEmpty) return null;

        final payloadEvents = batch
            .map((r) => Map<String, Object?>.from(r['e'] as Map))
            .toList();
        if (payloadEvents.length == 1) {
          final degraded = _degradeSingleEvent(client, payloadEvents[0]);
          // P2-4: гарантированный потолок фактического конверта ≤ 30 КБ после деградации Tier 3→2→1.
          if (enforceSingleEventByteCeiling &&
              _utf8EnvelopeSize(client, [degraded]) > batchBytes) {
            final badId = _id(batch[0]);
            _records.removeWhere((r) => _id(r) == badId);
            _droppedEventsCount++;
            await _persist();
            return (
              skip: true,
              items: const <(Object?, Object?)>[],
              payload: const <Map<String, Object?>>[],
            );
          }
          payloadEvents[0] = degraded;
          batch[0]['e'] = degraded;
        }
        final items = [for (final r in batch) (_id(r), r['rev'])];
        return (skip: false, items: items, payload: payloadEvents);
      });

      if (prepared == null) break;
      if (prepared.skip) continue;

      // 2. Сетевой запрос ВНЕ локальной очереди (не блокирует запись SLA на диск!).
      requests++;
      MediaQoeSendResult res;
      try {
        res = await send(client, prepared.payload);
      } catch (_) {
        res = const MediaQoeSendResult(-1);
      }

      // 3. Атомарно применяем результат к тем же ревизиям под локальной блокировкой.
      final shouldStop = await _localSerial(() async {
        final items = prepared.items;

        void removeByIndexes(Iterable<int> indexes) {
          for (final i in indexes) {
            final (id, rev) = items[i];
            _records.removeWhere((r) => _id(r) == id && r['rev'] == rev);
          }
        }

        if (res.status == 200) {
          removeByIndexes(Iterable<int>.generate(items.length));
          accepted += items.length;
          _backoffMs = 0;
          await _persist();
          return false;
        }

        if (res.status == 401 || res.status == 403 || res.status == 404) {
          _disabledUntil = _now() + disabledForMs;
          return true;
        }

        if (res.status == 400) {
          // Legacy-обёртка drain() (без JSON-тела) при одиночной записи.
          if (res.isLegacy) {
            if (items.length == 1) {
              removeByIndexes(const [0]);
              _droppedEventsCount++;
              await _persist();
              return false;
            }
            _applyBackoff();
            return true;
          }
          // P1-2: битый/неполный ответ или scope=envelope → сохраняем очередь и backoff.
          if (res.malformed || res.scope == 'envelope' || res.scope == null) {
            _applyBackoff();
            return true;
          }
          if (res.scope == 'event') {
            final allValid =
                res.badIndices.isNotEmpty &&
                res.badIndices.every((i) => i >= 0 && i < items.length) &&
                res.badIndices.toSet().length == res.badIndices.length;
            if (!allValid) {
              // Повреждённые/выходящие за границы индексы → ничего не удаляем!
              _applyBackoff();
              return true;
            }
            removeByIndexes(res.badIndices);
            _droppedEventsCount += res.badIndices.length;
            await _persist();
            return false;
          }
          _applyBackoff();
          return true;
        }

        if (res.status == 413) {
          // P1-2: при 413 (не legacy) делим/удаляем СТРОГО только при валидном
          // `scope == 'payload_size'` без повреждённых полей (при `event`/`envelope`/
          // `malformed` сохраняем очередь и применяем backoff).
          if (!res.isLegacy && (res.malformed || res.scope != 'payload_size')) {
            _applyBackoff();
            return true;
          }
          if (items.length > 1) {
            overrideIds = items
                .sublist(0, items.length ~/ 2)
                .map((e) => e.$1)
                .toList();
            return false;
          }
          removeByIndexes(const [0]);
          _droppedEventsCount++;
          await _persist();
          return false;
        }

        _applyBackoff();
        return true;
      });
      if (shouldStop) break;
    }
    return accepted;
  });

  List<Map<String, Object?>> _nextBatch(Map<String, Object> client) {
    final batch = <Map<String, Object?>>[];
    final baseOverhead =
        utf8
            .encode(jsonEncode({'schema': 1, 'client': client, 'events': []}))
            .length +
        _metaOverheadBytes;
    var size = baseOverhead;
    for (final r in _records) {
      if (r['s'] != 'done') continue;
      final evBytes = utf8.encode(jsonEncode(r['e'])).length + 1;
      if (batch.length >= batchEvents || size + evBytes > batchBytes) {
        if (batch.isEmpty) batch.add(r);
        break;
      }
      batch.add(r);
      size += evBytes;
    }
    return batch;
  }
}

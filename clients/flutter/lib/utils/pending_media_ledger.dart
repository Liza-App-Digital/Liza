import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import 'package:matrix/matrix.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/utils/pending_outbox_store.dart';

/// Состояние записи в журнале исходящих отправок (LABA-3373).
enum PendingSendState { sending, awaitingConfirmation }

/// Незавершённые отправки (медиа, голосовые, текст) и устойчивые отметки
/// отмены на диске: переживают перезапуск приложения (LABA-3373).
///
/// Журнал хранит метаданные (`roomId`, `clientName`, `deviceId`, `kind`,
/// thread/reply, `uploadedMxc`, `startedMs`, `autoAttempts`) и персистентные
/// tombstones отмены (`canceledPrefsKey`), чтобы:
/// 1. Отменённое пользователем сообщение никогда не воскресало после
///    перезапуска или позднего завершения SDK.
/// 2. Авто-повтор с тем же `txid` соблюдал окно идемпотентности Synapse
///    (24 часа и совпадение `deviceId`).
/// 3. У разных аккаунтов в мультиаккаунте очереди не пересекались.
class PendingMediaLedger {
  PendingMediaLedger._();

  static final PendingMediaLedger instance = PendingMediaLedger._();

  static const prefsKey = 'liza.pending_media.v1';
  static const canceledPrefsKey = 'liza.canceled_sends.v1';

  /// Авто-досылов на одно сообщение за всё время; дальше только ручной ↻.
  static const maxAutoAttempts = 3;

  /// Старше — не досылаем сами (совпадает с окном дедупликации `txn_id`
  /// в Synapse `events_worker.py` — 24 часа).
  static const autoWindow = Duration(hours: 24);

  /// Столько держим запись для ручного ↻ и tombstone отмены.
  static const retention = Duration(days: 7);

  static const maxEntries = 100;
  static const maxCanceledEntries = 200;

  final Map<String, _Entry> _entries = {};
  final Map<String, int> _canceled = {};
  SharedPreferences? _prefs;
  bool _loaded = false;
  Future<void>? _loading;

  /// Журнал при загрузке был не пуст: есть что досылать с прошлого запуска.
  bool hadEntriesAtLoad = false;

  bool get loaded => _loaded;

  Future<void> load({SharedPreferences? prefs, DateTime? now}) =>
      _loading ??= _load(prefs, now);

  Future<void> _load(SharedPreferences? prefs, DateTime? now) async {
    var loadSucceeded = false;
    try {
      _prefs = prefs ?? await SharedPreferences.getInstance();
      final raw = _prefs!.getString(prefsKey);
      if (raw != null) {
        final map = jsonDecode(raw) as Map<String, dynamic>;
        for (final e in map.entries) {
          final entry = _Entry.fromJson(e.value);
          if (entry != null) _entries[e.key] = entry;
        }
      }
      final rawCanceled = _prefs!.getString(canceledPrefsKey);
      if (rawCanceled != null) {
        final map = jsonDecode(rawCanceled) as Map<String, dynamic>;
        for (final e in map.entries) {
          if (e.value is int) _canceled[e.key] = e.value as int;
        }
      }
      loadSucceeded = true;
    } catch (e) {
      Logs().w('[pending-media] журнал не прочитан: ${e.runtimeType}');
    }
    if (!loadSucceeded) {
      // LABA-3373 NEW-P0-1: при ошибке чтения SharedPreferences/JSON НЕ
      // перезаписываем журнал, НЕ запускаем очистку outbox и разрешаем
      // повторную загрузку позже.
      _loading = null;
      return;
    }
    _loaded = true;
    // Убираем отменённые записи, если вдруг остались после сбоя.
    for (final txid in _canceled.keys) {
      _entries.remove(txid);
    }
    _prune(now ?? DateTime.now());
    hadEntriesAtLoad = _entries.isNotEmpty;
    unawaited(
      PendingOutboxStore.instance.pruneOlderThan(
        retention,
        now: now,
        keepTxids: _entries.keys.toSet(),
        isActiveKey: (safeKey) => _entries.keys.any(
          (txid) => PendingOutboxStore.safeKeyFor(txid) == safeKey,
        ),
      ),
    );
  }

  /// Отправка началась: регистрируем обязательство дослать под этим `txid`.
  void track(
    String roomId,
    String txid, {
    String? clientName,
    String? deviceId,
    String kind = 'media',
    String? threadRootEventId,
    String? threadLastEventId,
    String? inReplyToId,
    DateTime? now,
  }) {
    if (_canceled.containsKey(txid)) return;
    final existing = _entries[txid];
    _entries[txid] = _Entry(
      roomId: roomId,
      startedMs:
          existing?.startedMs ?? (now ?? DateTime.now()).millisecondsSinceEpoch,
      autoAttempts: existing?.autoAttempts ?? 0,
      clientName: clientName ?? existing?.clientName,
      deviceId: deviceId ?? existing?.deviceId,
      kind: kind,
      threadRootEventId: threadRootEventId ?? existing?.threadRootEventId,
      threadLastEventId: threadLastEventId ?? existing?.threadLastEventId,
      inReplyToId: inReplyToId ?? existing?.inReplyToId,
      uploadedMxc: existing?.uploadedMxc,
      state: existing?.state ?? PendingSendState.sending,
    );
    _prune(now ?? DateTime.now());
  }

  /// Зафиксировать уже залитый MXC URL (если upload прошёл, а PUT /send упал).
  void recordUploadedMxc(String txid, String mxcUrl) {
    final existing = _entries[txid];
    if (existing == null || _canceled.containsKey(txid)) return;
    _entries[txid] = existing.copyWith(
      uploadedMxc: mxcUrl,
      state: PendingSendState.awaitingConfirmation,
    );
    _persist();
  }

  String? uploadedMxc(String txid) => _entries[txid]?.uploadedMxc;

  PendingSendState? stateFor(String txid) => _entries[txid]?.state;

  int? startedMsFor(String txid) => _entries[txid]?.startedMs;

  String? threadRootFor(String txid) => _entries[txid]?.threadRootEventId;

  String? threadLastFor(String txid) => _entries[txid]?.threadLastEventId;

  String? inReplyToFor(String txid) => _entries[txid]?.inReplyToId;

  String? deviceIdFor(String txid) => _entries[txid]?.deviceId;

  String? clientNameFor(String txid) => _entries[txid]?.clientName;

  /// Доставлено — досылать нечего.
  void forget(String txid) {
    if (_entries.remove(txid) != null) _persist();
  }

  /// Пользователь явно отменил отправку: персистентный tombstone (LABA-3373
  /// P0-4 / P0-7), гарантирует невоскрешение после перезапуска и поздних
  /// callback-ов.
  void markCanceled(String txid, {DateTime? now}) {
    _entries.remove(txid);
    _canceled[txid] = (now ?? DateTime.now()).millisecondsSinceEpoch;
    unawaited(PendingOutboxStore.instance.delete(txid));
    _prune(now ?? DateTime.now());
  }

  /// Долговечная ожидаемая запись tombstone отмены ДО остановки исполнителей
  /// (LABA-3373 P0-4): проверяет фактический успех записи и делает 1 повтор.
  Future<bool> markCanceledAsync(String txid, {DateTime? now}) async {
    if (!_loaded) await load(now: now);
    _entries.remove(txid);
    _canceled[txid] = (now ?? DateTime.now()).millisecondsSinceEpoch;
    _pruneInMemory(now ?? DateTime.now());
    var saved = await _persistAsync();
    if (!saved) {
      saved = await _persistAsync();
    }
    unawaited(PendingOutboxStore.instance.delete(txid));
    return saved;
  }

  /// Очистить все записи и дисковые файлы outbox конкретного аккаунта
  /// (например при выходе из аккаунта — LABA-3373 P1-4).
  Future<void> clearForClient(String clientName) async {
    final removed = <String>[];
    _entries.removeWhere((txid, entry) {
      if (entry.clientName == clientName) {
        removed.add(txid);
        return true;
      }
      return false;
    });
    if (removed.isNotEmpty) {
      await _persistAsync();
      await PendingOutboxStore.instance.deleteAll(removed);
    }
  }

  bool isCanceled(String txid) => _canceled.containsKey(txid);

  /// Байты медиа/голосового могут лежать в локальном хранилище (на Web
  /// дискового кэша нет; текстовые сообщения `kind == 'text'` файлом не
  /// восстанавливаются — LABA-3373 NEW-P1-1).
  bool isRestorable(String txid) {
    if (kIsWeb || _canceled.containsKey(txid)) return false;
    final entry = _entries[txid];
    return entry != null && entry.roomId.isNotEmpty && entry.kind != 'text';
  }

  Iterable<String> txidsForRoom(String roomId, {String? clientName}) => _entries
      .entries
      .where((e) {
        if (e.value.roomId != roomId) return false;
        if (_canceled.containsKey(e.key)) return false;
        if (clientName != null &&
            e.value.clientName != null &&
            e.value.clientName != clientName) {
          return false;
        }
        return true;
      })
      .map((e) => e.key)
      .toList();

  int autoAttempts(String txid) => _entries[txid]?.autoAttempts ?? 0;

  /// Можно ли ещё досылать сами: кап попыток, не отменено, совпадение
  /// `deviceId` (LABA-3373 P1-3) и неизменяемое окно давности (24 ч — окно
  /// серверной дедупликации `txn_id` в Synapse).
  bool autoBudgetLeft(
    String txid,
    DateTime sentAt, {
    String? deviceId,
    DateTime? now,
  }) {
    if (_canceled.containsKey(txid)) return false;
    final entry = _entries[txid];
    final recordedDevice = entry?.deviceId;
    if (recordedDevice != null && recordedDevice.isNotEmpty) {
      if (deviceId == null || deviceId.isEmpty || recordedDevice != deviceId) {
        return false;
      }
    }
    if (autoAttempts(txid) >= maxAutoAttempts) return false;
    final effectiveNow = now ?? DateTime.now();
    // Используем неизменяемый startedMs первой отправки (если есть в журнале),
    // чтобы пересоздание local echo SDK с новой датой не продлевало окно 24ч.
    final firstSentAt = entry == null
        ? sentAt
        : DateTime.fromMillisecondsSinceEpoch(entry.startedMs).isBefore(sentAt)
        ? DateTime.fromMillisecondsSinceEpoch(entry.startedMs)
        : sentAt;
    return effectiveNow.difference(firstSentAt) <= autoWindow;
  }

  void countAutoAttempt(String txid, {DateTime? now}) {
    if (_canceled.containsKey(txid)) return;
    final existing = _entries[txid];
    _entries[txid] = _Entry(
      roomId: existing?.roomId ?? '',
      startedMs:
          existing?.startedMs ?? (now ?? DateTime.now()).millisecondsSinceEpoch,
      autoAttempts: (existing?.autoAttempts ?? 0) + 1,
      clientName: existing?.clientName,
      deviceId: existing?.deviceId,
      kind: existing?.kind ?? 'media',
      threadRootEventId: existing?.threadRootEventId,
      threadLastEventId: existing?.threadLastEventId,
      inReplyToId: existing?.inReplyToId,
      uploadedMxc: existing?.uploadedMxc,
      state: existing?.state ?? PendingSendState.sending,
    );
    _persist();
  }

  void _prune(DateTime now) {
    _pruneInMemory(now);
    _persist();
  }

  void _pruneInMemory(DateTime now) {
    final cutoff = now.subtract(retention).millisecondsSinceEpoch;
    final evicted = <String>[];
    _entries.removeWhere((txid, e) {
      if (e.startedMs < cutoff) {
        evicted.add(txid);
        return true;
      }
      return false;
    });
    if (_entries.length > maxEntries) {
      final sorted = _entries.entries.toList()
        ..sort((a, b) => a.value.startedMs.compareTo(b.value.startedMs));
      for (final e in sorted.take(_entries.length - maxEntries)) {
        _entries.remove(e.key);
        evicted.add(e.key);
      }
    }
    if (evicted.isNotEmpty) {
      unawaited(PendingOutboxStore.instance.deleteAll(evicted));
    }
    _canceled.removeWhere((_, ts) => ts < cutoff);
    if (_canceled.length > maxCanceledEntries) {
      final sorted = _canceled.entries.toList()
        ..sort((a, b) => a.value.compareTo(b.value));
      for (final e in sorted.take(_canceled.length - maxCanceledEntries)) {
        _canceled.remove(e.key);
      }
    }
  }

  void _persist() {
    unawaited(_persistAsync());
  }

  Future<bool>? _persistInFlight;

  Future<bool> _persistAsync() {
    final prefs = _prefs;
    if (prefs == null) return Future<bool>.value(false);
    final entriesSnapshot = jsonEncode({
      for (final e in _entries.entries) e.key: e.value.toJson(),
    });
    final canceledSnapshot = jsonEncode(_canceled);
    Future<bool> writeBoth() async {
      try {
        final results = await Future.wait([
          prefs.setString(canceledPrefsKey, canceledSnapshot),
          prefs.setString(prefsKey, entriesSnapshot),
        ]);
        final ok = results.every((r) => r);
        if (!ok) {
          Logs().w('[pending-media] SharedPreferences вернул false при записи');
        }
        return ok;
      } catch (e) {
        Logs().w('[pending-media] журнал не записан: ${e.runtimeType}');
        return false;
      }
    }

    final prev = _persistInFlight;
    final next = prev == null ? writeBoth() : prev.then((_) => writeBoth());
    _persistInFlight = next;
    unawaited(
      next.whenComplete(() {
        if (identical(_persistInFlight, next)) _persistInFlight = null;
      }),
    );
    return next;
  }

  @visibleForTesting
  void resetForTest() {
    _entries.clear();
    _canceled.clear();
    _prefs = null;
    _loaded = false;
    _loading = null;
    _persistInFlight = null;
    hadEntriesAtLoad = false;
  }
}

class _Entry {
  const _Entry({
    required this.roomId,
    required this.startedMs,
    required this.autoAttempts,
    this.clientName,
    this.deviceId,
    this.kind = 'media',
    this.threadRootEventId,
    this.threadLastEventId,
    this.inReplyToId,
    this.uploadedMxc,
    this.state = PendingSendState.sending,
  });

  final String roomId;
  final int startedMs;
  final int autoAttempts;
  final String? clientName;
  final String? deviceId;
  final String kind;
  final String? threadRootEventId;
  final String? threadLastEventId;
  final String? inReplyToId;
  final String? uploadedMxc;
  final PendingSendState state;

  _Entry copyWith({String? uploadedMxc, PendingSendState? state}) => _Entry(
    roomId: roomId,
    startedMs: startedMs,
    autoAttempts: autoAttempts,
    clientName: clientName,
    deviceId: deviceId,
    kind: kind,
    threadRootEventId: threadRootEventId,
    threadLastEventId: threadLastEventId,
    inReplyToId: inReplyToId,
    uploadedMxc: uploadedMxc ?? this.uploadedMxc,
    state: state ?? this.state,
  );

  static _Entry? fromJson(Object? json) {
    if (json is! Map) return null;
    final r = json['r'], t = json['t'], a = json['a'];
    if (r is! String || t is! int || a is! int) return null;
    return _Entry(
      roomId: r,
      startedMs: t,
      autoAttempts: a,
      clientName: json['c'] is String ? json['c'] as String : null,
      deviceId: json['d'] is String ? json['d'] as String : null,
      kind: json['k'] is String ? json['k'] as String : 'media',
      threadRootEventId: json['tr'] is String ? json['tr'] as String : null,
      threadLastEventId: json['tl'] is String ? json['tl'] as String : null,
      inReplyToId: json['re'] is String ? json['re'] as String : null,
      uploadedMxc: json['u'] is String ? json['u'] as String : null,
      state: json['s'] == 'awaitingConfirmation'
          ? PendingSendState.awaitingConfirmation
          : PendingSendState.sending,
    );
  }

  Map<String, Object> toJson() => {
    'r': roomId,
    't': startedMs,
    'a': autoAttempts,
    if (clientName != null) 'c': clientName!,
    if (deviceId != null) 'd': deviceId!,
    if (kind != 'media') 'k': kind,
    if (threadRootEventId != null) 'tr': threadRootEventId!,
    if (threadLastEventId != null) 'tl': threadLastEventId!,
    if (inReplyToId != null) 're': inReplyToId!,
    if (uploadedMxc != null) 'u': uploadedMxc!,
    if (state != PendingSendState.sending) 's': state.name,
  };
}

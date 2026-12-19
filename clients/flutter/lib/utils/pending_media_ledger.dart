import 'dart:convert';

import 'package:flutter/foundation.dart';

import 'package:matrix/matrix.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Незавершённые отправки медиа на диске: переживают перезапуск приложения.
///
/// Байты упавшей заливки SDK хранит в файловом кэше (`cache://file/<txid>`,
/// native), но приложение решало «есть ли что досылать» только по памяти
/// (`room.pendingSendFiles`). После перезапуска память пуста: голосовое
/// становилось «файл недоступен», а авто-досыл его не видел (17.12, голосовое
/// 42 с Новокшонова перезапуском в 22:13 потеряно, байты остались на диске).
///
/// Журнал держит txid, комнату, время и число авто-попыток. Байты он не
/// хранит и при старте не читает — их поднимает `resendPendingFile` в момент
/// повтора (видео на сотни МБ не грузится в память на старте). Счётчик
/// авто-попыток персистентный: перезапуск не обнуляет кап (шторм досыла).
class PendingMediaLedger {
  PendingMediaLedger._();

  static final PendingMediaLedger instance = PendingMediaLedger._();

  static const prefsKey = 'liza.pending_media.v1';

  /// Авто-досылов на одно сообщение за всё время; дальше только ручной ↻.
  static const maxAutoAttempts = 3;

  /// Старше — не досылаем сами: человек мог уже переслать иначе.
  static const autoWindow = Duration(hours: 24);

  /// Столько держим запись для ручного ↻ (кэш SDK живёт 30 дней).
  static const retention = Duration(days: 7);

  static const maxEntries = 100;

  final Map<String, _Entry> _entries = {};
  SharedPreferences? _prefs;
  bool _loaded = false;
  Future<void>? _loading;

  /// Журнал при загрузке был не пуст: есть что досылать с прошлого запуска.
  bool hadEntriesAtLoad = false;

  bool get loaded => _loaded;

  Future<void> load({SharedPreferences? prefs, DateTime? now}) =>
      _loading ??= _load(prefs, now);

  Future<void> _load(SharedPreferences? prefs, DateTime? now) async {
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
    } catch (e) {
      Logs().w('[pending-media] журнал не прочитан: ${e.runtimeType}');
    }
    _loaded = true;
    _prune(now ?? DateTime.now());
    hadEntriesAtLoad = _entries.isNotEmpty;
  }

  /// Отправка медиа началась: байты в кэше SDK под этим txid.
  void track(String roomId, String txid, {DateTime? now}) {
    final existing = _entries[txid];
    _entries[txid] = _Entry(
      roomId: roomId,
      startedMs:
          existing?.startedMs ?? (now ?? DateTime.now()).millisecondsSinceEpoch,
      autoAttempts: existing?.autoAttempts ?? 0,
    );
    _prune(now ?? DateTime.now());
  }

  /// Доставлено или отменено — досылать нечего.
  void forget(String txid) {
    if (_entries.remove(txid) != null) _persist();
  }

  /// Байты могут лежать в кэше SDK (на Web кэша нет).
  bool isRestorable(String txid) =>
      !kIsWeb && (_entries[txid]?.roomId.isNotEmpty ?? false);

  Iterable<String> txidsForRoom(String roomId) => _entries.entries
      .where((e) => e.value.roomId == roomId)
      .map((e) => e.key)
      .toList();

  int autoAttempts(String txid) => _entries[txid]?.autoAttempts ?? 0;

  /// Можно ли ещё досылать сами: кап попыток и окно давности.
  bool autoBudgetLeft(String txid, DateTime sentAt, {DateTime? now}) {
    if (autoAttempts(txid) >= maxAutoAttempts) return false;
    return (now ?? DateTime.now()).difference(sentAt) <= autoWindow;
  }

  void countAutoAttempt(String txid, {DateTime? now}) {
    final existing = _entries[txid];
    _entries[txid] = _Entry(
      roomId: existing?.roomId ?? '',
      startedMs:
          existing?.startedMs ?? (now ?? DateTime.now()).millisecondsSinceEpoch,
      autoAttempts: (existing?.autoAttempts ?? 0) + 1,
    );
    _persist();
  }

  void _prune(DateTime now) {
    final cutoff = now.subtract(retention).millisecondsSinceEpoch;
    _entries.removeWhere((_, e) => e.startedMs < cutoff);
    if (_entries.length > maxEntries) {
      final sorted = _entries.entries.toList()
        ..sort((a, b) => a.value.startedMs.compareTo(b.value.startedMs));
      for (final e in sorted.take(_entries.length - maxEntries)) {
        _entries.remove(e.key);
      }
    }
    _persist();
  }

  void _persist() {
    final prefs = _prefs;
    if (prefs == null) return;
    prefs
        .setString(
          prefsKey,
          jsonEncode({
            for (final e in _entries.entries) e.key: e.value.toJson(),
          }),
        )
        .catchError((Object e) {
          Logs().w('[pending-media] журнал не записан: ${e.runtimeType}');
          return false;
        });
  }

  @visibleForTesting
  void resetForTest() {
    _entries.clear();
    _prefs = null;
    _loaded = false;
    _loading = null;
    hadEntriesAtLoad = false;
  }
}

class _Entry {
  const _Entry({
    required this.roomId,
    required this.startedMs,
    required this.autoAttempts,
  });

  final String roomId;
  final int startedMs;
  final int autoAttempts;

  static _Entry? fromJson(Object? json) {
    if (json is! Map) return null;
    final r = json['r'], t = json['t'], a = json['a'];
    if (r is! String || t is! int || a is! int) return null;
    return _Entry(roomId: r, startedMs: t, autoAttempts: a);
  }

  Map<String, Object> toJson() => {
    'r': roomId,
    't': startedMs,
    'a': autoAttempts,
  };
}

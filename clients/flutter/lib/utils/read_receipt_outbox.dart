import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:matrix/matrix.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/config/setting_keys.dart';
import 'package:liza/utils/journey.dart';

/// Сетевой сбой, после которого квитанцию имеет смысл повторить.
bool isTransientReadMarkerError(Object e) {
  final status = e is MatrixException ? e.response?.statusCode : null;
  return e is TimeoutException ||
      e is IOException ||
      e is http.ClientException ||
      // matrix 4.1 сохраняет MatrixException только для 4xx; 5xx превращает в
      // это исключение без statusCode (Api fallback).
      (e is Exception && e.toString() == 'Exception: http error response') ||
      (e is MatrixException &&
          (status == 429 ||
              (status != null && status >= 500) ||
              e.errcode == 'M_LIMIT_EXCEEDED'));
}

/// Класс сбоя для поля `err` журнала — подмножество закрытого перечисления
/// сервера «Эталона» (`etalon_protocol.py`, kind `read_receipt`).
String _errClass(Object e) {
  final status = e is MatrixException ? e.response?.statusCode : null;
  if (status != null && status >= 400) {
    return status >= 500 ? 'http5xx' : 'http4xx';
  }
  if (e is Exception && e.toString() == 'Exception: http error response') {
    return 'http5xx';
  }
  final text = e.toString().toLowerCase();
  if (e is TimeoutException || text.contains('timed out')) return 'timeout';
  if (e is HandshakeException || e is TlsException) return 'tls';
  if (text.contains('failed host lookup')) return 'dns';
  if (text.contains('connection refused')) return 'refused';
  if (e is IOException || e is http.ClientException) return 'closed';
  return 'other';
}

/// Квитанция вне экрана чата (действие уведомления, десктопное «прочитано»):
/// намерение на диск до запроса — сбой больше не теряет прочтение молча,
/// досылает outbox на следующем sync, в том числе после перезапуска.
Future<void> sendReadMarkerViaOutbox(
  Room room,
  String eventId, {
  required ReadReceiptWriter writer,
}) async {
  final public = AppSettings.sendPublicReadReceipts.value;
  final outbox = ReadReceiptOutbox.instance;
  outbox.intend(room, eventId, public: public, writer: writer, owned: true);
  // Ручная пометка «непрочитанное» — часть того же прочтения: кнопка
  // уведомления без этого оставляла точку (LABA-3230). Сбой сети не должен
  // мешать самой квитанции, поэтому best-effort.
  if (room.markedUnread) {
    try {
      await room.markUnread(false).timeout(const Duration(seconds: 10));
    } catch (e) {
      Logs().w('[read-marker] markUnread(false) failed room=${room.id}', e);
    }
  }
  try {
    await room
        .setReadMarker(eventId, mRead: eventId, public: public)
        .timeout(const Duration(seconds: 30));
    outbox.acked(room, eventId);
  } catch (e) {
    outbox.failed(room, eventId, e);
    outbox.release(room, dueNow: true);
    rethrow;
  } finally {
    // Фоновый изолят может завершиться сразу после действия.
    await outbox.settle(room.client);
  }
}

/// Кто записал намерение прочитать (`writer` в Эталоне `read_receipt`).
enum ReadReceiptWriter { chat, notifAction, desktopSeen }

/// Хранилище записей outbox; в тестах — память.
abstract class ReadReceiptOutboxStore {
  Future<String?> read(String key);
  Future<void> write(String key, String? value);
}

class _PrefsStore implements ReadReceiptOutboxStore {
  @override
  Future<String?> read(String key) async {
    final prefs = await SharedPreferences.getInstance();
    // Фоновый изолят (действие уведомления) мог дописать запись.
    await prefs.reload();
    return prefs.getString(key);
  }

  @override
  Future<void> write(String key, String? value) async {
    final prefs = await SharedPreferences.getInstance();
    if (value == null) {
      await prefs.remove(key);
    } else {
      await prefs.setString(key, value);
    }
  }
}

/// Намерение «прочитал до этого события», которое доживает до сервера
/// (спека 2026-12-11-read-receipt-convergent-outbox-design).
///
/// Раньше квитанция держалась в памяти экрана чата и очереди упавших: смерть
/// процесса (iOS выгружает свёрнутое приложение), действие уведомления без
/// повтора и HTTP 200 без квитанции в sync теряли прочтение — точка висела до
/// следующего визита (UNREAD-DOT, кластер LABA-2632…3224). Здесь запись лежит
/// на диске и снимается только когда сервер сошёлся: своя квитанция на этом
/// или последнем событии, либо счётчики комнаты 0.
///
/// Outbox НИКОГДА не выбирает событие сам — шлёт только курсор, записанный
/// путём, который уже прошёл гейт «человек это видел» (LABA-2632). Поздняя
/// отправка безопасна: Synapse не двигает `m.read`/`m.fully_read` назад.
class ReadReceiptOutbox {
  ReadReceiptOutbox._();
  static final ReadReceiptOutbox instance = ReadReceiptOutbox._();

  static const maxAge = Duration(hours: 24);

  /// Дольше таймаута экрана чата (30 с): его собственный запрос не дублируем.
  static const pendingGrace = Duration(seconds: 35);

  /// Сколько ждать своей квитанции в sync после ACK, прежде чем дослать.
  static const ackGrace = Duration(seconds: 20);
  static const maxResends = 3;
  static const _keyPrefix = 'liza.read_outbox.v1.';

  ReadReceiptOutboxStore store = _PrefsStore();
  DateTime Function() now = DateTime.now;

  final Map<Client, _ClientQueue> _queues = {};

  _ClientQueue _queue(Client client) =>
      _queues.putIfAbsent(client, () => _ClientQueue(this, client));

  /// Поднять записи с диска (холодный старт) и подписаться на sync.
  Future<void> restore(Client client) => _queue(client).restore();

  /// Экран/уведомление собирается слать [eventId]. [owned] — экран чата сам
  /// повторяет запрос, outbox его не трогает, пока не [release].
  void intend(
    Room room,
    String eventId, {
    required bool public,
    ReadReceiptWriter writer = ReadReceiptWriter.chat,
    bool owned = false,
  }) {
    _guard(
      () => _queue(room.client).intend(room, eventId, public, writer, owned),
    );
  }

  /// HTTP 200 на [eventId]: ждём сходимости в sync.
  void acked(Room room, String eventId) =>
      _guard(() => _queues[room.client]?.acked(room.id, eventId));

  /// Запрос на [eventId] упал. Постоянная ошибка снимает запись.
  void failed(Room room, String eventId, Object error) =>
      _guard(() => _queues[room.client]?.failed(room.id, eventId, error));

  /// Экран больше не повторяет сам — досылает outbox на следующем sync.
  void release(Room room, {bool dueNow = false}) =>
      _guard(() => _queues[room.client]?.release(room.id, dueNow));

  /// Совместимость с прежним «усыновлением» упавшей квитанции.
  void adopt(Room room, String eventId, {required bool public}) {
    intend(room, eventId, public: public);
    release(room, dueNow: true);
  }

  /// Для датчика точки: есть ли несошедшееся намерение по комнате.
  bool hasOpen(Room room) => _queues[room.client]?.entries[room.id] != null;

  @visibleForTesting
  int pendingCount(Client client) =>
      _queues[client]?.entries.values
          .where((e) => e.state == 'pending')
          .length ??
      0;

  @visibleForTesting
  int openCount(Client client) => _queues[client]?.entries.length ?? 0;

  @visibleForTesting
  Future<void> flush(Client client) async => _queues[client]?.flush();

  /// Дождаться записи на диск.
  Future<void> settle(Client client) async => _queues[client]?._persisting;

  /// Смерть процесса: память пропадает, хранилище остаётся.
  @visibleForTesting
  void dropMemory() {
    for (final q in _queues.values) {
      q.dispose();
    }
    _queues.clear();
  }

  @visibleForTesting
  void reset() {
    for (final q in _queues.values) {
      q.dispose();
    }
    _queues.clear();
    store = _PrefsStore();
    now = DateTime.now;
  }

  static void _guard(void Function() f) {
    try {
      f();
    } catch (e, s) {
      Logs().w('[read-marker] outbox', e, s);
    }
  }
}

class _Entry {
  _Entry({
    required this.eventId,
    required this.public,
    required this.createdMs,
    required this.writer,
    this.resends = 0,
    this.state = 'pending',
    this.ackedMs,
    this.restored = false,
    this.owned = false,
  });

  final String eventId;
  final bool public;
  final int createdMs;
  final ReadReceiptWriter writer;
  int resends;

  /// pending — ещё не подтверждён HTTP; acked — 200 получен, ждём sync.
  String state;
  int? ackedMs;
  bool restored;
  bool owned;
  bool dueNow = false;
  String? err;

  Map<String, Object?> toJson() => {
    'e': eventId,
    'p': public,
    'c': createdMs,
    'w': writer.name,
    'a': resends,
    's': state,
    if (ackedMs != null) 'k': ackedMs,
  };

  static _Entry? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final e = raw['e'], c = raw['c'];
    if (e is! String || c is! int) return null;
    return _Entry(
      eventId: e,
      public: raw['p'] == true,
      createdMs: c,
      writer: ReadReceiptWriter.values.firstWhere(
        (w) => w.name == raw['w'],
        orElse: () => ReadReceiptWriter.chat,
      ),
      resends: raw['a'] is int ? raw['a'] as int : 0,
      state: raw['s'] == 'acked' ? 'acked' : 'pending',
      ackedMs: raw['k'] is int ? raw['k'] as int : null,
      restored: true,
    );
  }
}

class _ClientQueue {
  _ClientQueue(this.outbox, this.client) {
    // Удачный sync = сеть есть и пришли свежие квитанции/счётчики.
    _sync = client.onSync.stream.listen((_) => flush());
  }

  final ReadReceiptOutbox outbox;
  final Client client;
  final Map<String, _Entry> entries = {};
  StreamSubscription? _sync;
  Future<void>? _inFlight;
  Future<void>? _persisting;
  bool _restored = false;

  int get _nowMs => outbox.now().millisecondsSinceEpoch;

  String? get _key {
    final id = client.userID;
    return id == null ? null : '${ReadReceiptOutbox._keyPrefix}$id';
  }

  Future<void> restore() async {
    final key = _key;
    if (_restored || key == null) return;
    _restored = true;
    try {
      final raw = await outbox.store.read(key);
      if (raw == null) return;
      final map = jsonDecode(raw);
      if (map is! Map) return;
      for (final MapEntry(:key, :value) in map.entries) {
        final entry = _Entry.fromJson(value);
        // Запись в памяти новее диска.
        if (key is String && entry != null) {
          entries.putIfAbsent(key, () => entry);
        }
      }
      Logs().i('[read-marker] outbox restored ${entries.length}');
    } catch (e) {
      Logs().w('[read-marker] outbox restore failed', e);
    }
  }

  void intend(
    Room room,
    String eventId,
    bool public,
    ReadReceiptWriter writer,
    bool owned,
  ) {
    final old = entries[room.id];
    if (old != null && old.eventId == eventId) {
      old.owned = owned;
      return;
    }
    // Новое намерение вытесняет старое: сервер назад не двигает, старое
    // после нового ничего не значит.
    entries[room.id] = _Entry(
      eventId: eventId,
      public: public,
      createdMs: _nowMs,
      writer: writer,
      owned: owned,
    );
    _persist();
  }

  void acked(String roomId, String eventId) {
    final entry = entries[roomId];
    if (entry == null || entry.eventId != eventId) return;
    entry.state = 'acked';
    entry.ackedMs = _nowMs;
    entry.owned = false;
    _persist();
  }

  void failed(String roomId, String eventId, Object error) {
    final entry = entries[roomId];
    if (entry == null || entry.eventId != eventId) return;
    entry.err = _errClass(error);
    if (!isTransientReadMarkerError(error)) {
      _close(roomId, entry, 'failed_permanent');
    }
  }

  void release(String roomId, bool dueNow) {
    final entry = entries[roomId];
    if (entry == null) return;
    entry.owned = false;
    if (dueNow) entry.dueNow = true;
  }

  Future<void> flush() => _inFlight ??= _flush().whenComplete(() {
    _inFlight = null;
  });

  Future<void> _flush() async {
    await restore();
    for (final MapEntry(key: roomId, value: entry) in List.of(
      entries.entries,
    )) {
      if (!identical(entries[roomId], entry)) continue;
      final room = client.getRoomById(roomId);
      if (room == null || room.membership != Membership.join) {
        _close(roomId, entry, null);
        continue;
      }
      if (_converged(room, entry)) {
        _close(
          roomId,
          entry,
          entry.resends == 0 ? 'confirmed' : 'confirmed_resent',
        );
        continue;
      }
      final age = _nowMs - entry.createdMs;
      if (age > ReadReceiptOutbox.maxAge.inMilliseconds) {
        _close(roomId, entry, 'dropped_ttl');
        continue;
      }
      if (!_due(entry)) continue;
      if (entry.resends >= ReadReceiptOutbox.maxResends) {
        _close(roomId, entry, 'dropped_budget');
        continue;
      }
      entry.resends++;
      _persist();
      try {
        await room
            .setReadMarker(
              entry.eventId,
              mRead: entry.eventId,
              public: entry.public,
            )
            .timeout(const Duration(seconds: 30));
        if (!identical(entries[roomId], entry)) continue;
        entry.state = 'acked';
        entry.ackedMs = _nowMs;
        entry.dueNow = false;
        _persist();
        Logs().i('[read-marker] outbox sent room=$roomId n=${entry.resends}');
      } catch (e) {
        if (!identical(entries[roomId], entry)) continue;
        entry.err = _errClass(e);
        if (isTransientReadMarkerError(e)) {
          // Сеть всё ещё лежит — следующий sync, остальные комнаты не дёргаем.
          // Попытка не дошла до сервера, бюджет досылок не тратим.
          entry.resends--;
          _persist();
          Logs().w('[read-marker] outbox retry later room=$roomId', e);
          return;
        }
        Logs().w('[read-marker] outbox dropped room=$roomId', e);
        _close(roomId, entry, 'failed_permanent');
      }
    }
  }

  bool _due(_Entry entry) {
    if (entry.owned) return false;
    if (entry.dueNow || entry.restored && entry.state == 'pending') return true;
    final now = _nowMs;
    if (entry.state == 'acked') {
      return now - (entry.ackedMs ?? entry.createdMs) >=
          ReadReceiptOutbox.ackGrace.inMilliseconds;
    }
    return now - entry.createdMs >=
        ReadReceiptOutbox.pendingGrace.inMilliseconds;
  }

  /// Сервер сошёлся с намерением: то, что видит человек.
  static bool _converged(Room room, _Entry entry) {
    if (room.markedUnread) return false;
    if (room.notificationCount == 0 && room.highlightCount == 0) return true;
    final own =
        (room.receiptState.global.latestOwnReceipt ??
                room.receiptState.mainThread?.latestOwnReceipt)
            ?.eventId;
    if (own == null) return false;
    return own == entry.eventId || own == room.lastEvent?.eventId;
  }

  void _close(String roomId, _Entry entry, String? outcome) {
    if (!identical(entries[roomId], entry)) return;
    entries.remove(roomId);
    _persist();
    if (outcome == null) return;
    final room = client.getRoomById(roomId);
    Journey.record('read_receipt', outcome, {
      'writer': switch (entry.writer) {
        ReadReceiptWriter.chat => 'chat',
        ReadReceiptWriter.notifAction => 'notif_action',
        ReadReceiptWriter.desktopSeen => 'desktop_seen',
      },
      'attempts': entry.resends,
      'wait_ms': (_nowMs - entry.createdMs).clamp(0, 86400000),
      'restored': entry.restored,
      'acked': entry.state == 'acked',
      if (entry.err != null) 'err': entry.err!,
      if (room != null) 'notif': room.notificationCount.clamp(0, 99),
    });
  }

  void _persist() {
    final key = _key;
    if (key == null) return;
    final snapshot = entries.isEmpty
        ? null
        : jsonEncode({
            for (final e in entries.entries) e.key: e.value.toJson(),
          });
    // Последовательно: поздняя запись не перетирает более свежую.
    final previous = _persisting ?? Future<void>.value();
    _persisting = previous.then((_) async {
      try {
        await outbox.store.write(key, snapshot);
      } catch (e) {
        Logs().w('[read-marker] outbox persist failed', e);
      }
    });
  }

  void dispose() {
    _sync?.cancel();
    _sync = null;
  }
}

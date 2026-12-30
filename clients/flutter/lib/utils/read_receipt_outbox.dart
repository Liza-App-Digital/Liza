import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:matrix/matrix.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/config/setting_keys.dart';
import 'package:liza/utils/app_badge.dart';
import 'package:liza/utils/confirmed_read_state.dart';
import 'package:liza/utils/journey.dart';
import 'package:liza/utils/unseen_messages.dart';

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
  final gen = outbox.intend(
    room,
    eventId,
    public: public,
    writer: writer,
    owned: true,
  );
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
    outbox.acked(room, eventId, generation: gen);
  } catch (e) {
    outbox.failed(room, eventId, e, generation: gen);
    outbox.release(room, dueNow: true, eventId: eventId, generation: gen);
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

  /// Планировщик досылок по таймеру (в дополнение к `onSync`). Отключается
  /// только в глобальном `flutter_test_config.dart` для виджет-тестов с
  /// FakeAsync, чтобы не оставлять висячие таймеры после `dispose`; тесты
  /// самого outbox включают его явно.
  @visibleForTesting
  static bool enableDueTimer = true;

  @visibleForTesting
  static Duration immediateDueDelay = const Duration(seconds: 2);

  @visibleForTesting
  static List<Duration> transientBackoffDelays = const [
    Duration(seconds: 5),
    Duration(seconds: 15),
    Duration(seconds: 30),
    Duration(seconds: 60),
  ];

  final Map<Client, _ClientQueue> _queues = {};
  Expando<bool> _detached = Expando<bool>();

  _ClientQueue _queue(Client client) {
    final existing = _queues[client];
    if (existing != null) {
      if (existing.matchesAccount(client)) return existing;
      existing.dispose();
      _queues.remove(client);
    }
    _detached[client] = null;
    return _queues[client] = _ClientQueue(this, client);
  }

  _ClientQueue? _existingQueue(Client client) {
    final existing = _queues[client];
    if (existing == null) return null;
    if (existing.matchesAccount(client)) return existing;
    existing.dispose();
    _queues.remove(client);
    return null;
  }

  /// Поднять записи с диска (холодный старт) и подписаться на sync.
  Future<void> restore(Client client) => _queue(client).restore();

  /// Отвязать клиент при logout, замене клиента или dispose Matrix: отменяет
  /// подписку на sync, таймер и освобождает сильную ссылку на [Client].
  void detach(Client client) {
    _detached[client] = true;
    final existing = _queues.remove(client);
    existing?.dispose();
  }

  /// Экран/уведомление собирается слать [eventId]. [owned] — экран чата сам
  /// повторяет запрос, outbox его не трогает, пока не [release]. Возвращает
  /// монотонный идентификатор поколения намерения для безопасного `acked` /
  /// `failed` / `release`.
  int intend(
    Room room,
    String eventId, {
    required bool public,
    ReadReceiptWriter writer = ReadReceiptWriter.chat,
    bool owned = false,
  }) {
    var gen = 0;
    _guard(() {
      gen = _queue(room.client).intend(room, eventId, public, writer, owned);
    });
    return gen;
  }

  /// HTTP 200 на [eventId]: ждём сходимости в sync.
  void acked(Room room, String eventId, {int? generation}) => _guard(
    () => _existingQueue(room.client)?.acked(
      room.id,
      eventId,
      generation: generation,
    ),
  );

  /// Запрос на [eventId] упал. Постоянная ошибка снимает запись.
  void failed(Room room, String eventId, Object error, {int? generation}) =>
      _guard(
        () => _existingQueue(room.client)?.failed(
          room.id,
          eventId,
          error,
          generation: generation,
        ),
      );

  /// Экран больше не повторяет сам — досылает outbox на следующем sync
  /// или по таймеру ближайшего срока. Если передан [eventId]/[generation],
  /// освобождает только совпадающую запись (защита от гонки экранов).
  void release(
    Room room, {
    bool dueNow = false,
    String? eventId,
    int? generation,
  }) => _guard(
    () => _existingQueue(room.client)?.release(
      room.id,
      dueNow,
      eventId: eventId,
      generation: generation,
    ),
  );

  /// Совместимость с прежним «усыновлением» упавшей квитанции. Не вытесняет
  /// уже записанное в outbox более новое намерение для другой позиции и не
  /// воскрешает очередь для уже отвязанного/вышедшего клиента.
  void adopt(
    Room room,
    String eventId, {
    required bool public,
    int? generation,
  }) {
    _guard(() {
      final client = room.client;
      if (_detached[client] == true ||
          !client.isLogged() ||
          client.userID == null ||
          room.membership != Membership.join) {
        return;
      }
      _queue(client).adopt(
        room,
        eventId,
        public,
        generation: generation,
      );
    });
  }

  /// Для датчика точки: есть ли несошедшееся намерение по комнате.
  bool hasOpen(Room room) =>
      _existingQueue(room.client)?.entries[room.id] != null;

  @visibleForTesting
  int pendingCount(Client client) =>
      _existingQueue(client)?.entries.values
          .where((e) => e.state == 'pending')
          .length ??
      0;

  @visibleForTesting
  int openCount(Client client) => _existingQueue(client)?.entries.length ?? 0;

  @visibleForTesting
  Future<void> flush(Client client) async => _existingQueue(client)?.flush();

  /// Дождаться записи на диск.
  Future<void> settle(Client client) async =>
      _existingQueue(client)?._persisting;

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
    _detached = Expando<bool>();
    store = _PrefsStore();
    now = DateTime.now;
    immediateDueDelay = const Duration(seconds: 2);
    transientBackoffDelays = const [
      Duration(seconds: 5),
      Duration(seconds: 15),
      Duration(seconds: 30),
      Duration(seconds: 60),
    ];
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
    required this.generation,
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

  int generation;
  final String eventId;
  final bool public;
  final int createdMs;
  final ReadReceiptWriter writer;
  int resends;
  int transientFailures = 0;

  /// pending — ещё не подтверждён HTTP; acked — 200 получен, ждём sync.
  String state;
  int? ackedMs;
  int? nextAttemptMs;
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

  static _Entry? fromJson(Object? raw, {required int generation}) {
    if (raw is! Map) return null;
    final e = raw['e'], c = raw['c'];
    if (e is! String || c is! int) return null;
    return _Entry(
      generation: generation,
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
  _ClientQueue(this.outbox, this.client) : _boundUserId = client.userID {
    // Удачный sync = сеть есть и пришли свежие квитанции/счётчики.
    _sync = client.onSync.stream.listen((_) => flush(fromTimer: false));
  }

  final ReadReceiptOutbox outbox;
  final Client client;
  String? _boundUserId;
  final Map<String, _Entry> entries = {};
  StreamSubscription? _sync;
  Timer? _dueTimer;
  Future<void>? _inFlight;
  Future<void>? _persisting;
  int _nextGeneration = 1;
  bool _restored = false;
  bool _disposed = false;

  int get _nowMs => outbox.now().millisecondsSinceEpoch;

  bool matchesAccount(Client candidate) {
    if (_disposed || !identical(candidate, client)) return false;
    final currentUser = candidate.userID;
    if (_boundUserId == null) {
      if (currentUser != null) _boundUserId = currentUser;
      return true;
    }
    return currentUser == _boundUserId;
  }

  bool get _alive => matchesAccount(client);

  String? get _key {
    final id = _boundUserId ?? client.userID;
    return id == null ? null : '${ReadReceiptOutbox._keyPrefix}$id';
  }

  static int _transientBackoffMs(int failureCount) {
    final delays = ReadReceiptOutbox.transientBackoffDelays;
    if (delays.isEmpty) return 5000;
    final idx = (failureCount - 1).clamp(0, delays.length - 1);
    return delays[idx].inMilliseconds;
  }

  Future<void> restore() async {
    if (!_alive) return;
    final key = _key;
    final expectedUser = _boundUserId ?? client.userID;
    if (_restored || key == null || expectedUser == null) return;
    _boundUserId ??= expectedUser;
    _restored = true;
    try {
      final raw = await outbox.store.read(key);
      if (_disposed || client.userID != expectedUser) return;
      if (raw == null) return;
      final map = jsonDecode(raw);
      if (map is! Map) return;
      for (final MapEntry(:key, :value) in map.entries) {
        final entry = _Entry.fromJson(value, generation: _nextGeneration++);
        // Запись в памяти новее диска.
        if (key is String && entry != null) {
          entries.putIfAbsent(key, () => entry);
        }
      }
      Logs().i('[read-marker] outbox restored ${entries.length}');
      if (entries.isNotEmpty) _scheduleNextDue();
    } catch (e) {
      Logs().w('[read-marker] outbox restore failed', e);
    }
  }

  int intend(
    Room room,
    String eventId,
    bool public,
    ReadReceiptWriter writer,
    bool owned,
  ) {
    if (!_alive) return 0;
    final old = entries[room.id];
    if (old != null && old.eventId == eventId) {
      // Повторное намерение с тем же eventId (например, заново открытый экран
      // чата) получает новое поколение, чтобы поздний release/failed прежнего
      // экрана не задел нового владельца.
      final nextGen = _nextGeneration++;
      old.generation = nextGen;
      old.owned = owned;
      return nextGen;
    }
    // Новое намерение вытесняет старое: сервер назад не двигает, старое
    // после нового ничего не значит.
    final gen = _nextGeneration++;
    entries[room.id] = _Entry(
      generation: gen,
      eventId: eventId,
      public: public,
      createdMs: _nowMs,
      writer: writer,
      owned: owned,
    );
    _persist();
    _scheduleNextDue();
    return gen;
  }

  /// «Усыновить» упавшую квитанцию от уходящего экрана чата. Если в outbox
  /// уже лежит другое (более новое) намерение по этой комнате, старый
  /// провалившийся курсор его НЕ вытесняет.
  void adopt(Room room, String eventId, bool public, {int? generation}) {
    if (!_alive) return;
    final existing = entries[room.id];
    if (existing != null) {
      if (existing.eventId != eventId) return;
      if (generation != null && existing.generation != generation) return;
      existing.owned = false;
      existing.dueNow = true;
      // Не сбрасываем active backoff / Retry-After, если failed() уже его задал.
      _scheduleNextDue();
      return;
    }
    entries[room.id] = _Entry(
      generation: _nextGeneration++,
      eventId: eventId,
      public: public,
      createdMs: _nowMs,
      writer: ReadReceiptWriter.chat,
      owned: false,
    )..dueNow = true;
    _persist();
    _scheduleNextDue();
  }

  void acked(String roomId, String eventId, {int? generation}) {
    if (!_alive) return;
    final entry = entries[roomId];
    if (entry == null || entry.eventId != eventId) return;
    if (generation != null && entry.generation != generation) return;
    entry.state = 'acked';
    entry.ackedMs = _nowMs;
    entry.owned = false;
    entry.nextAttemptMs = null;
    entry.transientFailures = 0;
    _persist();
    _scheduleNextDue();
  }

  void failed(String roomId, String eventId, Object error, {int? generation}) {
    if (!_alive) return;
    final entry = entries[roomId];
    if (entry == null || entry.eventId != eventId) return;
    if (generation != null && entry.generation != generation) return;
    entry.err = _errClass(error);
    if (!isTransientReadMarkerError(error)) {
      _close(roomId, entry, 'failed_permanent');
    } else {
      // Серверный rate-limit (429 / M_LIMIT_EXCEEDED / Retry-After) обязан
      // соблюдаться сразу, даже на следующем /sync и после adopt/release.
      // Обычный обрыв сети (timeout/socket) экрана чата допускает немедленную
      // первую попытку outbox при восстановлении сети (/sync), после чего сам
      // `_flush()` применяет экспоненциальный backoff (5/15/30/60 с).
      final isRateLimit =
          error is MatrixException &&
          (error.response?.statusCode == 429 ||
              error.errcode == 'M_LIMIT_EXCEEDED' ||
              (error.retryAfterMs ?? 0) > 0);
      if (isRateLimit) {
        entry.transientFailures++;
        final retryAfterMs = error.retryAfterMs ?? 0;
        final backoffMs = math.max(
          _transientBackoffMs(entry.transientFailures),
          retryAfterMs,
        );
        final target = _nowMs + backoffMs;
        if (entry.nextAttemptMs == null || target > entry.nextAttemptMs!) {
          entry.nextAttemptMs = target;
        }
      }
      _scheduleNextDue();
    }
  }

  void release(
    String roomId,
    bool dueNow, {
    String? eventId,
    int? generation,
  }) {
    if (!_alive) return;
    final entry = entries[roomId];
    if (entry == null) return;
    if (eventId != null && entry.eventId != eventId) return;
    if (generation != null && entry.generation != generation) return;
    entry.owned = false;
    if (dueNow) {
      entry.dueNow = true;
      // Не обнуляем уже выставленный failed() backoff / Retry-After.
    }
    _scheduleNextDue();
  }

  Future<void> flush({bool fromTimer = false}) =>
      _inFlight ??= _flush(fromTimer: fromTimer).whenComplete(() {
        _inFlight = null;
      });

  Future<void> _flush({required bool fromTimer}) async {
    if (!_alive) return;
    try {
      await restore();
      if (!_alive) return;
      for (final MapEntry(key: roomId, value: entry) in List.of(
        entries.entries,
      )) {
        if (!_alive) return;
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
        if (!_due(entry, fromTimer: fromTimer)) continue;
        if (entry.resends >= ReadReceiptOutbox.maxResends) {
          _close(roomId, entry, 'dropped_budget');
          continue;
        }
        final expectedUser = _boundUserId ?? client.userID;
        final gen = entry.generation;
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
          if (!_alive || client.userID != expectedUser) return;
          if (!identical(entries[roomId], entry) || entry.generation != gen) {
            continue;
          }
          entry.state = 'acked';
          entry.ackedMs = _nowMs;
          entry.dueNow = false;
          entry.nextAttemptMs = null;
          entry.transientFailures = 0;
          _persist();
          final confirmedReads = ConfirmedReadState.forClient(client);
          confirmedReads.recordAcknowledgedCursor(
            room,
            entry.eventId,
            notify: true,
          );
          // Если доставленный курсор покрывает текущий хвост комнаты без
          // разрыва, подтверждаем локальную проекцию и обновляем иконку (не
          // выдумывая покрытие, если за время доставки пришло новое сообщение).
          final snapshot = confirmedReads.capturePreview(room);
          final confirmed =
              snapshot != null &&
              snapshot.targetEventId == entry.eventId &&
              confirmedReads.confirm(room, snapshot);
          if (confirmed) {
            unawaited(
              AppBadge.refreshFrom(client).catchError((Object e) {
                Logs().w('[read-marker] outbox badge refresh failed', e);
              }),
            );
          } else {
            // Хвост уже ушёл вперёд: инициируем пересчёт проекции через
            // DB-барьер владельца, не дожидаясь следующего `/sync`.
            UnseenProjectionSubscription.timelineUpdated(room);
          }
          Logs().i('[read-marker] outbox sent room=$roomId n=${entry.resends}');
        } catch (e) {
          if (!_alive || client.userID != expectedUser) return;
          if (!identical(entries[roomId], entry) || entry.generation != gen) {
            continue;
          }
          entry.err = _errClass(e);
          if (isTransientReadMarkerError(e)) {
            // Попытка не дошла до сервера: бюджет досылок не тратим, ставим
            // backoff именно этой записи (учитывая Retry-After на 429) и
            // продолжаем остальные комнаты.
            entry.resends--;
            entry.transientFailures++;
            entry.dueNow = false;
            final retryAfterMs = e is MatrixException
                ? (e.retryAfterMs ?? 0)
                : 0;
            final backoffMs = math.max(
              _transientBackoffMs(entry.transientFailures),
              retryAfterMs,
            );
            entry.nextAttemptMs = _nowMs + backoffMs;
            _persist();
            Logs().w('[read-marker] outbox retry later room=$roomId', e);
            continue;
          }
          Logs().w('[read-marker] outbox dropped room=$roomId', e);
          _close(roomId, entry, 'failed_permanent');
        }
      }
    } finally {
      _scheduleNextDue();
    }
  }

  void _scheduleNextDue() {
    _dueTimer?.cancel();
    _dueTimer = null;
    if (!ReadReceiptOutbox.enableDueTimer || !_alive || entries.isEmpty) {
      return;
    }
    final now = _nowMs;
    int? earliestWaitMs;
    for (final entry in entries.values) {
      if (entry.owned) continue;
      final int waitMs;
      if (entry.nextAttemptMs != null) {
        waitMs = (entry.nextAttemptMs! - now).clamp(50, 60000);
      } else if (entry.dueNow || (entry.restored && entry.state == 'pending')) {
        // Не дёргаем сеть синхронно внутри intend/release — ждём короткий
        // интервал (или ближайший sync), чтобы не создавать дублей и не
        // ломать тесты с синхронным flush().
        waitMs = ReadReceiptOutbox.immediateDueDelay.inMilliseconds;
      } else if (entry.state == 'acked') {
        final target =
            (entry.ackedMs ?? entry.createdMs) +
            ReadReceiptOutbox.ackGrace.inMilliseconds;
        waitMs = (target - now).clamp(
          1000,
          ReadReceiptOutbox.ackGrace.inMilliseconds,
        );
      } else {
        final target =
            entry.createdMs + ReadReceiptOutbox.pendingGrace.inMilliseconds;
        waitMs = (target - now).clamp(
          1000,
          ReadReceiptOutbox.pendingGrace.inMilliseconds,
        );
      }
      if (earliestWaitMs == null || waitMs < earliestWaitMs) {
        earliestWaitMs = waitMs;
      }
    }
    if (earliestWaitMs == null) return;
    _dueTimer = Timer(Duration(milliseconds: earliestWaitMs), () {
      _dueTimer = null;
      if (!_alive) return;
      unawaited(flush(fromTimer: true));
    });
  }

  bool _due(_Entry entry, {required bool fromTimer}) {
    if (entry.owned) return false;
    final now = _nowMs;
    if (entry.nextAttemptMs != null) {
      // Строго соблюдаем backoff и Retry-After и на таймере, и на /sync:
      // при постоянном 429/503 частый /sync не должен бить сервер без паузы.
      return now >= entry.nextAttemptMs!;
    }
    if (entry.dueNow || (entry.restored && entry.state == 'pending')) {
      return true;
    }
    if (entry.state == 'acked') {
      return now - (entry.ackedMs ?? entry.createdMs) >=
          ReadReceiptOutbox.ackGrace.inMilliseconds;
    }
    return now - entry.createdMs >=
        ReadReceiptOutbox.pendingGrace.inMilliseconds;
  }

  /// Сервер сошёлся с намерением: то, что видит человек.
  ///
  /// Важно (U1): нулевые `notificationCount` и `highlightCount` закрывают
  /// ТОЛЬКО уже подтверждённую HTTP 200 запись (`state == 'acked'`). Для
  /// `pending` в заглушённом чате или комнате с `m.notice` счётчики равны 0
  /// ещё ДО отправки — закрывать по ним нельзя, иначе квитанция теряется и
  /// оставляет вечную точку (`read_stuck` / `ordinal`).
  static bool _converged(Room room, _Entry entry) {
    if (room.markedUnread) return false;
    final receipts = room.receiptState;
    final ownIds = <String>{
      if (receipts.global.ownPrivate != null)
        receipts.global.ownPrivate!.eventId,
      if (receipts.global.ownPublic != null) receipts.global.ownPublic!.eventId,
      if (receipts.global.latestOwnReceipt != null)
        receipts.global.latestOwnReceipt!.eventId,
      if (receipts.mainThread?.latestOwnReceipt != null)
        receipts.mainThread!.latestOwnReceipt!.eventId,
      if (room.fullyRead.isNotEmpty) room.fullyRead,
    }..remove('');
    final lastId = room.lastEvent?.eventId;
    if (ownIds.contains(entry.eventId) ||
        (lastId != null && ownIds.contains(lastId))) {
      return true;
    }
    // Если локальный порядковый кэш уже доказал, что серверная квитанция
    // покрывает последнее событие комнаты (и оно не новее курсора), закрываем.
    if (ownIds.isNotEmpty &&
        lastId == entry.eventId &&
        UnseenOrderCache.lookup(room) == false) {
      return true;
    }
    if (entry.state == 'acked' &&
        room.notificationCount == 0 &&
        room.highlightCount == 0) {
      return true;
    }
    return false;
  }

  void _close(String roomId, _Entry entry, String? outcome) {
    if (!identical(entries[roomId], entry)) return;
    entries.remove(roomId);
    if (entries.isEmpty) {
      _dueTimer?.cancel();
      _dueTimer = null;
    }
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
    _disposed = true;
    _dueTimer?.cancel();
    _dueTimer = null;
    _sync?.cancel();
    _sync = null;
  }
}

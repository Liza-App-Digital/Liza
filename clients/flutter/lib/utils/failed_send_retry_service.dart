import 'dart:async';

import 'package:matrix/matrix.dart';

import 'package:liza/utils/file_description.dart';
import 'package:liza/utils/net_error_class.dart';
import 'package:liza/utils/pending_media_ledger.dart';
import 'package:liza/utils/resend_failed_media.dart';
import 'package:liza/utils/upload_error_classifier.dart';
import 'package:liza/utils/upload_progress_tracker.dart';
import 'package:liza/utils/upload_stall_guard.dart';
import 'package:liza/utils/pending_send_echo.dart';

/// Досылает упавшие текстовые, голосовые и медиа-сообщения, когда связь с
/// сервером возвращается, после ухода в фон или после перезапуска (LABA-3373).
///
/// Живёт на уровне `MatrixState` (НЕ `ChatController`): переживает уход из
/// чата, фон и перезапуск приложения. Каждое событие повторяется с тем же
/// `txid` (идемпотентность `PUT /send/{type}/{txnId}` в пределах 24 ч и
/// текущего `deviceId`), без воскрешения явно отменённых операций.
class FailedSendRetryService {
  FailedSendRetryService({
    required Stream<SyncStatusUpdate> syncStatus,
    required Future<List<Event>> Function() failedMediaEvents,
    Future<void> Function(Event)? resend,
    bool Function()? isForeground,
    Duration debounce = const Duration(seconds: 3),
    Duration continuationDelay = const Duration(seconds: 10),
    Stream<StallAbort>? stallAborts,
  }) : _syncStatus = syncStatus,
       _stallAborts = stallAborts ?? UploadStallGuard.onStallAbort,
       _failedMediaEvents = failedMediaEvents,
       _resend =
           resend ?? ((event) => FailedMediaResender.resendAndWait(event)),
       _isForeground = isForeground,
       _debounce = debounce,
       _continuationDelay = continuationDelay;

  /// Production-обёртка: собрать упавшие медиа- и голосовые события по
  /// `pendingSendFiles` и [PendingMediaLedger], а также упавшие/зависшие
  /// текстовые сообщения из `database.getEventList(..., onlySending: true)`
  /// строго для привязанного клиента (LABA-3373 P1-9).
  static Future<List<Event>> collectFailedMediaEvents(
    List<Room> Function() rooms, {
    String? clientName,
    bool includeTextEvents = true,
  }) async {
    await PendingMediaLedger.instance.load();
    final events = <Event>[];
    final seen = <String>{};
    for (final room in rooms()) {
      final effectiveClientName = clientName ?? room.client.clientName;
      final txids = {
        ...room.pendingSendFiles.keys,
        ...PendingMediaLedger.instance.txidsForRoom(
          room.id,
          clientName: effectiveClientName,
        ),
      };
      for (final txid in txids) {
        if (PendingMediaLedger.instance.isCanceled(txid) || !seen.add(txid)) {
          continue;
        }
        // getEventById при отсутствии события в БД уходит в СЕТЬ
        // (client.getOneRoomEvent) — глушим по одному (D-4).
        try {
          final event = await room.getEventById(txid);
          if (event != null) events.add(event);
        } catch (_) {
          continue;
        }
      }
      if (includeTextEvents) {
        try {
          final sending = await room.client.database.getEventList(
            room,
            onlySending: true,
          );
          for (final event in sending) {
            final txid = event.transactionId ?? event.eventId;
            if (PendingMediaLedger.instance.isCanceled(event.eventId) ||
                PendingMediaLedger.instance.isCanceled(txid)) {
              continue;
            }
            if (!seen.add(event.eventId)) continue;
            if (event.type != EventTypes.Message) continue;
            if (event.status.isError) {
              // Фиксируем текстовую отправку в журнале для соблюдения
              // неизменяемого окна 24 ч и привязки к deviceId (LABA-3373 P1-3).
              if (PendingMediaLedger.instance.startedMsFor(event.eventId) ==
                  null) {
                PendingMediaLedger.instance.track(
                  room.id,
                  event.eventId,
                  clientName: effectiveClientName,
                  deviceId: room.client.deviceID,
                  kind: 'text',
                  now: event.originServerTs,
                );
              }
              events.add(event);
            }
          }
        } catch (_) {}
      }
    }
    return events;
  }

  final Stream<SyncStatusUpdate> _syncStatus;
  final Stream<StallAbort> _stallAborts;
  final Future<List<Event>> Function() _failedMediaEvents;
  final Future<void> Function(Event) _resend;
  final bool Function()? _isForeground;
  final Duration _debounce;
  final Duration _continuationDelay;

  StreamSubscription<SyncStatusUpdate>? _sub;
  StreamSubscription<StallAbort>? _stallSub;
  Timer? _debounceTimer;
  Timer? _continuationTimer;
  final Map<String, Timer> _stallTimers = {};
  bool _disposed = false;

  /// Через сколько после обрыва сторожем пробовать досыл: SDK должен успеть
  /// перевести событие в error и отпустить удержание txid.
  static const stallRetryDelay = Duration(seconds: 3);

  /// Сколько раз ждать [stallRetryDelay], пока первая попытка не отпустит txid.
  static const stallRetryChecks = 10;

  /// Была ли СЕТЕВАЯ ошибка sync с прошлого успешного цикла.
  bool _hadConnectionError = false;

  /// Был ли хотя бы один успешный сетевой sync в этом запуске.
  bool _syncHealthy = false;

  /// Успешный sync пришёл раньше завершения `PendingMediaLedger.load()`.
  bool _sawSyncFinishedBeforeLoad = false;

  /// Кап авто-досыла — в [PendingMediaLedger]: не больше
  /// [PendingMediaLedger.maxAutoAttempts] на событие за всё время, не отменено,
  /// в пределах 24 ч и текущего `deviceId`.
  static bool autoBudgetLeft(Event event) => PendingMediaLedger.instance
      .autoBudgetLeft(
        event.eventId,
        event.originServerTs,
        deviceId: event.room.client.deviceID,
      );

  /// Не больше стольких событий за один проход: после долгого простоя очередь
  /// упавших не должна разом заливать всё. Остаток добирается продолжением.
  static const maxPerPass = 5;

  /// Первый успешный sync после старта досылает то, что журнал пережил с
  /// прошлого запуска.
  bool _restartPassPending = true;

  /// txid'ы с in-flight авто-`sendAgain` — против повторного входа.
  final Set<String> _retrying = {};

  void start() {
    _sub = _syncStatus.listen(_onStatus);
    _stallSub = _stallAborts.listen(_onStallAbort);
    // Устраняем гонку `_restartPassPending` vs `PendingMediaLedger.load()`
    // (LABA-3373): если sync успел завершиться до окончания чтения prefs,
    // запускаем проход сразу после завершения `load()`.
    if (!PendingMediaLedger.instance.loaded) {
      unawaited(
        PendingMediaLedger.instance.load().then((_) {
          if (_disposed) return;
          if (_sawSyncFinishedBeforeLoad &&
              _restartPassPending &&
              PendingMediaLedger.instance.hadEntriesAtLoad) {
            _sawSyncFinishedBeforeLoad = false;
            _restartPassPending = false;
            _schedulePass(_debounce);
          }
        }),
      );
    }
  }

  /// Приложение вернулось на передний план (в т.ч. после фонового старта):
  /// если sync уже здоров — планируем немедленный скан неотправленных
  /// текстовых/медиа-сообщений, не дожидаясь нового цикла `error → finished`
  /// (LABA-3373).
  void onForegroundResumed() {
    if (_disposed) return;
    if (!_syncHealthy) return;
    _restartPassPending = false;
    _hadConnectionError = false;
    _schedulePass(_debounce);
  }

  void _schedulePass(Duration delay) {
    if (_disposed) return;
    _debounceTimer?.cancel();
    _debounceTimer = Timer(delay, _retryNow);
  }

  void _onStallAbort(StallAbort abort) {
    if (_disposed) return;
    _stallTimers[abort.txid]?.cancel();
    var checks = 0;
    void tick() {
      if (_disposed) return;
      _stallTimers[abort.txid] = Timer(stallRetryDelay, () async {
        if (_disposed) return;
        checks++;
        final outcome = await _retryTxid(abort.txid, manual: abort.manual);
        if (_disposed) return;
        if (outcome == _StallRetry.wait && checks < stallRetryChecks) {
          tick();
        } else {
          _stallTimers.remove(abort.txid);
        }
      });
    }

    tick();
  }

  Future<_StallRetry> _retryTxid(String txid, {required bool manual}) async {
    if (_disposed) return _StallRetry.done;
    final isForeground = _isForeground;
    if (isForeground != null && !isForeground()) return _StallRetry.done;
    if (_retrying.contains(txid) ||
        PendingMediaLedger.instance.isCanceled(txid)) {
      return _StallRetry.done;
    }
    Event? event;
    for (final e in await _failedMediaEvents()) {
      if (e.eventId == txid) event = e;
    }
    if (_disposed) return _StallRetry.done;
    // Повторная проверка после await (LABA-3373 P1-8).
    if (_retrying.contains(txid) ||
        PendingMediaLedger.instance.isCanceled(txid)) {
      return _StallRetry.done;
    }
    if (event == null ||
        event.status.isSending ||
        event.room.isSendingTxidHeld(event.transactionId ?? txid)) {
      return _StallRetry.wait;
    }
    if (!canAutoResend(event)) return _StallRetry.done;
    if (!manual && !autoBudgetLeft(event)) return _StallRetry.done;
    if (!manual) PendingMediaLedger.instance.countAutoAttempt(txid);
    _retrying.add(txid);
    unawaited(_resend(event).whenComplete(() => _retrying.remove(txid)));
    return _StallRetry.done;
  }

  void _onStatus(SyncStatusUpdate update) {
    if (_disposed) return;
    if (update.status == SyncStatus.error && isSyncNetworkError(update)) {
      _hadConnectionError = true;
      _syncHealthy = false;
      return;
    }
    if (update.status != SyncStatus.finished) return;
    _syncHealthy = true;
    if (_restartPassPending && !PendingMediaLedger.instance.loaded) {
      // Не сбрасываем `_restartPassPending`, пока журнал не загрузился!
      _sawSyncFinishedBeforeLoad = true;
      if (!_hadConnectionError) return;
    }
    // Первый успешный сетевой sync после старта запускает ровно один проход,
    // если в журнале (медиа или текст) остались незавершённые отправки с
    // прошлого запуска (LABA-3373 P1-2 + RL-media-autoresend-on-reconnect/2).
    final restartPass =
        _restartPassPending &&
        PendingMediaLedger.instance.loaded &&
        PendingMediaLedger.instance.hadEntriesAtLoad;
    if (PendingMediaLedger.instance.loaded) {
      _restartPassPending = false;
    }
    if (!_hadConnectionError && !restartPass) return;
    _hadConnectionError = false;
    _schedulePass(_debounce);
  }

  Future<void> _retryNow() async {
    if (_disposed) return;
    final isForeground = _isForeground;
    if (isForeground != null && !isForeground()) {
      _hadConnectionError = true;
      return;
    }
    final candidates = await _failedMediaEvents();
    if (_disposed) return;
    var started = 0;
    var remainingEligible = false;
    for (final event in candidates) {
      if (_disposed) return;
      final txid = event.eventId;
      if (_retrying.contains(txid)) continue;
      if (PendingMediaLedger.instance.isCanceled(txid)) continue;
      // Синхронная проверка НЕПОСРЕДСТВЕННО перед sendAgain.
      if (!canAutoResend(event)) continue;
      if (!autoBudgetLeft(event)) continue;
      if (started >= maxPerPass) {
        remainingEligible = true;
        break;
      }
      PendingMediaLedger.instance.countAutoAttempt(txid);
      started++;
      _retrying.add(txid);
      unawaited(_resend(event).whenComplete(() => _retrying.remove(txid)));
    }
    // Если очередь превысила `maxPerPass`, планируем продолжение для остатка
    // (LABA-3373 P1-8), не нарушая бюджет одного прохода.
    if (remainingEligible && !_disposed) {
      _continuationTimer?.cancel();
      _continuationTimer = Timer(_continuationDelay, _retryNow);
    }
  }

  void dispose() {
    _disposed = true;
    _debounceTimer?.cancel();
    _continuationTimer?.cancel();
    for (final t in _stallTimers.values) {
      t.cancel();
    }
    _stallTimers.clear();
    _sub?.cancel();
    _stallSub?.cancel();
  }
}

enum _StallRetry { wait, done }

/// Пригодно ли событие (текст, голосовое или медиа) к АВТО-досылу при возврате
/// связи. Синхронно, проверять НЕПОСРЕДСТВЕННО перед `sendAgain`.
bool canAutoResend(Event event) {
  if (!event.status.isError) return false;
  final txid = event.transactionId ?? event.eventId;
  if (PendingMediaLedger.instance.isCanceled(event.eventId) ||
      PendingMediaLedger.instance.isCanceled(txid)) {
    return false;
  }
  if (event.isUnresendableMissingMedia) return false;
  if (UploadProgressTracker.instance.isOwnedBySeries(event.eventId)) {
    return false;
  }
  // Ручной ↻ по этому событию уже идёт — второй параллельный повтор не нужен.
  if (FailedMediaResender.isInFlight(event.eventId)) return false;
  // Первая попытка ещё жива (ложный error SDK на долгой заливке) — вторая
  // параллельная оставила бы пузырь-зомби с «!».
  if (event.room.isSendingTxidHeld(txid)) {
    return false;
  }
  final kind = UploadProgressTracker.instance.errorKindFor(event.eventId);
  return kind != UploadErrorKind.terminal;
}

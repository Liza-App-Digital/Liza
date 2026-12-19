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

/// Досылает упавшие голосовые/медиа-сообщения, когда связь с сервером
/// возвращается.
///
/// Проблема (кейс Алексея, 28-авг): на флапающей сети без VPN домен Synapse то
/// резолвится, то рвётся (`Failed host lookup errno=7`, `Connection attempt
/// cancelled`). Голосовое/медиа падает в `EventStatus.error`, и сегодня
/// пользователь вынужден вручную тыкать «отправить повторно» на каждом. Сервис
/// делает досыл автоматически при восстановлении sync.
///
/// Живёт на уровне `MatrixState` (НЕ `ChatController`): целевой сценарий —
/// «отправил голосовое → упало → УШЁЛ из чата → связь вернулась». Подписка,
/// привязанная к экрану чата, умерла бы вместе с ним. Событие в `error` и его
/// байты (`room.pendingSendFiles`) живут на `Room` независимо от
/// открытости чата.
///
/// Логика инъектируема (поток статуса, поставщик комнат, флаг foreground,
/// debounce) — тестируется без платформы, как `NetworkRecoveryTrigger`.
class FailedSendRetryService {
  FailedSendRetryService({
    required Stream<SyncStatusUpdate> syncStatus,
    required Future<List<Event>> Function() failedMediaEvents,
    Future<void> Function(Event)? resend,
    bool Function()? isForeground,
    Duration debounce = const Duration(seconds: 3),
    Stream<StallAbort>? stallAborts,
  }) : _syncStatus = syncStatus,
       _stallAborts = stallAborts ?? UploadStallGuard.onStallAbort,
       _failedMediaEvents = failedMediaEvents,
       _resend =
           resend ?? ((event) => FailedMediaResender.resendAndWait(event)),
       _isForeground = isForeground,
       _debounce = debounce;

  /// Production-обёртка: собрать упавшее медиа со всех комнат по ключам
  /// `pendingSendFiles` (= txid'ы медиа с ЖИВЫМИ байтами) и по журналу
  /// [PendingMediaLedger] (байты в кэше SDK после перезапуска — 17.12 голосовое
  /// пропало, потому что после перезапуска сюда не попадало). Переживает
  /// закрытие чата — данные на `Room`.
  static Future<List<Event>> collectFailedMediaEvents(
    List<Room> Function() rooms,
  ) async {
    await PendingMediaLedger.instance.load();
    final events = <Event>[];
    for (final room in rooms()) {
      final txids = {
        ...room.pendingSendFiles.keys,
        ...PendingMediaLedger.instance.txidsForRoom(room.id),
      };
      for (final txid in txids) {
        // getEventById при отсутствии события в БД уходит в СЕТЬ
        // (client.getOneRoomEvent) — а мы зовём его сразу на возврате связи,
        // когда сеть ещё нестабильна. Необработанное исключение прервало бы
        // сбор для ВСЕХ событий; глушим по одному (D-4).
        try {
          final event = await room.getEventById(txid);
          if (event != null) events.add(event);
        } catch (_) {
          continue;
        }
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

  StreamSubscription<SyncStatusUpdate>? _sub;
  StreamSubscription<StallAbort>? _stallSub;
  Timer? _debounceTimer;
  final Map<String, Timer> _stallTimers = {};

  /// Через сколько после обрыва сторожем пробовать досыл: SDK должен успеть
  /// перевести событие в error и отпустить удержание txid.
  static const stallRetryDelay = Duration(seconds: 3);

  /// Сколько раз ждать [stallRetryDelay], пока первая попытка не отпустит txid.
  static const stallRetryChecks = 10;

  /// Была ли СЕТЕВАЯ ошибка sync с прошлого успешного цикла. Взводится ТОЛЬКО
  /// на сетевой ошибке ([isSyncNetworkError]; не на 4xx-sync вроде `M_UNKNOWN_TOKEN`, где
  /// возврат «связи» ретрай не оправдывает). Триггер досыла = переход
  /// error→finished, а НЕ голый `finished` (он летит каждые ~30с в норме —
  /// иначе шторм в штатном sync-цикле).
  bool _hadConnectionError = false;

  /// Кап авто-досыла — в [PendingMediaLedger]: не больше
  /// [PendingMediaLedger.maxAutoAttempts] на событие за всё время (перезапуск
  /// его не обнуляет) и не старше [PendingMediaLedger.autoWindow]. Дальше —
  /// только ручной тап. Ограничивает и дубли при флапе («PUT дошёл, ответ
  /// потерян»), и orphaned MXC-объекты (каждый досыл = новый upload).
  static bool autoBudgetLeft(Event event) => PendingMediaLedger.instance
      .autoBudgetLeft(event.eventId, event.originServerTs);

  /// Не больше стольких событий за один проход: после долгого простоя очередь
  /// упавших не должна разом заливать всё.
  static const maxPerPass = 5;

  /// Первый успешный sync после старта досылает то, что журнал пережил с
  /// прошлого запуска (сеть могла вернуться ещё до перезапуска — перехода
  /// error→finished тогда не будет).
  bool _restartPassPending = true;

  /// txid'ы с in-flight авто-`sendAgain` (add перед вызовом, remove в
  /// `whenComplete`) — против повторного входа на дребезге сети.
  final Set<String> _retrying = {};

  void start() {
    _sub = _syncStatus.listen(_onStatus);
    _stallSub = _stallAborts.listen(_onStallAbort);
  }

  /// Заливку оборвал сторож простоя: если SDK не успел повторить сам (срок
  /// `sendFileEvent` вышел), событие станет error — досылаем его один раз,
  /// не дожидаясь возврата sync (sync мог и не падать: висел только сокет
  /// заливки). Тап «начать заново» в обход лимита одного авто-досыла — это
  /// явное действие человека.
  void _onStallAbort(StallAbort abort) {
    _stallTimers[abort.txid]?.cancel();
    var checks = 0;
    void tick() {
      _stallTimers[abort.txid] = Timer(stallRetryDelay, () async {
        checks++;
        final outcome = await _retryTxid(abort.txid, manual: abort.manual);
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
    final isForeground = _isForeground;
    if (isForeground != null && !isForeground()) return _StallRetry.done;
    if (_retrying.contains(txid)) return _StallRetry.done;
    Event? event;
    for (final e in await _failedMediaEvents()) {
      if (e.eventId == txid) event = e;
    }
    // SDK сам повторил заливку (срок не вышел) — первая попытка жива, ждём.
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
    if (update.status == SyncStatus.error && isSyncNetworkError(update)) {
      _hadConnectionError = true;
      return;
    }
    if (update.status != SyncStatus.finished) return;
    final restartPass =
        _restartPassPending && PendingMediaLedger.instance.hadEntriesAtLoad;
    _restartPassPending = false;
    if (!_hadConnectionError && !restartPass) return;
    _hadConnectionError = false;
    _debounceTimer?.cancel();
    _debounceTimer = Timer(_debounce, _retryNow);
  }

  Future<void> _retryNow() async {
    final isForeground = _isForeground;
    // Не досылаем в фоне/на нестабильном cold-sync после возврата из
    // background — только при resumed (mobile) / resumed|inactive (desktop),
    // как lifecycle-гейт `_sendReadMarkerNow`.
    if (isForeground != null && !isForeground()) {
      // Проход «должен» (после обрыва или перезапуска), но в фоне не идём —
      // оставляем долг на следующий завершённый sync, иначе пуш/cold start в
      // фоне теряет досыл насовсем.
      _hadConnectionError = true;
      return;
    }
    var started = 0;
    for (final event in await _failedMediaEvents()) {
      if (started >= maxPerPass) break;
      final txid = event.eventId;
      if (_retrying.contains(txid)) continue;
      // Синхронная проверка НЕПОСРЕДСТВЕННО перед sendAgain (не по кэшу).
      if (!canAutoResend(event)) continue;
      if (!autoBudgetLeft(event)) continue;
      PendingMediaLedger.instance.countAutoAttempt(txid);
      started++;
      _retrying.add(txid);
      unawaited(_resend(event).whenComplete(() => _retrying.remove(txid)));
    }
  }

  void dispose() {
    _debounceTimer?.cancel();
    for (final t in _stallTimers.values) {
      t.cancel();
    }
    _stallTimers.clear();
    _sub?.cancel();
    _stallSub?.cancel();
  }
}

enum _StallRetry { wait, done }

/// Пригодно ли событие к АВТО-досылу при возврате связи. Синхронно, проверять
/// НЕПОСРЕДСТВЕННО перед `sendAgain` (не по кэшу — закрывает race-окно
/// молчаливого удаления голосового, `RL-resend-missing-media-guard`).
///
/// - `status.isError` — только упавшее (не sending/sent);
/// - `!isUnresendableMissingMedia` — байты на месте, иначе `sendAgain` вызвал
///   бы `cancelSend` и УДАЛИЛ сообщение (LABA-2239, `RL-resend-missing-media-guard`);
/// - причина НЕ `terminal` — 403/413/диск возврат связи не лечит
///   (`RL-upload-terminal-error-no-retry`); отсутствие записи kind (сетевой
///   обрыв ДО ответа сервера — самый частый кейс) трактуем как transient
///   (ретраим);
/// - txid НЕ во владении идущей серии отправки альбома — её упавших членов
///   досылает сама серия (`AlbumSendSeries`), второй параллельный `sendAgain`
///   дал бы вторую заливку того же файла;
/// - txid НЕ удерживает живая отправка (`isSendingTxidHeld`).
bool canAutoResend(Event event) {
  if (!event.status.isError) return false;
  if (event.isUnresendableMissingMedia) return false;
  if (UploadProgressTracker.instance.isOwnedBySeries(event.eventId)) {
    return false;
  }
  // Ручной ↻ по этому событию уже идёт — второй параллельный повтор не нужен.
  if (FailedMediaResender.isInFlight(event.eventId)) return false;
  // Первая попытка ещё жива (ложный error SDK на долгой заливке) — вторая
  // параллельная оставила бы пузырь-зомби с «!» рядом с доставленным.
  if (event.room.isSendingTxidHeld(event.transactionId ?? event.eventId)) {
    return false;
  }
  final kind = UploadProgressTracker.instance.errorKindFor(event.eventId);
  return kind != UploadErrorKind.terminal;
}

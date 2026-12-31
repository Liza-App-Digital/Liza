import 'dart:async';

import 'package:flutter/foundation.dart';

import 'package:matrix/matrix.dart';

import 'package:liza/utils/media_qoe_session.dart';
import 'package:liza/utils/pending_media_ledger.dart';
import 'package:liza/utils/staged_media_sender.dart';
import 'package:liza/utils/upload_error_classifier.dart';
import 'package:liza/utils/pending_send_echo.dart';

/// Единый предикат отмены отправки (память трекера + tombstone на диске).
/// Проверяется перед и после каждой асинхронной границы жизненного цикла
/// отправки (LABA-3440 P0-4).
bool isSendCanceled(String txid) =>
    UploadProgressTracker.instance.isCancelled(txid) ||
    PendingMediaLedger.instance.isCanceled(txid);

/// Отменить отправку ещё не ушедшего сообщения — ЕДИНАЯ точка для крестика на
/// пузыре и всех «Удалить» у pending/упавших (LABA-2622).
///
/// Голый `cancelSend()` только снимает пузырь: серия отправки о нём не знает,
/// заливка идёт дальше, а после паузы сети серия досылала файл — удалённое
/// сообщение воскресало у собеседника. Флаг [UploadProgressTracker.requestCancel]
/// видят все три стадии: серия (пропуск файла), HTTP-клиент (обрыв отдачи) и
/// `upload()` диалога отправки (redact опоздавшей отмены).
///
/// Байты файла `sendFileEventWithPendingBytes` снимает только после ответа
/// сервера — после отмены они висели бы в памяти `Room` до перезапуска, а в
/// файловом кэше SDK — до 30 дней.
/// Error-статус не ставим никогда (LABA-2239).
Future<void> cancelPendingSend(Event event) async {
  final txid = event.eventId;
  final rawTxid = event.transactionId;
  // Сначала СИНХРОННО до первого `await` фиксируем отмену в памяти,
  // атомарно отсоединяем PendingUploadDraft (P0-3 / AC-42) и останавливаем
  // активную серию / XHR / IO-заливку в тот же кадр (AC:RL-pending-send-cancel/2),
  // затем долговечно записываем tombstone отмены на диск (LABA-3373 P0-4)
  // ДО event.cancelSend() и очистки байтов.
  PendingMediaLedger.instance.markCanceled(txid);
  PendingUploadDraftStore.instance.detachForCancel(txid);
  CanceledPutReconciler.instance.registerCancelScope(event.room, txid);
  if (rawTxid != null && rawTxid != txid) {
    PendingMediaLedger.instance.markCanceled(rawTxid);
    PendingUploadDraftStore.instance.detachForCancel(rawTxid);
    CanceledPutReconciler.instance.registerCancelScope(event.room, rawTxid);
  }
  // Флаг читает только серия диалога отправки — и снимает его сама
  // (`unregister`). У txid вне серии (текст, давно упавшее событие) снять его
  // некому: `_cancelledTxids` рос бы до конца процесса. Однако активные
  // cancel-хендлеры (например, XHR/IO-заливка голосового или ручной повтор)
  // обязаны сработать синхронно для ЛЮБОГО txid (LABA-3440 P0-3/P0-4).
  if (UploadProgressTracker.instance.byId(txid) != null) {
    UploadProgressTracker.instance.requestCancel(txid, room: event.room);
  } else {
    UploadProgressTracker.instance.triggerCancelHandlers(txid);
  }
  if (rawTxid != null && rawTxid != txid) {
    if (UploadProgressTracker.instance.byId(rawTxid) != null) {
      UploadProgressTracker.instance.requestCancel(rawTxid, room: event.room);
    } else {
      UploadProgressTracker.instance.triggerCancelHandlers(rawTxid);
    }
  }
  await PendingMediaLedger.instance.markCanceledAsync(txid);
  if (rawTxid != null && rawTxid != txid) {
    await PendingMediaLedger.instance.markCanceledAsync(rawTxid);
  }
  // Двусторонняя сверка PUT: если реальное событие уже успело прийти по /sync
  // или PUT уже уходил с неизвестным результатом — запускаем компенсацию/ожидание
  // (LABA-3440 P0-1 / AC-45).
  unawaited(CanceledPutReconciler.instance.onCanceled(event.room, txid));
  if (rawTxid != null && rawTxid != txid) {
    unawaited(CanceledPutReconciler.instance.onCanceled(event.room, rawTxid));
  }
  if (!event.status.isSent) {
    try {
      await event.cancelSend();
    } catch (e) {
      // Событие успело уйти или уже удалено — отменять нечего.
      Logs().v('[cancel-send] $txid: ${e.runtimeType}');
    }
  }
  await dropPendingSendBytes(
    event.room,
    txid,
    preserveCancelBarrier: true,
  );
}

/// Отмена опоздала: файл залит, событие [eventId] уже ушло (крестик нажат,
/// пока шёл `PUT /send`). Отзываем отправленное через единую идемпотентную
/// компенсацию с ретраями и диагностикой ([CanceledPutReconciler]).
bool revokeIfCancelledAfterSend(Room room, String txid, String eventId) {
  final reconciler = CanceledPutReconciler.instance;
  // Fail-closed (P0): компенсация разрешена ТОЛЬКО если подтверждена именно
  // отмена конкретной тройки `(room.client.clientName, room.id, txid)`.
  // Глобальный `isSendCanceled(txid)` от чужой комнаты/аккаунта или без
  // подтверждённого владельца не запускает `redactEvent`.
  if (!reconciler.isCanceledForRoom(room, txid)) {
    if (isSendCanceled(txid)) {
      Logs().w(
        '[cancel-reconcile] revokeIfCancelledAfterSend пропущен для '
        '$txid/$eventId: отмена для комнаты ${room.id} не подтверждена',
      );
    }
    return false;
  }
  unawaited(reconciler.compensateCanceledEvent(room, txid, eventId));
  return true;
}

/// Маркер опоздавшей отмены: файл залит и событие ушло, но пользователь уже
/// нажал «отмена» — отправленное отозвано redact-ом. Серия ловит его веткой
/// `isCancelled` и пишет итог `cancelled`, а не `sent`.
class SendCancelledAfterUploadException implements Exception {
  const SendCancelledAfterUploadException();
}

/// Глобальный реестр прогресса загрузки вложений, keyed по `txid`
/// (он же `event.eventId` для pending-события до того, как сервер вернёт
/// настоящий eventId).
///
/// Используется как мост между диалогом отправки (`send_file_dialog.dart`)
/// и виджетом-bubble видео-события в ленте (`pages/chat/events/
/// video_player.dart`), который рисует прогресс поверх превью.
///
/// Источников прогресса два:
/// - **реальный** — `UploadProgressHttpClient` считает отданные байты на
///   HTTP-уровне (не-Web платформы) и зовёт [reportActiveProgress];
/// - **псевдо** — `_UploadProgressReporter` в `send_file_dialog` оценивает
///   процент по времени; нужен на Web и в фазе до начала отдачи (шифрование
///   E2EE, мелкие файлы). Как только по `txid` пришёл реальный прогресс
///   ([hasRealProgress]), псевдо-источник умолкает.
/// Этап отправки вложения. Шкала прогресса НЕ сквозная: «Сжатие 100%» и
/// «Отправка 3%» — это два разных этапа с явной подписью, а не откат числа
/// назад (иначе читается как «зависло»). Внутри этапа значение монотонно.
///
/// Этап `preparing` — окно между тапом «Отправить» и началом транскода
/// (чтение файла, HEIC, извлечение постера). Раньше это окно было немым:
/// пузыря ещё не существовало, а снекбар физически не успевал отрисоваться.
///
/// Этап `waitingNetwork` — серия отправки альбома стоит на паузе до возврата
/// связи (`AlbumSendSeries`): файл либо ещё не начат, либо упал на обрыве и
/// будет дослан самой серией. Это НЕ ошибка — повтор руками не нужен.
/// Этап `waitingServer` — тело файла полностью отдано браузером/сокетом,
/// клиент ждёт подтверждение `mxc://` от сервера (MMR/S3). Проценты на этом
/// этапе не рисуются, чтобы не застревать на ложных `95%`/`99%` (LABA-3440).
enum UploadPhase {
  preparing,
  compressing,
  uploading,
  waitingServer,
  waitingNetwork,
}

class UploadProgressTracker {
  UploadProgressTracker._();
  static final UploadProgressTracker instance = UploadProgressTracker._();

  final Map<String, ValueNotifier<double>> _notifiers = {};

  /// Этап по `txid` — ОТДЕЛЬНЫЙ канал от `_notifiers`, чтобы не менять тип
  /// публичного `byId` (его читают бабл и стражи). SDK-шный
  /// `event.fileSendingStatus` сюда не годится: его enum
  /// (`generatingThumbnail/encrypting/uploading`) не покрывает нашу фазу ДО
  /// `sendFileEvent`, а посторонняя строка в `unsigned[fileSendingStatusKey]`
  /// молча читается как null (`singleWhereOrNull` по `.name`).
  final Map<String, ValueNotifier<UploadPhase>> _phases = {};
  final Set<String> _realProgressTxids = {};
  final Set<String> _cancelledTxids = {};
  final Map<String, String> _errorReasons = {};
  // Монотонный идентификатор активной попытки по txid (LABA-3440 P0-1):
  // поздние progress/phase/abort колбэки попытки A после старта B отбрасываются.
  final Map<String, int> _attemptIds = {};
  // Активные колбэки немедленной отмены (xhr.abort / watch.abortForCancel),
  // привязанные к (txid, attemptId).
  final Map<String, List<({int? attemptId, VoidCallback callback})>>
  _cancelHandlers = {};
  // Класс последней ошибки отправки по txid (terminal/transient). Читает
  // `FailedSendRetryService`: авто-ретрай при возврате связи досылает ТОЛЬКО
  // transient, а terminal (403/413/диск) НЕ трогает (иначе retry-шторм,
  // `RL-upload-terminal-error-no-retry`). Тот же двухфазный lifecycle, что
  // `_errorReasons`: НЕ чистится в `unregister` (читается ПОСЛЕ ухода события
  // в `EventStatus.error`), снимается на следующей попытке (`register`).
  final Map<String, UploadErrorKind> _errorKinds = {};
  // txid'ы, которыми владеет идущая серия отправки (`AlbumSendSeries`): от
  // пре-эмита до конца ВСЕЙ серии. Пока txid здесь, повторять его вправе только
  // сама серия — авто-досыл при возврате связи и ручной ↻ молчат. Иначе на
  // одном txid сходились три механизма повтора и шли параллельные заливки.
  final Set<String> _ownedBySeries = {};
  String? _activeTxid;

  /// Маяк качества отправки (RL-media-qoe-beacon): одна попытка на
  /// `register` с mime, итог — [reportSent]/[reportFailed]/[requestCancel].
  /// `unregister` без итога попытку снимает, не засчитывая.
  final MediaQoeSendTracker qoe = MediaQoeSendTracker();

  /// Создать notifier для указанного `txid` и положить его в реестр.
  /// Возвращает уже зарегистрированный notifier, если такой txid уже был —
  /// безопасно при повторных вызовах (например, retry на rate-limit).
  ValueNotifier<double> register(
    String txid, {
    String? mime,
    int? sizeBytes,
    bool? e2ee,
    bool? album,
  }) {
    if (mime != null) {
      qoe.begin(
        txid,
        mime: mime,
        sizeBytes: sizeBytes,
        e2ee: e2ee,
        album: album,
      );
    }
    // Свежая попытка по этому txid — снимаем причину прошлой ошибки, чтобы
    // не показать устаревший тултип поверх нового прогресса.
    _errorReasons.remove(txid);
    _errorKinds.remove(txid);
    _phases.putIfAbsent(
      txid,
      () => ValueNotifier<UploadPhase>(UploadPhase.preparing),
    );
    return _notifiers.putIfAbsent(txid, () => ValueNotifier<double>(0));
  }

  /// Начать новую попытку отправки [txid] и вернуть её неизменяемый
  /// монотонный [attemptId]. Все поздние колбэки предыдущих попыток с меньшим
  /// `attemptId` игнорируются во всех слоях (LABA-3440 P0-1).
  int beginAttempt(String txid) {
    final next = (_attemptIds[txid] ?? 0) + 1;
    _attemptIds[txid] = next;
    return next;
  }

  /// Текущий `attemptId` по [txid] (0 — попытка ещё не начиналась).
  int currentAttempt(String txid) => _attemptIds[txid] ?? 0;

  /// Актуальна ли попытка [attemptId] для [txid]. Если `attemptId == null`
  /// (legacy-вызов без явного id), возвращает `true`.
  bool isAttemptCurrent(String txid, int? attemptId) {
    if (attemptId == null) return true;
    return _attemptIds[txid] == attemptId;
  }

  /// Зарегистрировать обработчик немедленной отмены (например, `xhr.abort()`).
  /// Если [txid] уже отменён — [onCancel] вызывается синхронно немедленно и
  /// возвращается `false` (LABA-3440 P0-4 / AC-27).
  bool registerCancelHandler(
    String txid,
    VoidCallback onCancel, {
    int? attemptId,
  }) {
    if (isSendCanceled(txid) || !isAttemptCurrent(txid, attemptId)) {
      try {
        onCancel();
      } catch (_) {}
      return false;
    }
    final list = _cancelHandlers.putIfAbsent(txid, () => []);
    list.add((attemptId: attemptId, callback: onCancel));
    return true;
  }

  /// Снять ранее зарегистрированный обработчик отмены.
  void unregisterCancelHandler(String txid, VoidCallback onCancel) {
    final list = _cancelHandlers[txid];
    if (list == null) return;
    list.removeWhere((e) => identical(e.callback, onCancel));
    if (list.isEmpty) _cancelHandlers.remove(txid);
  }

  /// Синхронно дернуть и очистить все активные cancel-хендлеры по [txid].
  void triggerCancelHandlers(String txid) {
    final handlers = _cancelHandlers.remove(txid);
    if (handlers == null || handlers.isEmpty) return;
    for (final entry in handlers) {
      try {
        entry.callback();
      } catch (_) {}
    }
  }

  /// Этап по id события (`txid` до подтверждения сервером). null — отправка
  /// по этому id не идёт.
  ValueNotifier<UploadPhase>? phaseFor(String id) => _phases[id];

  /// Перевести отправку на новый этап и обнулить прогресс: шкала внутри
  /// этапа своя (см. [UploadPhase]).
  void reportPhase(String txid, UploadPhase phase, {int? attemptId}) {
    if (!isAttemptCurrent(txid, attemptId)) return;
    final notifier = _phases[txid];
    if (notifier == null || notifier.value == phase) return;
    qoe.phase(txid, phase.name);
    notifier.value = phase;
    _notifiers[txid]?.value = 0;
  }

  /// Прогресс ЭТАПА СЖАТИЯ (0..100 от `video_compress`). Отдельно от
  /// [reportActiveProgress], потому что тот принадлежит HTTP-отдаче и
  /// выставляет `_realProgressTxids` — а сжатие к отдаче отношения не имеет.
  /// Монотонность внутри этапа обязательна: назад не откатываемся.
  void reportCompressProgress(String txid, double percent) {
    if (_phases[txid]?.value != UploadPhase.compressing) return;
    final notifier = _notifiers[txid];
    if (notifier == null) return;
    final value = (percent / 100).clamp(0.0, 1.0);
    if (value < notifier.value) return;
    notifier.value = value;
  }

  /// Поднять notifier по id (`event.eventId`). Возвращает null, если
  /// загрузка не идёт.
  ValueNotifier<double>? byId(String id) => _notifiers[id];

  /// Удалить notifier (вызывается после complete/error). Disposed
  /// notifier более не используется виджетами.
  void unregister(String txid) {
    qoe.drop(txid);
    final n = _notifiers.remove(txid);
    n?.dispose();
    _phases.remove(txid)?.dispose();
    _realProgressTxids.remove(txid);
    _cancelledTxids.remove(txid);
    _cancelHandlers.remove(txid);
    if (_activeTxid == txid) _activeTxid = null;
    // ВНИМАНИЕ: _errorReasons НЕ чистим здесь. `_UploadRetryOverlay`/значок
    // ошибки бабла читают причину ПОСЛЕ того, как событие ушло в
    // `EventStatus.error` (а это происходит уже после unregister в finally
    // send_file_dialog). Причина снимается на следующей попытке отправки
    // (register) — двухфазный lifecycle.
  }

  /// Сохранить человекочитаемую причину терминальной ошибки отправки по `txid`
  /// (== `event.eventId` pending-события). Читают виджеты ленты для тултипа.
  void reportError(String txid, String reason) => _errorReasons[txid] = reason;

  /// Причина последней терминальной ошибки отправки по id события, или null.
  String? errorFor(String id) => _errorReasons[id];

  /// Сохранить КЛАСС ошибки отправки (terminal/transient) по `txid`.
  /// Заполняется в точке `catchError` отправки, где исключение ещё живо
  /// (`classifyUploadError(e)`) — на самом `Event` в статусе error errcode НЕ
  /// хранится, поэтому решить «ретраить ли» позже можно только по этой записи.
  void reportErrorKind(String txid, UploadErrorKind kind) =>
      _errorKinds[txid] = kind;

  /// Класс последней ошибки отправки по id события, или null (запись не
  /// делалась — напр. сетевой обрыв ДО ответа: трактуем как transient).
  UploadErrorKind? errorKindFor(String id) => _errorKinds[id];

  /// Снять записанный класс ошибки по `txid`. Зовётся при РУЧНОМ «отправить
  /// повторно»: иначе устаревший `terminal` (напр. от 403 квоты, которую уже
  /// подняли) навсегда блокировал бы АВТО-ретрай этого события, даже если
  /// следующий сбой был сетевым (transient). После сброса kind=null → авто-
  /// ретрай снова доверяет дефолту (null=transient).
  void clearErrorKind(String txid) => _errorKinds.remove(txid);

  /// Серия отправки забирает txid'ы во владение (см. [_ownedBySeries]).
  void claimForSeries(Iterable<String> txids) {
    _ownedBySeries.addAll(txids);
    seriesChanges.value++;
  }

  /// Серия закончилась — повтор этих txid снова доступен всем механизмам.
  /// Сигнал [seriesChanges] будит оверлеи: упавшие члены сразу рисуют ↻.
  void releaseFromSeries(Iterable<String> txids) {
    _ownedBySeries.removeAll(txids);
    seriesChanges.value++;
  }

  /// Тикает на каждом захвате/релизе серии. Оверлеи пузырей и плиток
  /// пересчитывают по нему «↻ или прогресс»: статус события при релизе не
  /// меняется, и без сигнала ↻ появился бы лишь при случайной перерисовке.
  final ValueNotifier<int> seriesChanges = ValueNotifier<int>(0);

  /// Владеет ли этим id идущая серия отправки.
  bool isOwnedBySeries(String id) => _ownedBySeries.contains(id);

  /// Запросить отмену загрузки по `txid`. Флаг читает
  /// [UploadProgressHttpClient]: на ближайшем чанке тела отдача обрывается
  /// `MatrixException`-ом (терминальная ошибка для retry-цикла
  /// `room.sendFileEvent` — иначе SDK повторял бы заливку до
  /// `sendTimelineEventTimeout`). Удаление самого pending-события из ленты —
  /// отдельно — [cancelPendingSend] делает оба шага разом.
  void requestCancel(String txid, {Room? room}) {
    _cancelledTxids.add(txid);
    if (room != null) {
      CanceledPutReconciler.instance.registerCancelScope(room, txid);
    }
    PendingUploadDraftStore.instance.detachForCancel(txid);
    qoe.canceled(txid);
    triggerCancelHandlers(txid);
  }

  /// Файл серии ушёл на сервер — итог попытки для маяка.
  void reportSent(String txid) => qoe.sent(txid);

  /// Окончательный провал попытки (подготовка или заливка) — итог для маяка.
  /// [kind] — закрытый класс (`terminal`/`transient`/`prepare`).
  void reportFailed(String txid, String kind) =>
      qoe.failed(txid, errorKind: kind);

  /// Запрошена ли отмена для этого `txid`.
  bool isCancelled(String txid) => _cancelledTxids.contains(txid);

  /// Запрошена ли отмена для текущего активного txid (для HTTP-клиента,
  /// который знает только про активную отдачу).
  bool get isActiveCancelled {
    final txid = _activeTxid;
    return txid != null && _cancelledTxids.contains(txid);
  }

  /// Назначить `txid`, к которому `UploadProgressHttpClient` привяжет
  /// отчёты о реальном прогрессе. Вызывается перед началом отдачи файла.
  void markActive(String? txid) => _activeTxid = txid;

  /// Реальный прогресс отдачи тела запроса (`sent`/`total` байт) для
  /// конкретного `txid` (используется из zone `UploadStallGuard.currentTxid` —
  /// исключает гонку глобального `_activeTxid` при параллельных отправках).
  void reportProgressFor(String txid, int sent, int total, {int? attemptId}) {
    if (total <= 0) return;
    if (!isAttemptCurrent(txid, attemptId)) return;
    if (isSendCanceled(txid)) return;
    final notifier = _notifiers[txid];
    if (notifier == null) return;
    _realProgressTxids.add(txid);
    // Кап 0.99: «все байты отданы в сокет» ≠ «сервер принял и подтвердил».
    // 100% показываем только фактом исчезновения overlay-я (unregister
    // после успешного ответа сервера) — иначе пользователь видит «100%»,
    // пока загрузка на деле ещё висит.
    notifier.value = (sent / total).clamp(0.0, 0.99);
  }

  /// Реальный прогресс отдачи тела запроса (`sent`/`total` байт) для
  /// активного txid. Источник — `UploadProgressHttpClient`.
  void reportActiveProgress(int sent, int total) {
    final txid = _activeTxid;
    if (txid == null) return;
    reportProgressFor(txid, sent, total);
  }

  /// Пришёл ли по этому txid хотя бы один отчёт реального прогресса.
  /// Если да — псевдо-прогресс по этому txid должен замолчать.
  bool hasRealProgress(String txid) => _realProgressTxids.contains(txid);
}

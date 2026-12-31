import 'dart:async' show unawaited;
import 'dart:io' show FileSystemException;

import 'package:flutter/foundation.dart';

import 'package:matrix/matrix.dart';

import 'package:liza/utils/compress_image.dart';
import 'package:liza/utils/mxc_uri_validator.dart';
import 'package:liza/utils/pending_media_ledger.dart';
import 'package:liza/utils/pending_outbox_store.dart';
import 'package:liza/utils/staged_media_sender.dart';
import 'package:liza/utils/upload_progress_tracker.dart';
import 'package:liza/utils/upload_stall_guard.dart';

/// Пре-эмит pending-события вложения в ленту — ДО тяжёлой подготовки файла.
///
/// **Зачем.** `room.sendFileEvent` (SDK `matrix`) первым же действием кладёт
/// placeholder в ленту через `_handleFakeSync` — это и есть «пузырь появился».
/// Но принимает он УЖЕ ГОТОВЫЙ `MatrixFile` с байтами в памяти. Поэтому на
/// mobile пузырь возникал только после извлечения постера + полного транскода
/// 720p + `readAsBytes()`: замерено покадрово 6.9 с от тапа «Прислать», из них
/// 6.3 с экран без единого индикатора. Отправитель считал, что отправка не
/// сработала.
///
/// **Как.** Мы эмитим ТОТ ЖЕ самый placeholder сами и заранее, с тем же `txid`.
/// Когда через несколько секунд SDK эмитнет свой, `Timeline._findEvent` матчит
/// по `event_id` **или** `transaction_id` и заменяет событие НА МЕСТЕ — второго
/// пузыря не возникает по построению, а не «потому что мы аккуратно сняли
/// первый». Лента (`chat_event_list.dart`) не трогается вообще: для неё это
/// обычное событие таймлайна, со штатными галереей, тредами, фильтрами и
/// аватарками прочтения.
///
/// **Инвариант:** [buildPendingAttachmentSync] обязан оставаться ЗЕРКАЛОМ
/// `SyncUpdate` из `room.sendFileEvent`. Меняется только момент времени, не
/// поведение. Расхождение здесь = расхождение пузыря до и после замены.

/// Ключ статуса отправки в `unsigned` — тот же, что использует SDK
/// (`room.dart`, `messageSendingStatusKey`). Импортируется из пакета.
SyncUpdate buildPendingAttachmentSync({
  required String roomId,
  required String senderId,
  required String txid,
  required String msgtype,
  required String name,
  required Map<String, dynamic> info,
  Map<String, dynamic>? extraContent,
  int? shrinkImageMaxDimension,
  String? threadRootEventId,
  String? threadLastEventId,
}) {
  return SyncUpdate(
    nextBatch: '',
    rooms: RoomsUpdate(
      join: {
        roomId: JoinedRoomUpdate(
          timeline: TimelineUpdate(
            events: [
              MatrixEvent(
                content: {
                  'msgtype': msgtype,
                  'body': name,
                  'filename': name,
                  'info': info,
                  if (extraContent != null) ...extraContent,
                  // Тред-связь по формуле SDK (`room.dart`, ветка
                  // `threadRootEventId != null` внутри `sendEvent`). Сам
                  // плейсхолдер `sendFileEvent` её НЕ несёт — SDK добавляет
                  // связь позже, вторым fake-sync'ом. Нам ждать нельзя: без
                  // `m.relates_to` `filterByVisibleInGui(threadId:)`
                  // выбрасывает событие из ленты треда и оставляет в
                  // основной — то есть на всё окно подготовки пузырь виден
                  // не там, где отправляли. `in_reply_to` из диалога
                  // отправки не приходит никогда, поэтому
                  // `is_falling_back` здесь всегда true.
                  if (threadRootEventId != null)
                    'm.relates_to': {
                      'event_id': threadRootEventId,
                      'rel_type': RelationshipTypes.thread,
                      'is_falling_back': true,
                      if (threadLastEventId != null)
                        'm.in_reply_to': {'event_id': threadLastEventId},
                    },
                },
                type: EventTypes.Message,
                eventId: txid,
                senderId: senderId,
                originServerTs: DateTime.now(),
                unsigned: {
                  messageSendingStatusKey: EventStatus.sending.intValue,
                  'transaction_id': txid,
                  // Зеркало `FileSendRequestCredentials.toJson()`. Сам класс
                  // SDK НЕ экспортирует из `package:matrix/matrix.dart`
                  // (лежит в `src/utils/`), поэтому воспроизводим его форму
                  // здесь. `in_reply_to`/`edit_event_id` из диалога отправки
                  // не приходят никогда — их тут нет намеренно.
                  if (shrinkImageMaxDimension != null)
                    'shrink_image_max_dimension': shrinkImageMaxDimension,
                  if (extraContent != null) 'extra_content': extraContent,
                },
              ),
            ],
          ),
        ),
      },
    ),
  );
}

/// Кладёт пре-эмитнутое событие в ленту и БД.
///
/// Обёртка в `database.transaction` — точное зеркало приватного
/// `Room._handleFakeSync`, который делает ровно это. `Client.handleSync`
/// помечен в SDK как «для тестовых утилит», но сам SDK зовёт его в проде из
/// `Event.cancelSend()` — прецедент есть, и дрейф здесь осознанный.
Future<void> emitPendingAttachment(Room room, SyncUpdate update) =>
    room.client.database.transaction(() => room.client.handleSync(update));

/// Снимает пре-эмитнутое событие, если подготовка не дошла до `sendFileEvent`.
///
/// **Только `cancelSend()`, НИКОГДА не перевод в `EventStatus.error`.** Событие
/// в статусе error, у которого нет байтов в `room.pendingSendFiles`,
/// попадает под `isUnresendableMissingMedia` → тост «файл больше недоступен»,
/// мёртвая кнопка повтора, и невидимость для `FailedSendRetryService` (тот
/// итерирует именно `pendingSendFiles.keys`). Это ровно LABA-2239 и
/// страж `RL-resend-missing-media-guard`. Error-статус законен только с того
/// момента, когда байтами владеет сам `sendFileEvent`.
Future<void> withdrawPendingAttachment(Room room, String txid) async {
  try {
    final event = await room.getEventById(txid);
    if (event == null || !event.status.isSending) return;
    await event.cancelSend();
  } catch (e, s) {
    // Событие могли уже снять (крестик на бабле — тоже fire-and-forget).
    Logs().w('Не удалось снять pending-вложение $txid', e, s);
  }
}

// ---------------------------------------------------------------------------
// Байты отправки по txid (замена `Room.sendingFilePlaceholders` из matrix 4.1)
// ---------------------------------------------------------------------------
//
// matrix 7.0 убрал in-memory `sendingFilePlaceholders`/`sendingFileThumbnails`:
// `sendFileEvent` пишет байты в файловый кэш БД (`cache://file/<txid>`,
// `cache://thumbnail/<txid>`). Этот кэш нам не заменяет словарь по трём
// причинам:
// 1. Он асинхронный, а решения «есть ли что досылать» принимаются синхронно
//    в build (↻ на пузыре, [isUnresendableMissingMedia]).
// 2. Без `fileStorageLocation` (весь Web, тестовая БД) `storeFile` — no-op:
//    байты упавшей заливки терялись бы сразу, и ↻ был бы невозможен.
// 3. `Event.sendAgain` и `downloadAndDecryptAttachment` у неотправленного
//    события без байтов в кэше зовут `cancelSend()` — сообщение исчезает
//    (ровно LABA-2239). Поэтому повтор идёт через [resendPendingFile], а
//    превью — через [pendingSendFile]/[pendingSendThumbnail], без SDK.
// Время жизни — как у прежнего поля `Room`: Expando на объекте комнаты.

final _pendingFiles = Expando<Map<String, MatrixFile>>('pendingSendFiles');
final _pendingThumbnails = Expando<Map<String, MatrixImageFile>>(
  'pendingSendThumbnails',
);

Uri _cacheUri(String host, String txid) =>
    Uri(scheme: 'cache', host: host, path: txid);

extension PendingSendBytes on Room {
  /// Байты отправляемых файлов по txid: живут с начала отправки и после её
  /// сбоя (для ↻), снимаются после ответа сервера и при отмене.
  Map<String, MatrixFile> get pendingSendFiles => _pendingFiles[this] ??= {};

  /// Превью отправляемых файлов по txid (постер видео, уменьшенное фото).
  Map<String, MatrixImageFile> get pendingSendThumbnails =>
      _pendingThumbnails[this] ??= {};
}

/// Байты неотправленного [event] без побочных эффектов SDK: сначала память,
/// затем долговечный [PendingOutboxStore], затем файловый кэш SDK.
Future<MatrixFile?> pendingSendFile(Event event) async {
  final inMemory = event.room.pendingSendFiles[event.eventId];
  if (inMemory != null) return inMemory;
  final txid = event.transactionId ?? event.eventId;
  final durable = await PendingOutboxStore.instance.read(txid);
  final bytes =
      durable.bytes ??
      await event.room.client.database.getFile(_cacheUri('file', txid));
  if (bytes == null) return null;
  return MatrixFile(
    bytes: bytes,
    name: event.content.tryGet<String>('filename') ?? event.body,
    mimeType: event.attachmentMimetype,
  );
}

/// Превью неотправленного [event]: память, затем долговечный
/// [PendingOutboxStore], затем файловый кэш SDK.
Future<MatrixImageFile?> pendingSendThumbnail(Event event) async {
  final inMemory = event.room.pendingSendThumbnails[event.eventId];
  if (inMemory != null) return inMemory;
  final txid = event.transactionId ?? event.eventId;
  final durable = await PendingOutboxStore.instance.readThumbnail(txid);
  final bytes =
      durable.bytes ??
      await event.room.client.database.getFile(_cacheUri('thumbnail', txid));
  if (bytes == null) return null;
  return MatrixImageFile(
    bytes: bytes,
    name: event.content.tryGet<String>('filename') ?? event.body,
    mimeType: event.thumbnailMimetype,
  );
}

/// Освободить байты отправки [txid]: память, долговечный outbox и файловый
/// кэш SDK (после отмены они висели бы до перезапуска, а на диске — до 30 дн).
///
/// При переданном [expectedAttemptId] проверяет поколение ДО очистки RAM и
/// передаёт поколение в сериализованную очередь [PendingOutboxStore.delete],
/// чтобы поздний callback попытки A не уничтожил данные попытки B (AC-41/AC-47).
/// При [preserveCancelBarrier] сохраняет tombstone отмены в [PendingMediaLedger]
/// (AC-42 / AC-45).
Future<void> dropPendingSendBytes(
  Room room,
  String txid, {
  int? expectedAttemptId,
  bool preserveCancelBarrier = false,
}) async {
  if (expectedAttemptId != null &&
      !UploadProgressTracker.instance.isAttemptCurrent(
        txid,
        expectedAttemptId,
      )) {
    return;
  }
  if (!preserveCancelBarrier) {
    PendingMediaLedger.instance.forget(txid);
  }
  final draftKey = DraftKey(room.client.clientName, room.id, txid);
  if (preserveCancelBarrier) {
    PendingUploadDraftStore.instance.detachForCancel(txid);
  } else {
    PendingUploadDraftStore.instance.clearForAttempt(
      draftKey,
      attemptId: expectedAttemptId,
    );
  }
  room.pendingSendFiles.remove(txid);
  room.pendingSendThumbnails.remove(txid);
  await PendingOutboxStore.instance.delete(
    txid,
    expectedGeneration: expectedAttemptId,
  );
  if (expectedAttemptId != null &&
      !UploadProgressTracker.instance.isAttemptCurrent(
        txid,
        expectedAttemptId,
      )) {
    return;
  }
  final db = room.client.database;
  try {
    await db.deleteFile(_cacheUri('file', txid));
    await db.deleteFile(_cacheUri('thumbnail', txid));
  } catch (e) {
    Logs().v('[pending-send] не удалось удалить кэш $txid: ${e.runtimeType}');
  }
}

/// `StagedMediaSender.send` с долговечным сохранением байтов в
/// [PendingOutboxStore] и [PendingSendBytes] (LABA-3373 P0-6 / LABA-3440).
///
/// При подтверждённом `eventId != null` или явной отмене обязательство и
/// локальная копия снимаются (с сохранением барьера отмены и идемпотентной
/// компенсацией `redactEvent` при поздней доставке). При возвращённом `null`
/// без отмены сохраняем байты и подтверждённый `PendingUploadDraft` для повтора.
Future<String?> sendFileEventWithPendingBytes(
  Room room,
  MatrixFile file, {
  required String txid,
  int? attemptId,
  Event? inReplyTo,
  String? editEventId,
  MatrixImageFile? thumbnail,
  Map<String, dynamic>? extraContent,
  String? threadRootEventId,
  String? threadLastEventId,
}) async {
  if (isSendCanceled(txid)) return null;
  final effectiveAttemptId =
      attemptId ?? UploadProgressTracker.instance.beginAttempt(txid);
  room.pendingSendFiles[txid] = file;
  if (thumbnail != null) room.pendingSendThumbnails[txid] = thumbnail;
  PendingMediaLedger.instance.track(
    room.id,
    txid,
    clientName: room.client.clientName,
    deviceId: room.client.deviceID,
    kind: file is MatrixAudioFile ? 'voice' : 'media',
    threadRootEventId: threadRootEventId,
    threadLastEventId: threadLastEventId,
    inReplyToId: inReplyTo?.eventId,
  );
  // До вызова SDK сохраняем долговечную копию с меткой поколения
  // `effectiveAttemptId` (переживает очистку SDK-кэша при eventId == null,
  // перезапуск процесса и защищена от позднего удаления попыткой A — AC-47).
  if (!kIsWeb && file.bytes.length <= PendingOutboxStore.maxPersistedBytes) {
    var status = await PendingOutboxStore.instance.saveWithStatus(
      txid,
      file.bytes,
      thumbnailBytes: thumbnail?.bytes,
      generation: effectiveAttemptId,
    );
    if (status == PendingOutboxSaveStatus.failed) {
      status = await PendingOutboxStore.instance.saveWithStatus(
        txid,
        file.bytes,
        thumbnailBytes: thumbnail?.bytes,
        generation: effectiveAttemptId,
      );
    }
    if (status == PendingOutboxSaveStatus.failed) {
      Logs().e(
        '[pending-outbox] persist failed before SDK send '
        '(size=${file.bytes.length}); aborting SDK call to preserve bytes',
      );
      throw const FileSystemException(
        'Unable to persist pending attachment copy before send',
      );
    }
  }
  if (isSendCanceled(txid)) {
    await dropPendingSendBytes(
      room,
      txid,
      expectedAttemptId: effectiveAttemptId,
      preserveCancelBarrier: true,
    );
    return null;
  }
  final String? eventId;
  try {
    // Реальный SDK `Room` (все боевые отправки) идёт через `StagedMediaSender`
    // с явными ролями main/thumbnail, переиспользованием MXC и E2EE-ключей и
    // единым бюджетом POST (LABA-3440). Тестовые подклассы `Room`, которые
    // переопределяют `sendFileEvent`, сохраняют совместимость напрямую.
    final useStaged = room.runtimeType == Room;
    eventId = await withSendingTxidHeld(
      room,
      txid,
      attemptId: effectiveAttemptId,
      () => useStaged
          ? StagedMediaSender.send(
              room: room,
              file: file,
              txid: txid,
              attemptId: effectiveAttemptId,
              inReplyTo: inReplyTo,
              editEventId: editEventId,
              thumbnail: thumbnail,
              extraContent: extraContent,
              threadRootEventId: threadRootEventId,
              threadLastEventId: threadLastEventId,
            )
          : room.sendFileEvent(
              file,
              txid: txid,
              inReplyTo: inReplyTo,
              editEventId: editEventId,
              thumbnail: thumbnail,
              extraContent: extraContent,
              threadRootEventId: threadRootEventId,
              threadLastEventId: threadLastEventId,
            ),
    );
  } catch (e) {
    // При удержании txid параллельных попыток быть не должно. Если строка
    // появится в логах — поздняя ошибка перезаписала доставленное сообщение,
    // и рядом с ним висит пузырь с «!».
    if (_deliveredTxids[room]?.contains(txid) ?? false) {
      Logs().w(
        '[send-zombie] упала попытка уже доставленного $txid: '
        '${e.runtimeType}',
      );
    }
    if (isSendCanceled(txid)) {
      unawaited(CanceledPutReconciler.instance.onCanceled(room, txid));
      await dropPendingSendBytes(
        room,
        txid,
        expectedAttemptId: effectiveAttemptId,
        preserveCancelBarrier: true,
      );
    }
    rethrow;
  }
  if (eventId != null) {
    // Поздняя отмена прямо во время `PUT /send` (работает и для голосовых,
    // и для фото/файлов — LABA-3373 P0-4 / LABA-3440 AC-45): отзываем событие
    // единой идемпотентной компенсацией с ретраями и очищаем тяжёлые байты,
    // сохраняя барьер отмены.
    final reconciler = CanceledPutReconciler.instance;
    if (reconciler.isCanceledForRoom(room, txid)) {
      unawaited(reconciler.compensateCanceledEvent(room, txid, eventId));
      await dropPendingSendBytes(
        room,
        txid,
        expectedAttemptId: effectiveAttemptId,
        preserveCancelBarrier: true,
      );
      return null;
    }
    if (isSendCanceled(txid)) {
      Logs().w(
        '[cancel-reconcile] пропущена компенсация $txid/$eventId: '
        'отмена для комнаты ${room.id} не подтверждена',
      );
    }
    final delivered = _deliveredTxids[room] ??= {};
    // Нужен только для лога `[send-zombie]` — держим последние, не все.
    if (delivered.length >= 200) delivered.remove(delivered.first);
    delivered.add(txid);
    await dropPendingSendBytes(
      room,
      txid,
      expectedAttemptId: effectiveAttemptId,
    );
    return eventId;
  }
  if (isSendCanceled(txid)) {
    unawaited(CanceledPutReconciler.instance.onCanceled(room, txid));
    await dropPendingSendBytes(
      room,
      txid,
      expectedAttemptId: effectiveAttemptId,
      preserveCancelBarrier: true,
    );
    return null;
  }
  // `eventId == null` без отмены: SDK мог вернуть null по таймауту/фону/
  // all_down. Сохраняем обязательство в журнале, долговечную копию на диске и
  // RAM-плейсхолдер (если попытка всё ещё актуальна — AC-41).
  if (UploadProgressTracker.instance.isAttemptCurrent(
    txid,
    effectiveAttemptId,
  )) {
    room.pendingSendFiles[txid] = file;
    if (thumbnail != null) room.pendingSendThumbnails[txid] = thumbnail;
  }
  return null;
}

// ---------------------------------------------------------------------------
// Удержание txid в очереди отправки SDK (ложный «!» на медленной заливке)
// ---------------------------------------------------------------------------
//
// Конструктор `Event` SDK (`event.dart`, ветка `status.isSending`) переводит
// событие старше `client.sendTimelineEventTimeout` (у нас 30 с) в
// `EventStatus.error`, если его txid нет в `room.sendingQueueEventsByTxId`.
// `sendFileEvent` кладёт txid туда только в `sendEvent` — ПОСЛЕ заливки.
// Поэтому любая заливка дольше 30 с (голосовое на плохой сети, видео) получала
// «!», хотя шла дальше. ↻ или авто-досыл запускали вторую попытку параллельно
// первой: вторая доставляла, поздняя ошибка первой оставляла рядом пузырь с
// «!» (жалоба 26.11: голосовое 12:12 доставлено в 12:14:55, у отправителя «!»).
// Держим txid в списке, пока отправкой владеет живой код. Читатель списка в
// SDK один — этот конструктор; очерёдность `sendingQueue` не трогаем.

/// Предохранитель: зависшая подготовка не держит txid дольше сетевого
/// таймаута клиента (`client_manager.dart`). Истечение ленивое — проверяется
/// при каждом обращении к удержаниям комнаты (следующая отправка, ↻,
/// авто-досыл): живой `Timer` на 30 мин держал бы процесс и ронял
/// widget-тесты («A Timer is still pending»). Дальше событие честно уходит в
/// error штатным путём SDK.
const sendingTxidHoldLimit = Duration(minutes: 30);

/// Часы удержаний; тесты подменяют, чтобы проверить предохранитель.
@visibleForTesting
DateTime Function() sendingTxidHoldClock = DateTime.now;

final _heldTxids = Expando<Map<String, ({DateTime since, Object token})>>(
  'heldSendingTxids',
);
final _deliveredTxids = Expando<Set<String>>('deliveredSendingTxids');

Map<String, ({DateTime since, Object token})> _liveHolds(Room room) {
  final held = _heldTxids[room] ??= {};
  final now = sendingTxidHoldClock();
  final expired = [
    for (final e in held.entries)
      if (now.difference(e.value.since) > sendingTxidHoldLimit) e.key,
  ];
  for (final txid in expired) {
    Logs().w(
      '[send-hold] $txid удерживался дольше '
      '${sendingTxidHoldLimit.inMinutes} мин — снимаю',
    );
    held.remove(txid);
    room.sendingQueueEventsByTxId.remove(txid);
  }
  return held;
}

extension SendingTxidHold on Room {
  /// txid сейчас отправляет живой код — второй попытки не начинать.
  bool isSendingTxidHeld(String txid) => _liveHolds(this).containsKey(txid);
}

/// Удерживает [txid] в очереди SDK. Токен — удержание взял этот вызов и он
/// же обязан снять его [releaseSendingTxid]; null — txid уже удерживает
/// внешний владелец (серия диалога), снимать не нам.
Object? holdSendingTxid(Room room, String txid) {
  final held = _liveHolds(room);
  if (held.containsKey(txid)) return null;
  room.sendingQueueEventsByTxId.add(txid);
  final token = Object();
  held[txid] = (since: sendingTxidHoldClock(), token: token);
  return token;
}

/// Отсчитывает предохранитель заново: серия вложений берёт удержания сразу на
/// все файлы, а очередь до последнего может идти дольше [sendingTxidHoldLimit].
void refreshSendingTxidHolds(Room room, Iterable<String> txids) {
  final held = _heldTxids[room];
  if (held == null) return;
  final now = sendingTxidHoldClock();
  for (final txid in txids) {
    final hold = held[txid];
    if (hold != null) held[txid] = (since: now, token: hold.token);
  }
}

/// Снимает удержание [txid]. С [token] — только своё: если предохранитель
/// уже снял удержание и txid взял повтор, поздний `finally` первой попытки
/// чужое не трогает. `List.remove` убирает одно вхождение: копию самого SDK
/// (`sendEvent`) он снимает сам.
void releaseSendingTxid(Room room, String txid, [Object? token]) {
  final held = _liveHolds(room);
  final hold = held[txid];
  if (hold == null || (token != null && !identical(hold.token, token))) {
    return;
  }
  held.remove(txid);
  room.sendingQueueEventsByTxId.remove(txid);
}

/// [send] с удержанием [txid] на всё время отправки. [send] идёт в zone с
/// txid: так сторож простоя заливки ([UploadStallGuard]) и статистика
/// отправки видят, чья это заливка, — у всех путей `sendFileEvent` (диалог,
/// голосовое, сторис, вставка из буфера, повтор через `sendAgain`).
Future<T> withSendingTxidHeld<T>(
  Room room,
  String txid,
  Future<T> Function() send, {
  int? attemptId,
}) async {
  final token = holdSendingTxid(room, txid);
  try {
    return await UploadStallGuard.runWithContext(
      txid: txid,
      attemptId: attemptId,
      body: send,
    );
  } finally {
    if (token != null) releaseSendingTxid(room, txid, token);
  }
}

/// Вернуть в память байты упавшей отправки после перезапуска: журнал знает
/// txid, байты — в [PendingOutboxStore] или кэше SDK. При временной ошибке
/// диска запись журнала НЕ снимается; при подтверждённом отсутствии байтов
/// запись снимается, и событие становится честным «файл недоступен».
MatrixFile _reconstructMatrixFile(Event event, Uint8List bytes) {
  final name = event.content.tryGet<String>('filename') ?? event.body;
  final mime = event.attachmentMimetype;
  switch (event.messageType) {
    case MessageTypes.Audio:
      return MatrixAudioFile(bytes: bytes, name: name, mimeType: mime);
    case MessageTypes.Image:
      return MatrixImageFile(bytes: bytes, name: name, mimeType: mime);
    case MessageTypes.Video:
      return MatrixVideoFile(bytes: bytes, name: name, mimeType: mime);
    default:
      return MatrixFile(bytes: bytes, name: name, mimeType: mime);
  }
}

Future<bool> restorePendingBytes(Event event) async {
  final room = event.room;
  final txid = event.eventId;
  if (PendingMediaLedger.instance.isCanceled(txid)) return false;
  if (room.pendingSendFiles[txid] != null) return true;
  if (!PendingMediaLedger.instance.isRestorable(txid)) return false;
  final durable = await PendingOutboxStore.instance.read(
    event.transactionId ?? txid,
  );
  if (durable.bytes != null) {
    room.pendingSendFiles[txid] = _reconstructMatrixFile(event, durable.bytes!);
    final thumbnail = await pendingSendThumbnail(event);
    if (thumbnail != null) room.pendingSendThumbnails[txid] = thumbnail;
    return true;
  }
  final file = await pendingSendFile(event);
  if (file == null) {
    // Забываем запись только при подтверждённом отсутствии файла (или на
    // платформе без outbox), НИКОГДА при временной ошибке ФС (LABA-3373 P0-3).
    if (durable.status != PendingOutboxReadStatus.transientError) {
      PendingMediaLedger.instance.forget(txid);
    }
    return false;
  }
  room.pendingSendFiles[txid] = file;
  final thumbnail = await pendingSendThumbnail(event);
  if (thumbnail != null) room.pendingSendThumbnails[txid] = thumbnail;
  return true;
}

/// Повтор упавшей отправки [event] с тем же `txid` (идемпотентность).
/// Сохраняет reply, edit, thread-связи, не повторяет отменённое и, если медиа
/// уже залито на сервер (`attachmentMxcUrl != null`), повторяет только
/// подтверждение события `PUT /send` без повторного `POST /upload`
/// (LABA-3373 P1-1).
Future<String?> resendPendingFile(Event event) async {
  final room = event.room;
  final txid = event.transactionId ?? event.eventId;
  if (PendingMediaLedger.instance.isCanceled(event.eventId) ||
      PendingMediaLedger.instance.isCanceled(txid)) {
    return null;
  }
  final isMediaMessage =
      event.messageType == MessageTypes.Audio ||
      event.messageType == MessageTypes.Image ||
      event.messageType == MessageTypes.Video ||
      event.messageType == MessageTypes.File;
  if (!isMediaMessage) {
    // Текстовое событие: повторяем напрямую через `event.sendAgain()`, никогда
    // не пытаясь восстанавливать файл (LABA-3373 NEW-P1-1).
    return withSendingTxidHeld(room, txid, event.sendAgain);
  }
  // Новая пользовательская сессия ручного/авто повтора — сбрасываем бюджет POST
  // (сохраняя уже подтверждённый MXC в PendingUploadDraftStore).
  UploadPostBudget.resetSession(room.client.clientName, room.id, txid);
  final attemptId = UploadProgressTracker.instance.beginAttempt(txid);
  // P1-1 / AC-39: если вложение уже загружено на сервер (валидный url или
  // encrypted file.url присутствует в event.content), повторяем отправку
  // события с тем же txid напрямую без повторного POST /upload, соблюдая
  // отмену и идемпотентную компенсацию поздней доставки.
  final uploadedMxc = event.attachmentMxcUrl;
  if (event.status.isError &&
      uploadedMxc != null &&
      isValidMxcUri(uploadedMxc)) {
    if (isSendCanceled(event.eventId) || isSendCanceled(txid)) return null;
    PendingMediaLedger.instance.recordUploadedMxc(txid, uploadedMxc.toString());
    final sentId = await withSendingTxidHeld(
      room,
      txid,
      attemptId: attemptId,
      () => room.sendEvent(
        Map<String, dynamic>.from(event.content),
        txid: txid,
      ),
    );
    if (sentId != null) {
      final reconciler = CanceledPutReconciler.instance;
      if (reconciler.isCanceledForRoom(room, txid) ||
          reconciler.isCanceledForRoom(room, event.eventId)) {
        final canceledTx = reconciler.isCanceledForRoom(room, txid)
            ? txid
            : event.eventId;
        unawaited(reconciler.compensateCanceledEvent(room, canceledTx, sentId));
        await dropPendingSendBytes(
          room,
          event.eventId,
          expectedAttemptId: attemptId,
          preserveCancelBarrier: true,
        );
        return null;
      }
      if (isSendCanceled(txid) || isSendCanceled(event.eventId)) {
        Logs().w(
          '[cancel-reconcile] пропущена компенсация resend $txid/$sentId: '
          'отмена для комнаты ${room.id} не подтверждена',
        );
      }
      await dropPendingSendBytes(
        room,
        event.eventId,
        expectedAttemptId: attemptId,
      );
    } else if (isSendCanceled(txid) || isSendCanceled(event.eventId)) {
      unawaited(CanceledPutReconciler.instance.onCanceled(room, txid));
      await dropPendingSendBytes(
        room,
        event.eventId,
        expectedAttemptId: attemptId,
        preserveCancelBarrier: true,
      );
    }
    return sentId;
  }
  if (event.status.isError &&
      room.pendingSendFiles[event.eventId] == null &&
      PendingMediaLedger.instance.isRestorable(event.eventId) &&
      !await restorePendingBytes(event)) {
    throw const PendingMediaBytesMissingException();
  }
  final file = room.pendingSendFiles[event.eventId];
  if (file == null || !event.status.isError) {
    // Текстовое событие или файл из кэша SDK — тот же `txid` под удержанием.
    return withSendingTxidHeld(room, txid, event.sendAgain);
  }
  final unsigned = event.unsigned ?? const <String, Object?>{};
  final inReplyToId =
      unsigned.tryGet<String>('in_reply_to') ??
      PendingMediaLedger.instance.inReplyToFor(txid);
  final inReplyTo = inReplyToId == null
      ? null
      : await room.getEventById(inReplyToId);
  final relates = event.content.tryGetMap<String, dynamic>('m.relates_to');
  String? relThreadRoot;
  String? relThreadLast;
  if (relates != null && relates['rel_type'] == RelationshipTypes.thread) {
    final ev = relates['event_id'];
    if (ev is String) relThreadRoot = ev;
    final reply = relates['m.in_reply_to'];
    if (reply is Map && reply['event_id'] is String) {
      relThreadLast = reply['event_id'] as String;
    }
  }
  final threadRoot =
      PendingMediaLedger.instance.threadRootFor(txid) ?? relThreadRoot;
  final threadLast =
      PendingMediaLedger.instance.threadLastFor(txid) ?? relThreadLast;
  // В очереди старых сборок могли остаться исходник и указание уменьшить
  // его в SDK. Новые отправки уже хранят подготовленные байты.
  final dimension = unsigned.tryGet<int>('shrink_image_max_dimension');
  final prepared = file is MatrixImageFile && dimension != null
      ? await prepareImageForUpload(room.client, file, dimension)
      : file;
  return sendFileEventWithPendingBytes(
    room,
    prepared,
    txid: txid,
    attemptId: attemptId,
    thumbnail: room.pendingSendThumbnails[event.eventId],
    inReplyTo: inReplyTo,
    editEventId: unsigned.tryGet<String>('edit_event_id'),
    extraContent: unsigned.tryGetMap<String, dynamic>('extra_content'),
    threadRootEventId: threadRoot,
    threadLastEventId: threadLast,
  );
}

/// Байтов неотправленного вложения нет ни в памяти, ни в файловом кэше SDK
/// (перезапуск приложения, Web). Пузырь остаётся; показать/открыть нечего.
class PendingMediaBytesMissingException implements Exception {
  const PendingMediaBytesMissingException();

  @override
  String toString() => 'PendingMediaBytesMissingException';
}

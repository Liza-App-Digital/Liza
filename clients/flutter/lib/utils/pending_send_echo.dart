import 'package:flutter/foundation.dart';

import 'package:matrix/matrix.dart';

import 'package:liza/utils/pending_media_ledger.dart';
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
/// затем файловый кэш SDK (на native он переживает перезапуск). null — байтов
/// нет нигде; в отличие от SDK, событие при этом НЕ удаляется.
Future<MatrixFile?> pendingSendFile(Event event) async {
  final inMemory = event.room.pendingSendFiles[event.eventId];
  if (inMemory != null) return inMemory;
  final txid = event.transactionId ?? event.eventId;
  final bytes = await event.room.client.database.getFile(
    _cacheUri('file', txid),
  );
  if (bytes == null) return null;
  return MatrixFile(
    bytes: bytes,
    name: event.content.tryGet<String>('filename') ?? event.body,
    mimeType: event.attachmentMimetype,
  );
}

/// Превью неотправленного [event]: память, затем файловый кэш SDK.
Future<MatrixImageFile?> pendingSendThumbnail(Event event) async {
  final inMemory = event.room.pendingSendThumbnails[event.eventId];
  if (inMemory != null) return inMemory;
  final txid = event.transactionId ?? event.eventId;
  final bytes = await event.room.client.database.getFile(
    _cacheUri('thumbnail', txid),
  );
  if (bytes == null) return null;
  return MatrixImageFile(
    bytes: bytes,
    name: event.content.tryGet<String>('filename') ?? event.body,
    mimeType: event.thumbnailMimetype,
  );
}

/// Освободить байты отправки [txid]: память и файловый кэш SDK (после отмены
/// они висели бы до перезапуска, а на диске — до 30 дней).
Future<void> dropPendingSendBytes(Room room, String txid) async {
  PendingMediaLedger.instance.forget(txid);
  room.pendingSendFiles.remove(txid);
  room.pendingSendThumbnails.remove(txid);
  final db = room.client.database;
  try {
    await db.deleteFile(_cacheUri('file', txid));
    await db.deleteFile(_cacheUri('thumbnail', txid));
  } catch (e) {
    Logs().v('[pending-send] не удалось удалить кэш $txid: ${e.runtimeType}');
  }
}

/// `Room.sendFileEvent` с байтами в [PendingSendBytes] — так, как это делал
/// SDK 4.1: кладёт байты ДО отправки (пузырь показывает превью сразу, в т.ч.
/// офлайн), снимает после ответа (успех или `null`), оставляет при исключении
/// (↻ и авто-досыл находят файл). На `null` вызывающий сам решает, вернуть ли
/// байты (LABA-2239) — с учётом отмены (LABA-2622).
Future<String?> sendFileEventWithPendingBytes(
  Room room,
  MatrixFile file, {
  required String txid,
  Event? inReplyTo,
  String? editEventId,
  int? shrinkImageMaxDimension,
  MatrixImageFile? thumbnail,
  Map<String, dynamic>? extraContent,
  String? threadRootEventId,
  String? threadLastEventId,
}) async {
  room.pendingSendFiles[txid] = file;
  if (thumbnail != null) room.pendingSendThumbnails[txid] = thumbnail;
  PendingMediaLedger.instance.track(room.id, txid);
  final String? eventId;
  try {
    eventId = await withSendingTxidHeld(
      room,
      txid,
      () => room.sendFileEvent(
        file,
        txid: txid,
        inReplyTo: inReplyTo,
        editEventId: editEventId,
        shrinkImageMaxDimension: shrinkImageMaxDimension,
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
    rethrow;
  }
  if (eventId != null) {
    final delivered = _deliveredTxids[room] ??= {};
    // Нужен только для лога `[send-zombie]` — держим последние, не все.
    if (delivered.length >= 200) delivered.remove(delivered.first);
    delivered.add(txid);
  }
  PendingMediaLedger.instance.forget(txid);
  room.pendingSendFiles.remove(txid);
  room.pendingSendThumbnails.remove(txid);
  return eventId;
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
  Future<T> Function() send,
) async {
  final token = holdSendingTxid(room, txid);
  try {
    return await UploadStallGuard.runWithTxid(txid, send);
  } finally {
    if (token != null) releaseSendingTxid(room, txid, token);
  }
}

/// Вернуть в память байты упавшей отправки после перезапуска: журнал знает
/// txid, байты — в кэше SDK. false — байтов нет (кэш почищен ОС, Web): запись
/// журнала снимается, и событие становится честным «файл недоступен» вместо
/// вечной очереди. Байты грузятся только здесь, в момент повтора.
Future<bool> restorePendingBytes(Event event) async {
  final room = event.room;
  final txid = event.eventId;
  if (room.pendingSendFiles[txid] != null) return true;
  if (!PendingMediaLedger.instance.isRestorable(txid)) return false;
  final file = await pendingSendFile(event);
  if (file == null) {
    PendingMediaLedger.instance.forget(txid);
    return false;
  }
  room.pendingSendFiles[txid] = file;
  final thumbnail = await pendingSendThumbnail(event);
  if (thumbnail != null) room.pendingSendThumbnails[txid] = thumbnail;
  return true;
}

/// Повтор упавшей отправки [event]. Файл — из [PendingSendBytes] через
/// [sendFileEventWithPendingBytes] (зеркало `Event.sendAgain` SDK, но без
/// чтения файлового кэша: на Web его нет, а без байтов `sendAgain` удаляет
/// сообщение). Не-файловые события и файл без байтов в памяти — штатный
/// `sendAgain` (вызывающий обязан заранее отсечь [isUnresendableMissingMedia]).
Future<String?> resendPendingFile(Event event) async {
  final room = event.room;
  if (event.status.isError &&
      room.pendingSendFiles[event.eventId] == null &&
      PendingMediaLedger.instance.isRestorable(event.eventId) &&
      !await restorePendingBytes(event)) {
    throw const PendingMediaBytesMissingException();
  }
  final file = room.pendingSendFiles[event.eventId];
  if (file == null || !event.status.isError) {
    // Файл из кэша SDK заливается тем же `sendFileEvent` — удержание нужно и тут.
    return withSendingTxidHeld(
      room,
      event.transactionId ?? event.eventId,
      event.sendAgain,
    );
  }
  final unsigned = event.unsigned ?? const <String, Object?>{};
  final inReplyToId = unsigned.tryGet<String>('in_reply_to');
  final inReplyTo = inReplyToId == null
      ? null
      : await room.getEventById(inReplyToId);
  return sendFileEventWithPendingBytes(
    room,
    file,
    txid: event.transactionId ?? event.eventId,
    thumbnail: room.pendingSendThumbnails[event.eventId],
    inReplyTo: inReplyTo,
    editEventId: unsigned.tryGet<String>('edit_event_id'),
    shrinkImageMaxDimension: unsigned.tryGet<int>('shrink_image_max_dimension'),
    extraContent: unsigned.tryGetMap<String, dynamic>('extra_content'),
  );
}

/// Байтов неотправленного вложения нет ни в памяти, ни в файловом кэше SDK
/// (перезапуск приложения, Web). Пузырь остаётся; показать/открыть нечего.
class PendingMediaBytesMissingException implements Exception {
  const PendingMediaBytesMissingException();

  @override
  String toString() => 'PendingMediaBytesMissingException';
}

// ledger:RL-matrix-sdk-upgrade
//
// Адаптер оракула обновления matrix SDK — ЕДИНСТВЕННОЕ место, где тесты
// `test/sdk_upgrade/**` трогают API SDK, которое меняется по ступеням
// С1 (8.1) / С2 (10.0.1) / С3 (16.0.4|17.x).
//
// Правило (KOMISSIYA.md): после `bump` ступени адаптер правит интегратор
// ступени (30/40/50), ОЖИДАНИЯ тестов-оракулов не трогает никто, кроме 25.
// Сигнатуры функций ниже — контракт: тела меняются, имена и типы — нет.
//
// Снято на matrix 4.1.0 (25.11.2026). Переведено на 8.1.0 (С1, 25.11.2026):
// единственное отступление от контракта — hasPendingBytes/dropPendingBytes
// стали асинхронными (байты в файловом кэше БД, синхронного доступа нет).
// Очередь отправки (31): sendFile идёт через sendFileEventWithPendingBytes —
// как приложение, байты по txid в реестре `pending_send_echo.dart`.

// ignore_for_file: depend_on_referenced_packages

import 'package:matrix/matrix.dart';

import 'package:liza/utils/matrix_sdk_extensions/matrix_locals.dart';
import 'package:liza/utils/pending_send_echo.dart';
import 'package:liza/utils/liza_body_with_sender.dart';
import 'package:liza/utils/liza_client.dart';

/// Matrix-JSON события для [seedRoom]: `type`, `sender`, `content`,
/// опционально `state_key`, `event_id`, `origin_server_ts`, `unsigned`.
typedef RawEvent = Map<String, Object?>;

int _seq = 0;

/// Собрать сырое событие с дефолтами id/времени.
RawEvent rawEvent({
  required String type,
  required String sender,
  required Map<String, Object?> content,
  String? stateKey,
  String? eventId,
  int? ts,
  Map<String, Object?>? unsigned,
}) => {
  'type': type,
  'sender': sender,
  'content': content,
  'state_key': ?stateKey,
  'event_id': eventId ?? '\$oracle-${++_seq}',
  'origin_server_ts': ts ?? 1700000000000 + _seq,
  'unsigned': ?unsigned,
};

MatrixEvent _toMatrixEvent(RawEvent e) =>
    MatrixEvent.fromJson(Map<String, Object?>.from(e));

/// Положить комнату в клиент через `handleSync` (тот же путь, что прод-sync):
/// state + timeline + room account data, с записью в БД (getEventById видит).
Future<Room> seedRoom(
  Client client,
  String roomId, {
  List<RawEvent> state = const [],
  List<RawEvent> timeline = const [],
  Map<String, Map<String, Object?>> roomAccountData = const {},
  int notificationCount = 0,
}) async {
  await client.database.transaction(
    () => client.handleSync(
      SyncUpdate(
        nextBatch: 'oracle-${++_seq}',
        rooms: RoomsUpdate(
          join: {
            roomId: JoinedRoomUpdate(
              state: [for (final e in state) _toMatrixEvent(e)],
              timeline: TimelineUpdate(
                events: [for (final e in timeline) _toMatrixEvent(e)],
              ),
              accountData: [
                for (final entry in roomAccountData.entries)
                  BasicEvent(type: entry.key, content: entry.value),
              ],
              unreadNotifications: UnreadNotificationCounts(
                notificationCount: notificationCount,
                highlightCount: 0,
              ),
            ),
          },
        ),
      ),
    ),
  );
  return client.getRoomById(roomId)!;
}

/// Догрузить полное состояние комнаты, как при открытии чата (на 4.1 —
/// `postLoad`: неважные state-события, например закрепы, лежат только в БД).
Future<void> openRoomState(Room room) => room.postLoad();

/// Глобальный account data клиента (например `m.direct`).
Future<void> seedAccountData(
  Client client,
  String type,
  Map<String, Object?> content,
) => client.database.transaction(
  () => client.handleSync(
    SyncUpdate(
      nextBatch: 'oracle-${++_seq}',
      accountData: [BasicEvent(type: type, content: content)],
    ),
  ),
);

/// Событие комнаты в памяти (без записи в БД) — для виджетов/предикатов,
/// которым не нужен таймлайн.
Event buildEvent(
  Room room,
  RawEvent raw, {
  EventStatus status = EventStatus.synced,
}) => Event.fromMatrixEvent(_toMatrixEvent(raw), room, status: status);

// ---------------------------------------------------------------------------
// Power levels (С1: PowerLevel extension type вместо int)
// ---------------------------------------------------------------------------

/// Уровень [userId] в комнате как int (С1: распаковать PowerLevel).
int powerLevelOf(Room room, String userId) =>
    room.getPowerLevelByUserId(userId).level;

/// Собственный уровень текущего пользователя как int.
int ownPowerLevelOf(Room room) => room.ownPowerLevel.level;

/// SDK-предикаты прав, которыми UI гейтит действия (меню участника,
/// закреп, настройки, смена роли). Имена — по действиям, не по API SDK.
bool sdkCanKickMember(Room room, String userId) =>
    room.unsafeGetUserFromMemoryOrFallback(userId).canKick;
bool sdkCanBanMember(Room room, String userId) =>
    room.unsafeGetUserFromMemoryOrFallback(userId).canBan;

/// `room.canChangePowerLevel && user.canChangeUserPowerLevel` — вход
/// `canChangeMemberPowerLevel(sdkAllows:)` (member_actions_popup_menu_button).
bool sdkAllowsChangeRoleOf(Room room, String userId) =>
    room.canChangePowerLevel &&
    room.unsafeGetUserFromMemoryOrFallback(userId).canChangeUserPowerLevel;
bool sdkCanInvite(Room room) => room.canInvite;
bool sdkCanSendMessages(Room room) => room.canSendDefaultMessages;
bool sdkCanChangeState(Room room, String type) =>
    room.canChangeStateEvent(type);
bool sdkCanRedactEvent(Event event) => event.canRedact;

// ---------------------------------------------------------------------------
// Квитанции (С1: receiptState вместо account data `com.famedly.receipts_state`)
// ---------------------------------------------------------------------------

/// Сменить собственное состояние прочтения комнаты так, как это делает sync
/// (на 4.1 — подменой room account data `com.famedly.receipts_state`).
/// [latestEventId] — новое последнее прочитанное событие в главном потоке.
///
/// 8.1: sync (`Client._handleRoomEvents` → `LatestReceiptState.update`) НЕ
/// заменяет объект `room.receiptState` — мутирует тот же экземпляр на месте
/// (новые `LatestReceiptStateData` в `global`) и присваивает его обратно.
/// Повторяем ровно это, иначе сверка «по identical(receiptState)» прошла бы
/// оракул и ослепла бы на проде.
void replaceOwnReceiptState(Room room, String latestEventId) {
  final state = room.receiptState;
  final data = LatestReceiptStateData(latestEventId, 1700000009999);
  state.global.ownPrivate = data;
  state.global.latestOwnReceipt = data;
  room.receiptState = state;
}

// ---------------------------------------------------------------------------
// Очередь отправки (С1: байты в файловом кэше SDK по txid, плейсхолдеры удалены)
// ---------------------------------------------------------------------------

/// Отправить файл в комнату так, как это делает приложение.
Future<String?> sendFile(
  Room room,
  MatrixFile file, {
  required String txid,
  MatrixImageFile? thumbnail,
}) =>
    sendFileEventWithPendingBytes(room, file, txid: txid, thumbnail: thumbnail);

Uri _pendingFileUri(String txid) =>
    Uri(scheme: 'cache', host: 'file', path: txid);

/// Имитация перезапуска приложения: байты упавшей отправки потеряны.
/// 8.1: байты в реестре Liza (`pendingSendFiles`, память) и в файловом кэше
/// БД (`cache://file|thumbnail/<txid>`) — сбрасываем оба.
Future<void> dropPendingBytes(Room room, String txid) =>
    dropPendingSendBytes(room, txid);

/// Есть ли байты для повтора отправки [txid] (диагностика оракула): реестр
/// Liza или файловый кэш SDK.
Future<bool> hasPendingBytes(Room room, String txid) async =>
    room.pendingSendFiles.containsKey(txid) ||
    await room.client.database.getFile(_pendingFileUri(txid)) != null;

// ---------------------------------------------------------------------------
// Архив (С3: SDK 12.0 убрал archivedRooms, кэш архива — в LizaClient)
// ---------------------------------------------------------------------------

/// id комнат в архиве клиента (ушедшие комнаты в памяти).
Iterable<String> archivedRoomIds(Client client) =>
    (client as LizaClient).archivedRoomIds;

// ---------------------------------------------------------------------------
// Превью «Имя:» (С3: withSenderNamePrefix удалён, calcLocalizedBody синхронный)
// ---------------------------------------------------------------------------

/// Подпись закрепа — как `PinnedEvents` (pinned_events.dart): заголовок плашки
/// и пункты списка. Плашку оракул рендерит реальным виджетом; это — для
/// списка закрепов (модалка, вне pumpWidget).
String pinnedListLabel(Event event, MatrixLocals locals) => lizaBodyWithSender(
  event,
  locals,
  withSenderNamePrefix: true,
  hideReply: true,
);

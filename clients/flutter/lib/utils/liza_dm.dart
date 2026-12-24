import 'dart:async';

import 'package:flutter/material.dart';

import 'package:collection/collection.dart';
import 'package:go_router/go_router.dart';
import 'package:matrix/matrix.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/utils/direct_chat_ensure.dart';
import 'package:liza/utils/liza_request_room.dart';
import 'package:liza/utils/miniapp_room.dart';
import 'package:liza/widgets/future_loading_dialog.dart';
import 'package:liza/widgets/app_toast.dart';

export 'package:liza/utils/liza_request_room.dart';

bool _hasOtherActiveMemberOrHero(Room room, String? myId, String partnerId) {
  final summaryCount =
      (room.summary.mJoinedMemberCount ?? 0) +
      (room.summary.mInvitedMemberCount ?? 0);
  if (summaryCount > 2) return true;
  if (room
      .getParticipants(const [Membership.join, Membership.invite])
      .any((member) => member.id != myId && member.id != partnerId)) {
    return true;
  }
  return room.summary.mHeroes?.any(
        (hero) => hero.isNotEmpty && hero != myId && hero != partnerId,
      ) ??
      false;
}

bool _isMappedToOtherDirectPartner(
  Map<String, List<String>> directChats,
  String roomId,
  String partnerId,
) => directChats.entries.any(
  (entry) => entry.key != partnerId && entry.value.contains(roomId),
);

/// Живая 1:1-комната с ассистентом Лизой.
///
/// Ищем по MEMBER-стейту, а НЕ по `directChatMatrixID`: последний выводится из
/// m.direct, а именно его запись могла не создаться (сетевой сбой после
/// `startDirectChat` / стухший кеш) — тогда поиск промахнулся бы и появился второй
/// DM. Мёртвый `@liza:synapse...` DM (партнёр leave) под условие не подходит.
/// mini App-чат исключаем по непустому имени, запрос — по маркеру (его имя
/// человек может стереть), чужие DM и группы с Лизой — по лишним участникам,
/// героям и привязке в m.direct к другому собеседнику.
Room? findLizaAssistantDm(Client client, String lizaMxid) {
  final myId = client.userID;
  final directChats = client.directChats;
  final lizaDirectIds = directChats[lizaMxid]?.toSet() ?? const <String>{};

  bool isCandidate(Room r) =>
      !r.isSpace &&
      r.membership == Membership.join &&
      !isLizaRequestRoom(r) &&
      (r.getState(EventTypes.RoomName)?.content.tryGet<String>('name') ?? '')
          .isEmpty &&
      r
              .getState(EventTypes.RoomMember, lizaMxid)
              ?.content
              .tryGet<String>('membership') ==
          'join' &&
      !_hasOtherActiveMemberOrHero(r, myId, lizaMxid) &&
      !_isMappedToOtherDirectPartner(directChats, r.id, lizaMxid);

  Room? fallback;
  for (final room in client.rooms) {
    if (!isCandidate(room)) continue;
    // Предпочитаем комнату, уже привязанную к Лизе в m.direct, чтобы более
    // свежая безымянная 2-участная комната не перехватила основной DM.
    if (lizaDirectIds.contains(room.id)) return room;
    fallback ??= room;
  }
  return fallback;
}

/// Комнаты в `m.direct[lizaMxid]`, попавшие туда ошибочно (чужой DM или группа
/// с Лизой). Настоящие 1:1-чаты с Лизой (основной, запросы, mini App) сюда не
/// попадают: они не числятся за другим собеседником и не имеют лишних участников.
Set<String> poisonedLizaDirectRoomIds(Client client, String lizaMxid) {
  final directChats = client.directChats;
  final lizaRooms = directChats[lizaMxid];
  if (lizaRooms == null || lizaRooms.isEmpty) return const <String>{};

  final myId = client.userID;
  final poisoned = <String>{};
  for (final roomId in lizaRooms) {
    if (_isMappedToOtherDirectPartner(directChats, roomId, lizaMxid)) {
      poisoned.add(roomId);
      continue;
    }
    final room = client.getRoomById(roomId);
    if (room == null) continue;
    if (room.isSpace || _hasOtherActiveMemberOrHero(room, myId, lizaMxid)) {
      poisoned.add(roomId);
    }
  }
  return poisoned;
}

/// Убирает ошибочные записи из `m.direct[lizaMxid]`, не затрагивая ключи других
/// собеседников. Сразу обновляет локальный кэш и БД, чтобы последующий
/// `addToDirectChat` до прихода `/sync`-эха не перезаписал `m.direct` старыми
/// данными.
Future<Set<String>> healPoisonedLizaDirectChats(
  Client client,
  String lizaMxid,
) async {
  final userId = client.userID;
  if (userId == null) return const <String>{};
  final poisoned = poisonedLizaDirectRoomIds(client, lizaMxid);
  if (poisoned.isEmpty) return const <String>{};

  final cleaned = <String, Object?>{};
  for (final entry in client.directChats.entries) {
    if (entry.key == lizaMxid) {
      final remaining = entry.value
          .where((id) => !poisoned.contains(id))
          .toList();
      if (remaining.isNotEmpty) {
        cleaned[entry.key] = remaining;
      }
    } else {
      cleaned[entry.key] = List<String>.from(entry.value);
    }
  }

  Logs().i(
    '[Liza] Self-heal m.direct: remove poisoned ${poisoned.join(', ')} from $lizaMxid',
  );
  await client.setAccountData(userId, 'm.direct', cleaned);
  // setAccountData — голый PUT: без синхронного обновления кэша следующий
  // addToDirectChat в том же запуске до эха /sync слил бы отравленный список.
  await client.database.storeAccountData('m.direct', cleaned);
  client.accountData['m.direct'] = BasicEvent(
    type: 'm.direct',
    content: cleaned,
  );
  return poisoned;
}

/// Живой личный чат с ботом [botMxid] (BotFather): я и бот в комнате, кроме
/// нас никого. По member-стейту, а не `getDirectChatFromUserId`: тот вернёт и
/// брошенный DM, где бот уже вышел, — команда ушла бы в пустоту.
Room? findBotDm(Client client, String botMxid) => client.rooms
    .where(
      (r) =>
          !r.isSpace &&
          r.membership == Membership.join &&
          (r.summary.mJoinedMemberCount ?? 0) +
                  (r.summary.mInvitedMemberCount ?? 0) ==
              2 &&
          r
                  .getState(EventTypes.RoomMember, botMxid)
                  ?.content
                  .tryGet<String>('membership') ==
              'join',
    )
    .sortedBy<num>(
      (r) => -(r.lastEvent?.originServerTs.millisecondsSinceEpoch ?? 0),
    )
    .firstOrNull;

/// Ждёт, пока [userId] вступит в комнату. Нужна свежему DM с ботом: событие,
/// отправленное до его join, бот увидит вперемешку с историей и приветствием.
Future<bool> waitForMemberJoin(
  Client client,
  String roomId,
  String userId, {
  Duration timeout = const Duration(seconds: 10),
}) async {
  bool joined() =>
      client
          .getRoomById(roomId)
          ?.getState(EventTypes.RoomMember, userId)
          ?.content
          .tryGet<String>('membership') ==
      'join';

  final deadline = DateTime.now().add(timeout);
  while (!joined()) {
    if (!DateTime.now().isBefore(deadline)) {
      Logs().w('[LizaDm] $userId не вступил в $roomId за $timeout');
      return false;
    }
    await Future<void>.delayed(const Duration(milliseconds: 300));
  }
  return true;
}

/// Основной чат с Лизой: существующий или новый.
///
/// SDK `startDirectChat` без skipExistingChat берёт из m.direct самый СВЕЖИЙ DM
/// с Лизой — это может быть запрос или mini App-чат. Тогда основной не
/// пересоздался бы никогда, а `agent.start` ушёл бы в чужой запрос. Поэтому, если
/// SDK вернул бы не ассистента, создаём новый DM.
Future<String> ensureLizaAssistantDm(Client client, String lizaMxid) {
  final existing = findLizaAssistantDm(client, lizaMxid);
  if (existing != null) return Future.value(existing.id);
  final sdkPickId = client.getDirectChatFromUserId(lizaMxid);
  final sdkPick = sdkPickId == null ? null : client.getRoomById(sdkPickId);
  final forceNew = sdkPick != null && !isLizaAssistantRoom(sdkPick, lizaMxid);
  return client.ensureDirectChat(lizaMxid, forceNew: forceNew);
}

/// Новый отдельный чат-запрос к Лизе с именем [title] («Новый запрос»).
/// Возвращает id комнаты и вступила ли Лиза за таймаут (до её join первое
/// сообщение бот увидел бы вперемешку с историей).
Future<(String, bool)> startLizaRequestChat(
  Client client,
  String lizaMxid, {
  required String title,
}) async {
  final id = await createLizaRequestRoom(client, lizaMxid, title: title);
  return (id, await waitForMemberJoin(client, id, lizaMxid));
}

/// Комната-запрос без ожидания Лизы. [firstMessage] — вопрос уйдёт сразу за
/// созданием (пустая панель): маркер велит боту не слать приглашение к задаче,
/// оно встало бы под вопросом. Комната нешифрованная, поэтому вопрос,
/// отправленный до join Лизы, бот получит в первом же sync.
Future<String> createLizaRequestRoom(
  Client client,
  String lizaMxid, {
  required String title,
  bool firstMessage = false,
  String? question,
  List<StateEvent> extraState = const [],
}) => client.ensureDirectChat(
  lizaMxid,
  forceNew: true,
  initialState: [
    StateEvent(
      type: lizaRequestStateType,
      content: {
        'placeholder': title,
        if (firstMessage) 'first_message': true,
        // Дублируем вопрос в state: сообщение может не доехать до HS ботов
        // из-за федеративной гонки сразу после join (прод 24.11).
        if (firstMessage && question != null && question.trim().isNotEmpty)
          'question': question.trim().length > 4000
              ? question.trim().substring(0, 4000)
              : question.trim(),
      },
    ),
    StateEvent(type: EventTypes.RoomName, content: {'name': title}),
    // Вопрос из пустой панели уходит до join Лизы. history_visibility=shared
    // оставляет его видимым боту после вступления — иначе getChatHistory
    // возвращает только приветствие, и пикап вопроса не находит.
    StateEvent(
      type: EventTypes.HistoryVisibility,
      content: {'history_visibility': 'shared'},
    ),
    ...extraState,
  ],
);

/// Открывает основной чат с Лизой и нажимает в нём кнопку её карточки
/// [buttonId] (`agent.start` — мастер «Подключить своего агента»). Входы: пункт
/// «+» и кнопка `bf.agent` стартового меню BotFather.
///
/// Шлём callback кнопки (контракт карточек бота), а НЕ текст-фразу: на шаге
/// «название чата» мастер принял бы фразу за название и создал бота, а открытая
/// сессия подбора товара забрала бы её себе. Кнопка всегда начинает мастер
/// заново. [body] — человекочитаемый fallback события.
Future<void> openLizaAssistantWithCallback(
  BuildContext context,
  Client client,
  String lizaMxid, {
  required String buttonId,
  required String body,
}) async {
  var roomId = findLizaAssistantDm(client, lizaMxid)?.id;
  if (roomId == null) {
    final created = await showFutureLoadingDialog(
      context: context,
      future: () async {
        final id = await ensureLizaAssistantDm(client, lizaMxid);
        return (id, await waitForMemberJoin(client, id, lizaMxid));
      },
    );
    final result = created.result;
    if (result == null || !context.mounted) return;
    final (id, joined) = result;
    // Лиза не вступила за таймаут — callback пришёл бы ей вперемешку с
    // историей и приветствием; просто открываем чат, приветствие придёт само.
    if (!joined) {
      context.go('/rooms/$id');
      return;
    }
    roomId = id;
  }
  final errorText = L10n.of(context).oopsSomethingWentWrong;
  final messenger = AppToastMessenger.of(context);
  var sent = false;
  try {
    await client.getRoomById(roomId)?.sendEvent({
      'msgtype': 'com.liza.miniapp.callback',
      'body': body,
      'button_id': buttonId,
    });
    sent = true;
  } catch (e, s) {
    Logs().w('[LizaDm] $buttonId не отправлен', e, s);
  }
  // В чат переходим и при сбое, но не молча: без карточки пользователь иначе
  // решил бы, что кнопка не работает.
  if (!sent) messenger.show(errorText, tone: AppToastTone.error);
  if (!context.mounted) return;
  context.go('/rooms/$roomId');
}

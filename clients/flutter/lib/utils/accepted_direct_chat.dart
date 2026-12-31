import 'package:matrix/matrix.dart';

import 'package:liza/utils/federated_user_search_service.dart';
import 'package:liza/utils/invite_target.dart';

final _pending = Expando<Future<bool>>('acceptedDirectChat');

/// Принятие через Client.joinRoom не записывает m.direct у получателя.
/// Исправляем также диалоги, принятые прежними версиями. Два участника
/// сами по себе не доказывают, что это личный чат.
Future<bool> restoreAcceptedDirectChat(Room room) async {
  final client = room.client;
  final me = client.userID;
  if (me == null ||
      !me.endsWith(':user.liza.ru') ||
      room.membership != Membership.join ||
      room.isSpace) {
    return false;
  }
  final create = room.getState(EventTypes.RoomCreate);
  if (create == null ||
      create.content['io.liza.direct_to'] != me ||
      !isFullUserAddress(create.senderId) ||
      externalPersonalAddress(create.senderId, me) != me ||
      (room.summary.mJoinedMemberCount ?? 0) +
              (room.summary.mInvitedMemberCount ?? 0) >
          2) {
    return false;
  }

  // m.direct передаётся целиком. Последующие открытия должны учитывать
  // уже записанные комнаты даже до следующего ответа /sync.
  final previous = _pending[client];
  Future<bool> remember() async {
    try {
      await previous;
      await client.accountDataLoading;
      if (client.userID != me ||
          room.membership != Membership.join ||
          room.directChatMatrixID != null) {
        return false;
      }
      final before = client.accountData['m.direct'];
      final peer = create.senderId;
      await room.addToDirectChat(peer);
      if (client.userID != me) return false;
      if (identical(before, client.accountData['m.direct'])) {
        final chats = client.directChats;
        final ids = chats.putIfAbsent(peer, () => []);
        if (!ids.contains(room.id)) ids.add(room.id);
        client.accountData['m.direct'] = BasicEvent(
          type: 'm.direct',
          content: chats,
        );
      }
      return room.directChatMatrixID == peer;
    } catch (e) {
      // Пользователь уже вступил. Не повторяем join и не блокируем чат.
      Logs().w('[DM] Не удалось сохранить тип принятого диалога', e);
      return false;
    }
  }

  final task = remember();
  _pending[client] = task;
  try {
    return await task;
  } finally {
    if (identical(_pending[client], task)) _pending[client] = null;
  }
}

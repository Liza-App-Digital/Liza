import 'package:matrix/matrix.dart';

import 'package:liza/utils/invite_with_timeout.dart';

/// Приглашает бота обычным участником (уровень 0), без выбора прав.
/// Бот, вышедший из чата с повышенными правами, возвращается обычным: сначала
/// понижаем старую запись, потом зовём, потом сверяем. Если понизить нельзя
/// (приглашающий не выше бота или у него нет права менять уровни), приглашение
/// всё равно проходит — бот остаётся с прежним уровнем.
Future<void> inviteBotAsUser(Room room, String botMxid) async {
  final client = room.client;
  final token = client.accessToken;
  final userId = client.userID;
  void checkSession() {
    if (client.accessToken != token || client.userID != userId) {
      throw StateError('Session changed');
    }
  }

  Future<void> demote() async {
    final raw = await client.getRoomStateWithKey(
      room.id,
      EventTypes.RoomPowerLevels,
      '',
    );
    checkSession();
    final users = Map<String, dynamic>.from(
      raw['users'] is Map ? raw['users'] as Map : const {},
    );
    final defaultLevel = raw['users_default'] is int
        ? raw['users_default'] as int
        : 0;
    final own = users[userId] is int ? users[userId] as int : defaultLevel;
    final previous = users[botMxid] is int
        ? users[botMxid] as int
        : defaultLevel;
    if (previous <= 0 || previous >= own || botMxid == userId) return;
    users[botMxid] = 0;
    try {
      await client.setRoomStateWithKey(
        room.id,
        EventTypes.RoomPowerLevels,
        '',
        {...raw, 'users': users},
      );
    } on MatrixException catch (e) {
      if (e.error != MatrixError.M_FORBIDDEN) rethrow;
    }
  }

  await demote();
  checkSession();
  await room.inviteWithTimeout(botMxid);
  await demote();
}

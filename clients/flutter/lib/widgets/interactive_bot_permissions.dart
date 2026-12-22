import 'package:matrix/matrix.dart';

import 'package:liza/utils/invite_with_timeout.dart';

/// Не удалось подтвердить уровень 0. После отправки нельзя предлагать
/// повторное приглашение: бот уже мог войти в чат.
class BotInviteLevelException implements Exception {
  const BotInviteLevelException({required this.invited});

  final bool invited;
}

/// Старые права сохраняются в m.room.power_levels даже после выхода бота.
/// Отправляем приглашение только после подтверждения PL=0 с сервера.
/// Возвращаем false, если за время проверки изменился список кандидатов.
Future<bool> inviteBotAsUser(
  Room room,
  String botMxid, {
  bool Function()? stillAllowed,
}) async {
  final client = room.client;
  final token = client.accessToken;
  final userId = client.userID;
  final homeserver = client.homeserver;

  void checkSession() {
    if (token == null ||
        userId == null ||
        botMxid == userId ||
        client.accessToken != token ||
        client.userID != userId ||
        client.homeserver != homeserver) {
      throw StateError('Session changed');
    }
  }

  Future<bool> ensureUserLevel({required bool invited}) async {
    try {
      checkSession();
      for (var attempt = 0; attempt < 2; attempt++) {
        final raw = await client.getRoomStateWithKey(
          room.id,
          EventTypes.RoomPowerLevels,
          '',
        );
        checkSession();
        if (!invited && stillAllowed?.call() == false) return false;

        // Значение по умолчанию действует только для отсутствующего поля.
        // Повреждённое значение нельзя интерпретировать как нулевой уровень.
        final users = raw.containsKey('users')
            ? Map<String, dynamic>.from(raw['users'] as Map)
            : <String, dynamic>{};
        final defaultLevel = raw.containsKey('users_default')
            ? raw['users_default'] as int
            : 0;
        int level(String id) =>
            users.containsKey(id) ? users[id] as int : defaultLevel;
        final previous = level(botMxid);
        if (previous == 0) return true;
        if (attempt > 0 || previous >= level(userId!)) return false;

        users[botMxid] = 0;
        await client.setRoomStateWithKey(
          room.id,
          EventTypes.RoomPowerLevels,
          '',
          {...raw, 'users': users},
        );
        checkSession();
      }
      return false;
    } catch (e, s) {
      Logs().w('[Invite] Failed to verify bot power level', e, s);
      throw BotInviteLevelException(invited: invited);
    }
  }

  if (!await ensureUserLevel(invited: false)) {
    if (stillAllowed?.call() == false) return false;
    throw const BotInviteLevelException(invited: false);
  }
  if (stillAllowed?.call() == false) return false;
  checkSession();
  await room.inviteWithTimeout(botMxid);
  if (!await ensureUserLevel(invited: true)) {
    throw const BotInviteLevelException(invited: true);
  }
  return true;
}

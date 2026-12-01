import 'dart:async';

import 'package:matrix/matrix.dart';

/// Приглашение не вернулось за [inviteTimeout]. Результат НЕИЗВЕСТЕН:
/// `Future.timeout` не отменяет запрос, и сервер мог приглашение создать.
/// Поэтому текст для пользователя — «проверьте список участников», а не
/// «не отправлено».
class InviteOutcomeUnknownException implements Exception {
  const InviteOutcomeUnknownException();

  @override
  String toString() => 'InviteOutcomeUnknownException';
}

const Duration inviteTimeout = Duration(seconds: 30);

extension InviteWithTimeout on Room {
  /// `Room.invite` без дедлайна на зависшем сокете держит диалог бесконечно.
  /// Повтор безопасен: приглашение уже приглашённого Synapse не дублирует.
  Future<void> inviteWithTimeout(
    String userId, {
    Duration timeout = inviteTimeout,
  }) => invite(userId).timeout(
    timeout,
    onTimeout: () => throw const InviteOutcomeUnknownException(),
  );
}

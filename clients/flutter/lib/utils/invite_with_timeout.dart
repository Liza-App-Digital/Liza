import 'dart:async';

import 'package:matrix/matrix.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/utils/federated_user_search_service.dart';
import 'package:liza/utils/invite_target.dart';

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
  /// Команда и одобрение заявки не проходят через экран подбора адресата.
  /// Заявку можно одобрять только пока она действительно находится в knock.
  Future<String?> invitationBlockReason(
    String userId,
    L10n l10n, {
    bool approving = false,
    void Function(String)? onPendingRequest,
  }) async {
    final requester = client.userID;
    if (!canInvite) return l10n.contactInvitePermissionsChanged;
    if (requester == null ||
        !isFullUserAddress(userId) ||
        userId == requester) {
      return l10n.contactInviteFailed;
    }
    try {
      final target = await FederatedUserSearchService(
        client,
      ).inviteTarget(id, userId: userId);
      if (!canInvite || !target.canInvite || client.userID != requester) {
        return l10n.contactInvitePermissionsChanged;
      }
      final recipient = target.invitee;
      if (recipient == null) return l10n.contactInviteFailed;
      if (approving && recipient.membership != Membership.knock) {
        return l10n.inviteScopeChanged;
      }
      if (approving && onPendingRequest != null) {
        final id = recipient.knockEventId;
        if (id == null || id.isEmpty) return l10n.contactInviteCheckFailed;
        onPendingRequest(id);
      }
      return switch (recipient.membership) {
        Membership.join => l10n.contactInviteJoined,
        Membership.invite => l10n.contactInviteSent,
        Membership.knock when !approving => l10n.knocking,
        _ => null,
      };
    } on CompanyScopeFetchException catch (error) {
      return error.statusCode == 403
          ? l10n.contactInvitePermissionsChanged
          : l10n.contactInviteCheckFailed;
    } catch (_) {
      return l10n.contactInviteCheckFailed;
    }
  }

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

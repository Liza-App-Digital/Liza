import 'package:matrix/matrix.dart';

bool isAgentAddress(String userId) =>
    userId.endsWith(':bots.liza.ru') || userId == '@cup:liza.cyber-agro.ru';

/// С момента ввода двоеточия частичный поиск адреса больше не допустим.
bool isAddressQuery(String query) =>
    query.startsWith('@') && query.contains(':');

bool isFullUserAddress(String text) =>
    text.startsWith('@') &&
    text.isValidMatrixIdStrict(
      allowHistoricalUserIds: false,
      strictDomainCheck: true,
    );

/// Базовый сервер задаёт границу справочника и локальных подсказок. Домен
/// Matrix (включая порт) может отличаться от адреса HTTP-сервера.
bool sameUserDirectory(String? requester, String userId) {
  final domain = requester?.domain;
  return domain != null &&
      requester?.sigil == '@' &&
      userId.sigil == '@' &&
      userId.domain == domain;
}

class VerifiedInvitee {
  const VerifiedInvitee({
    required this.userId,
    required this.displayName,
    required this.external,
    required this.personal,
    required this.membership,
    this.knockEventId,
    this.accountCompanyName,
  });

  final String userId;
  final String? displayName;

  /// Базовая компания адресата. Компания чата хранится в InviteTarget.
  final String? accountCompanyName;
  final bool external;
  final bool personal;
  final Membership? membership;
  final String? knockEventId;
}

/// Один ответ Synapse относится к одному аккаунту, назначению и запросу.
/// Явное space_id:null отличается от ответа старого или недоступного сервера.
class InviteTarget {
  const InviteTarget({
    required this.spaceId,
    required this.companyName,
    required this.canInvite,
    required this.canSearchPeople,
    required this.personalAccount,
    this.invitee,
  });

  final String? spaceId;
  final String? companyName;
  final bool canInvite;
  final bool canSearchPeople;
  final bool personalAccount;
  final VerifiedInvitee? invitee;

  bool sameDestination(InviteTarget other) =>
      spaceId == other.spaceId &&
      companyName == other.companyName &&
      personalAccount == other.personalAccount;

  factory InviteTarget.fromJson(
    Map<String, dynamic> body, {
    required String? roomId,
    String? userId,
  }) {
    final root = body['space_id'];
    final name = body['company_name'];
    final results = body['results'];
    final canInvite = body['can_invite'];
    final canSearch = body['can_search_people'];
    final requester = body['requester_type'];
    if (!body.containsKey('room_id') ||
        body['room_id'] != roomId ||
        !body.containsKey('space_id') ||
        !body.containsKey('company_name') ||
        (root == null && name != null) ||
        (root != null &&
            (root is! String ||
                !root.startsWith('!') ||
                root.length < 2 ||
                name is! String ||
                name.trim().isEmpty)) ||
        canInvite is! bool ||
        canSearch is! bool ||
        !const {'personal', 'company'}.contains(requester) ||
        results is! List ||
        results.length > 1 ||
        (results.isNotEmpty && (userId == null || !canInvite))) {
      throw const FormatException('Invalid invitation context');
    }

    VerifiedInvitee? invitee;
    if (userId != null && results.isNotEmpty) {
      final item = results.single;
      if (item is! Map) {
        throw const FormatException('Invalid invitation result');
      }
      final accountCompany = item['account_company_name'];
      if ((accountCompany != null &&
              (accountCompany is! String ||
                  accountCompany.trim().isEmpty ||
                  item['account_type'] != 'company')) ||
          !isFullUserAddress(userId) ||
          item['user_id'] != userId ||
          item['homeserver'] != userId.domain ||
          item['external'] is! bool ||
          !const {'personal', 'company'}.contains(item['account_type']) ||
          !item.containsKey('membership') ||
          !const {
            null,
            'join',
            'invite',
            'knock',
          }.contains(item['membership']) ||
          (item['display_name'] != null && item['display_name'] is! String) ||
          (root == null && item['account_type'] != 'personal')) {
        throw const FormatException('Invalid invitation result');
      }
      invitee = VerifiedInvitee(
        userId: userId,
        knockEventId: item['knock_event_id'] as String?,
        displayName: item['display_name'] as String?,
        accountCompanyName: (accountCompany as String?)?.trim(),
        external: item['external'] as bool,
        personal: item['account_type'] == 'personal',
        membership: switch (item['membership']) {
          'join' => Membership.join,
          'invite' => Membership.invite,
          'knock' => Membership.knock,
          _ => null,
        },
      );
    }
    return InviteTarget(
      spaceId: root as String?,
      companyName: (name as String?)?.trim(),
      canInvite: canInvite,
      canSearchPeople: canSearch,
      personalAccount: requester == 'personal',
      invitee: invitee,
    );
  }
}

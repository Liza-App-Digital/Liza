import 'dart:convert';

import 'package:matrix/matrix.dart';

import 'package:liza/utils/auth_proxy_service.dart';

enum InvitationAction { chat, company, subscribe, request }

enum InvitationState { ready, joined, requested, personalOnly }

/// Снимок для одного аккаунта. Код согласия живёт только на экране проверки.
class InvitationPreview {
  const InvitationPreview({
    required this.roomId,
    required this.roomName,
    required this.account,
    required this.personalAccount,
    required this.action,
    required this.status,
    this.companyId,
    this.companyName,
    this.accountCompany,
    this.accountSpaceId,
    this.inviter,
    this.consentToken,
    this.isSpace = false,
    this.isChannel = false,
    this.directInvite = false,
    this.isDirect = false,
  });

  final String roomId;
  final String roomName;
  final String account;
  final bool personalAccount;
  final String? accountCompany;
  final String? accountSpaceId;
  final String? companyId;
  final String? companyName;
  final String? inviter;
  final InvitationAction action;
  final InvitationState status;
  final String? consentToken;
  final bool isSpace;
  final bool isChannel;
  final bool directInvite;

  final bool isDirect;
  bool get personalGroup =>
      companyId == null && !isSpace && !isChannel && !isDirect;
  bool get otherCompany =>
      companyId != null && !personalAccount && accountSpaceId != companyId;

  InvitationPreview requestSent() => InvitationPreview(
    roomId: roomId,
    roomName: roomName,
    account: account,
    personalAccount: personalAccount,
    accountCompany: accountCompany,
    accountSpaceId: accountSpaceId,
    action: action,
    status: InvitationState.requested,
    companyId: companyId,
    companyName: companyName,
    inviter: inviter,
    isSpace: isSpace,
    isChannel: isChannel,
  );

  static String? _text(dynamic value) =>
      value is String && value.trim().isNotEmpty ? value.trim() : null;

  factory InvitationPreview.fromServer(
    Map<String, dynamic> data, {
    required String account,
    bool matrix = false,
  }) {
    final id = _text(data['room_id']);
    final companyKey = matrix ? 'space_id' : 'company_id';
    final company = _text(data[companyKey]);
    final type = data['account_type'] ?? data['requester_type'];
    final name = _text(data['company_name']);
    final kind = data['target_kind'];
    // Только корневое пространство даёт членство в самой компании.
    final isSpace = matrix
        ? data['room_type'] == 'm.space' && id == company
        : kind == 'space';
    final isChannel = matrix ? data['is_channel'] == true : kind == 'channel';
    final personal = type == 'personal';
    final isDirect = matrix && data['is_direct'] == true;
    if (id == null ||
        !id.startsWith('!') ||
        id.length < 2 ||
        (matrix &&
            (data['can_join'] is! bool ||
                data['is_direct'] is! bool ||
                data['is_channel'] is! bool ||
                !data.containsKey('room_type') ||
                !data.containsKey('membership') ||
                _text(data['join_rule']) == null)) ||
        (isSpace && company == null) ||
        data['account_mxid'] != account ||
        account.isEmpty ||
        !const ['personal', 'company'].contains(type) ||
        !data.containsKey(companyKey) ||
        (data[companyKey] != null && company == null) ||
        (company != null && (!company.startsWith('!') || name == null)) ||
        (company == null && name != null) ||
        (!matrix && !const ['group', 'channel', 'space'].contains(kind))) {
      throw const FormatException();
    }

    final member = data['membership'];
    final invited = matrix && member == 'invite';
    final request = matrix
        ? !invited &&
              const ['knock', 'knock_restricted'].contains(data['join_rule'])
        : data['action'] == 'request';
    final action = request
        ? InvitationAction.request
        : isSpace
        ? InvitationAction.company
        : isChannel
        ? InvitationAction.subscribe
        : InvitationAction.chat;
    final status = switch (matrix ? member : data['status']) {
      'join' || 'already_joined' => InvitationState.joined,
      'knock' || 'join_requested' => InvitationState.requested,
      'personal_only' => InvitationState.personalOnly,
      _ when !personal && company == null && !isSpace && !isDirect =>
        InvitationState.personalOnly,
      _ when matrix && data['can_join'] == true => InvitationState.ready,
      'confirmation_required' when !matrix => InvitationState.ready,
      _ when matrix && data['can_join'] == false => throw AuthProxyException(
        'Unavailable',
        statusCode: 403,
      ),
      _ => throw const FormatException(),
    };
    final consent = _text(data['consent_token']);
    if (!matrix &&
        status == InvitationState.ready &&
        (consent == null ||
            data['action'] !=
                switch (action) {
                  InvitationAction.chat => 'join_chat',
                  InvitationAction.company => 'join_company',
                  InvitationAction.subscribe => 'subscribe',
                  InvitationAction.request => 'request',
                })) {
      throw const FormatException();
    }
    return InvitationPreview(
      roomId: id,
      roomName: _text(data['room_name']) ?? (isSpace ? name : null) ?? id,
      companyId: company,
      companyName: name,
      account: account,
      personalAccount: personal,
      accountCompany: _text(data['account_company_name']),
      accountSpaceId: _text(data['account_space_id']),
      inviter: _text(data['inviter_name']),
      action: action,
      status: status,
      consentToken: consent,
      isSpace: isSpace,
      isChannel: isChannel,
      directInvite: invited,
      isDirect: isDirect,
    );
  }

  /// Даже при одинаковом названии это могут быть разные компании или цели.
  bool sameTerms(InvitationPreview other) =>
      account == other.account &&
      roomId == other.roomId &&
      companyId == other.companyId &&
      companyName == other.companyName &&
      roomName == other.roomName &&
      isSpace == other.isSpace &&
      isChannel == other.isChannel &&
      action == other.action &&
      personalAccount == other.personalAccount &&
      accountSpaceId == other.accountSpaceId &&
      accountCompany == other.accountCompany &&
      directInvite == other.directInvite &&
      isDirect == other.isDirect &&
      inviter == other.inviter;
}

/// У персонального Matrix-приглашения и старой ссылки нет короткого кода.
/// Отправляем Bearer только на собственный сервер клиента, в том числе при федерации.
Future<InvitationPreview> previewMatrixInvitation(
  Client client,
  String roomId, {
  List<String>? via,
}) async {
  final mxid = client.userID;
  final token = client.accessToken;
  if (mxid == null || token == null) throw const FormatException();
  final uri = client.homeserver!
      .resolve('/_synapse/client/user_search/v1/invite_target')
      .replace(
        queryParameters: {
          'preview': '1',
          'room_id': roomId,
          if (via != null && via.isNotEmpty) 'via': via.first,
        },
      );
  final response = await client.httpClient
      .get(uri, headers: {'Authorization': 'Bearer $token'})
      .timeout(const Duration(seconds: 20));
  if (response.statusCode != 200) {
    throw AuthProxyException('Preview failed', statusCode: response.statusCode);
  }
  final preview = InvitationPreview.fromServer(
    jsonDecode(utf8.decode(response.bodyBytes)) as Map<String, dynamic>,
    account: mxid,
    matrix: true,
  );
  if (roomId != preview.roomId || mxid != client.userID) {
    throw const FormatException();
  }
  return preview;
}

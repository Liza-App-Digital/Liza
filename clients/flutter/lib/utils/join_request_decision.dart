import 'dart:convert';

import 'package:matrix/matrix.dart';

class JoinRequestChanged implements Exception {
  const JoinRequestChanged();
}

/// Withdraw only a pending knock. Never fall back to leaving the room or
/// sending an unconditional invite if the server is too old or unavailable.
Future<void> decideJoinRequest({
  required Client client,
  required String account,
  required String roomId,
  String? applicant,
  String? knockEventId,
}) async {
  final token = client.accessToken;
  final home = client.homeserver;
  final approve = applicant != null;
  if (account != client.userID ||
      token == null ||
      home == null ||
      !roomId.startsWith('!') ||
      (approve && (knockEventId == null || knockEventId.isEmpty))) {
    throw const JoinRequestChanged();
  }
  final uri = home.replace(
    pathSegments: [
      '_matrix',
      'client',
      'v3',
      'join_requests',
      roomId,
      approve ? 'approve' : 'withdraw',
    ],
  );
  final response = await client.httpClient
      .post(
        uri,
        headers: {
          'Authorization': 'Bearer $token',
          'Content-Type': 'application/json',
        },
        body: jsonEncode({
          'account': account,
          if (approve) 'user_id': applicant,
          if (knockEventId != null) 'knock_event_id': knockEventId,
        }),
      )
      .timeout(const Duration(seconds: 30));
  if (client.userID != account ||
      client.accessToken != token ||
      response.statusCode == 409) {
    throw const JoinRequestChanged();
  }
  if (response.statusCode != 200) {
    throw const FormatException('Decision failed');
  }
  final data = jsonDecode(utf8.decode(response.bodyBytes));
  if (data is! Map ||
      data['room_id'] != roomId ||
      data['status'] != (approve ? 'approved' : 'withdrawn')) {
    throw const FormatException('Unexpected join request result');
  }
}

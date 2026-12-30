import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';

import 'test_client.dart';

/// В FakeMatrixApi логин по умолчанию игнорирует переданный MXID и подставляет
/// один фиксированный домен. Для проверок справочника важен реальный MXID.
Future<Client> directoryTestClient([
  String server = 'example.invalid',
  Uri? homeserver,
]) async {
  final api = FakeMatrixApi();
  configureDirectoryLogin(api, server);
  return prepareTestClient(
    loggedIn: true,
    httpClient: api,
    homeserver: homeserver,
  );
}

void configureDirectoryLogin(FakeMatrixApi api, String server) {
  final login = api.api['POST']!['/client/v3/login'];
  api.api['POST']!['/client/v3/login'] = (dynamic request) => {
    ...Map<String, dynamic>.from(login(request) as Map),
    'user_id': '@tester:$server',
  };
}

const inviteTargetPath = '/_synapse/client/user_search/v1/invite_target';

/// Транспорт Matrix из setUp завершает чтение HTTP-потока в реальном времени.
/// Продвигаем оба цикла, пока отрисуется ответ FakeMatrixApi.
Future<void> pumpInviteResponse(WidgetTester tester) async {
  await tester.pump();
  await tester.runAsync(() => Future<void>.delayed(Duration.zero));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 100));
}

Map<String, dynamic> inviteTargetResponse({
  String? roomId,
  String? company,
  String? spaceId,
  bool canInvite = true,
  bool canSearch = true,
  bool personal = true,
  List<Map<String, dynamic>> results = const [],
}) => {
  'room_id': roomId,
  'space_id': spaceId,
  'company_name': company,
  'requester_type': personal ? 'personal' : 'company',
  'can_invite': canInvite,
  'can_search_people': canSearch,
  'results': results,
};

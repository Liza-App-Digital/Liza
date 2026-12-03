import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:liza/utils/user_role_service.dart';

import 'test_client.dart';

// ledger:RL-client-network-deadlines
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() => UserRoleService.retryDelay = Duration.zero);
  tearDown(() => UserRoleService.retryDelay = const Duration(seconds: 1));

  Future<(int calls, String? role)> run(
    List<Object> responses, {
    int retries = 1,
  }) async {
    final client = await prepareTestClient(loggedIn: true);
    var calls = 0;
    final mock = MockClient((req) async {
      final r =
          responses[calls < responses.length ? calls : responses.length - 1];
      calls++;
      if (r is int) {
        return http.Response(
          r == 200
              ? '{"roles":{"@a:srv":{"code":"developer","label":"Dev"}}}'
              : '{}',
          r,
        );
      }
      throw r;
    });
    final service = UserRoleService(() => client, httpClient: mock);
    await service.fetchRoles(['@a:srv'], client: client, retries: retries);
    final role = service.getRole('@a:srv')?.code;
    service.dispose();
    await client.dispose(closeDatabase: true);
    return (calls, role);
  }

  test(
    '503 → 200: один повтор, роль применена [AC:RL-client-network-deadlines/1]',
    () async {
      expect(await run([503, 200]), (2, 'developer'));
    },
  );

  test(
    'сеть упала → повтор успешен [AC:RL-client-network-deadlines/2]',
    () async {
      expect(await run([Exception('net'), 200]), (2, 'developer'));
    },
  );

  test('500 дважды: ровно 2 вызова, роль не загружена, без исключения '
      '[AC:RL-client-network-deadlines/3]', () async {
    expect(await run([500, 500, 200]), (2, null));
  });

  test('4xx не повторяется [AC:RL-client-network-deadlines/4]', () async {
    for (final code in [401, 403, 404]) {
      expect(await run([code, 200]), (1, null));
    }
  });

  test(
    'retries: 0 — без повтора (путь входа) [AC:RL-client-network-deadlines/5]',
    () async {
      expect(await run([503, 200], retries: 0), (1, null));
    },
  );
}

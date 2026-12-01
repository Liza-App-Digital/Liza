// ignore_for_file: depend_on_referenced_packages

// С1 (matrix 4.1 → 8.1), ветка soft logout. Вход Лизы (auth-proxy,
// `m.login.token`) не просит refresh-токенов, `onSoftLogout` по умолчанию
// null (`chat.fluffy.enable_soft_logout` = false).
//
// 4.1: `M_UNKNOWN_TOKEN` + `soft_logout: true` → `logout()` → экран входа.
// 8.1: SDK зовёт `refreshAccessToken()`; без refresh-токена тот бросает
// обычный Exception, и SDK остаётся в `softLoggedOut`, крутя синк с мёртвым
// токеном. `LizaClient.refreshAccessToken` переводит это в MatrixException →
// SDK сам делает `clear()`. Запроса `/refresh` нет, поэтому 429 на этой ветке
// возникнуть не может.

import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:liza/utils/liza_client.dart';

Future<DatabaseApi> _db() async => MatrixSdkDatabase.init(
  'test',
  database: await databaseFactoryFfi.openDatabase(
    ':memory:',
    options: OpenDatabaseOptions(singleInstance: false),
  ),
  sqfliteFactory: databaseFactoryFfi,
);

void main() {
  final homeserver = Uri.parse('https://fakeserver.notexisting');

  // Статика FakeMatrixApi живёт весь процесс — не протекает в соседние тесты.
  tearDown(() => FakeMatrixApi.expectedAccessToken = null);

  Future<(Client, FakeMatrixApi)> loggedIn({required bool liza}) async {
    final api = FakeMatrixApi()..servers.add(homeserver.origin);
    // Фейк по умолчанию отдаёт refresh_token всегда; Synapse — только по
    // запросу `refresh_token: true`, а вход Лизы его не просит.
    api.api['POST']!['/client/v3/login'] = (req) => {
      'user_id': '@alice:example.invalid',
      'access_token': 'abc123',
      'device_id': 'GHTYAJCE',
    };
    final db = await _db();
    final client = liza
        ? LizaClient('soft logout', httpClient: api, database: db)
        : Client('soft logout', httpClient: api, database: db);
    await client.checkHomeserver(homeserver);
    await client.login(
      LoginType.mLoginToken,
      identifier: AuthenticationUserIdentifier(user: '@alice:example.invalid'),
      password: '1234',
    );
    expect(client.onSoftLogout, isNull);
    return (client, api);
  }

  Future<List<LoginState>> softLogoutOnSync(
    Client client,
    FakeMatrixApi api,
  ) async {
    final states = <LoginState>[];
    final sub = client.onLoginStateChanged.stream.listen(states.add);
    FakeMatrixApi.expectedAccessToken = 'не-тот-токен';
    await client.oneShotSync().catchError((_) {});
    await Future<void>.delayed(const Duration(milliseconds: 50));
    await sub.cancel();
    return states;
  }

  test(
    'LizaClient: soft logout без refresh-токена → выход, как на 4.1',
    () async {
      final (client, api) = await loggedIn(liza: true);

      final states = await softLogoutOnSync(client, api);

      expect(states, contains(LoginState.loggedOut));
      expect(states.last, LoginState.loggedOut);
      expect(client.isLogged(), isFalse);
      expect(
        FakeMatrixApi.calledEndpoints.keys,
        isNot(contains('/client/v3/refresh')),
      );
      await client.dispose(closeDatabase: true);
    },
  );

  test(
    'голый Client 8.1 в той же ситуации не выходит — причина обёртки',
    () async {
      final (client, api) = await loggedIn(liza: false);

      final states = await softLogoutOnSync(client, api);

      expect(states, [LoginState.softLoggedOut]);
      expect(client.isLogged(), isTrue);
      await client.dispose(closeDatabase: true);
    },
  );
}

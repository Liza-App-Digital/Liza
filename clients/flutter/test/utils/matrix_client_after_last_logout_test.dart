// Страж «выход из последнего аккаунта не валит build открытого чата»
// (RL-matrix-client-after-last-logout, GlitchTip #2415).
//
// При LoginState.loggedOut клиент удаляется из `clients`, а экран чата ещё
// пересобирается до ухода роутера на /home: `MatrixState.client` брал
// `clients.first` на пустом списке → StateError «No element».

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/widgets/matrix.dart';

import 'test_client.dart';

// Страж реестра регрессии: ledger:RL-matrix-client-after-last-logout
void main() {
  late Client client;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    client = await prepareTestClient(loggedIn: true);
    client.backgroundSync = false;
  });

  tearDown(() async {
    await client.dispose(closeDatabase: true);
  });

  testWidgets('после loggedOut единственного клиента `Matrix.client` не падает '
      '— AC:RL-matrix-client-after-last-logout/1', (tester) async {
    final store = await SharedPreferences.getInstance();
    final clients = [client];

    late MatrixState matrix;
    await tester.pumpWidget(
      MaterialApp(
        home: Matrix(
          clients: clients,
          store: store,
          child: Builder(
            builder: (context) {
              matrix = Matrix.of(context);
              return const SizedBox();
            },
          ),
        ),
      ),
    );
    expect(matrix.client, same(client));

    client.onLoginStateChanged.add(LoginState.loggedOut);
    await tester.pump(const Duration(milliseconds: 50));

    expect(clients, isEmpty, reason: 'клиент удалён из списка');
    expect(() => matrix.client, returnsNormally);
    expect(matrix.client, same(client));

    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(minutes: 10));
  });
}

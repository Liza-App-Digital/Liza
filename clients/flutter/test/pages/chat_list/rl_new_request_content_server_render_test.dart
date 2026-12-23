// ledger:RL-new-request-content-server
// Весь путь: ответ сервера → кэш → плашки настоящей NewRequestEmptyPage при
// следующем открытии; без ответа сервера и после reset — запасные из ARB.

// ignore_for_file: depend_on_referenced_packages

import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:matrix/matrix.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat_list/new_request_empty_page.dart';
import 'package:liza/utils/new_request_texts.dart';
import 'package:liza/widgets/matrix.dart';

import '../../utils/test_client.dart';

class _Matrix extends MatrixState {
  _Matrix(this._client, this._store);
  final Client _client;
  final SharedPreferences _store;
  @override
  Client get client => _client;
  @override
  SharedPreferences get store => _store;
}

void main() {
  late Client client;
  late SharedPreferences store;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    store = await SharedPreferences.getInstance();
    client = await prepareTestClient(loggedIn: true);
    client.backgroundSync = false;
    NewRequestTexts.instance.current = null;
    NewRequestEmptyPage.debugCanRecord = false;
  });
  tearDown(() async {
    NewRequestEmptyPage.debugCanRecord = null;
    NewRequestTexts.instance.current = null;
    await client.dispose(closeDatabase: true);
  });

  http.Response json(Object body) => http.Response.bytes(
    utf8.encode(jsonEncode(body)),
    200,
    headers: {'content-type': 'application/json; charset=utf-8'},
  );

  /// Открывает панель заново; сервер отвечает [server].
  Future<List<String>> open(
    WidgetTester tester,
    Future<http.Response> Function() server,
  ) async {
    await tester.pumpWidget(const SizedBox());
    await http.runWithClient(
      () async {
        await tester.pumpWidget(
          Provider<MatrixState>.value(
            value: _Matrix(client, store),
            child: const MaterialApp(
              locale: Locale('ru'),
              localizationsDelegates: L10n.localizationsDelegates,
              supportedLocales: L10n.supportedLocales,
              home: NewRequestEmptyPage(),
            ),
          ),
        );
        for (var i = 0; i < 5; i++) {
          await tester.pump(const Duration(milliseconds: 100));
        }
      },
      () => MockClient((request) {
        expect(request.url.path, endsWith('/liza/v1/new-request-content'));
        return server();
      }),
    );
    final chips = find.byType(ActionChip);
    return [
      for (var i = 0; i < chips.evaluate().length; i++)
        tester
            .widget<Text>(
              find.descendant(
                of: find.byKey(Key('new_request_preset_$i')),
                matching: find.byType(Text),
              ),
            )
            .data!,
    ];
  }

  testWidgets('серверные плашки — со следующего открытия, офлайн — из кэша, '
      'reset — запасные AC:RL-new-request-content-server/3', (tester) async {
    Future<http.Response> offline() async => http.Response('', 503);
    Future<http.Response> fresh() async => json({
      'ru': {
        'presets': ['Найти поставщика', 'Составить договор'],
        'examples': ['Пример с сервера'],
      },
    });

    final arb = await open(tester, offline);
    expect(arb, hasLength(3), reason: 'без сервера — три запасные из ARB');

    final first = await open(tester, fresh);
    expect(first, arb, reason: 'на открытом экране тексты не меняются');
    expect(await open(tester, offline), [
      'Найти поставщика',
      'Составить договор',
    ]);

    await open(tester, () async => json({'ru': {}}));
    expect(await open(tester, offline), arb, reason: 'после reset — запасные');
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 35));
  });
}

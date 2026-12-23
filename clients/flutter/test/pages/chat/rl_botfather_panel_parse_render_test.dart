// ledger:RL-botfather-panel-parse
//
// Настоящая панель BotFather на ответе /liza/mybots: что человек видит в
// списке, когда часть записей битая или без имени.

// ignore_for_file: depend_on_referenced_packages

import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:matrix/matrix.dart';
import 'package:provider/provider.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat/botfather_panel.dart';
import 'package:liza/widgets/matrix.dart' as liza_matrix;

import '../../utils/test_client.dart';

class _State extends liza_matrix.MatrixState {
  _State(this._client);
  final Client _client;
  @override
  Client get client => _client;
}

void main() {
  late Client client;
  late Room room;

  setUp(() async {
    client = await prepareTestClient(loggedIn: true);
    client.backgroundSync = false;
    room = Room(id: '!father:example.invalid', client: client);
  });

  tearDown(() async {
    await Future<void>.delayed(const Duration(milliseconds: 100));
    await client.dispose(closeDatabase: true);
  });

  testWidgets(
    'боты и приложения из ответа видны, бот без mxid пропущен, вместо '
    'пустого имени — mxid и app_id',
    (tester) async {
      tester.view.physicalSize = const Size(500, 1400);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      final server = MockClient(
        (request) async => http.Response.bytes(
          utf8.encode(
            jsonEncode({
              'bots': [
                {
                  'mxid': '@weather_bot:srv',
                  'name': 'Погода',
                  'username': 'weather_bot',
                },
                {'name': 'Битый бот'},
                {'mxid': 42, 'name': 'Битый с числом'},
                {'mxid': '@noname_bot:srv', 'name': '  '},
              ],
              'apps': [
                {'app_id': 'shop', 'name': 'Магазин'},
                {'app_id': 'quiz'},
              ],
            }),
          ),
          200,
        ),
      );

      await http.runWithClient(() async {
        await tester.pumpWidget(
          MaterialApp(
            locale: const Locale('ru'),
            localizationsDelegates: L10n.localizationsDelegates,
            supportedLocales: L10n.supportedLocales,
            home: Provider<liza_matrix.MatrixState>.value(
              value: _State(client),
              child: Scaffold(body: BotFatherPanel(room: room)),
            ),
          ),
        );
        for (var i = 0; i < 4; i++) {
          await tester.pump(const Duration(milliseconds: 500));
        }
      }, () => server);

      String titleOf(ListTile tile) => (tile.title! as Text).data!;
      final rows = tester
          .widgetList<ListTile>(find.byType(ListTile))
          .map(titleOf)
          .toList();
      final ru = await tester.runAsync(
        () => L10n.delegate.load(const Locale('ru')),
      );
      expect(rows, [
        ru!.botFatherCreateBot,
        'Погода',
        '@noname_bot:srv',
        ru.botFatherCreateApp,
        'Магазин',
        'quiz',
      ]);
      expect(find.text('@weather_bot'), findsOneWidget);
      expect(find.textContaining('Битый'), findsNothing);

      // Таймауты запросов профилей для аватарок.
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 200)),
      );
      await tester.pump(const Duration(seconds: 30));
    },
  );
}

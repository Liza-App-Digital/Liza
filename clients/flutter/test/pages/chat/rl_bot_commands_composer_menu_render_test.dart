// ledger:RL-bot-commands-composer-menu
// Живой `InputBar`: что видно в подсказках «/» в DM с ботом, в DM с человеком
// и в группе; выбор подсказки подставляет команду в поле.
//
// ignore_for_file: depend_on_referenced_packages

import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:matrix/matrix.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/config/setting_keys.dart';
import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat/input_bar.dart';
import 'package:liza/utils/bot_commands_registry.dart';
import 'package:liza/widgets/matrix.dart';

import '../../utils/test_client.dart';

const _bot = '@shop:bots.liza.ru';
const _human = '@bob:bots.liza.ru';
const _roomId = '!chat:x';

class _MatrixWithClient extends MatrixState {
  _MatrixWithClient(this.testClient);
  final Client testClient;
  @override
  Client get client => testClient;
}

void main() {
  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await AppSettings.init(loadWebConfigFile: false);
  });

  setUp(() {
    BotCommandsRegistry.instance.reset();
    BotCommandsRegistry.instance.httpClient = MockClient(
      (req) async => http.Response(
        jsonEncode({
          // Команды отдаёт только бот; про человека реестр знает пустоту.
          'commands': req.url.queryParameters['mxid'] == _bot
              ? [
                  {'command': 'shop', 'description': 'Магазин'},
                  {'command': 'status', 'description': 'Статус заказа'},
                ]
              : <Object>[],
        }),
        200,
        headers: {'content-type': 'application/json; charset=utf-8'},
      ),
    );
  });

  Future<TextEditingController> open(
    WidgetTester tester, {
    String? directPeer,
    bool preload = true,
  }) async {
    late final Client client;
    await tester.runAsync(() async {
      client = await prepareTestClient(loggedIn: true);
    });
    addTearDown(client.dispose);
    client.rooms.clear();
    final room = Room(id: _roomId, client: client);
    client.rooms.add(room);
    client.accountData['m.direct'] = BasicEvent(
      type: 'm.direct',
      content: {
        if (directPeer != null) directPeer: [_roomId],
      },
    );
    // Команды бота известны клиенту в любом из сценариев: в группе и в DM с
    // человеком они не должны всплыть.
    if (preload) {
      await tester.runAsync(() async {
        BotCommandsRegistry.instance.ensureLoaded(client, _bot);
        await BotCommandsRegistry.instance.loading(client, _bot);
      });
    }
    final controller = TextEditingController();
    final focus = FocusNode();
    addTearDown(controller.dispose);
    addTearDown(focus.dispose);
    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('ru'),
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        home: Provider<MatrixState>.value(
          value: _MatrixWithClient(client),
          child: Scaffold(
            body: Align(
              alignment: Alignment.bottomCenter,
              child: InputBar(
                room: room,
                controller: controller,
                focusNode: focus,
                minLines: 1,
                maxLines: 4,
                keyboardType: TextInputType.multiline,
                autofocus: true,
                onSubmitted: (_) {},
                onChanged: (_) {},
                decoration: const InputDecoration(),
                suggestionEmojis: const [],
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump(const Duration(milliseconds: 500));
    return controller;
  }

  Future<void> type(WidgetTester tester, String text) async {
    await tester.enterText(find.byType(TextField), text);
    for (var i = 0; i < 3; i++) {
      await tester.pump();
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
    }
    await tester.pump(const Duration(milliseconds: 300));
  }

  testWidgets('AC:RL-bot-commands-composer-menu/3 — DM с ботом: его команды с '
      'описанием, по префиксу; выбор подставляет «/команда »', (tester) async {
    final controller = await open(tester, directPeer: _bot);
    await type(tester, '/');
    expect(find.text('/shop'), findsOneWidget);
    expect(find.text('Магазин'), findsOneWidget);
    expect(find.text('/status'), findsOneWidget);
    expect(find.text('Статус заказа'), findsOneWidget);

    await type(tester, '/sta');
    expect(find.text('/shop'), findsNothing);
    expect(find.text('/status'), findsOneWidget);

    await tester.tap(find.text('/status'));
    await tester.pump();
    expect(controller.text, '/status ');
  });

  for (final (name, peer) in [('DM с человеком', _human), ('группа', null)]) {
    testWidgets('AC:RL-bot-commands-composer-menu/3 — $name: команд бота нет', (
      tester,
    ) async {
      await open(tester, directPeer: peer);
      await type(tester, '/');
      expect(find.text('/shop'), findsNothing);
      expect(find.text('Магазин'), findsNothing);
      await type(tester, '/sh');
      expect(find.text('/shop'), findsNothing);
    });
  }

  testWidgets('AC:RL-bot-commands-composer-menu/6 — команды ещё не загружены: '
      'меню видно с первого «/»', (tester) async {
    await open(tester, directPeer: _bot, preload: false);
    await type(tester, '/');
    expect(find.text('/shop'), findsOneWidget);
    expect(find.text('Магазин'), findsOneWidget);
  });
}

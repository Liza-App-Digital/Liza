// ledger:RL-bot-miniapp-button-config
// Настройки BotFather на живых `ChatInputRow` и `ChatListItem`: кнопка mini App
// есть, переименована или выключена — независимо в чате и в списке.
//
// ignore_for_file: depend_on_referenced_packages

import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:matrix/matrix.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/config/setting_keys.dart';
import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat/chat.dart';
import 'package:liza/pages/chat/chat_input_row.dart';
import 'package:liza/pages/chat_list/chat_list_item.dart';
import 'package:liza/utils/bot_interactive_api.dart';
import 'package:liza/utils/bot_miniapp_registry.dart';
import 'package:liza/widgets/matrix.dart';

import '../../utils/test_client.dart';

const _bot = '@shop:example.invalid';
const _roomId = '!shop:example.invalid';

class _Matrix extends MatrixState {
  _Matrix(this.testClient);
  final Client testClient;
  @override
  Client get client => testClient;
  @override
  bool get isMultiAccount => false;
}

class _Controller extends ChatController {
  _Controller(this.testRoom) {
    inputFocus = FocusNode();
    sendingClient = testRoom.client;
  }
  final Room testRoom;
  @override
  Room get room => testRoom;
  @override
  void onInputBarChanged(String text) {}
}

/// (настройки с сервера, что видно; `null` — кнопки нет)
const _cases = <(String, Map<String, Object?>, String?)>[
  ('настройки не заданы', {}, 'Открыть'),
  ('включена', {'enabled': true}, 'Открыть'),
  ('переименована', {'label': 'Каталог'}, 'Каталог'),
  ('пустое название', {'label': '   '}, 'Открыть'),
  ('выключена', {'enabled': false, 'label': 'Каталог'}, null),
];

void main() {
  late Client client;
  late SharedPreferences store;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await AppSettings.init(loadWebConfigFile: false);
    store = await SharedPreferences.getInstance();
    client = await prepareTestClient(loggedIn: true);
    client.backgroundSync = false;
    BotInteractiveApi.transportFactory = () =>
        MockClient((_) async => http.Response(jsonEncode({'bots': []}), 200));
    TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger
        .setMockMessageHandler(
          'dev.flutter.pigeon.wakelock_plus_platform_interface.'
          'WakelockPlusApi.toggle',
          (_) async =>
              const StandardMessageCodec().encodeMessage(<Object?>[null]),
        );
  });

  tearDown(() async {
    BotInteractiveApi.transportFactory = http.Client.new;
    await client.dispose(closeDatabase: true);
  });

  /// DM с ботом; реестр получает ответ `/liza/mybots` как от сервера.
  Future<Room> botDm(
    WidgetTester tester, {
    Map<String, Object?> composer = const {},
    Map<String, Object?> list = const {},
  }) async {
    client.rooms.clear();
    final room = Room(id: _roomId, client: client);
    client.rooms.add(room);
    client.accountData['m.direct'] = BasicEvent(
      type: 'm.direct',
      content: {
        _bot: [_roomId],
      },
    );
    final body = jsonEncode({
      'apps': [
        {
          'app_id': 'a1',
          'name': 'Shop',
          'app_url': 'https://shop.example.invalid',
          'bot_mxid': _bot,
          if (composer.containsKey('enabled'))
            'composer_button_enabled': composer['enabled'],
          if (composer.containsKey('label'))
            'composer_button_label': composer['label'],
          if (list.containsKey('enabled'))
            'list_button_enabled': list['enabled'],
          if (list.containsKey('label')) 'list_button_label': list['label'],
        },
      ],
    });
    await tester.runAsync(() async {
      final before = BotMiniAppRegistry.instance.revision.value;
      await http.runWithClient(
        () async {
          BotMiniAppRegistry.instance.ensureLoaded(client, force: true);
          while (BotMiniAppRegistry.instance.revision.value == before) {
            await Future<void>.delayed(const Duration(milliseconds: 10));
          }
        },
        () => MockClient(
          (_) async => http.Response(
            body,
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          ),
        ),
      );
    });
    return room;
  }

  Future<void> pumpApp(WidgetTester tester, Widget home) async {
    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('ru'),
        localizationsDelegates: const [
          L10n.delegate,
          GlobalMaterialLocalizations.delegate,
          GlobalWidgetsLocalizations.delegate,
          GlobalCupertinoLocalizations.delegate,
        ],
        supportedLocales: L10n.supportedLocales,
        home: home,
      ),
    );
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));
  }

  Future<void> unmount(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(minutes: 1));
  }

  Future<void> composer(WidgetTester tester, Room room) async {
    final controller = _Controller(room);
    addTearDown(controller.sendController.dispose);
    addTearDown(controller.inputFocus.dispose);
    addTearDown(controller.scrollController.dispose);
    await pumpApp(
      tester,
      Provider<MatrixState>.value(
        value: _Matrix(client),
        child: Scaffold(
          body: Align(
            alignment: Alignment.bottomCenter,
            child: ChatInputRow(controller),
          ),
        ),
      ),
    );
    expect(find.byIcon(Icons.add_circle_outline), findsOneWidget);
  }

  Future<void> chatList(WidgetTester tester, Room room) => pumpApp(
    tester,
    Matrix(
      clients: [client],
      store: store,
      child: Scaffold(body: ChatListItem(room, onTap: () {})),
    ),
  );

  void expectButton(String? label) {
    for (final candidate in ['Открыть', 'Каталог']) {
      expect(
        find.text(candidate),
        candidate == label ? findsOneWidget : findsNothing,
      );
    }
  }

  for (final (name, settings, label) in _cases) {
    testWidgets('кнопка в чате: $name', (tester) async {
      final room = await botDm(tester, composer: settings);
      await composer(tester, room);
      expectButton(label);
      await unmount(tester);
    });

    testWidgets('кнопка в списке чатов: $name', (tester) async {
      final room = await botDm(tester, list: settings);
      await chatList(tester, room);
      expectButton(label);
      await unmount(tester);
    });
  }

  testWidgets('выключение в чате не трогает список и наоборот', (tester) async {
    final room = await botDm(tester, composer: {'enabled': false});
    await composer(tester, room);
    expect(find.text('Открыть'), findsNothing);
    await unmount(tester);
    await chatList(tester, room);
    expect(find.text('Открыть'), findsOneWidget);
    await unmount(tester);

    final other = await botDm(tester, list: {'enabled': false});
    await chatList(tester, other);
    expect(find.text('Открыть'), findsNothing);
    await unmount(tester);
    await composer(tester, other);
    expect(find.text('Открыть'), findsOneWidget);
    await unmount(tester);
  });
}

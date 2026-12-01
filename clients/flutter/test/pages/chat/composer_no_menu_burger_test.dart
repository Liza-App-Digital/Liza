// ignore_for_file: depend_on_referenced_packages
// ledger:RL-composer-no-menu-burger
// guard.render:real-widget — настоящий ChatInputRow, подменены только зависимости.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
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
import 'package:liza/utils/bot_interactive_api.dart';
import 'package:liza/pages/chat/input_bar.dart';
import 'package:liza/widgets/matrix.dart';
import '../../utils/test_client.dart';

class _MatrixHarness extends MatrixState {
  _MatrixHarness(this.testClient);
  final Client testClient;
  @override
  Client get client => testClient;
  @override
  bool get isMultiAccount => false;
}

class _ControllerHarness extends ChatController {
  _ControllerHarness(this.currentRoom) {
    inputFocus = FocusNode();
    sendingClient = currentRoom.client;
  }
  Room currentRoom;
  @override
  Room get room => currentRoom;
  @override
  void onInputBarChanged(String text) {}
}

class _SendRoom extends Room {
  _SendRoom({required super.id, required super.client})
    : super(membership: Membership.join);
  final sends = <Map<String, Object?>>[];
  Completer<String?>? result;
  @override
  Future<String?> sendTextEvent(
    String message, {
    String? txid,
    Event? inReplyTo,
    String? editEventId,
    bool parseMarkdown = true,
    bool parseCommands = true,
    String msgtype = MessageTypes.Text,
    String? threadRootEventId,
    String? threadLastEventId,
    StringBuffer? commandStdout,
    bool addMentions = true,
    bool displayPendingEvent = true,
  }) async {
    sends.add({
      'message': message,
      'parseCommands': parseCommands,
      'reply': inReplyTo,
      'edit': editEventId,
      'thread': threadRootEventId,
    });
    return result == null ? r'$menu' : await result!.future;
  }
}

Future<(_SendRoom, _ControllerHarness)> _setup(
  WidgetTester tester, {
  String host = 'synapse.liza.laba.prodamus.tech',
  String? peer = '@support:bots.liza.ru',
  // false — m.direct знает собеседника, а состава комнаты в памяти нет вовсе.
  bool peerMemberState = true,
}) async {
  late Client client;
  await tester.runAsync(() async {
    client = await prepareTestClient(
      loggedIn: true,
      homeserver: Uri.https(host),
    );
  });
  client.backgroundSync = false;
  addTearDown(() => tester.runAsync(() => client.dispose(closeDatabase: true)));
  client.rooms.clear();
  final room = _SendRoom(id: '!support:$host', client: client);
  client.rooms.add(room);
  if (peer != null && peerMemberState) {
    room.setState(
      StrippedStateEvent(
        senderId: peer,
        type: EventTypes.RoomMember,
        stateKey: peer,
        content: {'membership': 'join', 'displayname': peer},
      ),
    );
  }
  client.accountData['m.direct'] = BasicEvent(
    type: 'm.direct',
    content: {
      if (peer != null) peer: [room.id],
    },
  );
  final controller = _ControllerHarness(room);
  addTearDown(controller.sendController.dispose);
  addTearDown(controller.inputFocus.dispose);
  addTearDown(controller.scrollController.dispose);
  return (room, controller);
}

Future<void> _mount(
  WidgetTester tester,
  _ControllerHarness controller, {
  String locale = 'ru',
  double scale = 1,
  String? fontFamily,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      locale: Locale(locale),
      theme: ThemeData(fontFamily: fontFamily),
      localizationsDelegates: L10n.localizationsDelegates,
      supportedLocales: L10n.supportedLocales,
      home: Provider<MatrixState>.value(
        value: _MatrixHarness(controller.room.client),
        child: RepaintBoundary(
          key: const Key("support-composer-image"),
          child: Scaffold(
            body: MediaQuery(
              data: MediaQueryData(textScaler: TextScaler.linear(scale)),
              child: Align(
                alignment: Alignment.bottomCenter,
                child: ValueListenableBuilder<TextEditingValue>(
                  valueListenable: controller.sendController,
                  builder: (context, _, _) => ChatInputRow(controller),
                ),
              ),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.pump(const Duration(milliseconds: 500));
  await tester.pump(const Duration(milliseconds: 500));
}

Finder get _burger => find.byIcon(Icons.menu);
Finder get _menuLabel => find.widgetWithText(TextButton, 'Меню');

void _expectNoBurger() {
  expect(_burger, findsNothing);
  expect(_menuLabel, findsNothing);
}

void _setName(Room room, String name) => room.setState(
  StrippedStateEvent(
    senderId: room.client.userID!,
    type: EventTypes.RoomName,
    stateKey: '',
    content: {'name': name},
  ),
);

void main() {
  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await AppSettings.init();
    await L10n.delegate.load(const Locale('ru'));
  });
  setUp(() {
    BotInteractiveApi.transportFactory = () =>
        MockClient((_) async => http.Response(jsonEncode({'bots': []}), 200));
  });
  tearDown(() => BotInteractiveApi.transportFactory = http.Client.new);

  // AC:RL-composer-no-menu-burger/1..6 — ∀ типов чата, поле пустое и непустое.
  for (final kind in [
    'human-dm',
    'group',
    'botfather',
    'support-dm',
    'support-hub',
    'bot-dm',
  ]) {
    testWidgets('бургера нет: $kind', (tester) async {
      final (room, controller) = await _setup(
        tester,
        peer: switch (kind) {
          'human-dm' => '@person:bots.liza.ru',
          'botfather' => '@botfather:bots.liza.ru',
          'support-dm' => '@support:bots.liza.ru',
          'bot-dm' => '@shop:bots.liza.ru',
          _ => null,
        },
      );
      if (kind == 'group') _setName(room, 'Группа');
      if (kind == 'support-hub') {
        _setName(room, 'Liza support hub');
        room.setState(
          StrippedStateEvent(
            senderId: room.client.userID!,
            type: EventTypes.RoomMember,
            stateKey: '@support:bots.liza.ru',
            content: {'membership': 'join'},
          ),
        );
      }
      await _mount(tester, controller);
      expect(find.byType(ChatInputRow), findsOneWidget);
      _expectNoBurger();
      // AC:RL-composer-no-menu-burger/7 — соседи на месте.
      expect(find.byType(TextField), findsOneWidget);
      expect(find.byIcon(Icons.add_circle_outline), findsWidgets);
      await tester.enterText(find.byType(TextField), 'привет');
      await tester.pump();
      _expectNoBurger();
      expect(tester.takeException(), isNull);
    });
  }

  // AC:RL-composer-no-menu-burger/8
  test('source-scan: в chat_input_row.dart нет Icons.menu и chatInputMenu', () {
    final src = File('lib/pages/chat/chat_input_row.dart').readAsStringSync();
    expect(src.contains('Icons.menu'), isFalse);
    expect(src.contains('chatInputMenu'), isFalse);
    expect(src.contains('InteractiveBotMenu'), isFalse);
  });

  // AC:RL-composer-no-menu-burger/9 — «/menu» вместо кнопки.
  for (final kind in ['botfather', 'support-dm', 'support-hub', 'human']) {
    testWidgets('подсказка /menu: $kind', (tester) async {
      final (room, _) = await _setup(
        tester,
        peer: switch (kind) {
          'botfather' => '@botfather:bots.liza.ru',
          'support-dm' => '@support:bots.liza.ru',
          'human' => '@person:bots.liza.ru',
          _ => null,
        },
      );
      if (kind == 'support-hub') {
        _setName(room, 'Liza support hub');
        room.setState(
          StrippedStateEvent(
            senderId: room.client.userID!,
            type: EventTypes.RoomMember,
            stateKey: '@support:bots.liza.ru',
            content: {'membership': 'join'},
          ),
        );
      }
      final s = botFatherMenuCommandSuggestion(room, 'me');
      if (kind == 'human') {
        expect(s, isNull);
      } else {
        expect(s?['name'], 'menu');
      }
    });
  }
}

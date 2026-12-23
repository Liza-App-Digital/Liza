// ignore_for_file: depend_on_referenced_packages
// ledger:RL-bot-commands-safety-menu
//
// Команды бота в композере (bot-api-compat-fixes, D11): подсказки «/»
// появляются по приезду команд без ввода следующего символа; кэш команд живёт
// 5 минут — повторное открытие чата после этого перечитывает их. Реальный
// виджет `InputBar`. (Кнопка меню удалена 2026-12-01, RL-composer-no-menu-burger.)
import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:matrix/matrix.dart';
import 'package:provider/provider.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat/input_bar.dart';
import 'package:liza/utils/bot_commands_registry.dart';
import 'package:liza/utils/client_manager.dart';
import 'package:liza/widgets/matrix.dart';
import '../../utils/test_client.dart';

const _bot = '@shop:bots.liza.ru';
const _botRoom = '!botdm:x';

http.Response _commands() => http.Response(
  jsonEncode({
    'commands': [
      {'command': 'shop', 'description': 'Магазин'},
      {'command': 'leave', 'description': 'Отписаться'},
    ],
  }),
  200,
  headers: {'content-type': 'application/json; charset=utf-8'},
);

/// Подсказки InputBar берут `Matrix.of(context).client`; в тесте нет
/// смонтированного Matrix — отдаём тестовый клиент.
class _MatrixWithClient extends MatrixState {
  final Client testClient;
  _MatrixWithClient(this.testClient);

  @override
  Client get client => testClient;
}

void main() {
  final requests = <Uri>[];
  Completer<void>? gate;

  setUp(() {
    requests.clear();
    gate = null;
    BotCommandsRegistry.instance.reset();
    BotCommandsRegistry.instance.httpClient = MockClient((req) async {
      requests.add(req.url);
      if (gate != null) await gate!.future;
      return _commands();
    });
  });

  Future<(Client, Room)> setup(WidgetTester tester) async {
    late final Client client;
    await tester.runAsync(() async {
      client = await prepareTestClient(loggedIn: true);
    });
    addTearDown(client.dispose);
    client.rooms.clear();
    client.rooms.add(Room(id: _botRoom, client: client));
    client.accountData['m.direct'] = BasicEvent(
      type: 'm.direct',
      content: {
        _bot: [_botRoom],
      },
    );
    return (client, client.getRoomById(_botRoom)!);
  }

  Widget app(Widget child, {MatrixState? matrix}) => MaterialApp(
    locale: const Locale('ru'),
    localizationsDelegates: L10n.localizationsDelegates,
    supportedLocales: L10n.supportedLocales,
    home: Provider<MatrixState>.value(
      value: matrix ?? MatrixState(),
      child: Scaffold(
        body: Align(alignment: Alignment.bottomCenter, child: child),
      ),
    ),
  );

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 3; i++) {
      await tester.pump();
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
    }
    await tester.pump(const Duration(milliseconds: 300));
  }

  testWidgets('«/» набран до загрузки команд → подсказки бота появляются, '
      'когда команды приехали, без ввода следующего символа', (tester) async {
    // AC:RL-bot-commands-safety-menu/4
    final (client, room) = await setup(tester);
    gate = Completer<void>();
    BotCommandsRegistry.instance.ensureLoaded(client, _bot);
    final controller = TextEditingController();
    final focus = FocusNode();
    addTearDown(controller.dispose);
    addTearDown(focus.dispose);
    await tester.pumpWidget(
      app(
        InputBar(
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
        matrix: _MatrixWithClient(client),
      ),
    );
    // L10n грузится отложенно (deferred) — даём ей подняться.
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump(const Duration(milliseconds: 500));
    await tester.enterText(find.byType(TextField), '/');
    await settle(tester);
    expect(find.text('/shop'), findsNothing);

    gate!.complete();
    await settle(tester);
    expect(find.text('/shop'), findsOneWidget);
    expect(find.text('Магазин'), findsOneWidget);
    expect(controller.text, '/', reason: 'текст не менялся');
  });

  test(
    'кэш 5 мин: повторное открытие чата в пределах TTL не ходит в сеть, '
    'после — перечитывает команды (setMyCommands виден без перезапуска)',
    () async {
      // AC:RL-bot-commands-safety-menu/5
      final client = await prepareTestClient(loggedIn: true);
      addTearDown(() => client.dispose(closeDatabase: true));
      var now = DateTime(2026, 10, 5, 12);
      final reg = BotCommandsRegistry.instance..now = () => now;
      final revisions = <int>[];
      void onRevision() => revisions.add(reg.revision.value);
      reg.revision.addListener(onRevision);
      addTearDown(() => reg.revision.removeListener(onRevision));

      reg.ensureLoaded(client, _bot);
      await reg.loading(client, _bot);
      expect(requests, hasLength(1));
      expect(reg.hasCommand(client, _bot, 'shop'), isTrue);

      now = now.add(const Duration(minutes: 4, seconds: 59));
      reg.ensureLoaded(client, _bot);
      expect(reg.loading(client, _bot), isNull);
      expect(requests, hasLength(1));

      reg.httpClient = MockClient((req) async {
        requests.add(req.url);
        return http.Response(
          jsonEncode({
            'commands': [
              {'command': 'new', 'description': 'Новая'},
            ],
          }),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      });
      now = now.add(const Duration(seconds: 2));
      reg.ensureLoaded(client, _bot);
      await reg.loading(client, _bot);
      expect(requests, hasLength(2));
      expect(reg.hasCommand(client, _bot, 'new'), isTrue);
      expect(reg.hasCommand(client, _bot, 'shop'), isFalse);
      expect(
        revisions,
        hasLength(2),
        reason: 'каждая загрузка бампает revision',
      );
    },
  );

  group('единый allowlist меню «/» для ботов и групп с агентами', () {
    Future<void> openSlash(
      WidgetTester tester,
      Client client,
      Room room,
    ) async {
      final controller = TextEditingController();
      final focus = FocusNode();
      addTearDown(controller.dispose);
      addTearDown(focus.dispose);
      await tester.pumpWidget(
        app(
          InputBar(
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
          matrix: _MatrixWithClient(client),
        ),
      );
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump(const Duration(milliseconds: 500));
      await tester.enterText(find.byType(TextField), '/');
      await settle(tester);
    }

    testWidgets(
      // AC:RL-bot-commands-composer-menu/7
      'DM с ботом без команд: меню «/» пустое, системных Matrix-команд нет',
      (tester) async {
        late final Client client;
        await tester.runAsync(() async {
          client = await prepareTestClient(loggedIn: true);
          ClientManager.registerLizaCommands(client);
        });
        addTearDown(() => client.dispose(closeDatabase: true));
        const reportsBot = '@reports:bots.liza.ru';
        const roomId = '!reports:x';
        client.rooms.clear();
        client.rooms.add(Room(id: roomId, client: client));
        client.accountData['m.direct'] = BasicEvent(
          type: 'm.direct',
          content: {
            reportsBot: [roomId],
          },
        );
        BotCommandsRegistry.instance.httpClient = MockClient(
          (_) async => http.Response(jsonEncode({'commands': []}), 200),
        );

        await openSlash(tester, client, client.getRoomById(roomId)!);

        expect(find.byType(ListTile), findsNothing);
        for (final forbidden in const [
          '/logoutall',
          '/discardsession',
          '/roomupgrade',
          '/ban',
          '/me',
          '/hug',
          '/myapps',
          '/newapp',
          '/capsule',
        ]) {
          expect(find.text(forbidden), findsNothing, reason: forbidden);
        }
      },
    );

    testWidgets(
      'DM с BotFather: /menu первой без дубля + его команды, без Matrix SDK',
      (tester) async {
        late final Client client;
        await tester.runAsync(() async {
          client = await prepareTestClient(loggedIn: true);
          ClientManager.registerLizaCommands(client);
        });
        addTearDown(() => client.dispose(closeDatabase: true));
        const bf = '@botfather:bots.liza.ru';
        const roomId = '!bf:x';
        client.rooms.clear();
        client.rooms.add(Room(id: roomId, client: client));
        client.accountData['m.direct'] = BasicEvent(
          type: 'm.direct',
          content: {
            bf: [roomId],
          },
        );
        BotCommandsRegistry.instance.httpClient = MockClient(
          (_) async => http.Response.bytes(
            utf8.encode(
              jsonEncode({
                'commands': [
                  {'command': 'menu', 'description': 'Меню'},
                  {'command': 'newbot', 'description': 'Создать бота'},
                  {'command': 'mybots', 'description': 'Мои боты'},
                  {'command': 'newapp', 'description': 'Подключить mini app'},
                  {'command': 'myapps', 'description': 'Мои приложения'},
                  {'command': 'cancel', 'description': 'Отмена'},
                ],
              }),
            ),
            200,
            headers: const {'content-type': 'application/json; charset=utf-8'},
          ),
        );

        await openSlash(tester, client, client.getRoomById(roomId)!);

        expect(find.text('/menu'), findsOneWidget);
        expect(find.text('/newbot'), findsOneWidget);
        expect(find.text('/mybots'), findsOneWidget);
        expect(find.text('/newapp'), findsOneWidget);
        // Остальные пункты в списке (ListView maxHeight: 280) доступны по скроллу.
        await tester.drag(find.byType(ListView), const Offset(0, -300));
        await tester.pump();
        expect(find.text('/myapps'), findsOneWidget);
        expect(find.text('/cancel'), findsOneWidget);
        expect(find.text('/logoutall'), findsNothing);
        expect(find.text('/clearcache'), findsNothing);
        expect(find.text('/send'), findsNothing);
        expect(find.text('/capsule'), findsNothing);
      },
    );

    testWidgets(
      'Группа с Лизой: /avatar, /capsule и групповые команды Лизы без /keys и Matrix SDK',
      (tester) async {
        late final Client client;
        await tester.runAsync(() async {
          client = await prepareTestClient(loggedIn: true);
          ClientManager.registerLizaCommands(client);
        });
        addTearDown(() => client.dispose(closeDatabase: true));
        const liza = '@liza:bots.liza.ru';
        const roomId = '!grp:x';
        client.rooms.clear();
        final room = Room(id: roomId, client: client);
        room.setState(
          Event(
            type: EventTypes.RoomPowerLevels,
            stateKey: '',
            eventId: 'pl',
            originServerTs: DateTime(2026),
            senderId: client.userID!,
            room: room,
            content: {
              'users': {client.userID!: 100},
              'state_default': 50,
            },
          ),
        );
        room.setState(
          Event(
            type: EventTypes.RoomMember,
            stateKey: liza,
            eventId: 'mem-liza',
            originServerTs: DateTime(2026),
            senderId: liza,
            room: room,
            content: {'membership': 'join', 'displayname': 'Liza'},
          ),
        );
        client.rooms.add(room);
        BotCommandsRegistry.instance.httpClient = MockClient((req) async {
          final scope = req.url.queryParameters['scope'];
          final cmds = scope == 'group'
              ? [
                  {'command': 'clear', 'description': 'Заново'},
                  {'command': 'page', 'description': 'Страница'},
                  {'command': 'help', 'description': 'Помощь'},
                ]
              : [
                  {'command': 'clear', 'description': 'Заново'},
                  {'command': 'keys', 'description': 'Ключи'},
                  {'command': 'page', 'description': 'Страница'},
                  {'command': 'help', 'description': 'Помощь'},
                ];
          return http.Response.bytes(
            utf8.encode(jsonEncode({'commands': cmds})),
            200,
            headers: const {'content-type': 'application/json; charset=utf-8'},
          );
        });

        await openSlash(tester, client, room);

        expect(find.text('/avatar'), findsOneWidget);
        expect(find.text('/capsule'), findsOneWidget);
        expect(find.text('/clear'), findsOneWidget);
        expect(find.text('/page'), findsOneWidget);
        await tester.drag(find.byType(ListView), const Offset(0, -300));
        await tester.pump();
        expect(find.text('/help'), findsOneWidget);
        expect(find.text('/keys'), findsNothing);
        expect(find.text('/logoutall'), findsNothing);
        expect(find.text('/ban'), findsNothing);
      },
    );
  });
}

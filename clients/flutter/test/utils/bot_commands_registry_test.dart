// ledger:RL-bot-commands-composer-menu
//
// Меню «/» бота (Liza Bot API setMyCommands → GET /liza/v1/bot-commands): реестр
// команд и подсказки композера. Требование — Даниэль Фурман 23.09: «setMyCommands
// и меню /: с нормальной отрисовкой на клиенте». Сервер — test_bot_commands.py.
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:matrix/matrix.dart';

import 'package:liza/pages/chat/chat.dart';
import 'package:liza/pages/chat/input_bar.dart';
import 'package:liza/utils/bot_commands_registry.dart';
import '../utils/test_client.dart';

const _bot = '@menu:bots.liza.ru';
const _human = '@bob:example.invalid';

void main() {
  final requested = <Uri>[];

  setUp(() {
    requested.clear();
    BotCommandsRegistry.instance.reset();
    BotCommandsRegistry.instance.httpClient = MockClient((req) async {
      requested.add(req.url);
      final mxid = req.url.queryParameters['mxid'];
      if (mxid == _bot) {
        return http.Response(
          jsonEncode({
            'commands': [
              {'command': 'start', 'description': 'Начать'},
              {'command': 'help', 'description': 'Помощь'},
              {'command': 'shop', 'description': 'Магазин'},
            ],
          }),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      }
      return http.Response(jsonEncode({'commands': []}), 200);
    });
  });

  Future<(Client, Room, Room, Room)> rooms() async {
    final client = await prepareTestClient(loggedIn: true);
    client.rooms.clear();
    client.rooms.addAll([
      Room(id: '!botdm:x', client: client),
      Room(id: '!humandm:x', client: client),
      Room(id: '!group:x', client: client),
    ]);
    client.accountData['m.direct'] = BasicEvent(
      type: 'm.direct',
      content: {
        _bot: ['!botdm:x'],
        _human: ['!humandm:x'],
      },
    );
    return (
      client,
      client.getRoomById('!botdm:x')!,
      client.getRoomById('!humandm:x')!,
      client.getRoomById('!group:x')!,
    );
  }

  test('parseBotCommands: нормализует и пропускает мусор', () {
    final parsed = parseBotCommands({
      'commands': [
        {'command': 'Start', 'description': 'Начать'},
        {'command': '', 'description': 'пусто'},
        {'description': 'без имени'},
        'мусор',
        {'command': 'help'},
      ],
    });
    expect(parsed.map((c) => '${c.command}:${c.description}').toList(), [
      'start:Начать',
      'help:',
    ]);
    expect(parseBotCommands({'error': 'x'}), isEmpty);
    expect(parseBotCommands(null), isEmpty);
  });

  test(
    // AC:RL-bot-commands-composer-menu/3
    '«/» в чатах ∀ {DM с ботом с командами → есть; DM с человеком, группа → нет}',
    () async {
      final (client, botRoom, humanRoom, group) = await rooms();
      await BotCommandsRegistry.instance.load(client, _bot);
      await BotCommandsRegistry.instance.load(client, _human);

      final all = botCommandSuggestions(botRoom, '');
      expect(all.map((s) => s['name']), ['start', 'help', 'shop']);
      expect(all.first['type'], 'botcommand');
      expect(all.first['description'], 'Начать');
      expect(botCommandSuggestions(botRoom, 'sh').map((s) => s['name']), [
        'shop',
      ]);

      expect(botCommandSuggestions(humanRoom, ''), isEmpty);
      expect(botCommandSuggestions(group, ''), isEmpty);
      // Запрос публичный: только mxid бота, без токена.
      expect(requested.first.path, '/liza/v1/bot-commands');
      await client.dispose(closeDatabase: true);
    },
  );

  test(
    // AC:RL-bot-commands-composer-menu/4
    'команда из меню бота — бот-команда; Matrix-команды SDK остаются за SDK',
    () async {
      final (client, _, _, _) = await rooms();
      await BotCommandsRegistry.instance.load(client, _bot);
      final reg = BotCommandsRegistry.instance;
      expect(reg.hasCommand(client, _bot, 'shop'), isTrue);
      expect(reg.hasCommand(client, _bot, 'SHOP'), isTrue);
      expect(reg.hasCommand(client, _bot, 'unknown'), isFalse);
      expect(reg.hasCommand(client, _human, 'shop'), isFalse);
      // Статический набор BotFather/Лизы не потерян.
      expect(ChatController.isBotComposerCommand('newbot'), isTrue);
      // Команда, которой нет в меню бота, остаётся за SDK (/me). Порядок
      // «меню бота раньше client.commands» — RL-bot-commands-safety-menu.
      expect(client.commands.containsKey('me'), isTrue);
      await client.dispose(closeDatabase: true);
    },
  );

  test(
    // AC:RL-bot-commands-composer-menu/6
    'первый «/» дожидается загрузки: параллельные ensureLoaded — один запрос, после await команды есть',
    () async {
      final (client, botRoom, _, _) = await rooms();
      final reg = BotCommandsRegistry.instance;
      final a = reg.ensureLoaded(client, _bot);
      final b = reg.ensureLoaded(client, _bot);
      expect(identical(a, b), isTrue);
      expect(botCommandSuggestions(botRoom, ''), isEmpty);
      await b;
      expect(requested, hasLength(1));
      expect(botCommandSuggestions(botRoom, '').map((s) => s['name']), [
        'start',
        'help',
        'shop',
      ]);
      // Кэш свежий — повторный вызов сразу завершён и в сеть не идёт.
      await reg.ensureLoaded(client, _bot);
      expect(requested, hasLength(1));
      await client.dispose(closeDatabase: true);
    },
  );

  test('сбой сети → команд нет, композер не падает; повтор по TTL', () async {
    final (client, botRoom, _, _) = await rooms();
    BotCommandsRegistry.instance.httpClient = MockClient(
      (_) async => throw Exception('offline'),
    );
    await BotCommandsRegistry.instance.load(client, _bot);
    expect(botCommandSuggestions(botRoom, ''), isEmpty);
    // ensureLoaded в пределах TTL после попытки не долбит сеть.
    var calls = 0;
    BotCommandsRegistry.instance.httpClient = MockClient((_) async {
      calls++;
      return http.Response('{}', 200);
    });
    BotCommandsRegistry.instance.ensureLoaded(client, _bot);
    await Future<void>.delayed(Duration.zero);
    expect(calls, 0);
    await client.dispose(closeDatabase: true);
  });

  test(
    // AC:RL-bot-commands-composer-menu/7
    'scope private/group раздельно кэшируются; группа с ботами и коллизии имён',
    () async {
      final (client, botRoom, _, group) = await rooms();
      const liza = '@liza:bots.liza.ru';
      const shop = '@shop:bots.liza.ru';
      final scopesSeen = <String>[];
      BotCommandsRegistry.instance.httpClient = MockClient((req) async {
        final mxid = req.url.queryParameters['mxid'];
        final scope = req.url.queryParameters['scope'] ?? 'default';
        scopesSeen.add('$mxid|$scope');
        http.Response jsonUtf8(Map<String, Object?> payload) =>
            http.Response.bytes(
              utf8.encode(jsonEncode(payload)),
              200,
              headers: const {
                'content-type': 'application/json; charset=utf-8',
              },
            );
        if (mxid == liza && scope == 'private') {
          return jsonUtf8({
            'commands': [
              {'command': 'clear', 'description': 'Заново'},
              {'command': 'keys', 'description': 'Ключи'},
              {'command': 'help', 'description': 'Помощь'},
            ],
          });
        }
        if (mxid == liza && scope == 'group') {
          return jsonUtf8({
            'commands': [
              {'command': 'clear', 'description': 'Заново'},
              {'command': 'help', 'description': 'Помощь'},
            ],
          });
        }
        if (mxid == shop && scope == 'group') {
          return jsonUtf8({
            'commands': [
              {'command': 'help', 'description': 'Помощь магазина'},
              {'command': 'capsule', 'description': 'Кофе в капсулах'},
            ],
          });
        }
        return jsonUtf8({'commands': []});
      });

      final reg = BotCommandsRegistry.instance;
      await reg.ensureLoaded(client, liza, scope: 'private');
      await reg.ensureLoaded(client, liza, scope: 'group');
      await reg.ensureLoaded(client, shop, scope: 'group');

      expect(
        reg.commandsFor(client, liza, scope: 'private').map((c) => c.command),
        ['clear', 'keys', 'help'],
      );
      expect(
        reg.commandsFor(client, liza, scope: 'group').map((c) => c.command),
        ['clear', 'help'],
      );
      expect(scopesSeen, ['$liza|private', '$liza|group', '$shop|group']);

      // В группе с одним ботом: без адресации, без DM-команды keys.
      expect(
        botCommandSuggestions(
          group,
          '',
          groupBots: const [liza],
        ).map((s) => s['name']),
        ['clear', 'help'],
      );

      // Два бота с общим именем /help и коллизия с локальной /capsule → @bot.
      expect(
        botCommandSuggestions(
          group,
          '',
          groupBots: const [liza, shop],
          reservedNames: const {'capsule'},
        ).map((s) => s['name']),
        ['clear', 'help@liza', 'help@shop', 'capsule@shop'],
      );

      // Дедуп skipNames (например /menu для BotFather).
      await reg.load(client, _bot);
      expect(
        botCommandSuggestions(
          botRoom,
          '',
          skipNames: const {'start'},
        ).map((s) => s['name']),
        isNot(contains('start')),
      );

      await client.dispose(closeDatabase: true);
    },
  );

  test(
    'передаёт Authorization и room_id для персональных команд и изолирует кэш по комнате',
    () async {
      final (client, botRoom, _, _) = await rooms();
      final seenRequests = <http.Request>[];
      BotCommandsRegistry.instance.httpClient = MockClient((req) async {
        seenRequests.add(req);
        final hasAuth =
            (req.headers['Authorization'] ?? '').startsWith('Bearer ');
        final roomId = req.url.queryParameters['room_id'];
        return http.Response.bytes(
          utf8.encode(
            jsonEncode({
              'commands': [
                {'command': 'help', 'description': 'Помощь'},
                if (hasAuth && roomId == '!botdm:x')
                  {'command': 'mobio', 'description': 'Личный кабинет покупок'},
              ],
            }),
          ),
          200,
          headers: const {'content-type': 'application/json; charset=utf-8'},
        );
      });

      final reg = BotCommandsRegistry.instance;
      await reg.ensureLoaded(
        client,
        _bot,
        scope: 'private',
        roomId: botRoom.id,
      );
      expect(seenRequests, hasLength(1));
      expect(seenRequests.first.url.queryParameters['room_id'], '!botdm:x');
      if ((client.accessToken ?? '').isNotEmpty) {
        expect(
          seenRequests.first.headers['Authorization'],
          'Bearer ${client.accessToken}',
        );
        expect(
          botCommandSuggestions(botRoom, '').map((s) => s['name']),
          ['help', 'mobio'],
        );
        expect(
          reg.hasCommand(
            client,
            _bot,
            'mobio',
            scope: 'private',
            roomId: botRoom.id,
          ),
          isTrue,
        );
        expect(
          reg.hasCommand(
            client,
            _bot,
            'mobio',
            scope: 'private',
            roomId: '!other:x',
          ),
          isFalse,
        );
      }

      await client.dispose(closeDatabase: true);
    },
  );
}

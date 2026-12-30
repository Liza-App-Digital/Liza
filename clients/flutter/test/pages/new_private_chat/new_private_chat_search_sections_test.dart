// ledger:RL-chat-invite-target
// ledger:RL-search-people-vs-bots-sections
//
// Экран «Новый личный чат» на РЕАЛЬНОМ виджете (NewPrivateChat →
// NewPrivateChatView): выдача поиска разбита на «Люди» / «Агенты».
// Сеть подменена: каталог пользователей — FakeMatrixApi, роли — управляемый
// двойник (может «тормозить»), ник и федерация — пустые.
//
// Покрываемые AC (tests/registry/RL-search-people-vs-bots-sections.md):
//   AC-1 два раздела в одном списке на этом экране.
//   AC-2 люди из своего каталога — под «Люди»; бот liza-bot-api,
//        бот по роли ai, ИИ liza, BotFather — под «Агенты», Лиза первая.
//   AC-3 только люди → заголовка «Агенты» нет.
//   AC-4 роли пришли позже 1,5 с → бот переезжает в «Агенты»; ответ
//        ролей устаревшего запроса выдачу нового не затирает.
//   AC-5 заголовки — из L10n, в ru «Люди» и «Агенты».
//
// Red-proof AC-4 (устаревший запрос): убрать `seq != _searchSeq` из onLate в
// new_private_chat.dart → поздние роли старого запроса возвращают на экран
// «Анна kot», тест «устаревший запрос» красный.
// ignore_for_file: depend_on_referenced_packages

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';

import 'package:liza/pages/new_private_chat/new_private_chat.dart';
import 'package:liza/widgets/search_people_bots_sections.dart';

import '../../utils/search_sections_stubs.dart';
import '../../utils/invite_test_data.dart';

const _directory = {
  '@anna:example.com': 'Анна kot',
  '@ivan:example.com': 'Иван kot',
  '@ivan:external.example': 'Внешний kot',
  '@shop_bot:bots.liza.ru': 'Магазин kot',
  '@cup_bot:example.com': 'Кубок kot',
  '@botfather:bots.liza.ru': 'BotFather kot',
  '@liza:bots.liza.ru': 'Лиза kot',
  '@zed:example.com': 'Зед zed',
};

void main() {
  late Client client;

  setUp(() async {
    client = await directoryTestClient('example.com');
    stubUserDirectory(client, _directory);
  });

  tearDown(() async {
    await client.dispose();
  });

  Future<void> pumpScreen(WidgetTester tester, StubRoleService roles) async {
    tester.view.physicalSize = const Size(800, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      wrapWithMatrix(
        SearchTestMatrixState(client, roles),
        const NewPrivateChat(),
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 50));
    await tester.pump();
  }

  Future<void> settle(WidgetTester tester, int ms) async {
    await Future<void>.delayed(Duration(milliseconds: ms));
    // Колбэк FutureBuilder регистрируется в кадре, срабатывает в следующем,
    // перерисовка — ещё через кадр.
    for (var i = 0; i < 3; i++) {
      await tester.pump();
    }
  }

  /// Элемент [name] стоит в разделе [section]: ниже его заголовка и, если
  /// раздел «Люди», выше заголовка «Агенты».
  void expectInSection(WidgetTester tester, String name, Key section) {
    final y = topOfText(tester, name);
    expect(y, greaterThan(topOf(tester, find.byKey(section))),
        reason: '«$name» должен стоять под заголовком своего раздела');
    final bots = find.byKey(botsAndAiSectionKey);
    if (section == peopleSectionKey && bots.evaluate().isNotEmpty) {
      expect(y, lessThan(topOf(tester, bots)),
          reason: '«$name» — человек, он выше раздела «Агенты»');
    }
  }

  testWidgets(
      // AC:RL-search-people-vs-bots-sections/1
      // AC:RL-search-people-vs-bots-sections/2
      // AC:RL-search-people-vs-bots-sections/5
      'выдача разбита на «Люди» и «Агенты», Лиза первая среди ботов',
      (tester) async {
    final roles = StubRoleService(
      client,
      serverAi: {'@cup_bot:example.com'},
    );
    await tester.runAsync(() async {
      await pumpScreen(tester, roles);
      await tester.enterText(find.byType(TextField), 'kot');
      await settle(tester, 800);
      await settle(tester, 300);
    });

    expect(find.text('Люди'), findsOneWidget);
    expect(find.text('Агенты'), findsOneWidget);
    expect(
      topOf(tester, find.byKey(peopleSectionKey)),
      lessThan(topOf(tester, find.byKey(botsAndAiSectionKey))),
      reason: '«Люди» — первым разделом',
    );
    expect(find.text('Внешний kot'), findsNothing);
    for (final human in ['Анна kot', 'Иван kot']) {
      expectInSection(tester, human, peopleSectionKey);
    }
    for (final bot in ['Лиза kot', 'Магазин kot', 'Кубок kot', 'BotFather kot']) {
      expectInSection(tester, bot, botsAndAiSectionKey);
    }
    final lizaY = topOfText(tester, 'Лиза kot');
    for (final bot in ['Магазин kot', 'Кубок kot', 'BotFather kot']) {
      expect(lizaY, lessThan(topOfText(tester, bot)),
          reason: 'Лиза — первая в «Агенты»');
    }
  });

  testWidgets(
      // AC:RL-search-people-vs-bots-sections/3
      'только люди → раздела «Агенты» нет вместе с заголовком',
      (tester) async {
    final roles = StubRoleService(client);
    await tester.runAsync(() async {
      await pumpScreen(tester, roles);
      await tester.enterText(find.byType(TextField), 'zed');
      await settle(tester, 800);
      await settle(tester, 300);
    });

    expect(find.text('Зед zed'), findsOneWidget);
    expect(find.byKey(peopleSectionKey), findsOneWidget);
    expect(find.byKey(botsAndAiSectionKey), findsNothing);
    expect(find.text('Агенты'), findsNothing);
  });

  testWidgets(
      // AC:RL-search-people-vs-bots-sections/4
      'роли пришли позже таймаута → бот переезжает в «Агенты»',
      (tester) async {
    final roles = StubRoleService(
      client,
      serverAi: {'@cup_bot:example.com'},
    )..hold = true;
    await tester.runAsync(() async {
      await pumpScreen(tester, roles);
      await tester.enterText(find.byType(TextField), 'kot');
      // дебаунс 500 мс + таймаут ролей 1,5 с
      await settle(tester, 800);
      await settle(tester, 1700);
    });

    // Роль ещё не пришла: бот на домене компании временно среди людей, но
    // выдача уже показана — поиск не висит на медленном каталоге ролей.
    expect(find.text('Кубок kot'), findsOneWidget);
    expectInSection(tester, 'Кубок kot', peopleSectionKey);

    await tester.runAsync(() async {
      roles.releaseAll();
      await settle(tester, 100);
    });

    expectInSection(tester, 'Кубок kot', botsAndAiSectionKey);
    expect(find.text('Кубок kot'), findsOneWidget);
  });

  testWidgets(
      // AC:RL-search-people-vs-bots-sections/4
      'поздние роли устаревшего запроса не возвращают его выдачу',
      (tester) async {
    final roles = StubRoleService(
      client,
      serverAi: {'@cup_bot:example.com'},
    )..hold = true;
    await tester.runAsync(() async {
      await pumpScreen(tester, roles);
      await tester.enterText(find.byType(TextField), 'kot');
      await settle(tester, 800);
      await settle(tester, 1700);
      expect(find.text('Анна kot'), findsOneWidget);

      // Новый запрос, пока роли старого всё ещё в пути.
      await tester.enterText(find.byType(TextField), 'zed');
      await settle(tester, 800);
      await settle(tester, 1700);
      expect(find.text('Зед zed'), findsOneWidget);

      // Приходят роли СТАРОГО запроса (первый вызов каталога), новый ещё
      // ждёт — поздний ответ старого обязан быть отброшен.
      roles.pending.first.complete();
      await settle(tester, 100);
      await settle(tester, 100);
    });

    expect(find.text('Зед zed'), findsOneWidget);
    expect(find.text('Анна kot'), findsNothing,
        reason: 'ответ ролей устаревшего запроса не показывается');
    expect(find.text('Кубок kot'), findsNothing);

    await tester.runAsync(() async {
      roles.releaseAll();
      await settle(tester, 100);
    });
    expect(find.text('Зед zed'), findsOneWidget);
    expect(find.text('Анна kot'), findsNothing);
  });

  testWidgets(
    'А1 сервер без ответа или чужой адрес не создают карточку [AC:RL-chat-invite-target/11]',
    (tester) async {
      final roles = StubRoleService(client);
      await tester.runAsync(() async {
        await pumpScreen(tester, roles);
        for (final query in [
          '@ivan:external.example',
          '@missing:example.com',
        ]) {
          await tester.enterText(find.byType(TextField), query);
          await settle(tester, 850);
          await settle(tester, 250);
          expect(find.byKey(ValueKey(query)), findsNothing);
          expect(find.byKey(peopleSectionKey), findsNothing);
        }
      });
    },
  );
}

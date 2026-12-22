// Экран «Архив» на РЕАЛЬНОМ виджете: чаты личного архива видны сразу, отдельным
// блоком, без ожидания тяжёлой загрузки покинутых; долгий тап — «Вернуть из
// архива».
//
// ledger:RL-personal-archive

// ignore_for_file: depend_on_referenced_packages

import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/archive/archive.dart';
import 'package:liza/utils/personal_archive.dart';
import 'package:liza/widgets/matrix.dart';

import '../../utils/test_client.dart';

void main() {
  late Client client;
  late SharedPreferences store;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    client = await prepareTestClient(loggedIn: true);
    client.backgroundSync = false;
    store = await SharedPreferences.getInstance();
  });

  tearDown(() async {
    await client.dispose(closeDatabase: true);
  });

  Room addArchivedRoom(String name) {
    final room = Room(
      id: '!pa:example.invalid',
      client: client,
      membership: Membership.join,
    );
    room.setState(
      Event(
        eventId: '\$name',
        senderId: '@creator:example.invalid',
        originServerTs: DateTime.fromMillisecondsSinceEpoch(1000),
        type: EventTypes.RoomName,
        content: {'name': name},
        room: room,
        stateKey: '',
      ),
    );
    room.roomAccountData['m.tag'] = BasicEvent(
      type: 'm.tag',
      content: {
        'tags': {
          personalArchiveTag: {'ts': DateTime.now().millisecondsSinceEpoch},
        },
      },
    );
    client.rooms.add(room);
    return room;
  }

  Future<void> pump(WidgetTester tester) async {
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
        home: Matrix(clients: [client], store: store, child: const Archive()),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
  }

  testWidgets(
    'AC:RL-personal-archive/8 чат личного архива виден в блоке «Чаты в архиве»',
    (tester) async {
      addArchivedRoom('Проект Альфа');
      await pump(tester);

      expect(find.text('Чаты в архиве'), findsOneWidget);
      expect(find.text('Проект Альфа'), findsOneWidget);
      // Пустой экран-спиннер больше не единственное, что видит пользователь.
      expect(find.byKey(const ValueKey('archive-empty')), findsNothing);

      await tester.longPress(find.text('Проект Альфа'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(find.text('Вернуть из архива'), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(minutes: 2));
    },
  );

  testWidgets(
    'AC:RL-personal-archive/8 зависшая загрузка покинутых не держит спиннер '
    'вечно: строка загрузки → после потолка ошибка и «Повторить»',
    (tester) async {
      await pump(tester);

      expect(find.text('Загружаю покинутые чаты…'), findsOneWidget);

      await tester.pump(leftRoomsLoadTimeout + const Duration(seconds: 1));
      await tester.pump();
      expect(find.text('Не удалось загрузить покинутые чаты'), findsOneWidget);
      expect(find.text('Повторить'), findsOneWidget);

      await tester.tap(find.text('Повторить'));
      await tester.pump();
      expect(find.text('Загружаю покинутые чаты…'), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(minutes: 2));
    },
  );
}

// ignore_for_file: depend_on_referenced_packages

import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat_list/chat_list.dart';
import 'package:liza/pages/chat_list/chat_list_filter_row.dart';
import 'package:liza/pages/chat_list/company_context_bar.dart';
import 'package:liza/pages/chat_list/space_view.dart';
import 'package:liza/widgets/matrix.dart';

import '../utils/test_client.dart';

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

  String ownDomain() => client.userID!.split(':').last;

  Room makeSpace({
    required String id,
    required String name,
    required int ownPowerLevel,
  }) {
    final room = Room(id: id, client: client, membership: Membership.join);
    room.setState(
      Event(
        eventId: '\$create_$id',
        senderId: '@creator:${ownDomain()}',
        originServerTs: DateTime.fromMillisecondsSinceEpoch(1000),
        type: EventTypes.RoomCreate,
        content: {'type': 'm.space'},
        room: room,
        stateKey: '',
      ),
    );
    room.setState(
      Event(
        eventId: '\$name_$id',
        senderId: '@creator:${ownDomain()}',
        originServerTs: DateTime.fromMillisecondsSinceEpoch(1000),
        type: EventTypes.RoomName,
        content: {'name': name},
        room: room,
        stateKey: '',
      ),
    );
    room.setState(
      Event(
        eventId: '\$pl_$id',
        senderId: '@creator:${ownDomain()}',
        originServerTs: DateTime.fromMillisecondsSinceEpoch(1000),
        type: EventTypes.RoomPowerLevels,
        content: {
          'users': {client.userID!: ownPowerLevel},
          'users_default': 0,
          'invite': 50,
          'state_default': 50,
        },
        room: room,
        stateKey: '',
      ),
    );
    client.rooms.add(room);
    return room;
  }

  Widget wrapWithMatrix(Widget child) => MaterialApp(
    locale: const Locale('ru'),
    localizationsDelegates: const [
      L10n.delegate,
      GlobalMaterialLocalizations.delegate,
      GlobalWidgetsLocalizations.delegate,
      GlobalCupertinoLocalizations.delegate,
    ],
    supportedLocales: L10n.supportedLocales,
    home: Matrix(
      clients: [client],
      store: store,
      child: Scaffold(body: child),
    ),
  );

  Widget wrapPlain(Widget child) => MaterialApp(
    locale: const Locale('ru'),
    localizationsDelegates: const [
      L10n.delegate,
      GlobalMaterialLocalizations.delegate,
      GlobalWidgetsLocalizations.delegate,
      GlobalCupertinoLocalizations.delegate,
    ],
    supportedLocales: L10n.supportedLocales,
    home: Scaffold(body: child),
  );

  Future<void> drainTimers(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 35));
  }

  group('CompanyContextBar (Зона ③)', () {
    testWidgets('показывает название, кнопку «Назад» на узком экране и меню ⋮ для админа своей компании', (
      tester,
    ) async {
      final laba = makeSpace(
        id: '!root:${ownDomain()}',
        name: 'Laba',
        ownPowerLevel: 100,
      );
      var backCalls = 0;
      SpaceActions? picked;

      await tester.pumpWidget(
        wrapWithMatrix(
          CompanyContextBar(
            space: laba,
            showBackButton: true,
            memberCount: 3,
            onBack: () => backCalls++,
            onAction: (action) => picked = action,
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));

      expect(find.text('Laba'), findsOneWidget);
      expect(find.byKey(const ValueKey('company_context_back')), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('company_context_back')));
      await tester.pump();
      expect(backCalls, 1);

      await tester.tap(find.byKey(const ValueKey('company_context_menu')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));

      expect(find.text('Пригласить в компанию'), findsOneWidget);
      expect(find.text('Настройки'), findsOneWidget);
      expect(find.text('Удалить компанию через поддержку'), findsOneWidget);

      await tester.tap(find.text('Пригласить в компанию'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(picked, SpaceActions.invite);

      await drainTimers(tester);
    });

    testWidgets('для чужой компании у участника скрыты Настройки и доступна Отписка', (
      tester,
    ) async {
      final mayak = makeSpace(
        id: '!root:mayak.invalid',
        name: 'Красный маяк',
        ownPowerLevel: 0,
      );

      await tester.pumpWidget(
        wrapWithMatrix(
          CompanyContextBar(
            space: mayak,
            showBackButton: false,
            memberCount: 2,
            onBack: () {},
            onAction: (_) {},
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));

      expect(find.byKey(const ValueKey('company_context_back')), findsNothing);
      await tester.tap(find.byKey(const ValueKey('company_context_menu')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));

      expect(find.text('Настройки'), findsNothing);
      expect(find.text('Отписаться'), findsOneWidget);

      await drainTimers(tester);
    });
  });

  group('ChatListFilterRow (№18)', () {
    testWidgets('на широком экране (showCompanies: false) дубль чипа «Компании» скрыт', (
      tester,
    ) async {
      await tester.pumpWidget(
        wrapPlain(
          ChatListFilterRow(
            activeFilter: ActiveFilter.allChats,
            onSelected: (_) {},
            store: store,
            userId: client.userID,
            showChannels: false,
            showCompanies: false,
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Все'), findsOneWidget);
      expect(find.text('Компании'), findsNothing);
    });

    testWidgets('на узком экране (showCompanies: true) чип «Компании» отображается', (
      tester,
    ) async {
      await tester.pumpWidget(
        wrapPlain(
          ChatListFilterRow(
            activeFilter: ActiveFilter.allChats,
            onSelected: (_) {},
            store: store,
            userId: client.userID,
            showChannels: false,
            showCompanies: true,
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Все'), findsOneWidget);
      expect(find.text('Компании'), findsOneWidget);
    });
  });
}

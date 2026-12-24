// ignore_for_file: depend_on_referenced_packages

import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:matrix/matrix.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/utils/liza_request_room.dart';
import 'package:liza/widgets/chat_settings_popup_menu.dart';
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

  void ignoreAhemOverflow() {
    final defaultOnError = FlutterError.onError;
    FlutterError.onError = (details) {
      if (details.exception.toString().contains('A RenderFlex overflowed')) {
        return;
      }
      defaultOnError?.call(details);
    };
    addTearDown(() => FlutterError.onError = defaultOnError);
  }

  Room buildDirectChat(
    String peer, {
    String id = '!dm:example.invalid',
    String? name,
    bool isRequestRoom = false,
  }) {
    final room = Room(id: id, client: client, membership: Membership.join);
    room.setState(
      Event(
        eventId: '\$create',
        senderId: peer,
        originServerTs: DateTime.fromMillisecondsSinceEpoch(1000),
        type: EventTypes.RoomCreate,
        content: {'creator': peer},
        room: room,
        stateKey: '',
      ),
    );
    if (name != null) {
      room.setState(
        Event(
          eventId: '\$name',
          senderId: client.userID!,
          originServerTs: DateTime.fromMillisecondsSinceEpoch(1000),
          type: EventTypes.RoomName,
          content: {'name': name},
          room: room,
          stateKey: '',
        ),
      );
    }
    if (isRequestRoom) {
      room.setState(
        Event(
          eventId: '\$req',
          senderId: client.userID!,
          originServerTs: DateTime.fromMillisecondsSinceEpoch(1000),
          type: lizaRequestStateType,
          content: const {'placeholder': 'Новый запрос'},
          room: room,
          stateKey: '',
        ),
      );
    }
    for (final mxid in [peer, client.userID!]) {
      room.setState(
        Event(
          eventId: '\$m_$mxid',
          senderId: mxid,
          originServerTs: DateTime.fromMillisecondsSinceEpoch(1000),
          type: EventTypes.RoomMember,
          content: const {'membership': 'join'},
          room: room,
          stateKey: mxid,
        ),
      );
    }
    client.rooms.add(room);
    client.accountData['m.direct'] = BasicEvent(
      type: 'm.direct',
      content: {
        peer: [id],
      },
    );
    return room;
  }

  void setRoomMuted(Room room) {
    client.accountData['m.push_rules'] = BasicEvent(
      type: 'm.push_rules',
      content: {
        'global': {
          'room': [
            {
              'rule_id': room.id,
              'enabled': true,
              'default': false,
              'actions': ['dont_notify'],
            },
          ],
        },
      },
    );
  }

  void setIgnoredUsers(List<String> mxids) {
    client.accountData['m.ignored_user_list'] = BasicEvent(
      type: 'm.ignored_user_list',
      content: {
        'ignored_users': {for (final id in mxids) id: <String, Object?>{}},
      },
    );
  }

  Future<void> openMenu(
    WidgetTester tester,
    Room room, {
    bool displayChatDetails = true,
  }) async {
    ignoreAhemOverflow();
    final router = GoRouter(
      routes: [
        GoRoute(
          path: '/',
          builder: (context, state) => Matrix(
            clients: [client],
            store: store,
            child: Scaffold(
              appBar: AppBar(
                actions: [ChatSettingsPopupMenu(room, displayChatDetails)],
              ),
            ),
          ),
        ),
        GoRoute(
          path: '/rooms',
          builder: (context, state) => const SizedBox.shrink(),
        ),
      ],
    );
    await tester.pumpWidget(
      MaterialApp.router(
        locale: const Locale('ru'),
        localizationsDelegates: const [
          L10n.delegate,
          GlobalMaterialLocalizations.delegate,
          GlobalWidgetsLocalizations.delegate,
          GlobalCupertinoLocalizations.delegate,
        ],
        supportedLocales: L10n.supportedLocales,
        routerConfig: router,
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));

    await tester.tap(find.byKey(StandardComponentType.moreButton.key));
    await tester.pumpAndSettle();
  }

  Future<void> teardownTree(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(minutes: 1));
  }

  final allPlatforms = TargetPlatformVariant({
    TargetPlatform.iOS,
    TargetPlatform.android,
    TargetPlatform.macOS,
    TargetPlatform.windows,
  });

  testWidgets(
    'основной чат Лизы: скрыты «Отключить уведомления», «Выйти из чата» и «Заблокировать»',
    (tester) async {
      final room = buildDirectChat(MatrixState.lizaMxid);
      await openMenu(tester, room);

      expect(find.text('Детали чата'), findsOneWidget);
      expect(find.text('Поиск'), findsOneWidget);
      expect(find.text('Отключить уведомления'), findsNothing);
      expect(find.text('Включить уведомления'), findsNothing);
      expect(find.text('Выйти из чата'), findsNothing);
      expect(find.text('Заблокировать'), findsNothing);
      expect(find.text('Разблокировать'), findsNothing);
      await teardownTree(tester);
    },
    variant: allPlatforms,
  );

  testWidgets(
    'основной чат Лизы в деталях (displayChatDetails=false): остаётся «Поиск», без разделителя и выхода',
    (tester) async {
      final room = buildDirectChat(MatrixState.lizaMxid);
      await openMenu(tester, room, displayChatDetails: false);

      expect(find.text('Поиск'), findsOneWidget);
      expect(find.text('Детали чата'), findsNothing);
      expect(find.text('Отключить уведомления'), findsNothing);
      expect(find.text('Выйти из чата'), findsNothing);
      expect(find.text('Заблокировать'), findsNothing);
      expect(find.byType(PopupMenuDivider), findsNothing);
      await teardownTree(tester);
    },
  );

  testWidgets(
    'основной чат Лизы: если ранее замьючен или заблокирован — остаются только пункты восстановления',
    (tester) async {
      final room = buildDirectChat(MatrixState.lizaMxid);
      setRoomMuted(room);
      setIgnoredUsers([MatrixState.lizaMxid]);
      await openMenu(tester, room);

      expect(find.text('Детали чата'), findsOneWidget);
      expect(find.text('Поиск'), findsOneWidget);
      expect(find.text('Включить уведомления'), findsOneWidget);
      expect(find.text('Разблокировать'), findsOneWidget);
      expect(find.text('Отключить уведомления'), findsNothing);
      expect(find.text('Выйти из чата'), findsNothing);
      expect(find.text('Заблокировать'), findsNothing);
      await teardownTree(tester);
    },
  );

  testWidgets(
    'отдельный чат «Новый запрос» к Лизе: можно замьютить и выйти, но нельзя заблокировать Лизу',
    (tester) async {
      final room = buildDirectChat(
        MatrixState.lizaMxid,
        id: '!request:example.invalid',
        name: 'Liza: проверить отчёт',
        isRequestRoom: true,
      );
      await openMenu(tester, room);

      expect(find.text('Детали чата'), findsOneWidget);
      expect(find.text('Отключить уведомления'), findsOneWidget);
      expect(find.text('Поиск'), findsOneWidget);
      expect(find.text('Выйти из чата'), findsOneWidget);
      expect(find.text('Заблокировать'), findsNothing);
      await teardownTree(tester);
    },
  );

  for (final peer in const [
    '@alice:example.invalid',
    '@liza-news:bots.liza.ru',
  ]) {
    testWidgets(
      'обычный DM ($peer): все стандартные пункты меню на месте',
      (tester) async {
        final room = buildDirectChat(peer);
        await openMenu(tester, room);

        expect(find.text('Детали чата'), findsOneWidget);
        expect(find.text('Отключить уведомления'), findsOneWidget);
        expect(find.text('Поиск'), findsOneWidget);
        expect(find.text('Выйти из чата'), findsOneWidget);
        expect(find.text('Заблокировать'), findsOneWidget);
        await teardownTree(tester);
      },
    );
  }
}

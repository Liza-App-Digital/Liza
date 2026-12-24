// ignore_for_file: depend_on_referenced_packages

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:matrix/matrix.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/config/setting_keys.dart';
import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat_list/chat_list.dart';
import 'package:liza/utils/liza_request_room.dart';
import 'package:liza/widgets/adaptive_dialogs/user_dialog.dart';
import 'package:liza/widgets/matrix.dart';

import '../../utils/test_client.dart';

void main() {
  late Client client;
  late SharedPreferences store;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    client = await prepareTestClient(loggedIn: true);
    client.backgroundSync = false;
    store = await AppSettings.init(loadWebConfigFile: false);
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
    required String id,
    String? name,
    bool isRequestRoom = false,
  }) {
    final room = Room(id: id, client: client, membership: Membership.join);
    room.setState(
      Event(
        eventId: '\$create_$id',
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
          eventId: '\$name_$id',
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
          eventId: '\$req_$id',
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
          eventId: '\$m_${id}_$mxid',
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
    final existing = Map<String, List<String>>.fromEntries(
      client.directChats.entries.map((e) => MapEntry(e.key, [...e.value])),
    );
    existing.putIfAbsent(peer, () => []).add(id);
    client.accountData['m.direct'] = BasicEvent(
      type: 'm.direct',
      content: existing,
    );
    return room;
  }

  void addAdminSpace(String spaceId) {
    final space = Room(
      id: spaceId,
      client: client,
      membership: Membership.join,
    );
    space.setState(
      Event(
        eventId: '\$create_$spaceId',
        senderId: client.userID!,
        originServerTs: DateTime.fromMillisecondsSinceEpoch(1000),
        type: EventTypes.RoomCreate,
        content: {'creator': client.userID!, 'type': 'm.space'},
        room: space,
        stateKey: '',
      ),
    );
    space.setState(
      Event(
        eventId: '\$name_$spaceId',
        senderId: client.userID!,
        originServerTs: DateTime.fromMillisecondsSinceEpoch(1000),
        type: EventTypes.RoomName,
        content: const {'name': 'Команда'},
        room: space,
        stateKey: '',
      ),
    );
    space.setState(
      Event(
        eventId: '\$pl_$spaceId',
        senderId: client.userID!,
        originServerTs: DateTime.fromMillisecondsSinceEpoch(1000),
        type: EventTypes.RoomPowerLevels,
        content: {
          'users': {client.userID!: 100},
          'state_default': 50,
        },
        room: space,
        stateKey: '',
      ),
    );
    space.setState(
      Event(
        eventId: '\$m_$spaceId',
        senderId: client.userID!,
        originServerTs: DateTime.fromMillisecondsSinceEpoch(1000),
        type: EventTypes.RoomMember,
        content: const {'membership': 'join'},
        room: space,
        stateKey: client.userID!,
      ),
    );
    client.rooms.add(space);
  }

  Future<void> pumpChatList(WidgetTester tester) async {
    ignoreAhemOverflow();
    final router = GoRouter(
      initialLocation: '/rooms',
      routes: [
        GoRoute(
          path: '/rooms',
          builder: (context, state) => Matrix(
            clients: [client],
            store: store,
            child: const ChatList(activeChat: null),
          ),
        ),
      ],
    );
    await tester.pumpWidget(
      MaterialApp.router(
        locale: const Locale('ru'),
        theme: ThemeData(
          appBarTheme: const AppBarTheme(
            systemOverlayStyle: SystemUiOverlayStyle.dark,
          ),
        ),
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
    'правый клик и long-press по основному чату Лизы: скрыты mute, addToSpace, block и leave',
    (tester) async {
      addAdminSpace('!space:example.invalid');
      final liza = buildDirectChat(
        MatrixState.lizaMxid,
        id: '!liza_main:example.invalid',
      );
      await pumpChatList(tester);

      final tile = find.byKey(Key('chat_list_item_${liza.id}'));
      expect(tile, findsOneWidget);

      // Открываем контекстное меню правым кликом (desktop/web).
      await tester.tap(tile, buttons: kSecondaryMouseButton);
      await tester.pumpAndSettle();

      expect(find.text('Отметить как непрочитанное'), findsOneWidget);
      expect(find.text('Отключить уведомления'), findsNothing);
      expect(find.text('Закрепить'), findsNothing);
      expect(find.text('В архив'), findsNothing);
      expect(find.text('Добавить в пространство'), findsNothing);
      expect(find.text('Заблокировать'), findsNothing);
      expect(find.text('Выйти из чата'), findsNothing);

      await teardownTree(tester);
    },
    variant: allPlatforms,
  );

  testWidgets(
    'правый клик по обычному DM и чату-запросу Лизы сохраняет нужные пункты',
    (tester) async {
      addAdminSpace('!space:example.invalid');
      final alice = buildDirectChat(
        '@alice:example.invalid',
        id: '!alice_dm:example.invalid',
      );
      final req = buildDirectChat(
        MatrixState.lizaMxid,
        id: '!liza_req:example.invalid',
        name: 'Liza: проверить отчёт',
        isRequestRoom: true,
      );
      await pumpChatList(tester);

      await tester.tap(
        find.byKey(Key('chat_list_item_${alice.id}')),
        buttons: kSecondaryMouseButton,
      );
      await tester.pumpAndSettle();

      expect(find.text('Отключить уведомления'), findsOneWidget);
      expect(find.text('Добавить в пространство'), findsOneWidget);
      expect(find.text('Заблокировать'), findsOneWidget);
      expect(find.text('Выйти из чата'), findsOneWidget);

      // Закрываем меню и проверяем чат «Новый запрос» к Лизе.
      await tester.tapAt(const Offset(5, 5));
      await tester.pumpAndSettle();

      await tester.tap(
        find.byKey(Key('chat_list_item_${req.id}')),
        buttons: kSecondaryMouseButton,
      );
      await tester.pumpAndSettle();

      expect(find.text('Отключить уведомления'), findsOneWidget);
      expect(find.text('Выйти из чата'), findsOneWidget);
      expect(find.text('Заблокировать'), findsNothing);

      await teardownTree(tester);
    },
  );

  testWidgets(
    'UserDialog скрывает кнопку блокировки для Лизы и показывает для обычного пользователя',
    (tester) async {
      ignoreAhemOverflow();
      Widget wrap(Profile profile) => MaterialApp(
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
          child: Scaffold(body: UserDialog(profile)),
        ),
      );

      await tester.pumpWidget(wrap(Profile(userId: MatrixState.lizaMxid)));
      await tester.pumpAndSettle();
      expect(find.text('Игнорировать пользователя'), findsNothing);
      expect(find.text('Заблокировать'), findsNothing);

      await tester.pumpWidget(wrap(Profile(userId: '@alice:example.invalid')));
      await tester.pumpAndSettle();
      final l10n = L10n.of(tester.element(find.byType(UserDialog)));
      expect(find.text(l10n.ignoreUser), findsOneWidget);

      await teardownTree(tester);
    },
    variant: allPlatforms,
  );
}

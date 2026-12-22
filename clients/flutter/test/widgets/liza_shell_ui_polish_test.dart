// ignore_for_file: depend_on_referenced_packages

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:matrix/matrix.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/config/setting_keys.dart';
import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat/input_bar.dart';
import 'package:liza/pages/chat/mini_app_manager.dart';
import 'package:liza/pages/chat/mini_app_overlay.dart';
import 'package:liza/pages/chat_list/chat_list.dart';
import 'package:liza/pages/chat_list/chat_list_item.dart';
import 'package:liza/pages/chat_list/client_chooser_button.dart';
import 'package:liza/pages/chat_list/company_context_bar.dart';
import 'package:liza/pages/chat_list/space_view.dart';
import 'package:liza/widgets/chat_settings_popup_menu.dart';
import 'package:liza/widgets/developer_mark.dart';
import 'package:liza/widgets/matrix.dart';

import '../pages/chat/tg_widget/tg_widget_test_support.dart';
import '../utils/test_client.dart';

class _StubChatListController extends ChatListController {
  Client? switchedClient;

  @override
  void setActiveClient(Client client) {
    switchedClient = client;
  }

  @override
  void setActiveBundle(String bundle) {}
}

void main() {
  late Client client;
  late SharedPreferences store;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await AppSettings.init(loadWebConfigFile: false);
    client = await prepareTestClient(loggedIn: true);
    client.backgroundSync = false;
    await client.abortSync();
    store = await SharedPreferences.getInstance();
  });

  tearDown(() async {
    await client.dispose(closeDatabase: true);
  });

  String ownDomain() => client.userID!.split(':').last;

  Future<void> teardownMatrix(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(minutes: 1));
  }

  Room makeSpace({
    required String id,
    required String name,
    required int ownPowerLevel,
    List<String> childRoomIds = const [],
  }) {
    final room = Room(id: id, client: client, membership: Membership.join);
    room.setState(
      Event(
        eventId: '\$create_$id',
        senderId: '@creator:${ownDomain()}',
        originServerTs: DateTime.fromMillisecondsSinceEpoch(1000),
        type: EventTypes.RoomCreate,
        content: const {'type': 'm.space'},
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
    for (final childId in childRoomIds) {
      room.setState(
        Event(
          eventId: '\$child_${id}_$childId',
          senderId: '@creator:${ownDomain()}',
          originServerTs: DateTime.fromMillisecondsSinceEpoch(1000),
          type: EventTypes.SpaceChild,
          content: {
            'via': [ownDomain()],
          },
          room: room,
          stateKey: childId,
        ),
      );
    }
    client.rooms.add(room);
    return room;
  }

  Future<void> syncRoom(
    WidgetTester tester,
    String roomId, {
    int notificationCount = 0,
    Map<String, dynamic> createContent = const {},
    Map<String, dynamic>? topologyContent,
  }) => tester.runAsync(
    () => client.handleSync(
      SyncUpdate(
        nextBatch: 'b-$roomId-$notificationCount',
        rooms: RoomsUpdate(
          join: {
            roomId: JoinedRoomUpdate(
              unreadNotifications: UnreadNotificationCounts(
                notificationCount: notificationCount,
                highlightCount: 0,
              ),
              state: [
                MatrixEvent(
                  type: EventTypes.RoomCreate,
                  eventId: '\$create-$roomId',
                  senderId: '@alice:${ownDomain()}',
                  originServerTs: DateTime.now(),
                  content: createContent,
                  stateKey: '',
                ),
                if (topologyContent != null)
                  MatrixEvent(
                    type: 'com.liza.chat.topology',
                    eventId: '\$topology-$roomId',
                    senderId: '@alice:${ownDomain()}',
                    originServerTs: DateTime.now(),
                    content: topologyContent,
                    stateKey: '',
                  ),
              ],
            ),
          },
        ),
      ),
    ),
  );

  Widget wrapWithMatrix(
    Widget child, {
    List<Client>? clients,
    GoRouter? router,
  }) {
    final effectiveClients = clients ?? [client];
    if (router != null) {
      return MaterialApp.router(
        locale: const Locale('ru'),
        localizationsDelegates: const [
          L10n.delegate,
          GlobalMaterialLocalizations.delegate,
          GlobalWidgetsLocalizations.delegate,
          GlobalCupertinoLocalizations.delegate,
        ],
        supportedLocales: L10n.supportedLocales,
        routerConfig: router,
      );
    }
    return MaterialApp(
      locale: const Locale('ru'),
      localizationsDelegates: const [
        L10n.delegate,
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],
      supportedLocales: L10n.supportedLocales,
      home: Matrix(
        clients: effectiveClients,
        store: store,
        child: Scaffold(body: child),
      ),
    );
  }

  group('#57 Slash command unfocuses composer', () {
    testWidgets('выбор /capsule в InputBar сбрасывает фокус и очищает ввод', (
      tester,
    ) async {
      final originalHttp = client.httpClient;
      addTearDown(() => client.httpClient = originalHttp);
      client.httpClient = MockClient(
        (_) async => http.Response('{"app_id":"capsules","capsules":[]}', 200),
      );

      final room = Room(
        id: '!chat:${ownDomain()}',
        client: client,
        membership: Membership.join,
      );
      room.setState(
        Event(
          eventId: '\$create_chat',
          senderId: client.userID!,
          originServerTs: DateTime.fromMillisecondsSinceEpoch(1000),
          type: EventTypes.RoomCreate,
          content: {'creator': client.userID!},
          room: room,
          stateKey: '',
        ),
      );
      room.setState(
        Event(
          eventId: '\$pl_chat',
          senderId: client.userID!,
          originServerTs: DateTime.fromMillisecondsSinceEpoch(1000),
          type: EventTypes.RoomPowerLevels,
          content: {
            'users': {client.userID!: 100},
            'state_default': 50,
          },
          room: room,
          stateKey: '',
        ),
      );
      client.rooms.add(room);

      final focusNode = FocusNode();
      final controller = TextEditingController();
      addTearDown(focusNode.dispose);
      addTearDown(controller.dispose);
      var createdCapsule = false;

      await tester.pumpWidget(
        wrapWithMatrix(
          Align(
            alignment: Alignment.bottomCenter,
            child: InputBar(
              room: room,
              keyboardType: TextInputType.multiline,
              autofocus: false,
              focusNode: focusNode,
              controller: controller,
              decoration: const InputDecoration(),
              onChanged: (_) {},
              suggestionEmojis: const [],
              onCreateCapsule: () => createdCapsule = true,
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));

      focusNode.requestFocus();
      await tester.pump();
      expect(focusNode.hasFocus, isTrue);

      await tester.enterText(find.byType(TextField), '/');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));

      final capsuleTile = find.text('Создать капсулу');
      expect(capsuleTile, findsOneWidget);
      await tester.tap(capsuleTile);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      expect(controller.text, isEmpty);
      expect(focusNode.hasFocus, isFalse);
      expect(createdCapsule, isTrue);

      await teardownMatrix(tester);
    });
  });

  group('#49 MiniAppHeader left padding', () {
    testWidgets('отступ слева у заголовка _MiniAppHeader равен 16 px', (
      tester,
    ) async {
      final manager = MiniAppManager.instance;
      const bot = '@shop_bot:example.invalid';
      final room = Room(id: '!miniapp:${ownDomain()}', client: client);
      client.rooms.add(room);
      final server = FakeWidgetServer(verifiedBots: {bot});
      resetTgWidgetGlobals(server);
      manager.closeAll();
      manager.windowsSupported = false;
      addTearDown(() {
        manager.closeAll();
        tearDownTgWidgetGlobals();
      });

      tester.view.physicalSize = const Size(402, 874);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: L10n.localizationsDelegates,
          supportedLocales: L10n.supportedLocales,
          locale: const Locale('ru'),
          builder: (context, child) => MiniAppOverlay(child: child!),
          home: const Scaffold(body: SizedBox.expand()),
        ),
      );
      await tester.pumpAndSettle();

      final event = Event(
        type: EventTypes.Message,
        eventId: r'$miniapp_w',
        senderId: bot,
        originServerTs: DateTime.fromMillisecondsSinceEpoch(1000),
        room: room,
        content: widgetContent(
          body: 'Заголовок',
          block: widgetBlockJson(
            html: '<div>Тело</div>',
            sender: bot,
            botId: bot,
            roomId: room.id,
          ),
        ),
      );

      manager.openWidget(event, title: 'Заголовок приложения');
      for (var i = 0; i < 10; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump(const Duration(milliseconds: 16));
      }
      await tester.pumpAndSettle();

      final titleFinder = find.text('Заголовок приложения');
      expect(titleFinder, findsOneWidget);
      final headerRow = find.ancestor(
        of: titleFinder,
        matching: find.byType(Row),
      );
      final rowWidget = tester.widget<Row>(headerRow.first);
      final leadingSpacer = rowWidget.children.first as SizedBox;
      expect(leadingSpacer.width, 16.0);
      expect(tester.getTopLeft(titleFinder).dx, 16.0);
    });
  });

  group('#46 Encryption moved from chat header to overflow menu', () {
    test('ChatView не рендерит EncryptionButton в шапке', () {
      final src = File('lib/pages/chat/chat_view.dart').readAsStringSync();
      expect(src, isNot(contains('EncryptionButton')));
    });

    testWidgets(
      'developer видит пункт шифрования в «⋯» с DeveloperMark и переходом на экран шифрования',
      (tester) async {
        final room = Room(
          id: '!enc:${ownDomain()}',
          client: client,
          membership: Membership.join,
        );
        room.setState(
          Event(
            eventId: '\$create_enc',
            senderId: client.userID!,
            originServerTs: DateTime.fromMillisecondsSinceEpoch(1000),
            type: EventTypes.RoomCreate,
            content: {'creator': client.userID!},
            room: room,
            stateKey: '',
          ),
        );
        room.setState(
          Event(
            eventId: '\$enc_state',
            senderId: client.userID!,
            originServerTs: DateTime.fromMillisecondsSinceEpoch(1000),
            type: EventTypes.Encryption,
            content: const {'algorithm': 'm.megolm.v1.aes-sha2'},
            room: room,
            stateKey: '',
          ),
        );
        final peer = '@bob:${ownDomain()}';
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
            peer: [room.id],
          },
        );

        String? navigatedTo;
        final router = GoRouter(
          routes: [
            GoRoute(
              path: '/',
              builder: (context, state) => Matrix(
                clients: [client],
                store: store,
                child: Scaffold(
                  appBar: AppBar(actions: [ChatSettingsPopupMenu(room, true)]),
                ),
              ),
            ),
            GoRoute(
              path: '/rooms/:roomid/encryption',
              builder: (context, state) {
                navigatedTo = state.uri.path;
                return const Scaffold(body: Text('Encryption Page'));
              },
            ),
          ],
        );

        await tester.pumpWidget(wrapWithMatrix(const SizedBox(), router: router));
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));

        tester
            .state<MatrixState>(find.byType(Matrix))
            .userRoleService
            .applyOwnAccountData(client.userID!, {
              'role_v2': {
                'code': 'developer',
                'label': 'Разработчик',
                'color': null,
              },
            });

        await tester.tap(find.byIcon(Icons.more_vert));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));

        final encItem = find.byKey(const ValueKey('chat_settings_encryption'));
        expect(encItem, findsOneWidget);
        expect(
          find.descendant(of: encItem, matching: find.byType(DeveloperMark)),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: encItem,
            matching: find.byIcon(Icons.lock_outlined),
          ),
          findsOneWidget,
        );

        await tester.tap(encItem);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));
        expect(navigatedTo, '/rooms/${room.id}/encryption');

        await teardownMatrix(tester);
      },
    );

    testWidgets('обычный пользователь не видит пункт шифрования в «⋯»', (
      tester,
    ) async {
      final room = Room(
        id: '!plain:${ownDomain()}',
        client: client,
        membership: Membership.join,
      );
      room.setState(
        Event(
          eventId: '\$create_plain',
          senderId: client.userID!,
          originServerTs: DateTime.fromMillisecondsSinceEpoch(1000),
          type: EventTypes.RoomCreate,
          content: {'creator': client.userID!},
          room: room,
          stateKey: '',
        ),
      );
      final peer = '@bob:${ownDomain()}';
      for (final mxid in [peer, client.userID!]) {
        room.setState(
          Event(
            eventId: '\$m_plain_$mxid',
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
          peer: [room.id],
        },
      );

      await tester.pumpWidget(
        wrapWithMatrix(
          Scaffold(
            appBar: AppBar(actions: [ChatSettingsPopupMenu(room, true)]),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));

      await tester.tap(find.byIcon(Icons.more_vert));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));

      expect(find.byType(PopupMenuItem<ChatPopupMenuActions>), findsWidgets);
      expect(
        find.byKey(const ValueKey('chat_settings_encryption')),
        findsNothing,
      );

      await teardownMatrix(tester);
    });
  });

  group('#45 Company overflow menu', () {
    testWidgets(
      'CompanyContextBar скрывает «Новое подпространство» и не переполняется на 375 px',
      (tester) async {
        tester.view.physicalSize = const Size(375, 812);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);

        final laba = makeSpace(
          id: '!root:${ownDomain()}',
          name: 'Laba',
          ownPowerLevel: 100,
        );

        await tester.pumpWidget(
          wrapWithMatrix(
            CompanyContextBar(
              space: laba,
              showBackButton: true,
              memberCount: 3,
              onBack: () {},
              onAction: (_) {},
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));

        await tester.tap(find.byKey(const ValueKey('company_context_menu')));
        await tester.pumpAndSettle();

        expect(find.text('Новое подпространство'), findsNothing);
        expect(find.text('Удалить компанию через поддержку'), findsOneWidget);
        expect(tester.takeException(), isNull);

        await teardownMatrix(tester);
      },
    );

    testWidgets(
      'SpaceView скрывает «Новое подпространство» и переносит «Удалить компанию через поддержку» на 375 px',
      (tester) async {
        tester.view.physicalSize = const Size(375, 812);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);

        final laba = makeSpace(
          id: '!root:${ownDomain()}',
          name: 'Laba',
          ownPowerLevel: 100,
        );

        await tester.pumpWidget(
          wrapWithMatrix(
            SpaceView(
              spaceId: laba.id,
              activeChat: null,
              onBack: () {},
              onChatTab: (_) {},
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));

        await tester.tap(find.byType(PopupMenuButton<SpaceActions>));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));

        expect(find.text('Новое подпространство'), findsNothing);
        expect(find.text('Удалить компанию через поддержку'), findsOneWidget);
        expect(tester.takeException(), isNull);

        await teardownMatrix(tester);
      },
    );
  });

  group('#41 Avatar menu multi-account layout', () {
    testWidgets(
      'единая колонка 32 px, разделители блоков и галочка активного аккаунта',
      (tester) async {
        final client2 = (await tester.runAsync(() async {
          final hs = Uri.parse('https://second.notexisting');
          final c = await prepareTestClient(
            loggedIn: false,
            homeserver: hs,
            clientName: 'Liza Widget Tests 2',
          );
          await c.init(
            newToken: 'token_bob',
            newUserID: '@bob:second.notexisting',
            newHomeserver: hs,
            newDeviceID: 'DEV_BOB',
            newDeviceName: 'Test 2',
            waitForFirstSync: false,
            waitUntilLoadCompletedLoaded: true,
          );
          c.backgroundSync = false;
          await c.abortSync();
          return c;
        }))!;
        addTearDown(
          () => tester.runAsync(() => client2.dispose(closeDatabase: true)),
        );
        expect(client2.userID, '@bob:second.notexisting');

        final controller = _StubChatListController();
        await tester.pumpWidget(
          wrapWithMatrix(
            Align(
              alignment: Alignment.topLeft,
              child: ClientChooserButton(controller),
            ),
            clients: [client, client2],
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));

        tester
            .state<MatrixState>(find.byType(Matrix))
            .userRoleService
            .applyOwnAccountData(client.userID!, {
              'role_v2': {
                'code': 'developer',
                'label': 'Разработчик',
                'color': null,
              },
            });

        await tester.tap(find.byType(ClientChooserButton));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));

        expect(find.byType(PopupMenuDivider), findsNWidgets(4));
        expect(
          find.byKey(ValueKey('active_account_check_${client.userID}')),
          findsOneWidget,
        );
        expect(
          find.byKey(ValueKey('active_account_check_${client2.userID}')),
          findsNothing,
        );

        final settingsDx = tester.getTopLeft(find.text('Настройки')).dx;
        final appsDx = tester.getTopLeft(find.text('Приложения')).dx;
        final activeAccDx = tester
            .getTopLeft(find.text(client.userID!.localpart!))
            .dx;
        final addAccountDx = tester
            .getTopLeft(find.text('Добавить аккаунт'))
            .dx;

        expect(appsDx, closeTo(settingsDx, 0.1));
        expect(activeAccDx, closeTo(settingsDx, 0.1));
        expect(addAccountDx, closeTo(settingsDx, 0.1));

        await teardownMatrix(tester);
      },
    );
  });

  group('#44 Space unread badge in Companies list', () {
    test('formatSpaceUnreadCount форматирует 0, 1..99 и 99+', () {
      expect(formatSpaceUnreadCount(0), isNull);
      expect(formatSpaceUnreadCount(-3), isNull);
      expect(formatSpaceUnreadCount(1), '1');
      expect(formatSpaceUnreadCount(42), '42');
      expect(formatSpaceUnreadCount(99), '99');
      expect(formatSpaceUnreadCount(100), '99+');
      expect(formatSpaceUnreadCount(250), '99+');
    });

    testWidgets(
      'ChatListItem для компании скрывает бейдж при 0 и показывает точное число и 99+',
      (tester) async {
        final unread1 = '!u1:${ownDomain()}';
        final unread2 = '!u2:${ownDomain()}';
        final readRoom = '!r1:${ownDomain()}';
        final hiddenStories = '!stories:${ownDomain()}';
        final outsideUnread = '!out:${ownDomain()}';

        await syncRoom(tester, unread1, notificationCount: 3);
        await syncRoom(tester, unread2, notificationCount: 1);
        await syncRoom(tester, readRoom, notificationCount: 0);
        await syncRoom(
          tester,
          hiddenStories,
          notificationCount: 5,
          topologyContent: const {'hidden': true},
        );
        await syncRoom(tester, outsideUnread, notificationCount: 7);

        final emptySpace = makeSpace(
          id: '!empty:${ownDomain()}',
          name: 'Пустая компания',
          ownPowerLevel: 100,
          childRoomIds: [readRoom, hiddenStories],
        );
        final activeSpace = makeSpace(
          id: '!active:${ownDomain()}',
          name: 'Активная компания',
          ownPowerLevel: 100,
          childRoomIds: [unread1, unread2, readRoom, hiddenStories],
        );

        expect(spaceUnreadCount(emptySpace), 0);
        expect(spaceUnreadCount(activeSpace), 2);

        await tester.pumpWidget(
          wrapWithMatrix(
            Column(
              children: [
                ChatListItem(emptySpace, onTap: () {}),
                ChatListItem(activeSpace, onTap: () {}),
              ],
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));

        expect(
          find.byKey(ValueKey('space_unread_badge_${emptySpace.id}')),
          findsNothing,
        );
        final activeBadge = find.byKey(
          ValueKey('space_unread_badge_${activeSpace.id}'),
        );
        expect(activeBadge, findsOneWidget);
        expect(
          find.descendant(of: activeBadge, matching: find.text('2')),
          findsOneWidget,
        );

        final activeTitle = tester.widget<Text>(find.text('Активная компания'));
        expect(activeTitle.style?.fontWeight, FontWeight.w500);

        final emptyTitle = tester.widget<Text>(find.text('Пустая компания'));
        expect(emptyTitle.style?.fontWeight, isNull);

        await teardownMatrix(tester);
      },
    );
  });
}

// ignore_for_file: depend_on_referenced_packages
// ledger:RL-company-menu-and-members

import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat_details/chat_details.dart';
import 'package:liza/pages/chat_details/chat_details_view.dart';
import 'package:liza/pages/chat_details/participant_list_item.dart';
import 'package:liza/pages/chat_list/company_context_bar.dart';
import 'package:liza/pages/chat_members/access_admin_panel.dart';
import 'package:liza/pages/chat_members/chat_members.dart';
import 'package:liza/pages/chat_members/chat_members_view.dart';
import 'package:liza/pages/chat_members/company_dossier_filter.dart';
import 'package:liza/pages/chat_members/member_filter_checkboxes.dart';
import 'package:liza/pages/chat_members/remove_from_company_dialog.dart';
import 'package:liza/utils/access_admin_service.dart';
import 'package:liza/utils/role_view.dart';
import 'package:liza/utils/single_space_service.dart';
import 'package:liza/widgets/company_actions_menu.dart';
import 'package:liza/widgets/matrix.dart' as liza_matrix;
import 'package:liza/widgets/user_role_badge.dart';

import '../../utils/test_client.dart';

class _FakeSingleSpaceService extends SingleSpaceService {
  _FakeSingleSpaceService(super.client, {required this.company, this.mainId});

  final bool company;
  final String? mainId;

  @override
  bool get isCompanyInstance => company;

  @override
  String? get mainRootSpaceId => mainId;
}

class _TestMatrixState extends liza_matrix.MatrixState {
  _TestMatrixState(this._client, {this.spaces, this.storeOverride});

  final Client _client;
  final SingleSpaceService? spaces;
  final SharedPreferences? storeOverride;

  @override
  Client get client => _client;

  @override
  SingleSpaceService get singleSpaceService =>
      spaces ?? _FakeSingleSpaceService(_client, company: false);

  @override
  SharedPreferences get store => storeOverride!;
}

class _TestDetailsController extends ChatDetailsController {
  _TestDetailsController(this._id);
  final String _id;

  @override
  ChatDetails get widget => ChatDetails(roomId: _id);
}

class _TestChatMembersController extends ChatMembersController {
  _TestChatMembersController(
    this._roomId, {
    required List<User> initialMembers,
  }) {
    members = initialMembers;
    filteredMembers = initialMembers;
    serverFilterUseful = true;
    companyFilterUseful = false;
    filterBaseEmpty = false;
  }

  final String _roomId;

  @override
  ChatMembersPage get widget => ChatMembersPage(roomId: _roomId);

  @override
  bool get companyRoster => false;

  @override
  bool get isCompanyRoom => false;

  @override
  bool get membershipFiltersReady => true;

  @override
  bool get canManageAccess => false;
}

const _allPlatforms = TargetPlatformVariant({
  TargetPlatform.iOS,
  TargetPlatform.android,
  TargetPlatform.macOS,
  TargetPlatform.windows,
});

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

  Room makeRoom({
    required String id,
    required String name,
    bool isSpace = false,
    bool isChannel = false,
    Map<String, Object?> extraCreate = const {},
    Map<String, int> users = const {},
    int inviteLevel = 99,
    int stateDefault = 50,
    int kickLevel = 50,
    int banLevel = 50,
    int topicLevel = 50,
    int powerLevelsLevel = 99,
    int? historyVisibilityLevel,
    int? canonicalAliasLevel,
    bool hiddenTopology = false,
    List<String> children = const [],
    String? directChatUserId,
  }) {
    final room = Room(id: id, client: client, membership: Membership.join);
    room.setState(
      Event(
        eventId: '\$create_$id',
        senderId: '@creator:${ownDomain()}',
        originServerTs: DateTime.fromMillisecondsSinceEpoch(1000),
        type: EventTypes.RoomCreate,
        content: {
          if (isSpace) 'type': 'm.space',
          if (isChannel) 'type': 'com.liza.channel',
          if (isChannel) 'com.liza.chat.type': 'channel',
          ...extraCreate,
        },
        room: room,
        stateKey: '',
      ),
    );
    if (name.isNotEmpty) {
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
    }
    room.setState(
      Event(
        eventId: '\$pl_$id',
        senderId: '@creator:${ownDomain()}',
        originServerTs: DateTime.fromMillisecondsSinceEpoch(1000),
        type: EventTypes.RoomPowerLevels,
        content: {
          'users': users,
          'users_default': 0,
          'invite': inviteLevel,
          'state_default': stateDefault,
          'kick': kickLevel,
          'ban': banLevel,
          'events': {
            'm.room.topic': topicLevel,
            'm.room.power_levels': powerLevelsLevel,
            if (historyVisibilityLevel != null)
              'm.room.history_visibility': historyVisibilityLevel,
            if (canonicalAliasLevel != null)
              'm.room.canonical_alias': canonicalAliasLevel,
          },
        },
        room: room,
        stateKey: '',
      ),
    );
    if (hiddenTopology) {
      room.setState(
        Event(
          eventId: '\$top_$id',
          senderId: '@creator:${ownDomain()}',
          originServerTs: DateTime.fromMillisecondsSinceEpoch(1000),
          type: 'com.liza.chat.topology',
          content: {'hidden': true},
          room: room,
          stateKey: '',
        ),
      );
    }
    for (final childId in children) {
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
    if (directChatUserId != null) {
      client.accountData['m.direct'] = BasicEvent(
        type: 'm.direct',
        content: {
          directChatUserId: [id],
        },
      );
    }
    client.rooms.add(room);
    return room;
  }

  Widget wrapWithMatrix(Widget child, {ThemeData? theme}) => MaterialApp(
    theme: theme,
    locale: const Locale('ru'),
    localizationsDelegates: const [
      L10n.delegate,
      GlobalMaterialLocalizations.delegate,
      GlobalWidgetsLocalizations.delegate,
      GlobalCupertinoLocalizations.delegate,
    ],
    supportedLocales: L10n.supportedLocales,
    home: liza_matrix.Matrix(
      clients: [client],
      store: store,
      child: Scaffold(body: child),
    ),
  );

  Widget wrapLightweight(Widget child, {ThemeData? theme}) => MaterialApp(
    theme: theme,
    locale: const Locale('ru'),
    localizationsDelegates: L10n.localizationsDelegates,
    supportedLocales: L10n.supportedLocales,
    home: Provider<liza_matrix.MatrixState>.value(
      value: _TestMatrixState(client),
      child: Scaffold(body: SingleChildScrollView(child: child)),
    ),
  );

  Future<void> drainTimers(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 35));
  }

  group('Единое меню компании и роли', () {
    // AC:RL-company-menu-and-members/1
    testWidgets(
      'Владелец (100) видит удаление, Админ (99) — нет; пункт называется «Управление участниками»',
      (tester) async {
        final ownerSpace = makeRoom(
          id: '!owner:${ownDomain()}',
          name: 'Компания Розенталь',
          isSpace: true,
          users: {client.userID!: 100},
        );
        final adminSpace = makeRoom(
          id: '!admin:${ownDomain()}',
          name: 'Компания Админа',
          isSpace: true,
          users: {client.userID!: 99},
        );

        await tester.pumpWidget(
          wrapWithMatrix(
            Column(
              children: [
                CompanyContextBar(
                  space: ownerSpace,
                  showBackButton: false,
                  memberCount: 5,
                  onBack: () {},
                  onAction: (_) {},
                ),
                CompanyActionsPopupMenu(
                  buttonKey: const ValueKey('owner_details_menu'),
                  space: ownerSpace,
                  hideDetails: true,
                  onAction: (_) {},
                ),
                CompanyActionsPopupMenu(
                  buttonKey: const ValueKey('admin_details_menu'),
                  space: adminSpace,
                  hideDetails: true,
                  onAction: (_) {},
                ),
              ],
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));

        // Левое «⋮» владельца: есть Детали, Изменить описание, Управление участниками, Удалить компанию.
        await tester.tap(find.byKey(const ValueKey('company_context_menu')));
        await tester.pumpAndSettle();
        expect(find.text('Детали'), findsOneWidget);
        expect(find.text('Изменить описание'), findsOneWidget);
        expect(find.text('Управление участниками'), findsOneWidget);
        expect(find.text('Пригласить в компанию'), findsOneWidget);
        expect(find.text('Настройки'), findsOneWidget);
        expect(find.text('Удалить компанию'), findsOneWidget);
        expect(find.text('Отключить уведомления'), findsNothing);
        expect(find.text('Поиск'), findsNothing);
        await tester.tapAt(Offset.zero);
        await tester.pumpAndSettle();

        // Правое «⋮» на «Деталях» у владельца: без дубля «Детали», но с «Удалить компанию».
        await tester.tap(find.byKey(const ValueKey('owner_details_menu')));
        await tester.pumpAndSettle();
        expect(find.text('Детали'), findsNothing);
        expect(find.text('Изменить описание'), findsOneWidget);
        expect(find.text('Управление участниками'), findsOneWidget);
        expect(find.text('Удалить компанию'), findsOneWidget);
        await tester.tapAt(Offset.zero);
        await tester.pumpAndSettle();

        // Правое «⋮» у Администратора (99): есть Настройки и Управление участниками, НЕТ «Удалить компанию».
        await tester.tap(find.byKey(const ValueKey('admin_details_menu')));
        await tester.pumpAndSettle();
        expect(find.text('Управление участниками'), findsOneWidget);
        expect(find.text('Настройки'), findsOneWidget);
        expect(find.text('Удалить компанию'), findsNothing);

        await drainTimers(tester);
      },
    );

    // AC:RL-company-menu-and-members/2
    testWidgets(
      'У обычного участника (PL 0) в своей компании правое «⋮» на Деталях скрыто, в чужой — есть Отписаться',
      (tester) async {
        final ownCompany = makeRoom(
          id: '!own:${ownDomain()}',
          name: 'Своя',
          isSpace: true,
          users: {client.userID!: 0},
        );
        final foreignCompany = makeRoom(
          id: '!foreign:other.invalid',
          name: 'Чужая',
          isSpace: true,
          users: {client.userID!: 0},
        );

        await tester.pumpWidget(
          wrapWithMatrix(
            Row(
              children: [
                CompanyActionsPopupMenu(
                  buttonKey: const ValueKey('own_member_right_menu'),
                  space: ownCompany,
                  hideDetails: true,
                  onAction: (_) {},
                ),
                CompanyActionsPopupMenu(
                  buttonKey: const ValueKey('foreign_member_right_menu'),
                  space: foreignCompany,
                  hideDetails: true,
                  onAction: (_) {},
                ),
              ],
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));

        expect(
          find.byKey(const ValueKey('own_member_right_menu')),
          findsNothing,
        );
        expect(
          find.byKey(const ValueKey('foreign_member_right_menu')),
          findsOneWidget,
        );

        await tester.tap(
          find.byKey(const ValueKey('foreign_member_right_menu')),
        );
        await tester.pumpAndSettle();
        expect(find.text('Отписаться'), findsOneWidget);

        await drainTimers(tester);
      },
    );

    // AC:RL-company-menu-and-members/3
    test('membersRouteForRoom включает ?company=1 для корневой компании', () {
      final company = makeRoom(
        id: '!comp:${ownDomain()}',
        name: 'Компания',
        isSpace: true,
        users: {client.userID!: 100},
      );
      final chat = makeRoom(
        id: '!chat:${ownDomain()}',
        name: 'Чат',
        users: {client.userID!: 100},
      );

      expect(
        membersRouteForRoom(company),
        '/rooms/!comp:${ownDomain()}/details/members?company=1',
      );
      expect(
        membersRouteForRoom(chat),
        '/rooms/!chat:${ownDomain()}/details/members',
      );
    });

    // AC:RL-company-menu-and-members/1 AC:RL-company-menu-and-members/2
    testWidgets(
      'Меню «⋮» и разделы Настроек динамически следуют настройкам «Права в компании»',
      (tester) async {
        // 1. В настройках компании разрешили приглашать всем (invite: 0):
        //    обычный участник (PL 0) получает «Пригласить в компанию» в левом и правом «⋮».
        final openInviteCompany = makeRoom(
          id: '!open_invite:${ownDomain()}',
          name: 'Открытые приглашения',
          isSpace: true,
          users: {client.userID!: 0},
          inviteLevel: 0,
        );
        // 2. В настройках компании разрешили участникам описание, kick и права:
        final openManageCompany = makeRoom(
          id: '!open_manage:${ownDomain()}',
          name: 'Открытое управление',
          isSpace: true,
          users: {client.userID!: 0},
          inviteLevel: 99,
          kickLevel: 0,
          topicLevel: 0,
          stateDefault: 99,
          powerLevelsLevel: 0,
        );
        // 3. В настройках компании закрыли все настройки и кик/бан от модераторов (99):
        final strictModCompany = makeRoom(
          id: '!strict_mod:${ownDomain()}',
          name: 'Строгая компания',
          isSpace: true,
          users: {client.userID!: 50},
          inviteLevel: 99,
          kickLevel: 99,
          banLevel: 99,
          topicLevel: 99,
          stateDefault: 99,
          powerLevelsLevel: 99,
          historyVisibilityLevel: 99,
          canonicalAliasLevel: 99,
        );
        // 4. Модератор с дефолтным state_default: 50 и power_levels: 99:
        //    видит Настройки («Доступность и видимость»), но НЕ видит «Права в компании».
        final defaultModCompany = makeRoom(
          id: '!default_mod:${ownDomain()}',
          name: 'Дефолт модератор',
          isSpace: true,
          users: {client.userID!: 50},
          inviteLevel: 99,
          kickLevel: 50,
          banLevel: 50,
          topicLevel: 50,
          stateDefault: 50,
          powerLevelsLevel: 99,
          historyVisibilityLevel: 99,
        );

        Widget wrapCompany(Widget child, String mainId) => MaterialApp(
          locale: const Locale('ru'),
          localizationsDelegates: L10n.localizationsDelegates,
          supportedLocales: L10n.supportedLocales,
          home: Provider<liza_matrix.MatrixState>.value(
            value: _TestMatrixState(
              client,
              spaces: _FakeSingleSpaceService(
                client,
                company: true,
                mainId: mainId,
              ),
              storeOverride: store,
            ),
            child: Scaffold(body: child),
          ),
        );

        // Кейс 1: PL 0 + invite: 0 -> правое «⋮» не скрыто, в нём «Пригласить в компанию».
        await tester.pumpWidget(
          wrapCompany(
            CompanyActionsPopupMenu(
              buttonKey: const ValueKey('member_open_invite_menu'),
              space: openInviteCompany,
              hideDetails: true,
              onAction: (_) {},
            ),
            openInviteCompany.id,
          ),
        );
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('member_open_invite_menu')),
          findsOneWidget,
        );
        await tester.tap(find.byKey(const ValueKey('member_open_invite_menu')));
        await tester.pumpAndSettle();
        expect(find.text('Пригласить в компанию'), findsOneWidget);
        expect(find.text('Управление участниками'), findsNothing);
        expect(find.text('Настройки'), findsNothing);
        await tester.tapAt(Offset.zero);
        await tester.pumpAndSettle();

        // Кейс 2: PL 0 + topic: 0, kick: 0, power_levels: 0 -> видны описание, участники, настройки.
        await tester.pumpWidget(
          wrapCompany(
            CompanyActionsPopupMenu(
              buttonKey: const ValueKey('member_open_manage_menu'),
              space: openManageCompany,
              hideDetails: true,
              onAction: (_) {},
            ),
            openManageCompany.id,
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('member_open_manage_menu')));
        await tester.pumpAndSettle();
        expect(find.text('Изменить описание'), findsOneWidget);
        expect(find.text('Управление участниками'), findsOneWidget);
        expect(find.text('Настройки'), findsOneWidget);
        expect(find.text('Пригласить в компанию'), findsNothing);
        await tester.tapAt(Offset.zero);
        await tester.pumpAndSettle();

        // Кейс 3: PL 50 + все пороги подняты до 99 -> на Деталях правое «⋮» пустое и скрыто.
        await tester.pumpWidget(
          wrapCompany(
            CompanyActionsPopupMenu(
              buttonKey: const ValueKey('strict_mod_menu'),
              space: strictModCompany,
              hideDetails: true,
              onAction: (_) {},
            ),
            strictModCompany.id,
          ),
        );
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('strict_mod_menu')), findsNothing);

        // Кейс 4: PL 50 + state_default: 50, power_levels: 99 -> в Настройках есть
        // «Доступность и видимость», но скрыты «Права в компании».
        tester.view.physicalSize = const Size(900, 1600);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        await tester.pumpWidget(
          wrapCompany(
            ChatDetailsView(
              _TestDetailsController(defaultModCompany.id),
              capsulesLoader: (_) async => null,
            ),
            defaultModCompany.id,
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('Доступность и видимость'), findsOneWidget);
        expect(find.text('Права в компании'), findsNothing);

        // Понижаем m.room.power_levels до 50 -> «Права в компании» появляются.
        defaultModCompany.setState(
          Event(
            eventId: '\$pl_lowered',
            senderId: '@creator:${ownDomain()}',
            originServerTs: DateTime.fromMillisecondsSinceEpoch(2000),
            type: EventTypes.RoomPowerLevels,
            content: {
              'users': {client.userID!: 50},
              'users_default': 0,
              'invite': 99,
              'state_default': 50,
              'kick': 50,
              'ban': 50,
              'events': {
                'm.room.topic': 50,
                'm.room.power_levels': 50,
                'm.room.history_visibility': 99,
              },
            },
            room: defaultModCompany,
            stateKey: '',
          ),
        );
        await tester.pumpWidget(
          wrapCompany(
            ChatDetailsView(
              _TestDetailsController(defaultModCompany.id),
              capsulesLoader: (_) async => null,
            ),
            defaultModCompany.id,
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('Доступность и видимость'), findsOneWidget);
        expect(find.text('Права в компании'), findsOneWidget);
      },
    );
  });

  group('Изоляция чатов компании и фильтрация сторисов', () {
    // AC:RL-company-menu-and-members/5
    test('filterDossierForCompany оставляет только комнаты текущей компании и режет Liza News, DM и сторисы', () {
      final companyChat = makeRoom(
        id: '!chat:${ownDomain()}',
        name: 'Групповой чат',
        users: {client.userID!: 100},
      );
      final lizaNews = makeRoom(
        id: '!news:synapse.invalid',
        name: 'Liza News',
        isChannel: true,
        users: {client.userID!: 0},
      );
      final dm = makeRoom(
        id: '!dm:${ownDomain()}',
        name: 'Даниэль Фурман',
        directChatUserId: '@daniel:other.invalid',
      );
      final storiesRoom = makeRoom(
        id: '!st:${ownDomain()}',
        name: '',
        extraCreate: {'com.liza.stories': true},
      );
      final hiddenRoom = makeRoom(
        id: '!hid:${ownDomain()}',
        name: 'Скрытая',
        hiddenTopology: true,
      );
      final company = makeRoom(
        id: '!company:${ownDomain()}',
        name: 'Компания Розенталь',
        isSpace: true,
        users: {client.userID!: 100},
        children: [companyChat.id, storiesRoom.id, hiddenRoom.id],
      );

      final raw = AccessDossier(
        displayName: 'Даниэль Фурман',
        deactivated: false,
        isLocal: false,
        serverName: ownDomain(),
        spaces: [
          DossierEntry(
            roomId: company.id,
            name: 'Компания Розенталь',
            level: AccessLevel.moderator,
            powerLevel: 50,
          ),
          const DossierEntry(
            roomId: '!other_company:other.invalid',
            name: 'Чужая компания',
            level: AccessLevel.admin,
            powerLevel: 100,
          ),
        ],
        channels: [
          DossierEntry(
            roomId: lizaNews.id,
            name: 'Liza News',
            level: AccessLevel.user,
            powerLevel: 0,
          ),
        ],
        bots: const [
          DossierEntry(
            roomId: '!orphan_bot:other.invalid',
            name: null,
            level: AccessLevel.admin,
            powerLevel: 100,
          ),
        ],
        chats: [
          DossierEntry(
            roomId: companyChat.id,
            name: 'Групповой чат',
            level: AccessLevel.admin,
            powerLevel: 99,
          ),
          DossierEntry(
            roomId: dm.id,
            name: 'Даниэль Фурман',
            level: AccessLevel.admin,
            powerLevel: 100,
          ),
          DossierEntry(
            roomId: storiesRoom.id,
            name: null,
            level: AccessLevel.admin,
            powerLevel: 100,
          ),
          DossierEntry(
            roomId: hiddenRoom.id,
            name: 'Скрытая',
            level: AccessLevel.admin,
            powerLevel: 100,
          ),
        ],
      );

      final filtered = filterDossierForCompany(
        dossier: raw,
        space: company,
        client: client,
      );

      expect(filtered.spaces.map((e) => e.roomId), [company.id]);
      expect(filtered.chats.map((e) => e.roomId), [companyChat.id]);
      expect(filtered.channels, isEmpty);
      expect(filtered.bots, isEmpty);
    });
  });

  group('Карточка участника: выпадашки ролей, исключение, удаление из компании', () {
    // AC:RL-company-menu-and-members/11
    void expectAligned(WidgetTester tester, Finder role, Finder remove) {
      final selector = tester.getRect(role);
      final button = tester.getRect(remove);
      expect(selector.top, closeTo(button.top, 0.1));
      expect(selector.bottom, closeTo(button.bottom, 0.1));
    }

    testWidgets(
      'Роль без прав и роль недоступной комнаты объясняют ограничение без сетевого действия',
      (tester) async {
        const target = '@alice:other.invalid';
        final chat = makeRoom(
          id: '!readonly:${ownDomain()}',
          name: 'Всё о полезном питании',
          users: {client.userID!: 50, target: 0},
        );
        final editable = makeRoom(
          id: '!project:${ownDomain()}',
          name: 'Проект',
          users: {client.userID!: 100, target: 99},
        );
        for (final joined in [true, false]) {
          final id = joined ? chat.id : '!missing:other.invalid';
          await tester.pumpWidget(
            wrapLightweight(
              AccessAdminPanel(
                userId: target,
                dossier: AccessDossier(
                  isLocal: true,
                  serverName: ownDomain(),
                  deactivated: false,
                  spaces: const [],
                  channels: const [],
                  bots: const [],
                  chats: [
                    DossierEntry(
                      roomId: editable.id,
                      name: 'Проект',
                      level: AccessLevel.admin,
                      powerLevel: 99,
                    ),
                    DossierEntry(
                      roomId: id,
                      name: 'Всё о полезном питании',
                      level: AccessLevel.user,
                    ),
                  ],
                ),
                onToggleActive: () => fail('Нельзя менять аккаунт'),
                onChangeRole: (_, _) async => fail('Нет доступа к смене роли'),
              ),
            ),
          );
          await tester.pumpAndSettle();
          final message = joined
              ? 'У вас нет прав на изменение роли этого участника'
              : 'Вы не состоите в этом чате или он недоступен';
          expect(find.text(message), findsNothing);
          expect(
            find.byKey(ValueKey('dossier_role_dropdown_$id')),
            findsNothing,
          );
          // AC:RL-company-menu-and-members/12
          final first = find.byKey(
            ValueKey('dossier_role_dropdown_${editable.id}'),
          );
          final second = find.byKey(ValueKey('dossier_role_unavailable_$id'));
          expect(
            tester.getTopLeft(second).dy - tester.getBottomLeft(first).dy,
            greaterThanOrEqualTo(8),
          );
          await tester.tap(second);
          await tester.pump(const Duration(milliseconds: 300));
          expect(find.text(message), findsOneWidget);
          await tester.pump(const Duration(seconds: 6));
          await tester.pumpAndSettle();
        }
      },
      variant: _allPlatforms,
    );

    testWidgets(
      'На узком экране подпространство не получает корзину компании, роль разработчика видна только разработчику',
      (tester) async {
        tester.view.physicalSize = const Size(320, 840);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        const target = '@test:example.com';
        final matrix = _TestMatrixState(client);
        final dossier = AccessDossier.fromJson({
          'is_local': true,
          'server': {
            'name': 'example.com',
            'role': {'code': 'developer', 'label': 'Разработчик'},
          },
          'spaces': [
            {
              'room_id': '!child:example.com',
              'name': 'Подпространство',
              'level': 'user',
            },
            {
              'room_id': '!root:example.com',
              'name': 'Компания Розенталь',
              'level': 'user',
            },
          ],
        }).copyWith();
        await tester.pumpWidget(
          wrapLightweight(
            Provider<liza_matrix.MatrixState>.value(
              value: matrix,
              child: AccessAdminPanel(
                userId: target,
                companyRoomId: '!root:example.com',
                dossier: dossier,
                onToggleActive: () {},
                onRemoveFromCompany: () {},
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('Разработчик'), findsNothing);
        final remove = find.byKey(
          const ValueKey('access_remove_from_company_button'),
        );
        expect(remove, findsOneWidget);
        expectAligned(
          tester,
          find.byKey(
            const ValueKey('dossier_role_unavailable_!root:example.com'),
          ),
          remove,
        );
        expect(
          tester.getTopLeft(remove).dy,
          greaterThan(tester.getTopLeft(find.text('Компания Розенталь')).dy),
        );
        matrix.userRoleService.applyOwnAccountData(client.userID!, {
          'role': 'user',
          'extra_roles': ['developer'],
        });
        await tester.pump();
        expect(find.text('Разработчик'), findsOneWidget);
        matrix.userRoleService.applyOwnAccountData(client.userID!, {
          'role': 'user',
        });
        await tester.pump();
        expect(find.text('Разработчик'), findsNothing);
      },
      variant: _allPlatforms,
    );

    // AC:RL-company-menu-and-members/6
    testWidgets(
      'Выпадашка роли, кнопка-урна «Исключить» и кнопка «Удалить из компании» (в т.ч. для чужого сервера)',
      (tester) async {
        const targetId = '@daniel:other.invalid';
        final company = makeRoom(
          id: '!comp:${ownDomain()}',
          name: 'Компания Розенталь',
          isSpace: true,
          users: {client.userID!: 100, targetId: 50},
        );
        final chat = makeRoom(
          id: '!chat:${ownDomain()}',
          name: 'Групповой чат',
          users: {client.userID!: 100, targetId: 0},
        );

        DossierEntry? changedEntry;
        int? changedPower;
        DossierEntry? kickedEntry;
        var removeCompanyTapped = 0;

        await tester.pumpWidget(
          wrapLightweight(
            AccessAdminPanel(
              userId: targetId,
              companyRoomId: company.id,
              dossier: AccessDossier(
                displayName: 'Даниэль Фурман',
                deactivated: false,
                isLocal: false,
                serverName: ownDomain(),
                spaces: [
                  DossierEntry(
                    roomId: company.id,
                    name: 'Компания Розенталь',
                    level: AccessLevel.moderator,
                    powerLevel: 50,
                  ),
                ],
                channels: const [],
                bots: const [],
                chats: [
                  DossierEntry(
                    roomId: chat.id,
                    name: 'Групповой чат',
                    level: AccessLevel.user,
                    powerLevel: 0,
                  ),
                ],
              ),
              onToggleActive: () {},
              onChangeRole: (entry, level) async {
                changedEntry = entry;
                changedPower = level;
              },
              onKickFromRoom: (entry) async {
                kickedEntry = entry;
              },
              onRemoveFromCompany: () => removeCompanyTapped++,
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Нет чипов-фильтров.
        expect(find.byType(ChoiceChip), findsNothing);

        // Есть выпадашки ролей у компании и у чата.
        await tester.tap(
          find.byKey(ValueKey('dossier_role_dropdown_${chat.id}')),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('Модератор').last);
        await tester.pumpAndSettle();
        expect(changedEntry?.roomId, chat.id);
        expect(changedPower, 50);

        // Исключение из чата и удаление из компании — разные действия.
        expect(
          find.byKey(ValueKey('dossier_kick_${company.id}')),
          findsNothing,
        );
        final kickBtn = find.byKey(ValueKey('dossier_kick_${chat.id}'));
        expect(kickBtn, findsOneWidget);
        expect(tester.widget<IconButton>(kickBtn).tooltip, 'Исключить');
        await tester.tap(kickBtn);
        await tester.pumpAndSettle();
        expect(kickedEntry?.roomId, chat.id);

        // Кнопка «Удалить из компании» выше «Деактивировать аккаунт» и активна для внешнего аккаунта.
        final removeBtn = find.byKey(
          const ValueKey('access_remove_from_company_button'),
        );
        final deactivateBtn = find.text('Деактивировать аккаунт');
        expect(removeBtn, findsOneWidget);
        expectAligned(
          tester,
          find.byKey(ValueKey('dossier_role_dropdown_${company.id}')),
          removeBtn,
        );
        expectAligned(
          tester,
          find.byKey(ValueKey('dossier_role_dropdown_${chat.id}')),
          kickBtn,
        );
        expect(
          tester.widget<IconButton>(removeBtn).tooltip,
          'Удалить из компании',
        );
        expect(find.text('Удалить из компании'), findsNothing);
        expect(
          tester.getCenter(removeBtn).dx,
          closeTo(tester.getCenter(kickBtn).dx, 0.1),
        );
        expect(
          tester.getSize(removeBtn).width,
          tester.getSize(removeBtn).height,
        );
        expect(
          tester.getTopLeft(removeBtn).dy,
          lessThan(tester.getTopLeft(deactivateBtn).dy),
        );
        await tester.tap(removeBtn);
        await tester.pump();
        expect(removeCompanyTapped, 1);
      },
      variant: _allPlatforms,
    );

    // AC:RL-company-menu-and-members/7
    testWidgets(
      'Диалог «Удалить из компании» даёт выбор обоих сценариев на всех платформах',
      (tester) async {
        CompanyRemovalMode? picked;
        await tester.pumpWidget(
          wrapLightweight(
            Builder(
              builder: (context) => ElevatedButton(
                onPressed: () async {
                  picked = await showRemoveFromCompanyDialog(
                    context,
                    userName: 'Даниэль Фурман',
                    companyName: 'Компания Розенталь',
                  );
                },
                child: const Text('Open'),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Сценарий 1: удалить полностью (по умолчанию).
        await tester.tap(find.text('Open'));
        await tester.pumpAndSettle();
        expect(find.text('Удалить полностью'), findsOneWidget);
        expect(find.text('Удалить только из компании'), findsOneWidget);
        await tester.tap(find.text('Удалить'));
        await tester.pumpAndSettle();
        expect(picked, CompanyRemovalMode.full);

        // Сценарий 2: удалить только из компании, оставить в текущих чатах.
        await tester.tap(find.text('Open'));
        await tester.pumpAndSettle();
        await tester.tap(
          find.byKey(const ValueKey('company_remove_option_companyOnly')),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('Удалить'));
        await tester.pumpAndSettle();
        expect(picked, CompanyRemovalMode.companyOnly);
      },
      variant: _allPlatforms,
    );
  });

  group('Выравнивание плашек ролей и значок разработчика', () {
    // AC:RL-company-menu-and-members/4
    testWidgets(
      'Плашки «Владелец» и «Модератор» идут после имени и не прыгают при наличии шеврона',
      (tester) async {
        final company = makeRoom(
          id: '!comp:${ownDomain()}',
          name: 'Компания Розенталь',
          isSpace: true,
          users: {client.userID!: 100, '@mod:${ownDomain()}': 50},
        );
        final ownerUser = User(
          client.userID!,
          displayName: 'Иван Иванов',
          membership: 'join',
          room: company,
        );
        final modUser = User(
          '@mod:${ownDomain()}',
          displayName: 'Иван Иванов',
          membership: 'join',
          room: company,
        );

        await tester.pumpWidget(
          wrapWithMatrix(
            SizedBox(
              width: 360,
              child: Column(
                children: [
                  ParticipantListItem(ownerUser, isCompanyRoom: true),
                  ParticipantListItem(
                    modUser,
                    isCompanyRoom: true,
                    onToggleAccess: () {},
                  ),
                ],
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));

        final ownerLeft = tester.getTopLeft(find.text('Владелец')).dx;
        final modLeft = tester.getTopLeft(find.text('Модератор')).dx;
        expect((ownerLeft - modLeft).abs(), lessThan(1.0));

        await drainTimers(tester);
      },
      variant: _allPlatforms,
    );

    // AC:RL-company-menu-and-members/8
    testWidgets(
      'Значок разработчика «Р» у людей — чёрная плашка в светлой и инверсная в тёмной теме',
      (tester) async {
        for (final brightness in [Brightness.light, Brightness.dark]) {
          final theme = ThemeData(
            colorScheme: ColorScheme.fromSeed(
              seedColor: Colors.deepPurple,
              brightness: brightness,
            ),
          );
          await tester.pumpWidget(
            wrapLightweight(
              const UserRoleBadge.forTest(
                role: RoleView(code: 'developer', label: 'Разработчик'),
                viewerIsDeveloper: true,
              ),
              theme: theme,
            ),
          );
          await tester.pumpAndSettle();

          final letter = tester.widget<Text>(find.text('Р'));
          final box = tester.widget<DecoratedBox>(
            find
                .ancestor(
                  of: find.text('Р'),
                  matching: find.byType(DecoratedBox),
                )
                .first,
          );
          expect(
            (box.decoration as BoxDecoration).color,
            theme.colorScheme.onSurface,
          );
          expect(letter.style?.color, theme.colorScheme.surface);
        }
      },
    );

    // AC:RL-company-menu-and-members/3
    testWidgets(
      'В списке участников обычного группового чата нет чекбокса «На сервере …»',
      (tester) async {
        final chat = makeRoom(
          id: '!team:actizitesta.liza.ru',
          name: 'Команда',
          users: {
            '@owner:actizitesta.liza.ru': 100,
            '@guest:other.invalid': 0,
          },
        );
        final localUser = User(
          '@owner:actizitesta.liza.ru',
          displayName: 'Роман Север',
          membership: 'join',
          room: chat,
        );
        final remoteUser = User(
          '@guest:other.invalid',
          displayName: 'Внешний Участник',
          membership: 'join',
          room: chat,
        );
        final ctrl = _TestChatMembersController(
          chat.id,
          initialMembers: [localUser, remoteUser],
        );
        addTearDown(ctrl.filterController.dispose);

        await tester.pumpWidget(
          MaterialApp(
            locale: const Locale('ru'),
            localizationsDelegates: L10n.localizationsDelegates,
            supportedLocales: L10n.supportedLocales,
            home: Provider<liza_matrix.MatrixState>.value(
              value: _TestMatrixState(client, storeOverride: store),
              child: ChatMembersView(ctrl),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.byType(MemberFilterCheckboxes), findsNothing);
        expect(find.textContaining('На сервере'), findsNothing);
        expect(find.text('Роман Север'), findsOneWidget);
        expect(find.text('Внешний Участник'), findsOneWidget);
      },
    );
  });
}

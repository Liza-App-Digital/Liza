import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:matrix/matrix.dart';

import 'package:liza/pages/chat_list/chat_list.dart';
import 'package:liza/pages/chat_list/create_menu_sections.dart';
import 'package:liza/utils/bot_interactive_api.dart';
import 'package:liza/utils/company_scope.dart';
import 'package:liza/utils/federated_user_search_service.dart';
import 'package:liza/utils/invite_contacts.dart';
import 'package:liza/utils/personal_archive.dart';

import 'search_sections_stubs.dart';
import 'test_client.dart';

const _labaSpaceId = '!laba_root:laba.local';
const _labaSubspaceId = '!laba_sub:laba.local';
const _labaGroupId = '!laba_group:laba.local';
const _labaSubGroupId = '!laba_sub_group:laba.local';
const _mayakSpaceId = '!mayak_root:mayak.local';
const _mayakGroupId = '!mayak_group:mayak.local';
const _personalGroupId = '!personal_books:user.liza.ru';

const _anna = '@anna:laba.local';
const _petr = '@petr:laba.local';
const _olga = '@olga:mayak.local';
const _guest = '@guest:user.liza.ru';

const _liza = '@liza:bots.liza.ru';
const _capsules = '@capsules:laba.local';
const _lawyerAi = '@lawyer_ai:bots.liza.ru';
const _agroAi = '@cup:mayak.local';
const _foodBot = '@bo_food:bots.liza.ru';
const _botFather = '@botfather:bots.liza.ru';
const _supportBot = '@support:bots.liza.ru';
const _reportsBot = '@reports:laba.local';

bool _isBotOrAi(String userId) => const {
  _liza,
  _capsules,
  _lawyerAi,
  _agroAi,
  _foodBot,
  _botFather,
  _supportBot,
  _reportsBot,
}.contains(userId);

Future<Client> _buildMultiCompanyClient() async {
  final client = await prepareTestClient(
    loggedIn: true,
    userId: _anna,
    homeserver: Uri.parse('https://laba.local'),
  );

  final labaSpace = Room(
    id: _labaSpaceId,
    client: client,
    membership: Membership.join,
  );
  labaSpace.setState(
    StrippedStateEvent(
      type: EventTypes.RoomCreate,
      stateKey: '',
      senderId: _anna,
      content: {'type': 'm.space'},
    ),
  );
  labaSpace.setState(
    StrippedStateEvent(
      type: EventTypes.SpaceChild,
      stateKey: _labaGroupId,
      senderId: _anna,
      content: {
        'via': ['laba.local'],
      },
    ),
  );
  labaSpace.setState(
    StrippedStateEvent(
      type: EventTypes.SpaceChild,
      stateKey: _labaSubspaceId,
      senderId: _anna,
      content: {
        'via': ['laba.local'],
      },
    ),
  );
  for (final member in [_anna, _petr]) {
    labaSpace.setState(
      StrippedStateEvent(
        type: EventTypes.RoomMember,
        stateKey: member,
        senderId: member,
        content: {'membership': 'join', 'displayname': member},
      ),
    );
  }

  final labaSubspace = Room(
    id: _labaSubspaceId,
    client: client,
    membership: Membership.join,
  );
  labaSubspace.setState(
    StrippedStateEvent(
      type: EventTypes.RoomCreate,
      stateKey: '',
      senderId: _anna,
      content: {'type': 'm.space'},
    ),
  );
  labaSubspace.setState(
    StrippedStateEvent(
      type: EventTypes.SpaceChild,
      stateKey: _labaSubGroupId,
      senderId: _anna,
      content: {
        'via': ['laba.local'],
      },
    ),
  );

  final mayakSpace = Room(
    id: _mayakSpaceId,
    client: client,
    membership: Membership.join,
  );
  mayakSpace.setState(
    StrippedStateEvent(
      type: EventTypes.RoomCreate,
      stateKey: '',
      senderId: _olga,
      content: {'type': 'm.space'},
    ),
  );
  mayakSpace.setState(
    StrippedStateEvent(
      type: EventTypes.SpaceChild,
      stateKey: _mayakGroupId,
      senderId: _olga,
      content: {
        'via': ['mayak.local'],
      },
    ),
  );
  for (final member in [_anna, _olga]) {
    mayakSpace.setState(
      StrippedStateEvent(
        type: EventTypes.RoomMember,
        stateKey: member,
        senderId: member,
        content: {'membership': 'join', 'displayname': member},
      ),
    );
  }

  final labaGroup = Room(
    id: _labaGroupId,
    client: client,
    membership: Membership.join,
  );
  final labaSubGroup = Room(
    id: _labaSubGroupId,
    client: client,
    membership: Membership.join,
  );
  final mayakGroup = Room(
    id: _mayakGroupId,
    client: client,
    membership: Membership.join,
  );
  final personalGroup = Room(
    id: _personalGroupId,
    client: client,
    membership: Membership.join,
  );

  final dmPetr = Room(
    id: '!dm_petr:laba.local',
    client: client,
    membership: Membership.join,
  );
  final dmOlga = Room(
    id: '!dm_olga:mayak.local',
    client: client,
    membership: Membership.join,
  );
  final dmCapsules = Room(
    id: '!dm_capsules:laba.local',
    client: client,
    membership: Membership.join,
  );
  final dmAgro = Room(
    id: '!dm_agro:mayak.local',
    client: client,
    membership: Membership.join,
  );
  final dmBotFather = Room(
    id: '!dm_bf:bots.liza.ru',
    client: client,
    membership: Membership.join,
  );
  client.accountData['m.direct'] = BasicEvent(
    type: 'm.direct',
    content: {
      _petr: [dmPetr.id],
      _olga: [dmOlga.id],
      _capsules: [dmCapsules.id],
      _agroAi: [dmAgro.id],
      _botFather: [dmBotFather.id],
    },
  );

  client.rooms.addAll([
    labaSpace,
    labaSubspace,
    mayakSpace,
    labaGroup,
    labaSubGroup,
    mayakGroup,
    personalGroup,
    dmPetr,
    dmOlga,
    dmCapsules,
    dmAgro,
    dmBotFather,
  ]);
  return client;
}

class _Scopes extends StubFederatedSearch {
  _Scopes(super.client);

  final first = Completer<List<FederatedUserEntry>>();
  final calls = <String?>[];
  bool failed = false;

  @override
  Future<String?> resolveCompanyForRoom(String roomId) async =>
      roomId == _labaSubspaceId ? _labaSpaceId : roomId;

  @override
  Future<({Set<String> members, Set<String> agents})> fetchCompanyDirectory(
    String spaceId,
  ) async {
    if (failed) throw const CompanyScopeFetchException('unavailable');
    return (
      members: {_anna, if (spaceId == _labaSpaceId) _petr else _olga},
      agents: <String>{},
    );
  }

  @override
  Future<List<FederatedUserEntry>> searchUsers(
    String query, {
    String? spaceId,
    bool excludeSpaceMembers = false,
  }) async {
    calls.add(spaceId);
    if (calls.length == 1) return first.future;
    return [
      FederatedUserEntry(
        userId: spaceId == _labaSpaceId ? _petr : _olga,
        displayName: 'Новый результат',
      ),
      const FederatedUserEntry(userId: _guest, displayName: 'Гость'),
    ];
  }
}

class _Matrix extends SearchTestMatrixState {
  _Matrix(Client client, this.search) : super(client, StubRoleService(client));
  final _Scopes search;
  @override
  FederatedUserSearchService get federatedUserSearchService => search;
}

class _Controller extends ChatListController {
  _Controller(this.host) {
    activeFilter = ActiveFilter.allChats;
  }
  final BuildContext host;
  @override
  BuildContext get context => host;
  @override
  bool get mounted => host.mounted;
  @override
  void setState(VoidCallback fn) => fn();
}

void main() {
  // Жалоба 21.12 (сборка 3836): тег стоял, а в компании чат оставался — экран
  // компании рисовался отдельным списком без фильтра архива. Права ни при чём:
  // у Романа не пропадал и чат, где он администратор.
  // ledger:RL-personal-archive
  testWidgets('AC:RL-personal-archive/9 чат в архиве скрыт в общем списке, в '
      'компании и в подпространстве при правах 0, 50 и 100', (tester) async {
    final client = (await tester.runAsync(_buildMultiCompanyClient))!;
    client.backgroundSync = false;
    for (final id in [_labaSpaceId, _labaSubspaceId]) {
      client.getRoomById(id)!.partial = false;
    }
    late BuildContext host;
    await tester.pumpWidget(
      wrapWithMatrix(
        _Matrix(client, _Scopes(client)),
        Builder(
          builder: (context) {
            host = context;
            return const SizedBox.shrink();
          },
        ),
      ),
    );
    final c = _Controller(host);
    try {
      for (final (spaceId, roomId) in [
        (null, _personalGroupId),
        (null, _labaGroupId),
        (_labaSpaceId, _labaGroupId),
        (_labaSpaceId, _labaSubGroupId),
        (_labaSubspaceId, _labaSubGroupId),
      ]) {
        spaceId == null ? c.clearActiveSpace() : c.setActiveSpace(spaceId);
        await tester.pump();
        final room = client.getRoomById(roomId)!;
        for (final power in [0, 50, 100]) {
          room.setState(
            StrippedStateEvent(
              type: EventTypes.RoomPowerLevels,
              stateKey: '',
              senderId: _petr,
              content: {
                'users': {_anna: power},
              },
            ),
          );
          final where = '$roomId в ${spaceId ?? 'общем списке'}, права $power';
          room.roomAccountData.remove('m.tag');
          expect(c.filteredRooms, contains(room), reason: where);
          room.roomAccountData['m.tag'] = BasicEvent(
            type: 'm.tag',
            content: {
              'tags': {
                personalArchiveTag: {'ts': 1},
              },
            },
          );
          expect(c.filteredRooms, isNot(contains(room)), reason: where);
        }
        room.roomAccountData.remove('m.tag');
      }
    } finally {
      c.clearActiveSpace();
      await tester.pump(const Duration(milliseconds: 5));
      await tester.runAsync(() => client.dispose(closeDatabase: true));
    }
  });

  // ledger:RL-chat-list-search-empty-and-order
  // AC:RL-chat-list-search-empty-and-order/7
  testWidgets(
    'смена A → B → A, подпространство и отказ сервера не возвращают старую выдачу',
    (tester) async {
      final client = (await tester.runAsync(_buildMultiCompanyClient))!;
      client.backgroundSync = false;
      for (final id in [_labaSubspaceId, _mayakSpaceId]) {
        client.getRoomById(id)!.partial = false;
      }
      final search = _Scopes(client);
      var globalCalls = 0;
      fakeApi(client).api['POST']!['/client/v3/user_directory/search'] = (_) {
        globalCalls++;
        return {'limited': false, 'results': []};
      };
      late BuildContext host;
      await tester.pumpWidget(
        wrapWithMatrix(
          _Matrix(client, search),
          Builder(
            builder: (context) {
              host = context;
              return const SizedBox.shrink();
            },
          ),
        ),
      );
      final c = _Controller(host);
      try {
        c.searchController.text = 'Иван';
        c.isSearchMode = true;
        c.setActiveSpace(_labaSubspaceId);
        await tester.pump();
        expect(search.calls, [_labaSpaceId]);
        c.setActiveSpace(_mayakSpaceId);
        await tester.pump();
        expect(c.userSearchResult!.results.single.userId, _olga);
        c.setActiveSpace(_labaSubspaceId);
        expect(c.userSearchSections, isNull);
        expect(c.userSearchResult, isNull);
        await tester.pump();
        search.first.complete([
          const FederatedUserEntry(
            userId: _petr,
            displayName: 'Старый результат',
          ),
        ]);
        await tester.pump();
        expect(
          c.userSearchResult!.results.single.displayName,
          'Новый результат',
        );
        expect(search.calls, [_labaSpaceId, _mayakSpaceId, _labaSpaceId]);
        final workChat = client.getRoomById(_labaSubGroupId)!;
        workChat.roomAccountData['m.tag'] = BasicEvent(
          type: 'm.tag',
          content: {
            'tags': {
              personalArchiveTag: {'ts': 1},
            },
          },
        );
        expect(c.filteredRooms, contains(workChat));
        c.cancelSearch(unfocus: false);
        expect(c.filteredRooms, isNot(contains(workChat)));
        expect(
          c.filteredRooms,
          isNot(contains(client.getRoomById(_mayakGroupId))),
        );
        search.failed = true;
        await c.reloadActiveSpaceScope();
        expect(c.activeSpaceScopeError, isTrue);
        expect(c.userSearchSections, isNull);
        expect(c.activeSpaceMembers, isNull);
        expect(c.canRequestLiza, isFalse);
        expect(
          createMenuSections(
            isDeveloper: true,
            showNewRequest: c.canRequestLiza,
          ).expand((actions) => actions),
          isNot(contains(CreateMenuAction.newRequest)),
        );
        expect(c.filteredRooms.any((r) => r.isDirectChat), isFalse);
        expect(globalCalls, 0);
      } finally {
        c.cancelSearch(unfocus: false);
        c.clearActiveSpace();
        await tester.pump(const Duration(milliseconds: 5));
        await tester.runAsync(() => client.dispose(closeDatabase: true));
      }
    },
  );

  test(
    'в иерархии остаются только открытые неприсоединённые дочерние комнаты',
    () async {
      final client = await _buildMultiCompanyClient();
      addTearDown(client.dispose);
      final root = client.getRoomById(_labaSpaceId)!;
      for (final id in ['!public:host', '!private:host']) {
        root.setState(
          StrippedStateEvent(
            type: EventTypes.SpaceChild,
            stateKey: id,
            senderId: _anna,
            content: {
              'via': ['host'],
            },
          ),
        );
      }
      SpaceRoomsChunk$2 item(String id, [String rule = 'public']) =>
          SpaceRoomsChunk$2(
            roomId: id,
            joinRule: rule,
            guestCanJoin: false,
            numJoinedMembers: 1,
            worldReadable: false,
            childrenState: [],
          );
      final visible = publicSpaceChildren(root, [
        item(_labaGroupId),
        item('!public:host'),
        item('!public:host'),
        item('!private:host', 'invite'),
        item(_mayakGroupId),
        item('!other:host'),
      ]);
      expect(visible.single.roomId, '!public:host');
    },
  );

  test(
    'только явный null разрешает личную комнату, старый сервер и битые ответы закрывают поиск',
    () async {
      final client = await _buildMultiCompanyClient();
      addTearDown(client.dispose);
      final service = FederatedUserSearchService(client);
      final requester = client.userID!;
      Future<T> answer<T>(
        Object body,
        Future<T> Function() call, {
        int status = 200,
      }) => http.runWithClient(
        call,
        () =>
            MockClient((req) async => http.Response(jsonEncode(body), status)),
      );
      Future<String?> resolve() =>
          service.resolveCompanyForRoom(_personalGroupId);
      Future<Set<String>> members() =>
          service.fetchCompanyMembers(_labaSpaceId);
      expect(
        await answer({'room_id': _personalGroupId, 'space_id': null}, resolve),
        isNull,
      );
      for (final request in [resolve, members]) {
        await expectLater(
          answer({'errcode': 'M_UNRECOGNIZED'}, request, status: 404),
          throwsA(isA<CompanyScopeFetchException>()),
        );
        await expectLater(
          answer({}, request),
          throwsA(isA<CompanyScopeFetchException>()),
        );
      }
      for (final body in [
        {
          'space_id': _mayakSpaceId,
          'members': [requester],
          'agents': [],
        },
        {
          'space_id': _labaSpaceId,
          'members': [_petr],
          'agents': [],
        },
        {
          'space_id': _labaSpaceId,
          'members': [requester, 42],
          'agents': [],
        },
        {
          'space_id': _labaSpaceId,
          'members': [requester],
          'agents': [requester],
        },
      ]) {
        await expectLater(
          answer(body, members),
          throwsA(isA<CompanyScopeFetchException>()),
        );
      }
      expect(
        await answer({
          'space_id': _labaSpaceId,
          'members': [requester, _petr],
          'agents': [_liza],
        }, members),
        {requester, _petr},
      );
    },
  );

  group('company_scope: навигация и фильтры (№16–18)', () {
    test('чип «Компании» скрыт при боковой панели и внутри компании (№18)', () {
      expect(
        shouldShowCompaniesFilterChip(
          hasNavigationRail: true,
          activeSpaceId: null,
        ),
        isFalse,
      );
      expect(
        shouldShowCompaniesFilterChip(
          hasNavigationRail: false,
          activeSpaceId: null,
        ),
        isTrue,
      );
      expect(
        shouldShowCompaniesFilterChip(
          hasNavigationRail: false,
          activeSpaceId: _labaSpaceId,
        ),
        isFalse,
      );
    });

    test(
      'в текущем разделе доступный фильтр сохраняется, скрытый заменяется на «Все»',
      () {
        expect(
          normalizeFilterForScope(
            current: ActiveFilter.groups,
            showCompanies: false,
            showChannels: false,
          ),
          ActiveFilter.groups,
        );
        expect(
          normalizeFilterForScope(
            current: ActiveFilter.spaces,
            showCompanies: false,
            showChannels: true,
          ),
          ActiveFilter.allChats,
        );
      },
    );
  });

  group('company_scope: резолв компании и фильтрация чатов/ЛС', () {
    test(
      'группа, подпространство, корень компании и личная группа распознаются точно',
      () async {
        final client = await _buildMultiCompanyClient();

        expect(
          resolveCompanySpaceIdForRoom(
            client.getRoomById(_labaGroupId)!,
            client,
          ),
          _labaSpaceId,
        );
        expect(
          resolveCompanySpaceIdForRoom(
            client.getRoomById(_labaSubGroupId)!,
            client,
          ),
          _labaSpaceId,
        );
        expect(
          resolveCompanySpaceIdForRoom(
            client.getRoomById(_mayakGroupId)!,
            client,
          ),
          _mayakSpaceId,
        );
        expect(
          resolveCompanySpaceIdForRoom(
            client.getRoomById(_personalGroupId)!,
            client,
          ),
          isNull,
        );

        expect(
          inviteModeForRoom(client.getRoomById(_labaSpaceId)!, client),
          CompanyInviteMode.toCompany,
        );
        expect(
          inviteModeForRoom(client.getRoomById(_labaGroupId)!, client),
          CompanyInviteMode.toCompanyChat,
        );
        expect(
          inviteModeForRoom(client.getRoomById(_personalGroupId)!, client),
          CompanyInviteMode.toPersonalChat,
        );
      },
    );

    test(
      'в компании Laba видны её группы, подгруппы, ЛС с Петром и Капсулами, но скрыты Маяк и BotFather',
      () async {
        final client = await _buildMultiCompanyClient();
        final laba = client.getRoomById(_labaSpaceId)!;
        final subtree = collectSpaceSubtreeRoomIds(laba, client);
        const labaMembers = {_anna, _petr};
        const labaAgents = {_liza, _capsules, _lawyerAi};

        bool inLaba(String roomId) => roomBelongsToCompany(
          room: client.getRoomById(roomId)!,
          spaceId: _labaSpaceId,
          subtreeRoomIds: subtree,
          companyMemberIds: labaMembers,
          companyAgentIds: labaAgents,
          lizaMxid: _liza,
          isBotOrAi: _isBotOrAi,
        );

        expect(inLaba(_labaGroupId), isTrue);
        expect(inLaba(_labaSubGroupId), isTrue);
        expect(inLaba('!dm_petr:laba.local'), isTrue);
        expect(inLaba('!dm_capsules:laba.local'), isTrue);

        expect(inLaba(_mayakGroupId), isFalse);
        expect(inLaba(_personalGroupId), isFalse);
        expect(inLaba('!dm_olga:mayak.local'), isFalse);
        expect(inLaba('!dm_agro:mayak.local'), isFalse);
        expect(inLaba('!dm_bf:bots.liza.ru'), isFalse);
      },
    );

    test(
      'подключённый агент вне bots.liza.ru виден в компании даже до загрузки кэша ролей',
      () async {
        final client = await _buildMultiCompanyClient();
        final laba = client.getRoomById(_labaSpaceId)!;
        final subtree = collectSpaceSubtreeRoomIds(laba, client);

        // Роли ещё не загружены: isBotOrAi возвращает false для @capsules:laba.local.
        expect(
          roomBelongsToCompany(
            room: client.getRoomById('!dm_capsules:laba.local')!,
            spaceId: _labaSpaceId,
            subtreeRoomIds: subtree,
            companyMemberIds: const {_anna, _petr},
            companyAgentIds: const {_liza, _capsules, _lawyerAi},
            lizaMxid: _liza,
            isBotOrAi: (_) => false,
          ),
          isTrue,
        );
        // При этом чужой агент Маяка по-прежнему скрыт в Laba.
        expect(
          roomBelongsToCompany(
            room: client.getRoomById('!dm_agro:mayak.local')!,
            spaceId: _labaSpaceId,
            subtreeRoomIds: subtree,
            companyMemberIds: const {_anna, _petr},
            companyAgentIds: const {_liza, _capsules, _lawyerAi},
            lizaMxid: _liza,
            isBotOrAi: (_) => false,
          ),
          isFalse,
        );
      },
    );
  });

  group('company_scope: приглашения С1–С3 и белый список агентов (№19–24)', () {
    final allContacts = <InviteContact>[
      const InviteContact(
        userId: _petr,
        displayName: 'Пётр Сидоров',
        avatarUrl: null,
        isAi: false,
      ),
      const InviteContact(
        userId: _olga,
        displayName: 'Ольга Орлова',
        avatarUrl: null,
        isAi: false,
      ),
      const InviteContact(
        userId: _guest,
        displayName: 'Внешний Гость',
        avatarUrl: null,
        isAi: false,
      ),
      const InviteContact(
        userId: _liza,
        displayName: 'Liza',
        avatarUrl: null,
        isAi: true,
        isBotOrAi: true,
      ),
      const InviteContact(
        userId: _capsules,
        displayName: 'Капсулы Laba',
        avatarUrl: null,
        isAi: false,
        isBotOrAi: true,
      ),
      const InviteContact(
        userId: _lawyerAi,
        displayName: 'Юрист-ИИ',
        avatarUrl: null,
        isAi: true,
        isBotOrAi: true,
      ),
      const InviteContact(
        userId: _agroAi,
        displayName: 'Агро-ИИ',
        avatarUrl: null,
        isAi: true,
        isBotOrAi: true,
      ),
      const InviteContact(
        userId: _foodBot,
        displayName: 'Бо Фуд',
        avatarUrl: null,
        isAi: false,
        isBotOrAi: true,
      ),
      const InviteContact(
        userId: _botFather,
        displayName: 'BotFather',
        avatarUrl: null,
        isAi: false,
        isBotOrAi: true,
      ),
      const InviteContact(
        userId: _supportBot,
        displayName: 'Служба поддержки',
        avatarUrl: null,
        isAi: false,
        isBotOrAi: true,
      ),
      const InviteContact(
        userId: _reportsBot,
        displayName: 'Reports',
        avatarUrl: null,
        isAi: false,
        isBotOrAi: true,
      ),
    ];

    test(
      'С2+С6 (чат Laba): только Пётр + Лиза + Капсулы + Юрист-ИИ; Ольга, Гость, Маяк, Бо Фуд и служебные скрыты',
      () {
        final filtered = filterInviteContactsByScope(
          contacts: allContacts,
          mode: CompanyInviteMode.toCompanyChat,
          companyMemberIds: const {_anna, _petr},
          companyAgentIds: const {_liza, _capsules, _lawyerAi},
          personalAvailableAgentIds: null,
        );
        expect(filtered.map((c) => c.userId).toList(), [
          _petr,
          _liza,
          _capsules,
          _lawyerAi,
        ]);
      },
    );

    test(
      'С1 (пригласить в компанию Laba): Пётр и все боты скрыты, внешние Ольга и Гость видны',
      () {
        final filtered = filterInviteContactsByScope(
          contacts: allContacts,
          mode: CompanyInviteMode.toCompany,
          companyMemberIds: const {_anna, _petr},
          companyAgentIds: null,
          personalAvailableAgentIds: null,
        );
        expect(filtered.map((c) => c.userId).toList(), [_olga, _guest]);
      },
    );

    test(
      'С1 скрывает ботов вне bots.liza.ru через knownBotIds даже до загрузки кэша ролей',
      () {
        const contactsWithoutRoleCache = <InviteContact>[
          InviteContact(
            userId: _olga,
            displayName: 'Ольга Орлова',
            avatarUrl: null,
            isAi: false,
          ),
          InviteContact(
            userId: _agroAi,
            displayName: 'Агро-ИИ',
            avatarUrl: null,
            isAi: false,
            isBotOrAi: false,
          ),
        ];
        final filtered = filterInviteContactsByScope(
          contacts: contactsWithoutRoleCache,
          mode: CompanyInviteMode.toCompany,
          companyMemberIds: const {_anna, _petr},
          companyAgentIds: null,
          personalAvailableAgentIds: null,
          knownBotIds: const {_agroAi, _capsules},
        );
        expect(filtered.map((c) => c.userId).toList(), [_olga]);

        final searchFiltered = filterSearchProfilesByScope(
          profiles: [
            Profile(userId: _olga, displayName: 'Ольга Орлова'),
            Profile(userId: _agroAi, displayName: 'Агро-ИИ'),
          ],
          mode: CompanyInviteMode.toCompany,
          companyMemberIds: const {_anna, _petr},
          companyAgentIds: null,
          personalAvailableAgentIds: null,
          isBotOrAi: (_) => false,
          knownBotIds: const {_agroAi},
        );
        expect(searchFiltered.map((p) => p.userId).toList(), [_olga]);
      },
    );

    test(
      'поиск в чате Laba режет Ольгу, Гостя, неподключённых и служебных ботов',
      () {
        final profiles = [
          for (final c in allContacts)
            Profile(userId: c.userId, displayName: c.displayName),
        ];
        final filtered = filterSearchProfilesByScope(
          profiles: profiles,
          mode: CompanyInviteMode.toCompanyChat,
          companyMemberIds: const {_anna, _petr},
          companyAgentIds: const {_liza, _capsules, _lawyerAi},
          personalAvailableAgentIds: null,
          isBotOrAi: _isBotOrAi,
        );
        expect(filtered.map((p) => p.userId).toList(), [
          _petr,
          _liza,
          _capsules,
          _lawyerAi,
        ]);
      },
    );

    test(
      'внутреннего бота разрешает сервер, один домен и членство не дают доступ',
      () async {
        final client = await _buildMultiCompanyClient();
        final mayak = client.getRoomById(_mayakSpaceId)!;
        final mayakSubtree = collectSpaceSubtreeRoomIds(mayak, client);
        final laba = client.getRoomById(_labaSpaceId)!;
        final labaSubtree = collectSpaceSubtreeRoomIds(laba, client);

        // Состав и разрешённые агенты приходят отдельно.
        const mayakMembersWithCup = {_anna, _olga, _agroAi};
        expect(
          roomBelongsToCompany(
            room: client.getRoomById('!dm_agro:mayak.local')!,
            spaceId: _mayakSpaceId,
            subtreeRoomIds: mayakSubtree,
            companyMemberIds: mayakMembersWithCup,
            companyAgentIds: const {_liza, _agroAi},
            lizaMxid: _liza,
            isBotOrAi: _isBotOrAi,
          ),
          isTrue,
        );
        expect(
          roomBelongsToCompany(
            room: client.getRoomById('!dm_agro:mayak.local')!,
            spaceId: _mayakSpaceId,
            subtreeRoomIds: mayakSubtree,
            companyMemberIds: mayakMembersWithCup,
            companyAgentIds: const {_liza},
            lizaMxid: _liza,
            isBotOrAi: _isBotOrAi,
          ),
          isFalse,
        );
        // В Laba тот же @cup:mayak.local по-прежнему скрыт.
        expect(
          roomBelongsToCompany(
            room: client.getRoomById('!dm_agro:mayak.local')!,
            spaceId: _labaSpaceId,
            subtreeRoomIds: labaSubtree,
            companyMemberIds: const {_anna, _petr},
            companyAgentIds: const {_liza},
            lizaMxid: _liza,
            isBotOrAi: _isBotOrAi,
          ),
          isFalse,
        );
        // Приглашение в чат Маяка: @cup:mayak.local и @liza видны, @bo_food и служебные скрыты.
        final inviteMayak = filterInviteContactsByScope(
          contacts: allContacts,
          mode: CompanyInviteMode.toCompanyChat,
          companyMemberIds: mayakMembersWithCup,
          companyAgentIds: const {_liza, _agroAi},
          personalAvailableAgentIds: null,
          companySpaceId: _mayakSpaceId,
        );
        expect(inviteMayak.map((c) => c.userId).toList(), [
          _olga,
          _liza,
          _agroAi,
        ]);
        // Служебные бриджи и адаптеры всегда отсекаются.
        expect(isServiceBotMxid('@capsules-admin:mayak.local'), isTrue);
        expect(isServiceBotMxid('@tg-bot-adapter:laba.local'), isTrue);
        expect(isServiceBotMxid('@manage-admin-db:bots.liza.ru'), isTrue);
      },
    );

    test(
      'BotInteractiveApi.availableBots передаёт space_id и парсит белый список',
      () async {
        final client = await prepareTestClient(
          loggedIn: true,
          userId: _anna,
          homeserver: Uri.parse('https://laba.local'),
        );
        Uri? captured;
        final transport = MockClient((req) async {
          captured = req.url;
          return http.Response(
            jsonEncode({
              'space_id': _labaSpaceId,
              'bots': [
                {
                  'mxid': _liza,
                  'name': 'Liza',
                  'is_system': true,
                  'discoverable': true,
                  'connected_to_space': false,
                },
                {
                  'mxid': _lawyerAi,
                  'name': 'Юрист-ИИ',
                  'is_system': false,
                  'discoverable': true,
                  'connected_to_space': true,
                },
              ],
            }),
            200,
            headers: {'content-type': 'application/json'},
          );
        });

        final api = BotInteractiveApi(client, transport: transport);
        try {
          final bots = await api.availableBots(spaceId: _labaSpaceId);
          expect(captured?.path, '/liza/bots/available');
          expect(captured?.queryParameters['space_id'], _labaSpaceId);
          expect(bots.map((b) => b.mxid).toList(), [_liza, _lawyerAi]);
          expect(bots.last.connectedToSpace, isTrue);
        } finally {
          api.dispose();
        }
      },
    );
  });
}

// ignore_for_file: depend_on_referenced_packages
// ledger:RL-bot-invite-as-user
import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:matrix/matrix.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/invitation_selection/invitation_selection.dart';
import 'package:liza/utils/bot_interactive_api.dart';
import 'package:liza/utils/company_scope.dart';
import 'package:liza/utils/federated_user_search_service.dart';
import 'package:liza/utils/stories/frequent_contacts.dart';
import 'package:liza/utils/user_handle_service.dart';
import 'package:liza/widgets/search_people_bots_sections.dart';

import '../../utils/search_sections_stubs.dart';
import '../../utils/test_client.dart';

const _target = '!group:example.invalid';
const _root = '!company:liza.cyber-agro.ru';
const _member = '@anna:example.invalid';
const _outside = '@boris:other.invalid';
const _cup = '@cup:liza.cyber-agro.ru';
const _unlisted = '@unlisted:liza.cyber-agro.ru';
const _retry = ValueKey('invite_company_scope_retry');
const _error = ValueKey('invite_company_scope_error');

class _Group extends Room {
  _Group(Client client, String id, {bool space = false})
    : super(id: id, client: client) {
    if (space) {
      setState(
        Event(
          type: EventTypes.RoomCreate,
          eventId: r'$create',
          stateKey: '',
          senderId: client.userID!,
          originServerTs: DateTime.now(),
          room: this,
          content: const {'type': 'm.space'},
        ),
        notifyRoomState: false,
      );
    }
  }

  final invited = <String>[];

  @override
  Future<void> invite(
    String userID, {
    String? reason,
    bool? waitForSync,
  }) async => invited.add(userID);
}

typedef _SearchRequest = ({String text, String? space, bool exclude});

class _Directory extends StubFederatedSearch {
  _Directory(super.client);

  String? root = _root;
  final members = {_member};
  final agents = {_cup, _unlisted};
  final rooms = <String>[];
  final lookups = <String>[];
  final searches = <_SearchRequest>[];
  final pending = <String, Completer<List<FederatedUserEntry>>>{};
  Completer<String?>? pendingRoot;
  String? failure;
  List<FederatedUserEntry> entries = const [];

  @override
  Future<String?> resolveCompanyForRoom(String roomId) async {
    rooms.add(roomId);
    if (failure == 'resolve') throw const CompanyScopeFetchException('403');
    final gate = pendingRoot;
    if (gate != null) return gate.future;
    return root;
  }

  @override
  Future<({Set<String> members, Set<String> agents})> fetchCompanyDirectory(
    String spaceId,
  ) async {
    lookups.add(spaceId);
    if (failure == 'members') throw const CompanyScopeFetchException('403');
    return (members: {...members, client.userID!}, agents: {...agents});
  }

  @override
  Future<List<FederatedUserEntry>> searchUsers(
    String query, {
    String? spaceId,
    bool excludeSpaceMembers = false,
  }) async {
    searches.add((text: query, space: spaceId, exclude: excludeSpaceMembers));
    if (failure == 'search') throw const CompanyScopeFetchException('403');
    final gate = pending[query];
    if (gate != null) return gate.future;
    return entries;
  }
}

class _Handles extends StubHandleService {
  final searches = <_SearchRequest>[];
  List<UserHandleMatch> matches = const [];

  @override
  Future<List<UserHandleMatch>> searchHandles(
    String query, {
    String? companySpaceId,
    bool excludeSpaceMembers = false,
  }) async {
    searches.add((
      text: query,
      space: companySpaceId,
      exclude: excludeSpaceMembers,
    ));
    return matches;
  }
}

class _Matrix extends SearchTestMatrixState {
  _Matrix(super.client, super.roles)
    : federatedUserSearchService = _Directory(client);

  @override
  final _Directory federatedUserSearchService;
  @override
  final _Handles userHandleService = _Handles();
}

void main() {
  late Client client;
  late _Group room;
  late _Matrix matrix;
  late StubRoleService roles;
  late _Directory directory;
  late Set<String> available;
  late Set<String> privateBots;
  late List<String?> botQueries;
  late int globalLookups;

  setUp(() async {
    client = await prepareTestClient(loggedIn: true);
    room = _Group(client, _target);
    client.rooms
      ..clear()
      ..add(room);
    FrequentContactsCache.instance.seed(client.userID!, []);
    roles = StubRoleService(client);
    matrix = _Matrix(client, roles);
    directory = matrix.federatedUserSearchService;
    globalLookups = 0;
    for (final root in [_root, '!new:example.invalid']) {
      final path =
          '/client/v3/rooms/${Uri.encodeComponent(root)}/members?membership=join';
      fakeApi(client).api['GET']![path] = (_) => {'chunk': []};
    }
    fakeApi(client).api['POST']!['/client/v3/user_directory/search'] = (_) {
      globalLookups++;
      return {
        'results': [
          {'user_id': _outside, 'display_name': 'Борис'},
        ],
        'limited': false,
      };
    };

    available = {_cup};
    privateBots = {};
    botQueries = [];
    final original = BotInteractiveApi.transportFactory;
    addTearDown(() => BotInteractiveApi.transportFactory = original);
    BotInteractiveApi.transportFactory = () => MockClient((req) async {
      final root = req.url.queryParameters['space_id'];
      if (req.url.path == '/liza/bots/available') {
        botQueries.add(root);
        if (directory.failure == 'bots') return http.Response('', 403);
        return http.Response.bytes(
          utf8.encode(
            jsonEncode({
              'space_id': root,
              'bots': [
                for (final id in available) {'mxid': id, 'name': 'Кубок'},
              ],
            }),
          ),
          200,
        );
      }
      if (req.url.path == '/liza/bots/foreign-private') {
        return http.Response(jsonEncode({'hidden': privateBots.toList()}), 200);
      }
      return http.Response('{"registered":false}', 200);
    });
  });

  tearDown(() async {
    roles.dispose();
    FrequentContactsCache.instance.reset();
    await client.dispose(closeDatabase: true);
  });

  Finder row(String id) => find.byKey(ValueKey(id));

  void addContacts(List<String> users) {
    final direct = <String, List<String>>{};
    for (final id in users) {
      final dm = Room(
        id: '!dm${direct.length}:example.invalid',
        client: client,
      );
      client.rooms.add(dm);
      direct[id] = [dm.id];
    }
    client.accountData['m.direct'] = BasicEvent(
      type: 'm.direct',
      content: direct,
    );
  }

  Future<void> open(WidgetTester tester, [String id = _target]) async {
    tester.view.physicalSize = const Size(800, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      wrapWithMatrix(matrix, InvitationSelection(roomId: id)),
    );
    await tester.pump();
    // После HTTP-ответа FakeMatrixApi откладывает уведомление на 1 мс.
    await tester.pump(const Duration(milliseconds: 2));
  }

  Future<void> search(WidgetTester tester, String query) async {
    await tester.enterText(find.byType(TextField), query);
    await tester.pump(const Duration(milliseconds: 510));
    await tester.pump();
  }

  InvitationSelectionController state(WidgetTester tester) => tester
      .state<InvitationSelectionController>(find.byType(InvitationSelection));

  Future<void> invite(WidgetTester tester, String id) async {
    await tester.tap(
      find.descendant(of: row(id), matching: find.byIcon(Icons.add)),
    );
    await tester.pump();
    // Два чтения уровней прав проходят через асинхронный парсер Matrix.
    // Ждём фактического завершения обновления и отправки приглашения.
    for (var i = 0; i < 30 && state(tester).inviting; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(state(tester).inviting, isFalse);
    await tester.pump(const Duration(milliseconds: 150));
    await tester.pump();
  }

  L10n l10n(WidgetTester tester) =>
      L10n.of(tester.element(find.byType(InvitationSelection)));

  testWidgets(
    'неполное дерево: нет контактов и поиска до ответа, затем только компания',
    (tester) async {
      addContacts([_outside, _unlisted]);
      directory.pendingRoot = Completer<String?>();
      directory.entries = const [
        FederatedUserEntry(userId: _member, displayName: 'Анна'),
        FederatedUserEntry(userId: _outside, displayName: 'Борис'),
        FederatedUserEntry(userId: _unlisted, displayName: 'Сторонний бот'),
      ];
      await open(tester);
      expect(state(tester).scopeLoading, isTrue);
      expect(row(_outside), findsNothing);
      expect(find.byType(ListTile), findsNothing);
      await search(tester, 'найти');
      expect(directory.searches, isEmpty);
      expect(matrix.userHandleService.searches, isEmpty);
      expect(globalLookups, 0);

      directory.pendingRoot!.complete(_root);
      await tester.pump();
      await tester.pump();
      expect(state(tester).inviteMode, CompanyInviteMode.toCompanyChat);
      expect(directory.rooms, [_target]);
      expect(
        find.byKey(const ValueKey('invite_company_scope_chip')),
        findsOneWidget,
      );
      expect(row(_member), findsOneWidget);
      expect(row(_outside), findsNothing);
      expect(row(_unlisted), findsNothing);
      expect(directory.searches.single, (
        text: 'найти',
        space: _root,
        exclude: false,
      ));
      expect(matrix.userHandleService.searches, directory.searches);
      expect(botQueries, [_root]);
      expect(globalLookups, 0);

      await search(tester, '');
      expect(row(_member), findsOneWidget);
      expect(row(_cup), findsOneWidget);
      expect(row(_outside), findsNothing);
      expect(row(_unlisted), findsNothing);
      final calls = roles.calls;
      for (var i = 0; i < 5; i++) {
        roles.rolesVersion.value++;
        await tester.pump();
      }
      expect(roles.calls, calls);
    },
  );

  // AC:RL-bot-invite-as-user/8
  for (final membership in [
    Membership.invite,
    Membership.join,
    Membership.knock,
  ]) {
    testWidgets('Статус ${membership.name} в контактах и поиске чата', (
      tester,
    ) async {
      room.setState(
        Event(
          type: EventTypes.RoomMember,
          stateKey: _cup,
          senderId: client.userID!,
          eventId: r'$membership',
          originServerTs: DateTime.now(),
          room: room,
          content: {'membership': membership.name},
        ),
        notifyRoomState: false,
      );
      await open(tester);
      final strings = l10n(tester);
      final label = switch (membership) {
        Membership.invite => strings.invited,
        Membership.join => strings.participant,
        Membership.knock => strings.knocking,
        _ => throw StateError('Unexpected membership'),
      };
      for (final query in ['', 'кубок']) {
        if (query.isNotEmpty) await search(tester, query);
        final status = find.descendant(
          of: row(_cup),
          matching: find.text(label),
        );
        expect(status, findsOneWidget);
        final button = find.ancestor(
          of: status,
          matching: find.bySubtype<TextButton>(),
        );
        expect(tester.widget<TextButton>(button).onPressed, isNull);
      }
    });
  }

  testWidgets(
    'Подключённый агент доступен только в чате своей компании [AC:RL-bot-invite-as-user/7]',
    (tester) async {
      const agent = '@capsules:example.invalid';
      const other = '@private:example.invalid';
      addContacts([agent, other]);
      privateBots.addAll([agent, other]);
      available.addAll([agent, other]);
      directory.agents.add(agent);
      await open(tester);
      expect(row(agent), findsOneWidget);
      expect(row(other), findsNothing);
      await search(tester, 'capsules');
      expect(row(agent), findsOneWidget);
      await search(tester, '');
      available.remove(agent);
      await state(tester).reloadScope();
      await tester.pump(const Duration(milliseconds: 2));
      expect(row(agent), findsNothing);
      available.add(agent);
      directory.root = null;
      await state(tester).reloadScope();
      await tester.pump(const Duration(milliseconds: 2));
      expect(row(agent), findsNothing);
      expect(row(other), findsNothing);
    },
  );

  testWidgets(
    'подпространство использует режим чата, внешний ник, номер и MXID не проходят',
    (tester) async {
      const childId = '!subspace:example.invalid';
      final child = _Group(client, childId, space: true);
      client.rooms.add(child);
      matrix.userHandleService.matches = const [
        UserHandleMatch(handle: 'boris', mxid: _outside),
        UserHandleMatch(handle: 'hidden', mxid: _unlisted),
      ];
      await open(tester, childId);
      expect(child.isSpace, isTrue);
      expect(state(tester).inviteMode, CompanyInviteMode.toCompanyChat);
      for (final text in ['@boris', '+70000000000', _outside, _unlisted]) {
        if (text == _outside) matrix.userHandleService.matches = const [];
        await search(tester, text);
        expect(row(_outside), findsNothing);
        expect(row(_unlisted), findsNothing);
        expect(
          find.byKey(const ValueKey('invite_search_empty')),
          findsOneWidget,
        );
        expect(directory.searches.last, (
          text: text,
          space: _root,
          exclude: false,
        ));
        expect(matrix.userHandleService.searches.last, directory.searches.last);
      }
      expect(globalLookups, 0);
      expect(
        FakeMatrixApi.calledEndpoints.keys.where(
          (path) => path.contains('/profile/') && path.contains('boris'),
        ),
        isEmpty,
      );
    },
  );

  testWidgets('приглашение в компанию исключает текущих, себя и агентов', (
    tester,
  ) async {
    client.rooms.add(_Group(client, _root, space: true));
    addContacts([_member, _outside, _unlisted, _cup]);
    directory.entries = [
      const FederatedUserEntry(userId: _member, displayName: 'Анна'),
      const FederatedUserEntry(userId: _outside, displayName: 'Борис'),
      const FederatedUserEntry(userId: _cup, displayName: 'Кубок'),
      FederatedUserEntry(userId: client.userID!, displayName: 'Я'),
    ];
    matrix.userHandleService.matches = const [
      UserHandleMatch(handle: 'agent', mxid: _unlisted),
      UserHandleMatch(handle: 'anna', mxid: _member),
    ];
    await open(tester, _root);
    expect(state(tester).inviteMode, CompanyInviteMode.toCompany);
    expect(find.text(l10n(tester).inviteToCompany), findsOneWidget);
    for (final text in ['', 'все', _member, _cup]) {
      if (text.isNotEmpty) await search(tester, text);
      expect(row(_outside), findsOneWidget);
      expect(row(client.userID!), findsNothing);
      expect(row(_member), findsNothing);
      expect(row(_cup), findsNothing);
      expect(row(_unlisted), findsNothing);
    }
    expect(globalLookups, 0);
    expect(
      directory.searches.every((r) => r.space == _root && r.exclude),
      isTrue,
    );
    expect(matrix.userHandleService.searches, directory.searches);
    directory.entries = const [];
    matrix.userHandleService.matches = const [];
    for (final id in [_member, _cup, _unlisted]) {
      await search(tester, id);
      expect(row(id), findsNothing);
    }
    expect(find.text(l10n(tester).noContactsToShow), findsOneWidget);
  });

  // AC:RL-company-settings-wording/3
  testWidgets('подтверждение в подпространстве не упоминает группу', (
    tester,
  ) async {
    const childId = '!subspace:example.invalid';
    final child = _Group(client, childId, space: true);
    client.rooms.add(child);
    await open(tester, childId);
    await invite(tester, _member);
    expect(child.invited, [_member]);
    expect(find.text(l10n(tester).companyInvitationSent), findsOneWidget);
    expect(
      find.text(l10n(tester).contactHasBeenInvitedToTheGroup),
      findsNothing,
    );
  });

  testWidgets('при входе в компанию подтверждение не упоминает группу', (
    tester,
  ) async {
    final root = _Group(client, _root, space: true);
    client.rooms.add(root);
    addContacts([_outside]);
    await open(tester, _root);
    await invite(tester, _outside);
    expect(root.invited, [_outside]);
    expect(find.text(l10n(tester).companyInvitationSent), findsOneWidget);
    expect(
      find.text(l10n(tester).contactHasBeenInvitedToTheGroup),
      findsNothing,
    );
  });

  for (final failure in ['resolve', 'members', 'bots', 'search']) {
    testWidgets(
      'ошибка $failure не открывает общий каталог, повтор сохраняет запрос',
      (tester) async {
        addContacts([_outside]);
        directory.failure = failure;
        directory.entries = const [
          FederatedUserEntry(userId: _member, displayName: 'Анна'),
        ];
        await open(tester);
        await search(tester, 'Анна');
        expect(find.byKey(_error), findsOneWidget);
        expect(state(tester).scopeFailure, switch (failure) {
          'resolve' => CompanyLoadFailure.space,
          'bots' => CompanyLoadFailure.agents,
          'search' => CompanyLoadFailure.search,
          _ => CompanyLoadFailure.members,
        });
        expect(row(_member), findsNothing);
        expect(row(_outside), findsNothing);
        expect(row(_cup), findsNothing);
        expect(globalLookups, 0);
        directory.failure = null;
        await tester.tap(find.byKey(_retry));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 2));
        expect(find.byKey(_error), findsNothing);
        expect(row(_member), findsOneWidget);
        expect(directory.searches.last.text, 'Анна');
        expect(globalLookups, 0);
      },
    );
  }

  testWidgets(
    'новый запрос обгоняет старый, запоздалый результат не заменяет выдачу',
    (tester) async {
      directory.pending['раньше'] = Completer<List<FederatedUserEntry>>();
      await open(tester);
      await search(tester, 'раньше');
      await search(tester, 'Кубок');
      expect(row(_cup), findsOneWidget);
      expect(find.byKey(botsAndAiSectionKey), findsOneWidget);
      expect(find.byKey(peopleSectionKey), findsNothing);
      directory.pending['раньше']!.complete(const [
        FederatedUserEntry(userId: _member, displayName: 'Анна'),
      ]);
      await tester.pump();
      expect(row(_cup), findsOneWidget);
      expect(row(_member), findsNothing);
      expect(state(tester).loading, isFalse);
    },
  );

  testWidgets(
    'запоздалый ответ из личной комнаты не сбрасывает новую компанию',
    (tester) async {
      final old = Completer<String?>();
      directory.pendingRoot = old;
      await open(tester);
      final original = state(tester);
      const next = '!second:example.invalid';
      client.rooms.add(_Group(client, next));
      directory.pendingRoot = null;
      await open(tester, next);
      expect(identical(state(tester), original), isTrue);
      old.complete(null);
      await tester.pump();
      expect(state(tester).companySpaceId, _root);
      expect(botQueries, [_root]);
      expect(row(_member), findsOneWidget);
      expect(globalLookups, 0);
    },
  );

  testWidgets(
    'после выхода из root исчезают результаты и контакты без перезапуска экрана',
    (tester) async {
      directory.entries = const [
        FederatedUserEntry(userId: _member, displayName: 'Анна'),
      ];
      await open(tester);
      await search(tester, 'Анна');
      expect(row(_member), findsOneWidget);
      directory.members.remove(_member);
      client.onRoomState.add((
        roomId: _root,
        state: Event(
          eventId: r'$leave',
          type: EventTypes.RoomMember,
          senderId: _member,
          stateKey: _member,
          room: Room(id: _root, client: client),
          originServerTs: DateTime.now(),
          content: const {'membership': 'leave'},
        ),
      ));
      await tester.pump();
      await tester.pump();
      expect(row(_member), findsNothing);
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pump();
      expect(directory.lookups, [_root, _root]);
      expect(directory.searches.last.text, 'Анна');
      expect(row(_member), findsNothing);
      await search(tester, '');
      expect(row(_member), findsNothing);
      expect(row(_cup), findsOneWidget);
    },
  );

  testWidgets(
    'перед отправкой клиент замечает выход человека, даже без /sync',
    (tester) async {
      await open(tester);
      expect(row(_member), findsOneWidget);
      directory.members.remove(_member);
      await invite(tester, _member);
      expect(directory.lookups, [_root, _root]);
      expect(room.invited, isEmpty);
      expect(row(_member), findsNothing);
      expect(find.text(l10n(tester).inviteScopeChanged), findsOneWidget);
    },
  );

  testWidgets('при ошибке повторной проверки доступ закрыт до повтора', (
    tester,
  ) async {
    await open(tester);
    directory.failure = 'members';
    await invite(tester, _member);
    expect(room.invited, isEmpty);
    expect(find.byKey(_retry), findsOneWidget);
    expect(row(_member), findsNothing);
    expect(row(_cup), findsNothing);
    expect(globalLookups, 0);
  });

  testWidgets('в корень нельзя повторно пригласить уже вступившего', (
    tester,
  ) async {
    final root = _Group(client, _root, space: true);
    client.rooms.add(root);
    addContacts([_outside]);
    await open(tester, _root);
    expect(row(_outside), findsOneWidget);
    directory.members.add(_outside);
    await invite(tester, _outside);
    expect(directory.lookups, [_root, _root]);
    expect(root.invited, isEmpty);
    expect(row(_outside), findsNothing);
    expect(find.text(l10n(tester).inviteScopeChanged), findsOneWidget);
  });

  testWidgets(
    'при смене компании не отправляет старое приглашение общему участнику',
    (tester) async {
      await open(tester);
      directory.root = '!new:example.invalid';
      await invite(tester, _member);
      expect(directory.lookups, [_root, directory.root]);
      expect(room.invited, isEmpty);
      expect(find.text(l10n(tester).inviteScopeChanged), findsOneWidget);
    },
  );

  testWidgets('приглашение в канал не называется приглашением в группу', (
    tester,
  ) async {
    room.setState(
      Event(
        type: EventTypes.RoomCreate,
        stateKey: '',
        senderId: client.userID!,
        eventId: r'$channel',
        originServerTs: DateTime.now(),
        room: room,
        content: const {'com.liza.chat.type': 'channel'},
      ),
      notifyRoomState: false,
    );
    await open(tester);
    await invite(tester, _member);
    expect(room.invited, [_member]);
    expect(find.text(l10n(tester).channelInvitationSent), findsOneWidget);
    expect(
      find.text(l10n(tester).contactHasBeenInvitedToTheGroup),
      findsNothing,
    );
  });

  testWidgets('приглашает подтверждённого человека без изменения прав', (
    tester,
  ) async {
    await open(tester);
    await invite(tester, _member);
    expect(room.invited, [_member]);
    expect(
      find.text(l10n(tester).contactHasBeenInvitedToTheGroup),
      findsOneWidget,
    );
  });

  for (final source in ['available', 'company_members']) {
    // AC:RL-bot-invite-as-user/6
    testWidgets(
      'бот на домене компании после отключения из /$source недоступен',
      (tester) async {
        addContacts([_cup]);
        await open(tester);
        expect(row(_cup), findsOneWidget);
        if (source == 'available') {
          available.clear();
        } else {
          directory.agents.remove(_cup);
        }
        await invite(tester, _cup);
        expect(botQueries, [_root, _root]);
        expect(room.invited, isEmpty);
        expect(row(_cup), findsNothing);
        await search(tester, _cup);
        expect(row(_cup), findsNothing);
      },
    );
  }

  testWidgets('при расхождении источников агент не становится человеком', (
    tester,
  ) async {
    available.add(_unlisted);
    directory.agents.remove(_unlisted);
    directory.members.add(_unlisted);
    addContacts([_unlisted]);
    await open(tester);
    expect(row(_unlisted), findsNothing);
    await search(tester, _unlisted);
    expect(row(_unlisted), findsNothing);
  });

  for (final level in [0, 100]) {
    // AC:RL-bot-invite-as-user/6
    testWidgets(
      'агент @cup без /descriptor, PL=$level: приглашение только с PL=0',
      (tester) async {
        final path =
            '/client/v3/rooms/${Uri.encodeComponent(room.id)}/state/m.room.power_levels';
        var reads = 0;
        fakeApi(client).api['GET']![path] = (_) {
          reads++;
          return {
            'users': {client.userID!: 100, _cup: level},
          };
        };
        await open(tester);
        await invite(tester, _cup);
        expect(botQueries, [_root, _root]);
        if (level == 0) {
          expect(reads, 2);
          expect(room.invited, [_cup]);
          expect(
            find.text(l10n(tester).contactHasBeenInvitedToTheGroup),
            findsOneWidget,
          );
        } else {
          expect(reads, 1);
          expect(room.invited, isEmpty);
          expect(find.text(l10n(tester).botInviteLevelBlocked), findsOneWidget);
        }
      },
    );
  }

  testWidgets(
    'приглашение в компанию скрывает уже состоящих и приглашённых федеративных участников без локального кэша',
    (tester) async {
      const federatedJoined = '@roman.b:synapse.liza.laba.prodamus.tech';
      const federatedInvited = '@pending:synapse.liza.laba.prodamus.tech';
      final company = _Group(client, _root, space: true);
      client.rooms.add(company);
      directory.members.add(federatedJoined);
      final encodedRoom = Uri.encodeComponent(_root);
      for (final roomPart in [encodedRoom, Uri.encodeComponent(encodedRoom)]) {
        final invitePath =
            '/client/v3/rooms/$roomPart/members?membership=invite';
        fakeApi(client).api['GET']![invitePath] = (_) => {
          'chunk': [
            {
              'type': 'm.room.member',
              'room_id': _root,
              'state_key': federatedInvited,
              'sender': client.userID!,
              'event_id': r'$inv1',
              'origin_server_ts': 1,
              'content': {'membership': 'invite'},
            },
          ],
        };
      }
      addContacts([federatedJoined, federatedInvited, _outside]);
      directory.entries = [
        FederatedUserEntry(userId: federatedJoined, displayName: 'Роман'),
        FederatedUserEntry(userId: federatedInvited, displayName: 'Ожидающий'),
        FederatedUserEntry(userId: _outside, displayName: 'Борис'),
      ];

      await open(tester, _root);
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 5));
      // Ни уже состоящий, ни ожидающий приглашение федеративный участник не предлагаются.
      expect(row(federatedJoined), findsNothing);
      expect(row(federatedInvited), findsNothing);
      expect(row(_outside), findsOneWidget);

      await search(tester, 'Роман');
      expect(row(federatedJoined), findsNothing);
      expect(row(federatedInvited), findsNothing);
      expect(row(_outside), findsOneWidget);
    },
  );
}

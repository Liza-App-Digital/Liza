// ignore_for_file: depend_on_referenced_packages

import 'dart:async';
import 'dart:convert';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:matrix/matrix.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/config/setting_keys.dart';
import 'package:liza/pages/chat_list/chat_list.dart';
import 'package:liza/pages/chat_list/chat_list_body.dart';
import 'package:liza/pages/chat_list/chat_list_filter_row.dart';
import 'package:liza/pages/chat_list/company_context_bar.dart';
import 'package:liza/pages/chat_list/dummy_chat_list_item.dart';
import 'package:liza/pages/stories/stories_bar.dart';
import 'package:liza/utils/chat_topology.dart';
import 'package:liza/utils/federated_user_search_service.dart';

import '../../utils/search_sections_stubs.dart';
import '../../utils/test_client.dart';

const _north = '!north:example.com';
const _south = '!south:example.com';
const _chat = '!team:example.com';
const _colleague = '@colleague:example.com';

class _Api extends FakeMatrixApi {
  final lastPage = Completer<http.Response>();
  var fail = false;

  @override
  Future<http.Response> mockIntercept(http.Request request) async {
    final url = request.url;
    if (!url.path.endsWith('/hierarchy')) return super.mockIntercept(request);
    if (fail) return http.Response('{"errcode":"M_FORBIDDEN"}', 403);
    if (url.pathSegments.contains(_north)) {
      return http.Response('{"rooms":[]}', 200);
    }
    if (url.queryParameters['from'] == 'next') return lastPage.future;
    return http.Response('{"rooms":[],"next_batch":"next"}', 200);
  }
}

class _Directory extends StubFederatedSearch {
  _Directory(super.client);

  final gate = Completer<void>();
  var fail = false;

  @override
  Future<String?> resolveCompanyForRoom(String roomId) async => roomId;

  @override
  Future<({Set<String> members, Set<String> agents})> fetchCompanyDirectory(
    String spaceId,
  ) async {
    if (fail) throw const CompanyScopeFetchException('offline');
    if (spaceId == _south) await gate.future;
    return (members: {_colleague}, agents: <String>{});
  }
}

class _Matrix extends SearchTestMatrixState {
  _Matrix(Client client, this.directory)
    : super(client, StubRoleService(client));

  final _Directory directory;
  @override
  FederatedUserSearchService get federatedUserSearchService => directory;
  @override
  SharedPreferences get store => AppSettings.store;
}

class _Controller extends ChatListController {
  _Controller(this.host, this.update) {
    activeFilter = ActiveFilter.allChats;
  }
  final BuildContext host;
  final StateSetter update;

  @override
  BuildContext get context => host;
  @override
  bool get mounted => host.mounted;
  @override
  String? activeChat;
  int closed = 0;
  @override
  void closeUnrelatedChat() {
    closed++;
    activeChat = null;
  }

  @override
  void setState(VoidCallback fn) => update(fn);
}

typedef _CompanyScenario =
    Future<void> Function(
      WidgetTester tester,
      _Controller controller,
      Client client,
      _Api api,
      _Directory directory,
      Future<void> Function() pumpResponses,
    );

void main() {
  void testCompanies(
    String description,
    _CompanyScenario verify, {
    bool includeHub = false,
    TestVariant<Object?> variant = const DefaultTestVariant(),
  }) {
    testWidgets(description, (tester) async {
      SharedPreferences.setMockInitialValues({
        AppSettings.showPresences.key: includeHub,
      });
      await AppSettings.init(loadWebConfigFile: false);
      final api = _Api();
      final client = (await tester.runAsync(() async {
        final client = await prepareTestClient(loggedIn: true, httpClient: api);
        client.backgroundSync = false;
        if (client.prevBatch == null) {
          await client.oneShotSync(timeout: Duration.zero);
        }
        if (includeHub) client.rooms.clear();
        return client;
      }))!;
      for (final id in [_north, _south]) {
        final space = Room(id: id, client: client, membership: Membership.join)
          ..partial = false;
        space.setState(
          StrippedStateEvent(
            type: EventTypes.RoomCreate,
            stateKey: '',
            senderId: client.userID!,
            content: {'type': 'm.space'},
          ),
        );
        if (id == _south) {
          space.setState(
            StrippedStateEvent(
              type: EventTypes.SpaceChild,
              stateKey: _chat,
              senderId: client.userID!,
              content: {
                'via': ['example.com'],
              },
            ),
          );
        }
        client.rooms.add(space);
      }
      final directory = _Directory(client);
      _Controller? controller;
      await tester.pumpWidget(
        wrapWithMatrix(
          _Matrix(client, directory),
          StatefulBuilder(
            builder: (context, update) {
              final c = controller ??= _Controller(context, update);
              if (!includeHub && c.activeSpaceId == null) {
                return const SizedBox.shrink();
              }
              return Scaffold(body: ChatListViewBody(c));
            },
          ),
        ),
      );
      final c = controller!;
      // HTTP-клиент SDK создан в runAsync. Передаём ему управление между
      // кадрами, не ожидая завершения анимации индикатора.
      Future<void> pumpResponses() async {
        for (var i = 0; i < 4; i++) {
          await tester.pump();
          await tester.runAsync(() => Future<void>.delayed(Duration.zero));
        }
        await tester.pump();
      }

      try {
        await verify(tester, c, client, api, directory, pumpResponses);
      } finally {
        c.clearActiveSpace();
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 2));
        await tester.runAsync(() => client.dispose(closeDatabase: true));
      }
    }, variant: variant);
  }

  testCompanies(
    'Сторис и фильтры только на главной, «Каналы» не скрывают чаты компаний',
    (tester, c, client, api, directory, pumpResponses) async {
      tester.view.physicalSize = const Size(340, 650);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      client.accountData[ownRoleAccountDataType] = BasicEvent(
        type: ownRoleAccountDataType,
        content: {'role': 'developer'},
      );
      client.rooms.add(
        Room(id: _chat, client: client, membership: Membership.join)
          ..partial = false,
      );
      directory.gate.complete();
      api.lastPage.complete(http.Response('{"rooms":[]}', 200));
      const dmId = '!colleague:example.com';
      client.rooms.add(
        Room(id: dmId, client: client, membership: Membership.join)
          ..partial = false,
      );
      client.accountData['m.direct'] = BasicEvent(
        type: 'm.direct',
        content: {
          _colleague: [dmId],
        },
      );
      c.clearActiveSpace();
      await pumpResponses();
      final dm = find.byKey(const Key('chat_list_item_$dmId'));
      expect(dm, findsOneWidget);
      expect(find.byType(StoriesBar), findsOneWidget);
      expect(find.byType(ChatListFilterRow), findsOneWidget);
      await tester.scrollUntilVisible(
        find.text('Каналы'),
        180,
        scrollable: find.descendant(
          of: find.byType(ChatListFilterRow),
          matching: find.byType(Scrollable),
        ),
      );
      await pumpResponses();
      await tester.tap(find.text('Каналы'));
      await pumpResponses();
      expect(c.activeFilter, ActiveFilter.channels);

      c.setActiveSpace(_north);
      await pumpResponses();
      expect(find.byType(CompanyContextBar), findsOneWidget);
      expect(dm, findsNothing);
      expect(find.byType(StoriesBar), findsNothing);
      expect(find.byType(ChatListFilterRow), findsNothing);
      expect(find.byKey(const Key('chat_list_item_$_chat')), findsNothing);

      c.setActiveSpace(_south);
      await pumpResponses();
      expect(c.activeFilter, ActiveFilter.allChats);
      expect(dm, findsNothing);
      expect(find.byType(StoriesBar), findsNothing);
      expect(find.byType(ChatListFilterRow), findsNothing);
      expect(find.byKey(const Key('chat_list_item_$_chat')), findsOneWidget);
      expect(find.text('Нет чатов'), findsNothing);

      // Даже запоздалый выбор фильтра из общего раздела не прячет рабочий чат.
      c.setActiveFilter(ActiveFilter.channels);
      await pumpResponses();
      expect(c.filteredRooms.map((room) => room.id), contains(_chat));
      expect(find.byKey(const Key('chat_list_item_$_chat')), findsOneWidget);
      expect(find.byType(ChatListFilterRow), findsNothing);

      c.clearActiveSpace();
      await pumpResponses();
      expect(dm, findsOneWidget);
      expect(find.byType(StoriesBar), findsOneWidget);
      expect(find.text('Все').hitTestable(), findsOneWidget);
    },
    includeHub: true,
    variant: TargetPlatformVariant(const {
      TargetPlatform.android,
      TargetPlatform.iOS,
      TargetPlatform.macOS,
      TargetPlatform.windows,
    }),
  );

  testCompanies(
    'Фильтр действует до смены раздела, поисковый запрос сохраняется',
    (tester, c, client, api, directory, pumpResponses) async {
      c.setActiveFilter(ActiveFilter.people);
      c.setActiveSpace(_north);
      await pumpResponses();
      expect(c.activeFilter, ActiveFilter.allChats);

      c.setActiveFilter(ActiveFilter.groups);
      c.setActiveSpace(_north);
      await pumpResponses();
      expect(c.activeFilter, ActiveFilter.groups);
      unawaited(c.reloadActiveSpaceScope());
      await pumpResponses();
      expect(c.activeFilter, ActiveFilter.groups);

      c.searchController.text = 'команда';
      c.onSearchEnter(c.searchController.text, globalSearch: false);
      c.setActiveSpace(_south);
      expect(c.activeFilter, ActiveFilter.allChats);
      expect(c.isSearchMode, isTrue);
      expect(c.searchController.text, 'команда');
      c.cancelSearch(unfocus: false);

      c.setActiveFilter(ActiveFilter.unread);
      c.clearActiveSpace();
      expect(c.activeFilter, ActiveFilter.allChats);
    },
  );

  testCompanies(
    'Пустой список только после загрузки состава и последней страницы компании',
    (tester, c, client, api, directory, pumpResponses) async {
      final empty = find.text('Нет чатов');
      final spinner = find.byType(CupertinoActivityIndicator);
      final chat = find.byKey(const ValueKey('public_space_child_$_chat'));
      final joined = Room(
        id: _chat,
        client: client,
        membership: Membership.join,
      )..partial = false;
      client.rooms.add(joined);
      c.activeChat = _chat;
      c.setActiveSpace(_south);
      await pumpResponses();
      expect(c.closed, 0);
      expect(find.byKey(const Key('chat_list_item_$_chat')), findsOneWidget);
      expect(spinner, findsNothing);
      expect(empty, findsNothing);

      client.rooms.remove(joined);
      c.setActiveSpace(_south);
      await pumpResponses();
      expect(empty, findsNothing);
      expect(tester.getSize(spinner), const Size.square(16));
      directory.gate.complete();
      await pumpResponses();
      expect(empty, findsNothing);
      expect(spinner, findsOneWidget);

      c.setActiveSpace(_north);
      await pumpResponses();
      expect(c.closed, 1);
      expect(empty, findsOneWidget);
      expect(tester.getSize(empty).height, lessThan(30));
      expect(find.byType(DummyChatListItem), findsNothing);
      api.lastPage.complete(
        http.Response(
          jsonEncode({
            'rooms': [
              {
                'room_id': _chat,
                'name': 'Team',
                'num_joined_members': 2,
                'join_rule': 'public',
                'guest_can_join': false,
                'world_readable': false,
                'children_state': [],
              },
            ],
          }),
          200,
        ),
      );
      await pumpResponses();
      expect(empty, findsOneWidget);
      expect(chat, findsNothing);

      api.fail = true;
      c.setActiveSpace(_south);
      await pumpResponses();
      expect(empty, findsNothing);
      expect(spinner, findsNothing);
      api.fail = false;
      await tester.tap(find.text('Повторить'));
      await pumpResponses();
      expect(chat, findsOneWidget);
      expect(spinner, findsNothing);
      expect(empty, findsNothing);

      directory.fail = true;
      c.setActiveSpace(_south);
      await pumpResponses();
      expect(chat, findsOneWidget);
      expect(c.activeSpaceScopeError, isTrue);
      expect(
        find.byKey(const ValueKey('company_search_scope_error')),
        findsNothing,
      );
      c.isSearchMode = true;
      c.searchController.text = 'Team';
      c.setState(() {});
      await pumpResponses();
      expect(
        find.byKey(const ValueKey('company_search_scope_error')),
        findsOneWidget,
      );
      directory.fail = false;
      await tester.tap(find.text('Повторить'));
      await pumpResponses();
      expect(c.activeSpaceScopeError, isFalse);
    },
  );
}

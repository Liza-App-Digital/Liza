// В компании приглашают только те, кому разрешено настройкой (по умолчанию —
// админы). С 22.12 (звонок с Надеждой) у остальных входов «Пригласить» и
// «Получить ссылку-приглашение» нет вовсе; правило 14.10 «кнопка видна всем,
// без права плашка» отменено. Плашка осталась у ссылок «в Лизу» и QR профиля и
// у экрана, открытого до смены прав. Право считается по корню компании, в том
// числе чужой; общий инстанс и комнаты вне компании — поведение прежнее.
//
// Входы проверяются на РЕАЛЬНЫХ виджетах: детали (ChatDetailsView), ⋮
// пространства (SpaceView), полоса компании (CompanyContextBar), QR экрана
// «Новый чат» и деталей лички, LizaShare.*.
//
// Red-proof: до правки 22.12 кейсы «входа нет» красные (пункты видны всем);
// убрать ensureCanInviteToLiza у QR → красные «QR…: участник».
//
// ledger:RL-space-invite-admin-only
// AC:RL-space-invite-admin-only/1 AC:RL-space-invite-admin-only/2
// AC:RL-space-invite-admin-only/3 AC:RL-space-invite-admin-only/4
// AC:RL-space-invite-admin-only/5 AC:RL-space-invite-admin-only/6
// AC:RL-space-invite-admin-only/11 AC:RL-space-invite-admin-only/12
// AC:RL-space-invite-admin-only/13
// guard.render:real-widget

import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:matrix/matrix.dart';
import 'package:pretty_qr_code/pretty_qr_code.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/config/setting_keys.dart';
import 'package:liza/pages/chat_details/chat_details.dart';
import 'package:liza/pages/chat_details/chat_details_view.dart';
import 'package:liza/pages/chat_members/chat_members.dart';
import 'package:liza/pages/chat_members/chat_members_view.dart';
import 'package:liza/pages/chat_list/chat_list.dart';
import 'package:liza/pages/chat_list/chat_list_header.dart';
import 'package:liza/pages/chat_list/company_context_bar.dart';
import 'package:liza/pages/chat_list/create_menu_sections.dart';
import 'package:liza/pages/new_private_chat/new_private_chat.dart';
import 'package:liza/pages/chat_list/chat_list_item.dart';
import 'package:liza/utils/composer_draft.dart';
import 'package:liza/pages/chat_list/space_view.dart';
import 'package:liza/pages/chat_list/unread_bubble.dart';
import 'package:liza/utils/chat_topology.dart';
import 'package:liza/utils/company_invite_gate.dart';
import 'package:liza/utils/knock_requests.dart';
import 'package:liza/utils/liza_share.dart';
import 'package:liza/utils/single_space_service.dart';
import 'package:liza/widgets/chat_settings_popup_menu.dart';
import 'package:liza/widgets/company_actions_menu.dart';
import 'package:liza/widgets/matrix.dart' as liza_matrix;

import 'test_client.dart';

const _notAllowed = 'У вас недостаточно прав для приглашения пользователей';

class _FakeSingleSpaceService extends SingleSpaceService {
  _FakeSingleSpaceService(super.client, {required this.company, this.mainId});

  final bool company;
  final String? mainId;

  @override
  Future<({bool exists, String? roomId})> fetch() async =>
      (exists: mainId != null, roomId: mainId);

  @override
  bool get isCompanyInstance => company;

  @override
  String? get mainRootSpaceId => mainId;
}

class _TestMatrixState extends liza_matrix.MatrixState {
  _TestMatrixState(this._client, this._spaces, this._store);

  final Client _client;
  final SingleSpaceService _spaces;
  final SharedPreferences _store;

  @override
  Client get client => _client;

  @override
  SingleSpaceService get singleSpaceService => _spaces;

  @override
  SharedPreferences get store => _store;

  @override
  liza_matrix.Matrix get widget =>
      liza_matrix.Matrix(clients: [_client], store: _store);
}

class _Header extends ChatListController {
  _Header(this._space);
  final Room? _space;
  @override
  Room? get activeSpaceRoom => _space;
}

class _Members extends ChatMembersController {
  _Members(this._id);
  final String _id;
  @override
  ChatMembersPage get widget => ChatMembersPage(roomId: _id);
}

class _Details extends ChatDetailsController {
  _Details(this._id);
  final String _id;
  @override
  ChatDetails get widget => ChatDetails(roomId: _id);
}

class _ChatListActions extends ChatListController {
  _ChatListActions(this._context);
  final BuildContext _context;
  @override
  BuildContext get context => _context;
  @override
  bool get mounted => _context.mounted;
}

class _CompanyChat extends Room {
  _CompanyChat({required super.id, required super.client})
    : super(membership: Membership.join);
  final receipts = <String>[];
  @override
  PushRuleState get pushRuleState => PushRuleState.mentionsOnly;

  @override
  Future<void> setReadMarker(
    String? eventId, {
    String? mRead,
    bool? public,
  }) async {
    receipts.add(eventId!);
    // Подтверждение сервера пришло, а обновление sync ещё нет.
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Client client;
  late FakeMatrixApi api;
  late SharedPreferences store;
  var ts = 1000;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    api = FakeMatrixApi();
    client = await prepareTestClient(loggedIn: true, httpClient: api);
    client.backgroundSync = false;
    store = await SharedPreferences.getInstance();
  });

  tearDown(() async {
    await client.dispose(closeDatabase: true);
  });

  String userDomain() => client.userID!.domain!;

  void state(
    Room room,
    String type,
    Map<String, Object?> content, [
    String stateKey = '',
  ]) {
    room.setState(
      Event(
        eventId: '\$${ts++}',
        senderId: '@creator:example.invalid',
        originServerTs: DateTime.fromMillisecondsSinceEpoch(ts),
        type: type,
        content: content,
        room: room,
        stateKey: stateKey,
      ),
    );
  }

  /// Пространство, в котором пользователь состоит с уровнем [ownLevel] при
  /// пороге [invite].
  Room addSpace(
    String id, {
    required int ownLevel,
    int? invite,
    List<String> children = const [],
  }) {
    final room = Room(id: id, client: client, membership: Membership.join);
    state(room, EventTypes.RoomCreate, {'type': 'm.space'});
    state(room, EventTypes.RoomName, {'name': 'Компания'});
    state(room, EventTypes.RoomPowerLevels, {
      'users': {client.userID!: ownLevel},
      'users_default': 0,
      if (invite != null) 'invite': invite,
    });
    for (final c in children) {
      state(room, EventTypes.SpaceChild, {
        'via': [userDomain()],
      }, c);
    }
    client.rooms.add(room);
    return room;
  }

  group('умолчание при создании — AC:RL-space-invite-admin-only/1', () {
    test('компания: events_default 100, invite 99', () {
      expect(spacePowerLevelOverride(companyInstance: true), {
        'events_default': 100,
        'invite': adminPowerLevel,
      });
      expect(adminPowerLevel, 99);
    });

    test('общий инстанс: invite не задаётся (preset), events_default 100', () {
      expect(spacePowerLevelOverride(companyInstance: false), {
        'events_default': 100,
      });
    });

    test('модель владельца: нормализация не трогает invite 99, админ вправе '
        'выставить «только админы»', () {
      final normalized = normalizeOwnerModelThresholds({
        ...spacePowerLevelOverride(companyInstance: true),
        'users': {'@o:x': 100},
      });
      expect(normalized['invite'], 99);
      expect(normalized['events_default'], 99);
      for (final own in [adminPowerLevel, ownerPowerLevel]) {
        expect(
          permissionThresholdMaxLevel(key: 'invite', ownPowerLevel: own),
          99,
        );
      }
    });
  });

  test('скилл /liza-company создаёт главное пространство с тем же '
      'override (AC:RL-space-invite-admin-only/1)', () {
    final skill = File(
      '../../.claude/skills/liza-company/SKILL.md',
    ).readAsStringSync();
    final body = skill
        .split('\n')
        .firstWhere((l) => l.contains("'creation_content':{'type':'m.space'}"));
    expect(
      body,
      contains(
        "'power_level_content_override':{'events_default':100,'invite':99}",
      ),
    );
  });

  group('таблица гейта', () {
    test('плашка только в пространстве компании без права', () {
      expect(companyInviteBlocked(companySpace: true, canInvite: false), true);
      expect(companyInviteBlocked(companySpace: true, canInvite: true), false);
      expect(
        companyInviteBlocked(companySpace: false, canInvite: false),
        false,
      );
      expect(companyInviteBlocked(companySpace: false, canInvite: true), false);
    });

    test('класс — по домену КОРНЯ: подпространство с чужого домена внутри '
        'своей компании — компания; корень на чужом домене — нет', () {
      final root = '!root:${userDomain()}';
      const foreignSub = '!sub:other.invalid';
      addSpace(root, ownLevel: 0, invite: 99, children: [foreignSub]);
      final sub = addSpace(foreignSub, ownLevel: 0, invite: 99);
      final foreignRoot = addSpace('!f:other.invalid', ownLevel: 0);

      expect(companyRootOf(sub).id, root);
      expect(isOwnCompanySpace(sub, companyInstance: true), isTrue);
      expect(isOwnCompanySpace(sub, companyInstance: false), isFalse);
      expect(isOwnCompanySpace(foreignRoot, companyInstance: true), isFalse);
    });

    test('цикл m.space.child не зацикливает поиск корня', () {
      final a = '!a:${userDomain()}';
      final b = '!b:${userDomain()}';
      addSpace(a, ownLevel: 0, children: [b]);
      final rb = addSpace(b, ownLevel: 0, children: [a]);
      expect(companyRootOf(rb).id, anyOf(a, b));
    });
  });

  group('заявки — AC:RL-space-invite-admin-only/6', () {
    test('порог max(50, invite)', () {
      expect(knockReviewThreshold(null), 50);
      expect(knockReviewThreshold(0), 50);
      expect(knockReviewThreshold(50), 50);
      expect(knockReviewThreshold(99), 99);
    });

    test('модератор при invite 99 заявок не видит, админ видит; при invite 0 '
        'модератор видит', () {
      final d = userDomain();
      expect(
        canReviewKnockRequests(addSpace('!m99:$d', ownLevel: 50, invite: 99)),
        isFalse,
      );
      expect(
        canReviewKnockRequests(addSpace('!a99:$d', ownLevel: 99, invite: 99)),
        isTrue,
      );
      expect(
        canReviewKnockRequests(addSpace('!m0:$d', ownLevel: 50, invite: 0)),
        isTrue,
      );
      expect(
        canReviewKnockRequests(addSpace('!u0:$d', ownLevel: 0, invite: 0)),
        isFalse,
      );
    });
  });

  test('SingleSpaceService читает поле company; нет поля → false '
      '(AC:RL-space-invite-admin-only/4)', () async {
    for (final (body, expected) in [
      ('{"exists":true,"room_id":"!r:x","company":true}', true),
      ('{"exists":true,"room_id":"!r:x","company":false}', false),
      ('{"exists":true,"room_id":"!r:x"}', false),
    ]) {
      final service = SingleSpaceService(client);
      await http.runWithClient(
        service.fetch,
        () => MockClient((req) async {
          expect(req.url.path, '/_synapse/client/single_space/v1/root');
          return http.Response(body, 200);
        }),
      );
      expect(service.isCompanyInstance, expected, reason: body);
    }
  });

  // ── входы ──────────────────────────────────────────────────────────────

  Widget app(Widget home, {required bool company, String? mainId}) {
    final router = GoRouter(
      routes: [
        GoRoute(path: '/', builder: (context, state) => home),
        GoRoute(
          path: '/rooms/:roomId/invite',
          builder: (context, state) => const Scaffold(body: Text('INVITE')),
        ),
        GoRoute(
          path: '/rooms/:roomId',
          builder: (context, state) => const Scaffold(body: Text('ROOM')),
        ),
      ],
    );
    return Provider<liza_matrix.MatrixState>.value(
      value: _TestMatrixState(
        client,
        _FakeSingleSpaceService(client, company: company, mainId: mainId),
        store,
      ),
      child: MaterialApp.router(
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        locale: const Locale('ru'),
        routerConfig: router,
      ),
    );
  }

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 8; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  // Три роли × два входа в Лизу. Компания-участник — плашка, приглашение не
  // создаётся (нет диалога загрузки createUserInvite); админ и общий
  // инстанс — обычный поток (диалог загрузки).
  const roles = <(String, bool, int, bool)>[
    // (кейс, company, ownLevel, ожидается плашка)
    ('компания, участник PL0', true, 0, true),
    ('компания, модератор PL50', true, 50, true),
    ('компания, админ PL99', true, 99, false),
    ('общий инстанс, участник PL0', false, 0, false),
  ];

  for (final entry in <(String, Future<void> Function(BuildContext))>[
    ('«Пригласить людей»', LizaShare.shareInvitePeople),
    ('ссылка в Лизу', LizaShare.shareInviteLink),
  ]) {
    for (final (label, company, own, blocked) in roles) {
      testWidgets(
        '${entry.$1}: $label → ${blocked ? 'плашка' : 'поток'} '
        '(AC:RL-space-invite-admin-only/${blocked ? 2 : (company ? 3 : 4)})',
        (tester) async {
          final mainId = '!main:${userDomain()}';
          addSpace(mainId, ownLevel: own, invite: 99);
          await tester.pumpWidget(
            app(
              Builder(
                builder: (context) => Scaffold(
                  body: TextButton(
                    onPressed: () => entry.$2(context),
                    child: const Text('GO'),
                  ),
                ),
              ),
              company: company,
              mainId: mainId,
            ),
          );
          await settle(tester);
          await tester.tap(find.text('GO'));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 300));

          expect(
            find.text(_notAllowed),
            blocked ? findsOneWidget : findsNothing,
          );
          expect(
            find.byType(Dialog),
            blocked ? findsNothing : findsWidgets,
            reason: 'диалог загрузки = вызван createUserInvite',
          );
          await tester.pumpWidget(const SizedBox.shrink());
          await settle(tester);
        },
      );
    }
  }

  // ledger:RL-chat-refinements AC:RL-chat-refinements/16
  testWidgets('В компании та же строка, что во всех чатах, без соседней группы', (
    tester,
  ) async {
    const ownerId = '@ira:example.invalid';
    final id = '!company:${userDomain()}';
    await AppSettings.init(loadWebConfigFile: false);
    final child = _CompanyChat(id: '!mychat:${userDomain()}', client: client);
    final actions = <bool>[];
    final other = Room(
      id: '!other:${userDomain()}',
      client: client,
      membership: Membership.join,
    );
    addSpace(id, ownLevel: 0, children: [child.id]);
    client.rooms.addAll([child, other]);
    state(child, EventTypes.RoomName, {'name': 'Команда'});
    state(other, EventTypes.RoomName, {'name': 'Чужая группа'});
    state(child, EventTypes.RoomMember, {
      'membership': 'join',
      'displayname': 'Ира',
    }, ownerId);
    child.lastEvent = Event(
      eventId: r'$msg',
      type: EventTypes.Message,
      senderId: ownerId,
      originServerTs: DateTime(2026, 12, 14),
      content: const {'body': 'Отчёт готов', 'msgtype': 'm.text'},
      room: child,
    );
    // В чате со звуком только для упоминаний счётчик равен их числу.
    child.notificationCount = 2;
    child.highlightCount = 2;
    api.api['GET']!['/client/v1/rooms/${Uri.encodeComponent(id)}/hierarchy?suggested_only=false&max_depth=2'] =
        (_) => {'rooms': []};
    await tester.pumpWidget(
      app(
        Row(
          children: [
            Expanded(
              child: Scaffold(body: ChatListItem(child, onTap: () {})),
            ),
            Expanded(
              child: SpaceView(
                spaceId: id,
                onBack: () {},
                onChatTab: (_) {},
                onChatContext: (room, ctx, manage) {
                  actions.add(manage != null);
                  _ChatListActions(
                    ctx,
                  ).chatContextAction(room, ctx, null, manage);
                },
                activeChat: null,
              ),
            ),
          ],
        ),
        company: true,
        mainId: id,
      ),
    );
    await settle(tester);
    final rows = find.byType(ChatListItem);
    expect(rows, findsNWidgets(2));
    expect(find.text('Чужая группа'), findsNothing);
    expect(find.textContaining('Отчёт готов'), findsNWidgets(2));
    expect(
      find.descendant(of: rows, matching: find.byType(UnreadBubble)),
      findsNWidgets(2),
    );
    expect(find.text('2'), findsNWidgets(2));
    expect(find.byIcon(Icons.notifications_off_outlined), findsNWidgets(2));
    final draft = RoomComposerDraft.forRoom(store, child);
    await draft.save(child, 'Обсудим\nзавтра');
    await tester.pumpAndSettle();
    expect(
      find.text('Черновик  Обсудим завтра', findRichText: true),
      findsNWidgets(2),
    );
    expect(find.text('2'), findsNWidgets(2));
    expect(find.textContaining('Отчёт готов'), findsNothing);
    await draft.save(child, '');
    await tester.pumpAndSettle();
    expect(find.textContaining('Отчёт готов'), findsNWidgets(2));
    // AC:RL-chat-refinements/12 AC:RL-chat-refinements/14
    await tester.longPress(rows.last);
    await tester.pumpAndSettle();
    expect(find.text('Отметить как прочитанное'), findsOneWidget);
    expect(find.text('Управление чатом в компании'), findsNothing);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(child.receipts, isEmpty);
    await tester.tap(
      rows.last,
      kind: PointerDeviceKind.mouse,
      buttons: kSecondaryButton,
    );
    await tester.pumpAndSettle();
    expect(actions, [false, false]);
    await tester.tap(find.text('Отметить как прочитанное'));
    await settle(tester);
    expect(child.receipts, [r'$msg']);
    expect(find.text('2'), findsNothing);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(minutes: 1));
  });

  // Реальный SpaceView: ⋮ → «Пригласить».
  const spaceRoles = <(String, bool, int, bool, String)>[
    // (кейс, company, ownLevel, пункт виден, результат тапа)
    ('компания, участник PL0', true, 0, false, ''),
    ('компания, модератор PL50', true, 50, false, ''),
    ('компания, админ PL99', true, 99, true, 'INVITE'),
    ('общий инстанс, участник PL0', false, 0, false, ''),
    ('общий инстанс, модератор PL50', false, 50, true, 'INVITE'),
  ];
  for (final (label, company, own, visible, outcome) in spaceRoles) {
    testWidgets('⋮ пространства: $label', (tester) async {
      // Ширина PopupMenu ограничена, а тестовый шрифт Ahem шире реального —
      // переполнение строк меню к гейту отношения не имеет.
      final onError = FlutterError.onError;
      FlutterError.onError = (details) {
        if (details.exceptionAsString().contains('RenderFlex overflowed')) {
          return;
        }
        onError?.call(details);
      };
      addTearDown(() => FlutterError.onError = onError);
      final spaceId = '!space:${userDomain()}';
      addSpace(spaceId, ownLevel: own, invite: company ? 99 : 0);
      // Иначе ошибка /hierarchy встанет снэкбаром в очередь перед плашкой.
      api.api['GET']!['/client/v1/rooms/${Uri.encodeComponent(spaceId)}'
          '/hierarchy?suggested_only=false&max_depth=2'] = (_) => {
        'rooms': [],
      };
      await tester.pumpWidget(
        app(
          SpaceView(
            spaceId: spaceId,
            onBack: () {},
            onChatTab: (_) {},
            activeChat: null,
          ),
          company: company,
          mainId: spaceId,
        ),
      );
      await settle(tester);
      await tester.tap(find.byType(PopupMenuButton<SpaceActions>));
      await settle(tester);
      final item = find.text('Пригласить в компанию');
      expect(item, visible ? findsOneWidget : findsNothing);
      if (visible) {
        await tester.tap(item);
        await settle(tester);
        expect(find.text(outcome), findsOneWidget);
      }
      await tester.pumpWidget(const SizedBox.shrink());
      await settle(tester);
    });
  }

  // Детали пространства: оба входа идут через тот же гейт, что проверен выше.
  testWidgets('ensureCanInviteToSpace: компания без права — плашка и false; '
      'с правом / не компания — true без плашки', (tester) async {
    final d = userDomain();
    final member = addSpace('!cm:$d', ownLevel: 0, invite: 99);
    final admin = addSpace('!ca:$d', ownLevel: 99, invite: 99);
    late BuildContext ctx;
    await tester.pumpWidget(
      app(
        Builder(
          builder: (context) {
            ctx = context;
            return const Scaffold(body: SizedBox());
          },
        ),
        company: true,
        mainId: '!cm:$d',
      ),
    );
    await settle(tester);
    expect(ensureCanInviteToSpace(ctx, admin), isTrue);
    await tester.pump();
    expect(find.text(_notAllowed), findsNothing);
    expect(ensureCanInviteToSpace(ctx, member), isFalse);
    await tester.pump();
    expect(find.text(_notAllowed), findsOneWidget);
  });

  // ── детали: ссылка и «Пригласить контакт» ──────────────────────────────

  /// Группа/канал [id], пользователь в ней модератор: порога комнаты хватает,
  /// решает только право компании.
  Room addChat(String id, {bool channel = false, int own = 50}) {
    final room = Room(id: id, client: client, membership: Membership.join);
    state(room, EventTypes.RoomCreate, {
      if (channel) 'com.liza.chat.type': channelChatType,
    });
    state(room, EventTypes.RoomName, {'name': 'Рабочий'});
    state(room, EventTypes.RoomPowerLevels, {
      'users': {client.userID!: own},
      'users_default': 0,
      'invite': 50,
    });
    client.rooms.add(room);
    return room;
  }

  Future<void> pumpDetails(
    WidgetTester tester,
    Room room, {
    required bool company,
    String? mainId,
  }) async {
    tester.view.physicalSize = const Size(900, 3000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      app(
        ChatDetailsView(_Details(room.id), capsulesLoader: (_) async => null),
        company: company,
        mainId: mainId,
      ),
    );
    await settle(tester);
    expect(
      find.byType(
        room.isSpace ? CompanyActionsPopupMenu : ChatSettingsPopupMenu,
      ),
      findsOneWidget,
    );
  }

  const linkText = 'Получить ссылку-приглашение';
  const contactText = 'Пригласить контакт';

  // (кейс, домен корня, company, порог invite компании, уровень в компании,
  //  ссылка видна)
  final rights = <(String, String?, bool, int?, int, bool)>[
    ('участник, приглашают админы', null, true, 99, 0, false),
    ('модератор, приглашают админы', null, true, 99, 50, false),
    ('админ, приглашают админы', null, true, 99, 99, true),
    ('участник, приглашают модераторы', null, true, 50, 0, false),
    ('модератор, приглашают модераторы', null, true, 50, 50, true),
    ('участник, приглашают все', null, true, 0, 0, true),
    ('участник, порог не задан', null, true, null, 0, true),
    ('гость чужой компании', 'other.invalid', true, 99, 0, false),
    ('гость с общего сервера', 'other.invalid', false, 99, 0, false),
    ('общий сервер, участник', null, false, 99, 0, true),
    ('место на user.liza.ru', 'user.liza.ru', true, 99, 0, true),
    ('место на bots.liza.ru', 'bots.liza.ru', true, 99, 0, true),
  ];
  for (final place in ['группа', 'канал', 'подпространство', 'компания']) {
    for (final (label, domain, company, invite, own, visible) in rights) {
      testWidgets('детали, $place: $label → ${visible ? 'ссылка есть' : 'нет'} '
          '(AC:RL-space-invite-admin-only/11)', (tester) async {
        final d = domain ?? userDomain();
        final rootId = '!root:$d';
        const childId = '!child:third.invalid';
        final root = addSpace(
          rootId,
          ownLevel: own,
          invite: invite,
          children: [if (place != 'компания') childId],
        );
        final room = switch (place) {
          'группа' => addChat(childId),
          'канал' => addChat(childId, channel: true),
          'подпространство' => addSpace(childId, ownLevel: 50, invite: 50),
          _ => root,
        };
        await pumpDetails(tester, room, company: company, mainId: rootId);
        // Порог самого места действует как раньше: в компании он же и есть
        // порог корня (без поля ссылке нужен 50, приглашению — 0).
        final isRoot = place == 'компания';
        final isChat = place == 'группа' || place == 'канал';
        expect(
          find.text(linkText),
          visible && (!isRoot || own >= (invite ?? 50))
              ? findsOneWidget
              : findsNothing,
        );
        // «Пригласить контакт» в чате — прежнее правило самого чата.
        expect(
          find.text(contactText),
          isChat || (visible && (!isRoot || own >= (invite ?? 0)))
              ? findsOneWidget
              : findsNothing,
        );
      });
    }
  }

  testWidgets('детали: группа вне компании и группа, корень которой клиенту '
      'не виден, — правило самой группы', (tester) async {
    final d = userDomain();
    addSpace('!main:$d', ownLevel: 0, invite: 99);
    final outside = addChat('!outside:$d');
    await pumpDetails(tester, outside, company: true, mainId: '!main:$d');
    expect(find.text(linkText), findsOneWidget);
    final member = addChat('!member:$d', own: 0);
    await pumpDetails(tester, member, company: true, mainId: '!main:$d');
    expect(find.text(linkText), findsNothing);
    expect(find.text(contactText), findsNothing);
  });

  for (final (label, own, visible) in const [
    ('без права компании', 0, false),
    ('с правом компании', 99, true),
  ]) {
    testWidgets('участники подпространства, $label: иконка приглашения '
        '${visible ? 'есть' : 'скрыта'} (AC:RL-space-invite-admin-only/11)', (
      tester,
    ) async {
      final id = '!root:${userDomain()}';
      addSpace(id, ownLevel: own, invite: 99, children: ['!sub:x.y']);
      final sub = addSpace('!sub:x.y', ownLevel: 50, invite: 50);
      await tester.pumpWidget(
        app(
          ChatMembersView(_Members(sub.id)..error = Exception('x')),
          company: true,
          mainId: id,
        ),
      );
      await settle(tester);
      expect(
        find.byIcon(Icons.person_add_outlined),
        visible ? findsOneWidget : findsNothing,
      );
    });
  }

  testWidgets('чат mini App в компании: ссылка по правилу самого чата, право '
      'компании не нужно (AC:RL-space-invite-admin-only/11)', (tester) async {
    final id = '!root:${userDomain()}';
    addSpace(id, ownLevel: 0, invite: 99, children: ['!app:x.y']);
    final launcher = addChat('!app:x.y');
    await pumpDetails(tester, launcher, company: true, mainId: id);
    expect(find.text(linkText), findsNothing);
    state(launcher, 'com.liza.miniapp.config', {
      'app_url': 'https://app.example.invalid',
    });
    await pumpDetails(tester, launcher, company: true, mainId: id);
    expect(find.text(linkText), findsOneWidget);
  });

  testWidgets('экран открыт до смены прав: тап по ссылке — плашка, диалога '
      'нет (AC:RL-space-invite-admin-only/11)', (tester) async {
    final id = '!root:${userDomain()}';
    final root = addSpace(id, ownLevel: 99, invite: 99, children: ['!g:x.y']);
    final group = addChat('!g:x.y');
    await pumpDetails(tester, group, company: true, mainId: id);
    state(root, EventTypes.RoomPowerLevels, {
      'users': {client.userID!: 0},
      'invite': 99,
    });
    await tester.tap(find.text(linkText));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text(_notAllowed), findsOneWidget);
    expect(find.byType(Dialog), findsNothing);
    await settle(tester);
  });

  // ── полоса компании и «+» ──────────────────────────────────────────────

  for (final (label, own, visible) in [
    ('участник', 0, false),
    ('модератор', 50, false),
    ('админ', 99, true),
  ]) {
    for (final inSubspace in [false, true]) {
      testWidgets('полоса компании, $label, подпространство: $inSubspace → '
          '${visible ? 'есть' : 'нет'} «Пригласить» '
          '(AC:RL-space-invite-admin-only/12)', (tester) async {
        final d = userDomain();
        final root = addSpace(
          '!root:$d',
          ownLevel: own,
          invite: 99,
          children: ['!sub:$d'],
        );
        // В подпространстве пользователь — создатель: решает право компании.
        final sub = addSpace('!sub:$d', ownLevel: 100, invite: 50);
        await tester.pumpWidget(
          app(
            Scaffold(
              body: CompanyContextBar(
                space: inSubspace ? sub : root,
                showBackButton: false,
                onBack: () {},
                onAction: (_) {},
              ),
            ),
            company: true,
            mainId: root.id,
          ),
        );
        await settle(tester);
        await tester.tap(find.byType(PopupMenuButton<SpaceActions>));
        await settle(tester);
        expect(find.byType(PopupMenuItem<SpaceActions>), findsWidgets);
        expect(
          find.text('Пригласить в компанию'),
          visible ? findsOneWidget : findsNothing,
        );
      });
    }
  }

  for (final (label, active, own, visible) in [
    ('участник, компания выбрана', true, 0, false),
    ('админ, компания выбрана', true, 99, true),
    ('участник, компания не выбрана', false, 0, true),
  ]) {
    testWidgets('«+» в шапке: $label → ${visible ? 'есть' : 'нет'} приглашения '
        '(AC:RL-space-invite-admin-only/12)', (tester) async {
      await AppSettings.init(loadWebConfigFile: false);
      final root = addSpace('!root:${userDomain()}', ownLevel: own, invite: 99);
      final controller = _Header(active ? root : null);
      addTearDown(controller.searchController.dispose);
      addTearDown(controller.searchFocusNode.dispose);
      await tester.pumpWidget(
        app(
          Scaffold(
            body: CustomScrollView(
              slivers: [ChatListHeader(controller: controller)],
            ),
          ),
          company: true,
          mainId: root.id,
        ),
      );
      await settle(tester);
      final finder = find.byType(PopupMenuButton<CreateMenuAction>);
      final items = tester
          .widget<PopupMenuButton<CreateMenuAction>>(finder)
          .itemBuilder(tester.element(finder))
          .whereType<PopupMenuItem<CreateMenuAction>>()
          .map((item) => item.value);
      expect(items, contains(CreateMenuAction.group));
      expect(items.contains(CreateMenuAction.invite), visible);
    });
  }

  // ── QR профиля ─────────────────────────────────────────────────────────

  for (final (label, company, own, blocked) in roles) {
    testWidgets('QR «Новый чат»: $label → ${blocked ? 'плашка' : 'поток'} '
        '(AC:RL-space-invite-admin-only/13)', (tester) async {
      final mainId = '!main:${userDomain()}';
      addSpace(mainId, ownLevel: own, invite: 99);
      tester.view.physicalSize = const Size(900, 1600);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        app(const NewPrivateChat(), company: company, mainId: mainId),
      );
      await settle(tester);
      await tester.tap(find.byType(PrettyQrView));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text(_notAllowed), blocked ? findsOneWidget : findsNothing);
      expect(find.byType(Dialog), blocked ? findsNothing : findsWidgets);
      await tester.pumpWidget(const SizedBox.shrink());
      await settle(tester);
    });

    testWidgets('QR в деталях лички: $label → '
        '${blocked ? 'плашка' : 'поток'} '
        '(AC:RL-space-invite-admin-only/13)', (tester) async {
      final mainId = '!main:${userDomain()}';
      addSpace(mainId, ownLevel: own, invite: 99);
      final dm = addChat('!dm:${userDomain()}');
      client.accountData['m.direct'] = BasicEvent(
        type: 'm.direct',
        content: {
          '@ira:example.invalid': [dm.id],
        },
      );
      expect(dm.isDirectChat, isTrue);
      await tester.pumpWidget(
        app(
          ChatDetailsView(_Details(dm.id), capsulesLoader: (_) async => null),
          company: company,
          mainId: mainId,
        ),
      );
      await settle(tester);
      await tester.tap(find.byIcon(Icons.qr_code_rounded));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text(_notAllowed), blocked ? findsOneWidget : findsNothing);
      expect(find.byType(Dialog), blocked ? findsNothing : findsWidgets);
      await tester.pumpWidget(const SizedBox.shrink());
      await settle(tester);
    });
  }

  test(
    'поиск людей не зависит от права приглашать — рядовой участник '
    'компании видит раздел «Люди» (source, AC:RL-space-invite-admin-only/5)',
    () {
      final src = File(
        'lib/pages/chat_list/chat_list_body.dart',
      ).readAsStringSync();
      expect(src, isNot(contains('canBrowseUserDirectory')));
      expect(src, isNot(contains('.canInvite')));
      expect(src, contains('SearchUsersHorizontalList('));
    },
  );
}

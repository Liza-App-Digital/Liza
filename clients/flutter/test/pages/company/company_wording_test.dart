// Экраны настроек компании говорят «компания», а не «чат»/«группа» (звонок с
// Надеждой 22.12). Реальные экраны: детали, «Доступность и видимость», права,
// оба диалога уровня, меню ⋮, диалог описания. ∀ {своя компания, её
// подпространство, компания другого сервера глазами гостя}; у группы и канала
// тексты прежние.
//
// ledger:RL-company-settings-wording
// AC:RL-company-settings-wording/1 AC:RL-company-settings-wording/2
// AC:RL-company-settings-wording/3 AC:RL-company-settings-wording/4
// guard.render:real-widget

// ignore_for_file: depend_on_referenced_packages

import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:matrix/matrix.dart' hide Visibility;
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/config/setting_keys.dart';
import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat_access_settings/chat_access_settings_controller.dart';
import 'package:liza/pages/chat_access_settings/chat_access_settings_page.dart';
import 'package:liza/pages/chat_details/chat_capsules_section.dart';
import 'package:liza/pages/chat_details/chat_details.dart';
import 'package:liza/pages/chat_details/chat_details_view.dart';
import 'package:liza/pages/chat_details/invite_link_dialog.dart';
import 'package:liza/pages/chat_permissions_settings/chat_permissions_settings.dart';
import 'package:liza/pages/chat_permissions_settings/chat_permissions_settings_view.dart';
import 'package:liza/utils/auth_proxy_service.dart';
import 'package:liza/utils/chat_topology.dart';
import 'package:liza/utils/single_space_service.dart';
import 'package:liza/widgets/chat_settings_popup_menu.dart';
import 'package:liza/widgets/matrix.dart' as liza_matrix;
import 'package:liza/widgets/permission_slider_dialog.dart';

import '../../utils/test_client.dart';

Future<ChatCapsules?> _noCapsules(Room _) async => null;

class _Spaces extends SingleSpaceService {
  _Spaces(super.client, this.mainId);
  final String? mainId;
  @override
  bool get isCompanyInstance => true;
  @override
  String? get mainRootSpaceId => mainId;
}

class _MatrixState extends liza_matrix.MatrixState {
  _MatrixState(this._client, this._spaces, this._store);
  final Client _client;
  final SingleSpaceService _spaces;
  final SharedPreferences _store;
  @override
  Client get client => _client;
  @override
  SingleSpaceService get singleSpaceService => _spaces;
  @override
  SharedPreferences get store => _store;
}

class _Access extends ChatAccessSettingsController {
  _Access(this._room);
  final Room _room;
  @override
  Room get room => _room;
  @override
  // ignore: must_call_super
  void initState() {}
}

class _Permissions extends ChatPermissionsSettingsController {
  _Permissions(this._id);
  final String _id;
  @override
  String? get roomId => _id;
  @override
  Stream get onChanged => const Stream.empty();
}

class _Details extends ChatDetailsController {
  _Details(this._id);
  final String _id;
  late BuildContext testContext;
  @override
  ChatDetails get widget => ChatDetails(roomId: _id);
  @override
  BuildContext get context => testContext;
}

/// Слова про чат. Исключения — строки про настоящие чаты внутри компании.
final _ruChat = RegExp(r'(^|[^а-яё])(чат|групп)[а-яё]*', caseSensitive: false);
const _realChats = {
  'Добавлять и убирать чаты',
  'Создание чатов',
  'Создание каналов',
};

/// Весь видимый текст: Text, RichText и подсказки кнопок.
Set<String> _texts(WidgetTester tester) => {
  for (final w in tester.allWidgets)
    if (w is Text)
      w.data ?? w.textSpan!.toPlainText()
    else if (w is RichText)
      w.text.toPlainText()
    else if (w is Tooltip && w.message != null)
      w.message!,
};

enum _Kind { company, subspace, foreignCompany, group, channel }

const _spaces = [_Kind.company, _Kind.subspace, _Kind.foreignCompany];

void main() {
  late Client client;
  late SharedPreferences store;
  var ts = 1000;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await AppSettings.init(loadWebConfigFile: false);
    store = await SharedPreferences.getInstance();
    client = await prepareTestClient(loggedIn: true);
    client.backgroundSync = false;
  });
  tearDown(() => client.dispose(closeDatabase: true));

  void state(
    Room room,
    String type,
    Map<String, Object?> content, [
    String key = '',
  ]) => room.setState(
    Event(
      eventId: '\$${ts++}',
      senderId: client.userID!,
      originServerTs: DateTime.fromMillisecondsSinceEpoch(ts),
      type: type,
      content: content,
      room: room,
      stateKey: key,
    ),
  );

  String domain() => client.userID!.domain!;

  Room addRoom(
    String id, {
    bool space = false,
    bool channel = false,
    int own = 100,
    List<String> children = const [],
    String topic = 'О нас',
  }) {
    final room = Room(id: id, client: client, membership: Membership.join);
    state(room, EventTypes.RoomCreate, {
      if (space) 'type': 'm.space',
      if (channel) 'com.liza.chat.type': channelChatType,
    });
    state(room, EventTypes.RoomName, {'name': 'Ромашка'});
    state(room, EventTypes.RoomTopic, {'topic': topic});
    state(room, EventTypes.RoomJoinRules, {'join_rule': 'public'});
    state(room, EventTypes.HistoryVisibility, {'history_visibility': 'shared'});
    // Флаг уже включён — единственный случай, когда блок запрета сохранения
    // виден у пространства.
    state(room, channelNoForwardsState, {'enabled': true});
    state(room, EventTypes.RoomPowerLevels, {
      'users': {client.userID!: own},
      'users_default': 0,
      'events_default': 100,
      'state_default': 50,
      'ban': 50,
      'kick': 50,
      'redact': 50,
      'invite': 50,
      'events': {
        for (final type in [
          EventTypes.RoomName,
          EventTypes.RoomTopic,
          EventTypes.RoomPowerLevels,
          EventTypes.HistoryVisibility,
          EventTypes.RoomCanonicalAlias,
          EventTypes.RoomAvatar,
          EventTypes.RoomPinnedEvents,
          EventTypes.SpaceChild,
          EventTypes.SpaceParent,
        ])
          type: 50,
      },
      'notifications': {'rooms': 50},
    });
    for (final child in children) {
      state(room, EventTypes.SpaceChild, {
        'via': [domain()],
      }, child);
    }
    client.rooms.add(room);
    return room;
  }

  String mainId() => '!main:${domain()}';

  Room make(_Kind kind, {String topic = 'О нас'}) => switch (kind) {
    _Kind.company => addRoom(mainId(), space: true, topic: topic),
    _Kind.subspace => () {
      final id = '!sub:${domain()}';
      addRoom(mainId(), space: true, children: [id]);
      return addRoom(id, space: true, topic: topic);
    }(),
    // Гость: на чужом сервере, без прав.
    _Kind.foreignCompany => addRoom(
      '!company:other.invalid',
      space: true,
      own: 0,
      topic: topic,
    ),
    _Kind.group => addRoom('!group:${domain()}', topic: topic),
    _Kind.channel => addRoom(
      '!channel:${domain()}',
      channel: true,
      topic: topic,
    ),
  };

  Future<void> pump(
    WidgetTester tester,
    Widget home, {
    String locale = 'ru',
  }) async {
    tester.view.physicalSize = const Size(900, 5000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.runAsync(() => L10n.delegate.load(Locale(locale)));
    await tester.pumpWidget(
      MaterialApp(
        locale: Locale(locale),
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        builder: (_, child) => Provider<liza_matrix.MatrixState>.value(
          value: _MatrixState(client, _Spaces(client, mainId()), store),
          child: child!,
        ),
        home: home,
      ),
    );
    for (var i = 0; i < 6; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 15)),
      );
      await tester.pump(const Duration(milliseconds: 200));
    }
  }

  void expectNoChatWords(WidgetTester tester, String screen) {
    final texts = _texts(tester)..removeAll(_realChats);
    expect(texts, isNotEmpty);
    expect(texts.where(_ruChat.hasMatch), isEmpty, reason: screen);
  }

  Widget details(_Details controller) => Builder(
    builder: (context) {
      controller.testContext = context;
      return ChatDetailsView(controller, capsulesLoader: _noCapsules);
    },
  );

  for (final kind in _spaces) {
    testWidgets('детали: $kind', (tester) async {
      final room = make(kind);
      await pump(tester, details(_Details(room.id)));
      expectNoChatWords(tester, 'детали');
      expect(find.text('Детали компании'), findsOneWidget);
      expect(find.text('Описание компании'), findsOneWidget);
      // Гостю чужой компании (own: 0) недоступно управление компанией.
      final adminControls = kind == _Kind.foreignCompany
          ? findsNothing
          : findsOneWidget;
      expect(find.text('Права в компании'), adminControls);
      expect(find.text('Доступность и видимость'), adminControls);
      expect(
        find.text(
          'Кому разрешено войти в эту компанию и как эта компания может '
          'быть обнаружена.',
        ),
        adminControls,
      );
      expect(find.byTooltip('Установить описание компании'), adminControls);
      expect(find.byTooltip('Изменить аватар компании'), adminControls);
    });

    testWidgets('доступ: $kind', (tester) async {
      final room = make(kind);
      await pump(tester, ChatAccessSettingsPageView(_Access(room)));
      expectNoChatWords(tester, 'доступ');
      expect(find.text('Видимость истории компании'), findsOneWidget);
      expect(
        find.text('Кому разрешено вступать в эту компанию'),
        findsOneWidget,
      );
      // У своей компании этого блока нет: публичность — «Тип компании».
      if (kind == _Kind.company) return;
      expect(find.text('Адреса публичной компании'), findsOneWidget);
    });

    testWidgets('права: $kind — все строки и порядок', (tester) async {
      final room = make(kind);
      await pump(tester, ChatPermissionsSettingsView(_Permissions(room.id)));
      expectNoChatWords(tester, 'права');
      // Заголовок окна и заголовок секции.
      expect(find.text('Права в компании'), findsNWidgets(2));
      final rows = [
        'Уровень разрешений по умолчанию для новых пользователей',
        'Отправить сообщения',
        'Изменить общие настройки компании',
        'Заблокировать в компании',
        'Исключить из компании',
        'Удалить сообщение',
        'Пригласить других пользователей в эту компанию',
        'Уведомления',
        'Упоминать @room',
        'Настроить компанию',
        'Изменить название компании',
        'Изменить описание компании',
        'Изменить права доступа к компании',
        'Изменить видимость истории компании',
        'Изменить основной общедоступный адрес компании',
        'Изменить аватар компании',
        'Закреплять сообщения',
        'Добавлять и убирать чаты',
        'Указывать родительское пространство',
        if (kind == _Kind.company) ...[
          'Создание в компании',
          'Создание чатов',
          'Создание каналов',
        ],
      ];
      var last = -1.0;
      for (final row in rows) {
        expect(find.text(row), findsOneWidget, reason: row);
        final top = tester.getTopLeft(find.text(row)).dy;
        expect(top, greaterThan(last), reason: 'порядок: $row');
        last = top;
      }
    });
  }

  testWidgets('меню ⋮ компании — «Детали компании»', (tester) async {
    final room = make(_Kind.company);
    await pump(tester, Scaffold(body: ChatSettingsPopupMenu(room, true)));
    await tester.tap(find.byIcon(Icons.adaptive.more));
    await tester.pump();
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();
    expect(find.text('Детали компании'), findsOneWidget);
    expectNoChatWords(tester, 'меню');
  });

  testWidgets('диалог описания компании: заголовок и пустое описание', (
    tester,
  ) async {
    final room = make(_Kind.company, topic: '');
    final controller = _Details(room.id);
    await pump(tester, details(controller));
    controller.setTopicAction();
    await tester.pumpAndSettle();
    expect(find.text('Установить описание компании'), findsOneWidget);
    expect(find.text('Описание компании не создано.'), findsOneWidget);
    expectNoChatWords(tester, 'диалог описания');
  });

  for (final kind in [_Kind.company, _Kind.subspace, _Kind.group]) {
    final isSpace = kind != _Kind.group;
    testWidgets('диалог названия: $kind', (tester) async {
      final room = make(kind);
      final controller = _Details(room.id);
      await pump(tester, details(controller));
      controller.setDisplaynameAction();
      await tester.pumpAndSettle();
      expect(
        find.text(
          isSpace ? 'Изменить название компании' : 'Изменить название группы',
        ),
        findsOneWidget,
      );
      if (isSpace) expectNoChatWords(tester, 'диалог названия');
    });

    testWidgets('диалог ссылки: $kind', (tester) async {
      final room = make(kind);
      final authProxy = AuthProxyService(
        httpClient: MockClient(
          (_) async => http.Response(
            jsonEncode({
              'status': 'already_joined',
              'room_id': room.id,
              'room_name': isSpace ? 'Лаба' : 'Проект',
              'account_type': 'company',
              'account_mxid': client.userID,
              'company_id': mainId(),
              'company_name': 'Лаба',
              'target_kind': isSpace ? 'space' : 'group',
              'action': isSpace ? 'join_company' : 'join_chat',
              'code': 'abc',
              'url': 'https://x.test/i/abc',
              'created_at': '2026-12-22T00:00:00Z',
              'created_by_mxid': client.userID,
            }),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          ),
        ),
      );
      await pump(
        tester,
        Scaffold(
          body: Builder(
            builder: (context) => InviteLinkDialog(
              room: room,
              client: client,
              scaffoldMessenger: ScaffoldMessenger.of(context),
              authProxy: authProxy,
            ),
          ),
        ),
      );
      expect(find.text('https://x.test/i/abc'), findsOneWidget);
      expect(
        find.textContaining(
          isSpace ? 'сможет вступить в компанию' : 'сможет вступить только в этот чат',
        ),
        findsOneWidget,
      );
      if (isSpace) expectNoChatWords(tester, 'диалог ссылки');
    });
  }

  for (final forMember in [false, true]) {
    testWidgets('диалог уровня компании, для участника: $forMember', (
      tester,
    ) async {
      final room = make(_Kind.company);
      late BuildContext ctx;
      await pump(
        tester,
        Builder(
          builder: (context) {
            ctx = context;
            return const Scaffold();
          },
        ),
      );
      if (forMember) {
        showPermissionChooser(
          ctx,
          isSpace: true,
          powerLevels: room.getState(EventTypes.RoomPowerLevels)!.content,
        );
      } else {
        _Permissions(room.id).editPowerLevel(ctx, 'invite', 50);
      }
      await tester.pumpAndSettle();
      expect(find.text('Права в компании'), findsOneWidget);
      expectNoChatWords(tester, 'диалог уровня');
      if (!forMember) return;
      await tester.tap(find.byIcon(Icons.info_outline).first);
      await tester.pumpAndSettle();
      expect(
        find.textContaining('Изменить название компании', findRichText: true),
        findsWidgets,
      );
      expectNoChatWords(tester, 'права роли');
    });
  }

  for (final (kind, detailTexts, accessTexts, permissionTexts) in const [
    (
      _Kind.group,
      ['Детали чата', 'Описание чата', 'Права в чате'],
      [
        'Видимость истории чата',
        'Кому разрешено вступать в эту группу',
        'Адресы публичного чата',
      ],
      [
        'Настроить чат',
        'Изменить общие настройки чата',
        'Пригласить других пользователей в этот чат',
        'Изменить название группы',
        'Изменить описание чата',
        'Изменить аватар чата',
      ],
    ),
    (
      _Kind.channel,
      ['Детали канала', 'Описание канала', 'Права в канале'],
      ['Видимость истории канала', 'Кому разрешено вступать в этот канал'],
      [
        'Настроить канал',
        'Изменить общие настройки канала',
        'Изменить название канала',
        'Изменить описание канала',
      ],
    ),
  ]) {
    testWidgets('прежние тексты: $kind', (tester) async {
      final room = make(kind);
      await pump(tester, details(_Details(room.id)));
      for (final text in detailTexts) {
        expect(find.text(text), findsOneWidget, reason: text);
      }
      await pump(tester, ChatAccessSettingsPageView(_Access(room)));
      for (final text in accessTexts) {
        expect(find.text(text), findsOneWidget, reason: text);
      }
      await pump(tester, ChatPermissionsSettingsView(_Permissions(room.id)));
      for (final text in permissionTexts) {
        expect(find.text(text), findsOneWidget, reason: text);
      }
      expect(find.textContaining('компани'), findsNothing);
    });
  }

  testWidgets('английский: у компании нет chat/group/room', (tester) async {
    final room = make(_Kind.company);
    final words = RegExp(
      r'(^|[^@\w])(chat|group|room)s?\b',
      caseSensitive: false,
    );
    const real = {'Add and remove chats', 'Create chats'};
    for (final screen in <Widget>[
      details(_Details(room.id)),
      ChatAccessSettingsPageView(_Access(room)),
      ChatPermissionsSettingsView(_Permissions(room.id)),
    ]) {
      await pump(tester, screen, locale: 'en');
      expect(_texts(tester), isNotEmpty);
      expect(
        _texts(tester).difference(real).where(words.hasMatch),
        isEmpty,
        reason: '${screen.runtimeType}',
      );
    }
  });
}

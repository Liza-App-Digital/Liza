// ledger:RL-matrix-sdk-upgrade
// AC:RL-matrix-sdk-upgrade/7
//
// Оракул превью «Имя:» (AC-7). Снят на matrix 4.1.0 (25.11.2026): ТОЧНЫЕ
// строки, которые пользователь видит на каждой поверхности × кейс. В С3
// (matrix 15+) `withSenderNamePrefix` удалён и 14 мест компилируются, но молча
// теряют «Имя:» — этот файл обязан остаться зелёным БЕЗ правки таблицы.
//
// Поверхности (реальный код приложения, не реплика):
//  - chat_list   — РЕАЛЬНЫЙ `ChatListItem` (pumpWidget), текст превью;
//  - local       — РЕАЛЬНЫЙ `showLocalNotification` (macOS-харнесс, как
//                  local_notification_submission_test) → `show` title/body;
//  - pinned      — РЕАЛЬНЫЙ `PinnedEvents` (плашка закрепа над чатом);
//  - pinned_list — пункт модалки списка закрепов: через адаптер
//                  (`pinnedListLabel` = вызов из pinned_events.dart);
//  - reply       — РЕАЛЬНЫЙ `ReplyContent` (цитата в пузыре ответа):
//                  «<строка имени> | <строка тела>».
// Тело удалённого пуша (`pushHelper`) здесь не снимается: на macOS-хосте он
// возвращается до `plugin.show` (баннер рисует натив), а пуш на устройстве —
// owner-gated device-flow (01-plan.md §7: «AC-7 для реального пуша»). Ближайшая
// Dart-поверхность того же баннера — `local`.
// Кейсы: DM от собеседника / своё в DM / группа / своё в группе / канал /
// удалённое / медиа / ответ.
//
// Перезапись таблицы — ТОЛЬКО задача 25 по заявке с обоснованием
// (KOMISSIYA.md). Режим записи (печать фактических строк):
//   ORACLE_RECORD=1 flutter test test/sdk_upgrade/preview_sender_oracle_test.dart

// ignore_for_file: depend_on_referenced_packages

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat/chat.dart';
import 'package:liza/pages/chat/chat_app_bar_list_tile.dart';
import 'package:liza/pages/chat/events/reply_content.dart';
import 'package:liza/pages/chat/pinned_events.dart';
import 'package:liza/pages/chat_list/chat_list_item.dart';
import 'package:liza/utils/background_push.dart';
import 'package:liza/utils/matrix_sdk_extensions/matrix_locals.dart';
import 'package:liza/widgets/local_notifications_extension.dart';
import 'package:liza/widgets/matrix.dart' as liza;

import '../utils/test_client.dart';
import 'sdk_adapter.dart';

const _boris = '@boris:example.invalid';
const _vera = '@vera:example.invalid';
const _host = 'example.invalid';

/// Ожидания 4.1 (ru-локаль). Ключ — `<поверхность>/<кейс>`.
const Map<String, String> _expected4_1 = {
  // ORACLE-TABLE-BEGIN
  'chat_list/dm': 'привет от Бориса',
  'chat_list/dm_own': 'Вы: своё сообщение',
  'chat_list/group': 'Борис: привет от Бориса',
  'chat_list/group_own': 'Вы: своё сообщение',
  'chat_list/channel': 'Борис: привет от Бориса',
  'chat_list/redacted': 'Пока нет сообщений',
  'chat_list/media': '🖼️ Изображение от Борис',
  'chat_list/reply': 'Борис: ответ',
  'reply/dm': 'Борис: | привет от Бориса',
  'reply/dm_own': 'Я Тестов: | своё сообщение',
  'reply/group': 'Борис: | привет от Бориса',
  'reply/group_own': 'Я Тестов: | своё сообщение',
  'reply/channel': 'Борис: | привет от Бориса',
  'reply/redacted': 'Борис: | Удалено пользователем Борис',
  'reply/media': 'Борис: | 🖼️ Изображение от Борис',
  'reply/reply': 'Борис: | ответ',
  'pinned/dm': 'Борис: привет от Бориса',
  'pinned/dm_own': 'Вы: своё сообщение',
  'pinned/group': 'Борис: привет от Бориса',
  'pinned/group_own': 'Вы: своё сообщение',
  'pinned/channel': 'Борис: привет от Бориса',
  'pinned/redacted': 'Удалено пользователем Борис',
  'pinned/media': '🖼️ Изображение от Борис',
  'pinned/reply': 'Борис: ответ',
  'pinned_list/dm': 'Борис: привет от Бориса',
  'pinned_list/dm_own': 'Вы: своё сообщение',
  'pinned_list/group': 'Борис: привет от Бориса',
  'pinned_list/group_own': 'Вы: своё сообщение',
  'pinned_list/channel': 'Борис: привет от Бориса',
  'pinned_list/redacted': 'Удалено пользователем Борис',
  'pinned_list/media': '🖼️ Изображение от Борис',
  'pinned_list/reply': 'Борис: ответ',
  'local/dm': 'Борис || привет от Бориса',
  'local/dm_own': '<нет уведомления>',
  'local/group': 'Группа || Борис: привет от Бориса',
  'local/group_own': '<нет уведомления>',
  'local/channel': 'Канал || Борис: привет от Бориса',
  'local/redacted': 'Группа || Удалено пользователем Борис',
  'local/media': 'Группа || 🖼️ Изображение от Борис',
  'local/reply': 'Группа || Борис: ответ',
  // ORACLE-TABLE-END
};

final bool _record = Platform.environment['ORACLE_RECORD'] == '1';

void _oracle(String key, String actual) {
  if (_record) {
    // ignore: avoid_print
    print("ORACLE  '$key': ${_dartString(actual)},");
    return;
  }
  expect(
    _expected4_1.containsKey(key),
    isTrue,
    reason: 'нет ожидания 4.1 для $key',
  );
  expect(actual, _expected4_1[key], reason: 'поверхность/кейс $key');
}

String _dartString(String s) =>
    "'${s.replaceAll(r'\', r'\\').replaceAll("'", r"\'").replaceAll('\n', r'\n').replaceAll(r'$', r'\$')}'";

/// Кейсы: имя → (комната-вид, автор, контент, unsigned).
enum _Kind { dm, group, channel }

class _Case {
  const _Case(this.name, this.kind, {required this.own, this.make});
  final String name;
  final _Kind kind;
  final bool own;
  final RawEvent Function(String me, String roomId)? make;
}

RawEvent _text(String sender, String body, {String? id}) => rawEvent(
  type: EventTypes.Message,
  sender: sender,
  eventId: id,
  content: {'msgtype': MessageTypes.Text, 'body': body},
);

final _cases = <_Case>[
  _Case('dm', _Kind.dm, own: false),
  _Case('dm_own', _Kind.dm, own: true),
  _Case('group', _Kind.group, own: false),
  _Case('group_own', _Kind.group, own: true),
  _Case('channel', _Kind.channel, own: false),
  _Case(
    'redacted',
    _Kind.group,
    own: false,
    make: (me, roomId) => rawEvent(
      type: EventTypes.Message,
      sender: _boris,
      eventId: '\$redacted-$roomId',
      content: const {},
      unsigned: {
        'redacted_because': {
          'type': EventTypes.Redaction,
          'event_id': '\$redaction-$roomId',
          'sender': _boris,
          'origin_server_ts': 1700000005000,
          'redacts': '\$redacted-$roomId',
          'content': const <String, Object?>{},
        },
      },
    ),
  ),
  _Case(
    'media',
    _Kind.group,
    own: false,
    make: (me, roomId) => rawEvent(
      type: EventTypes.Message,
      sender: _boris,
      content: {
        'msgtype': MessageTypes.Image,
        'body': 'photo.jpg',
        'url': 'mxc://$_host/photo',
        'info': {'mimetype': 'image/jpeg', 'w': 10, 'h': 10, 'size': 100},
      },
    ),
  ),
  _Case(
    'reply',
    _Kind.group,
    own: false,
    make: (me, roomId) => rawEvent(
      type: EventTypes.Message,
      sender: _boris,
      content: {
        'msgtype': MessageTypes.Text,
        'body': '> <$me> исходное\n\nответ',
        'format': 'org.matrix.custom.html',
        'formatted_body':
            '<mx-reply><blockquote>исходное</blockquote></mx-reply>ответ',
        'm.relates_to': {
          'm.in_reply_to': {'event_id': '\$orig-$roomId'},
        },
      },
    ),
  ),
];

RawEvent _member(String userId, String name) => rawEvent(
  type: EventTypes.RoomMember,
  sender: userId,
  stateKey: userId,
  content: {'membership': 'join', 'displayname': name},
);

/// Комната кейса + её последнее событие (из таймлайна SDK).
Future<(Room, Event)> _seedCase(
  Client client,
  _Case c, {
  int notificationCount = 0,
}) async {
  final me = client.userID!;
  final roomId = '!${c.name}:$_host';
  final last =
      c.make?.call(me, roomId) ??
      _text(c.own ? me : _boris, c.own ? 'своё сообщение' : 'привет от Бориса');
  final state = <RawEvent>[
    rawEvent(
      type: EventTypes.RoomCreate,
      sender: c.kind == _Kind.dm ? _boris : me,
      stateKey: '',
      content: {if (c.kind == _Kind.channel) 'com.liza.chat.type': 'channel'},
    ),
    _member(me, 'Я Тестов'),
    _member(_boris, 'Борис'),
    if (c.kind != _Kind.dm) _member(_vera, 'Вера'),
    if (c.kind != _Kind.dm)
      rawEvent(
        type: EventTypes.RoomName,
        sender: me,
        stateKey: '',
        content: {'name': c.kind == _Kind.channel ? 'Канал' : 'Группа'},
      ),
    rawEvent(
      type: EventTypes.RoomPinnedEvents,
      sender: me,
      stateKey: '',
      content: {
        'pinned': [last['event_id']],
      },
    ),
  ];
  final room = await seedRoom(
    client,
    roomId,
    state: state,
    notificationCount: notificationCount,
    timeline: [
      if (c.name == 'reply') _text(me, 'исходное', id: '\$orig-$roomId'),
      last,
    ],
  );
  if (c.kind == _Kind.dm) {
    final direct = Map<String, Object?>.from(
      client.accountData['m.direct']?.content ?? const {},
    );
    direct[_boris] = [...?(direct[_boris] as List?)?.cast<String>(), roomId];
    await seedAccountData(client, 'm.direct', direct);
  }
  final event = room.lastEvent!;
  expect(event.eventId, last['event_id'], reason: 'lastEvent кейса ${c.name}');
  return (room, event);
}

Widget _app(Client client, SharedPreferences store, Widget child) =>
    MaterialApp(
      locale: const Locale('ru'),
      localizationsDelegates: const [
        L10n.delegate,
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],
      supportedLocales: L10n.supportedLocales,
      home: liza.Matrix(
        clients: [client],
        store: store,
        child: Scaffold(body: child),
      ),
    );

class _FakeChatController extends ChatController {
  _FakeChatController(this._room);
  final Room _room;
  @override
  Room get room => _room;
}

const _notifications = MethodChannel(
  'dexterous.com/flutter/local_notifications',
);
const _apns = MethodChannel('com.prodamus.laba.liza/apns');

class _NotificationState extends liza.MatrixState {
  _NotificationState(this._widget, this._context);
  final liza.Matrix _widget;
  final BuildContext _context;
  @override
  liza.Matrix get widget => _widget;
  @override
  BuildContext get context => _context;
  @override
  bool get mounted => _context.mounted;
  @override
  String? get activeRoomId => null;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Client client;
  late SharedPreferences store;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    store = await SharedPreferences.getInstance();
    client = await prepareTestClient(loggedIn: true);
    client.backgroundSync = false;
  });

  tearDown(() async {
    await client.dispose(closeDatabase: true);
  });

  /// Снять дерево и дать фоновым задачам Matrix-виджета (DM с Лизой, чистка
  /// призраков) закончить ВНУТРИ теста: их IO идёт в реальном времени, а
  /// таймауты — в фейковом. Без чередования на 8.1 операция БД из
  /// `ensureLizaAssistantDm` (кейс dm_own) остаётся висеть после тела, и
  /// `client.dispose()` в tearDown ждёт её в `database.close()` 10 минут.
  Future<void> unmount(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    for (var i = 0; i < 3; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 100)),
      );
      await tester.pump(const Duration(minutes: 1));
    }
  }

  group('chat_list — реальный ChatListItem', () {
    for (final c in _cases) {
      testWidgets('${c.name} AC:RL-matrix-sdk-upgrade/7', (tester) async {
        final (room, event) =
            await tester.runAsync(() => _seedCase(client, c)) as (Room, Event);
        await tester.pumpWidget(
          _app(client, store, ChatListItem(room, onTap: () {})),
        );
        await tester.pump();
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await tester.pump(const Duration(seconds: 1));
        final key = event.redacted
            ? const ValueKey('null_null_null')
            : ValueKey('${event.eventId}_${event.type}_${event.redacted}');
        final text = tester.widget<Text>(
          find.descendant(of: find.byKey(key), matching: find.byType(Text)),
        );
        _oracle('chat_list/${c.name}', text.data!);
        await unmount(tester);
      });
    }
  });

  group('reply — реальный ReplyContent', () {
    for (final c in _cases) {
      testWidgets('${c.name} AC:RL-matrix-sdk-upgrade/7', (tester) async {
        final (_, event) =
            await tester.runAsync(() => _seedCase(client, c)) as (Room, Event);
        await tester.pumpWidget(_app(client, store, ReplyContent(event)));
        await tester.pump();
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await tester.pump(const Duration(seconds: 1));
        final texts = tester
            .widgetList<Text>(
              find.descendant(
                of: find.byType(ReplyContent),
                matching: find.byType(Text),
              ),
            )
            .map((t) => t.data ?? t.textSpan?.toPlainText() ?? '')
            .toList();
        _oracle('reply/${c.name}', texts.join(' | '));
        await unmount(tester);
      });
    }
  });

  group('pinned — реальный PinnedEvents + пункт списка закрепов', () {
    for (final c in _cases) {
      testWidgets('${c.name} AC:RL-matrix-sdk-upgrade/7', (tester) async {
        final (room, event) =
            await tester.runAsync(() async {
                  final seeded = await _seedCase(client, c);
                  await openRoomState(seeded.$1);
                  return seeded;
                })
                as (Room, Event);
        await tester.pumpWidget(
          _app(client, store, PinnedEvents(_FakeChatController(room))),
        );
        await tester.pump(const Duration(seconds: 1));
        final tileFinder = find.descendant(
          of: find.byType(PinnedEvents),
          matching: find.byType(ChatAppBarListTile),
        );
        final loading = L10n.of(
          tester.element(find.byType(PinnedEvents)),
        ).loadingPleaseWait;
        // getEventById плашки — настоящий IO SQLite: даём ему реальное время,
        // кадр за кадром, пока FutureBuilder не получит событие.
        for (
          var i = 0;
          i < 40 &&
              tester.widget<ChatAppBarListTile>(tileFinder).title == loading;
          i++
        ) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump();
        }
        final tile = tester.widget<ChatAppBarListTile>(tileFinder);
        _oracle('pinned/${c.name}', tile.title);
        final l10n = L10n.of(tester.element(find.byType(PinnedEvents)));
        _oracle(
          'pinned_list/${c.name}',
          pinnedListLabel(event, MatrixLocals(l10n)),
        );
        await unmount(tester);
      });
    }
  });

  group('local — реальный showLocalNotification (macOS)', () {
    late List<MethodCall> calls;
    late BackgroundPush push;
    setUp(() {
      FlutterLocalNotificationsPlatform.instance =
          MacOSFlutterLocalNotificationsPlugin();
      calls = [];
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(_notifications, (call) async {
        calls.add(call);
        return null;
      });
      messenger.setMockMethodCallHandler(_apns, (call) async => false);
      push = BackgroundPush.forTest([client]);
    });
    tearDown(() {
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(_notifications, null);
      messenger.setMockMethodCallHandler(_apns, null);
    });

    for (final c in _cases) {
      testWidgets(
        '${c.name} AC:RL-matrix-sdk-upgrade/7',
        (tester) async {
          final (
            _,
            seeded,
          ) = await tester.runAsync(
                // Непрочитанное: баннер не рисуется по чату, который не в бейдже.
                () => _seedCase(client, c, notificationCount: 1),
              )
              as (Room, Event);
          // Свежий originServerTs: старше 3 минут локальный баннер не
          // показывается (_localNotificationMaxAge).
          final event = Event.fromJson({
            ...seeded.toJson(),
            'origin_server_ts': DateTime.now().millisecondsSinceEpoch,
          }, seeded.room);
          late BuildContext context;
          await tester.pumpWidget(
            MaterialApp(
              locale: const Locale('ru'),
              localizationsDelegates: const [
                L10n.delegate,
                GlobalMaterialLocalizations.delegate,
                GlobalWidgetsLocalizations.delegate,
                GlobalCupertinoLocalizations.delegate,
              ],
              supportedLocales: L10n.supportedLocales,
              home: Builder(
                builder: (ctx) {
                  context = ctx;
                  return const SizedBox();
                },
              ),
            ),
          );
          await tester.pumpAndSettle();
          final state = _NotificationState(
            liza.Matrix(clients: [client], store: store),
            context,
          )..backgroundPush = push;
          state.showLocalNotification(event);
          await tester.pumpAndSettle();
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 50)),
          );
          await tester.pumpAndSettle();
          final shows = calls.where((c) => c.method == 'show').toList();
          _oracle(
            'local/${c.name}',
            shows.isEmpty
                ? '<нет уведомления>'
                : '${(shows.last.arguments as Map)['title']} || '
                      '${(shows.last.arguments as Map)['body']}',
          );
        },
        skip: !Platform.isMacOS,
        variant: TargetPlatformVariant.only(TargetPlatform.macOS),
      );
    }
  });
}

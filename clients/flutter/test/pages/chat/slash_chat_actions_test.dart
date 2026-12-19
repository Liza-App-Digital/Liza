// ledger:RL-chat-audit-december
// ignore_for_file: depend_on_referenced_packages

import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:matrix/matrix.dart';
import 'package:provider/provider.dart';

import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/config/setting_keys.dart';
import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat/input_bar.dart';
import 'package:liza/pages/chat/mini_app_manager.dart';
import 'package:liza/pages/chat_details/chat_capsules_section.dart';
import 'package:liza/widgets/matrix.dart' as liza_matrix;

import '../../utils/test_client.dart';

class _AvatarRoom extends Room {
  _AvatarRoom({required super.id, required super.client});
  final saved = <MatrixFile>[];
  VoidCallback? loadPowerLevels;

  @override
  Future<void> postLoad() async {
    final load = loadPowerLevels;
    if (load == null) return super.postLoad();
    load();
    partial = false;
  }

  @override
  Future<String> setAvatar(MatrixFile? file) async {
    saved.add(file!);
    return r'$avatar';
  }
}

class _TestMatrixState extends liza_matrix.MatrixState {
  _TestMatrixState(this._client);
  final Client _client;
  @override
  Client get client => _client;
}

Widget _wrap(Widget child, Client client) => MaterialApp(
  locale: const Locale('ru'),
  localizationsDelegates: L10n.localizationsDelegates,
  supportedLocales: L10n.supportedLocales,
  builder: (_, app) => Provider<liza_matrix.MatrixState>.value(
    value: _TestMatrixState(client),
    child: app!,
  ),
  home: Scaffold(
    body: Align(alignment: Alignment.bottomCenter, child: child),
  ),
);

void main() {
  late Client client;
  late _AvatarRoom room;
  late TextEditingController input;
  late FocusNode focus;
  final sent = <String>[];
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await AppSettings.init(loadWebConfigFile: false);
    client = await prepareTestClient(loggedIn: true);
    client.backgroundSync = false;
    room = _AvatarRoom(id: '!room:example.invalid', client: client);
    client.rooms.add(room);
    input = TextEditingController();
    focus = FocusNode();
    sent.clear();
  });
  tearDown(() async {
    input.dispose();
    focus.dispose();
    await client.dispose(closeDatabase: true);
  });

  void level(int power, {int? avatarThreshold}) {
    room.setState(
      Event(
        type: EventTypes.RoomPowerLevels,
        stateKey: '',
        eventId: 'power-$power-$avatarThreshold',
        originServerTs: DateTime(2026),
        senderId: client.userID!,
        room: room,
        content: {
          'users': {client.userID!: power},
          'state_default': 50,
          if (avatarThreshold != null)
            'events': {EventTypes.RoomAvatar: avatarThreshold},
        },
      ),
    );
  }

  Future<void> start(WidgetTester tester) async {
    await tester.pumpWidget(
      _wrap(
        InputBar(
          room: room,
          keyboardType: TextInputType.multiline,
          autofocus: false,
          focusNode: focus,
          controller: input,
          decoration: const InputDecoration(),
          suggestionEmojis: const [],
          onSubmitted: sent.add,
          onChanged: (_) {},
        ),
        client,
      ),
    );
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), '/');
    await tester.pumpAndSettle();
  }

  // AC:RL-chat-audit-december/5
  const avatar = 'Сгенерировать аватарку чата';
  const upload = 'Создать капсулу';

  List<Uri> mockCapsules({required bool allowed}) {
    final originalClient = client.httpClient;
    addTearDown(() => client.httpClient = originalClient);
    final requests = <Uri>[];
    client.httpClient = MockClient((req) async {
      requests.add(req.url);
      return allowed
          ? http.Response('{"app_id":"capsules","capsules":[]}', 200)
          : http.Response('{}', 403);
    });
    return requests;
  }

  Future<void> checkEmptyComposer(WidgetTester tester) async {
    expect(find.byType(ListTile), findsNothing);
    focus.unfocus();
    await tester.pumpAndSettle();
    focus.requestFocus();
    await tester.pumpAndSettle();
    expect(input.text, isEmpty);
    expect(find.text(avatar), findsNothing);
    expect(find.text(upload), findsNothing);
    expect(sent, isEmpty);
    expect(room.saved, isEmpty);
  }

  // AC:RL-chat-audit-december/5b
  testWidgets('Повторное открытие аватарки после отмены и Escape', (
    tester,
  ) async {
    level(100);
    await start(tester);
    await tester.tap(find.text(avatar));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Отмена'));
    await tester.pumpAndSettle();
    await checkEmptyComposer(tester);

    await tester.enterText(find.byType(TextField), '/');
    await tester.pumpAndSettle();
    await tester.tap(find.text(avatar));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    await checkEmptyComposer(tester);
    await tester.enterText(find.byType(TextField), '/');
    await tester.pumpAndSettle();
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);
    await tester.tap(find.text('Отмена'));
    await tester.pumpAndSettle();
    await checkEmptyComposer(tester);
  });

  testWidgets(
    'Повторное открытие загрузки после закрытия Капсул в этом же чате',
    (tester) => http.runWithClient(
      () async {
        final manager = MiniAppManager.instance;
        addTearDown(() => manager.closeForClient(client));
        final repeats = <MiniAppInstance>[];
        final subscription = manager.capsuleUploadRequests.listen(repeats.add);
        addTearDown(subscription.cancel);
        final requests = mockCapsules(allowed: true);
        level(0);
        await start(tester);
        for (var i = 1; i <= 3; i++) {
          if (i > 1) {
            await tester.enterText(find.byType(TextField), '/');
            await tester.pumpAndSettle();
          }
          await tester.tap(find.text(upload));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 200));
          await tester.pumpAndSettle();
          expect(requests, hasLength(i));
          expect(requests.last.path, '/liza/chat-capsules');
          expect(requests.last.queryParameters['room_id'], room.id);
          final app = manager.apps.single;
          expect(app.appId, 'capsules');
          expect(app.room, same(room));
          expect(app.appStartPath, '?room=1&upload=1');
          // Полное закрытие, затем повтор при живой панели Капсул.
          if (i == 1) manager.close(app.appId);
          // AC:RL-chat-audit-december/5c
          expect(repeats, i == 3 ? [app] : isEmpty);
          await checkEmptyComposer(tester);
        }
      },
      () => MockClient(
        (req) async => http.Response(
          req.url.path == '/_synapse/client/miniapp/v1/apps'
              ? '{"apps":{"capsules":{"name":"Capsules","type":"first_party","url":"https://example.invalid/"}}}'
              : '{}',
          200,
        ),
      ),
    ),
  );

  test(
    'Команда в отдельном окне относится только к той же сессии чата',
    () async {
      final manager = MiniAppManager.instance;
      final windowsSupported = manager.windowsSupported;
      manager.windowsSupported = true;
      final repeats = <MiniAppInstance>[];
      final subscription = manager.capsuleUploadRequests.listen(repeats.add);
      addTearDown(() async {
        await subscription.cancel();
        manager.closeForClient(client);
        manager.windowsSupported = windowsSupported;
      });
      void open(Room target, {String path = capsuleUploadPath}) => manager.open(
        appUrl: 'https://example.invalid/',
        appId: 'capsules',
        appName: 'Капсулы',
        room: target,
        appStartPath: path,
      );
      open(room);
      final first = manager.detachedApps.single;
      open(room);
      await Future<void>.delayed(Duration.zero);
      expect(repeats, [first]);
      expect(manager.detachedApps.single, same(first));
      final other = _AvatarRoom(id: '!other:example.invalid', client: client);
      open(other);
      open(other, path: '');
      await Future<void>.delayed(Duration.zero);
      expect(manager.detachedApps.single.room, same(other));
      expect(first.sessionCurrent, isFalse);
      expect(repeats, [first]);
    },
  );

  // AC:RL-chat-refinements/5
  testWidgets('Виден выбор стрелками, Enter не отправляет слеш', (
    tester,
  ) async {
    level(100);
    await start(tester);
    final first = find.widgetWithText(ListTile, avatar);
    final second = find.widgetWithText(ListTile, upload);
    expect(tester.widget<ListTile>(first).selected, isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();
    expect(tester.widget<ListTile>(second).selected, isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.pumpAndSettle();
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);
    expect(input.text, isEmpty);
    expect(sent, isEmpty);
  });

  testWidgets(
    'Без права на аватарку Enter выбирает Капсулу, Esc возвращает ввод',
    (tester) async {
      level(0);
      final requests = mockCapsules(allowed: false);
      focus.onKeyEvent = (node, event) {
        if (event.logicalKey != LogicalKeyboardKey.enter ||
            event is! KeyDownEvent) {
          return KeyEventResult.ignored;
        }
        if (!InputBar.submitChatAction(node)) sent.add(input.text);
        return KeyEventResult.handled;
      };
      await start(tester);
      expect(find.text(avatar), findsNothing);
      final capsule = find.widgetWithText(ListTile, upload);
      expect(tester.widget<ListTile>(capsule).selected, isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pumpAndSettle();
      expect(tester.widget<ListTile>(capsule).selected, isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pumpAndSettle();
      expect(requests.single.queryParameters['room_id'], room.id);
      expect(
        find.text('Загрузка недоступна для этого чата или аккаунта'),
        findsOneWidget,
      );
      expect(sent, isEmpty);
      expect(input.text, isEmpty);
      expect(find.text(upload), findsNothing);
      expect(room.saved, isEmpty);
      expect(find.byType(AlertDialog), findsNothing);
      await tester.pump(const Duration(seconds: 5));
      await tester.enterText(find.byType(TextField), '/');
      await tester.pumpAndSettle();
      expect(capsule, findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(capsule, findsNothing);
      await tester.enterText(find.byType(TextField), 'Сообщение');
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(sent, ['Сообщение']);
    },
  );

  // AC:RL-chat-audit-december/5d
  for (final width in [320.0, 1024.0]) {
    testWidgets('Отступ под аватаром при смене варианта, ширина $width', (
      tester,
    ) async {
      await tester.binding.setSurfaceSize(Size(width, 700));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      level(100);
      await start(tester);
      await tester.tap(find.text(avatar));
      await tester.pumpAndSettle();

      final dialog = find.byType(AlertDialog);
      final circle = find.descendant(
        of: dialog,
        matching: find.byType(ClipOval),
      );
      Finder surface(String label) => find
          .ancestor(of: find.text(label), matching: find.byType(Material))
          .first;
      final button = surface('Другой вариант');
      final preview = tester.getRect(circle);
      final control = tester.getRect(button);
      expect(control.top - preview.bottom, 16);
      expect(control.center.dx, closeTo(preview.center.dx, 0.5));
      expect(find.text('Аватар чата'), findsOneWidget);

      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      addTearDown(mouse.removePointer);
      await mouse.addPointer(location: control.center);
      await mouse.moveTo(control.center);
      await tester.pumpAndSettle();
      expect(tester.getRect(button), control);
      final icon = find.descendant(of: circle, matching: find.byType(Icon));
      final original = tester.widget<Icon>(icon).icon;
      await tester.tap(button);
      await tester.pumpAndSettle();
      expect(tester.widget<Icon>(icon).icon, isNot(original));
      expect(tester.getRect(circle), preview);
      expect(tester.getRect(button), control);
      final cancel = tester.getRect(surface('Отмена'));
      final apply = tester.getRect(surface('Применить'));
      expect(cancel.center.dy, apply.center.dy);
      expect(cancel.width, apply.width);
      expect(cancel.width, greaterThanOrEqualTo(118));
      await tester.tap(find.text('Отмена'));
      await tester.pumpAndSettle();
      expect(room.saved, isEmpty);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('Крупный шрифт и низкое окно оставляют действия доступными', (
    tester,
  ) async {
    level(100);
    await start(tester);
    await tester.tap(find.text(avatar));
    await tester.pumpAndSettle();
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    addTearDown(() => tester.binding.setSurfaceSize(null));
    tester.platformDispatcher.textScaleFactorTestValue = 1.5;
    await tester.binding.setSurfaceSize(const Size(320, 320));
    await tester.pumpAndSettle();
    final cancel = find.text('Отмена');
    final apply = find.text('Применить');
    expect(tester.getRect(cancel).bottom, lessThan(tester.getRect(apply).top));
    expect(tester.getSize(apply).height, tester.getSize(cancel).height);
    expect(apply.hitTestable(), findsOneWidget);
    final next = find.text('Другой вариант');
    await tester.ensureVisible(next);
    await tester.pumpAndSettle();
    expect(next.hitTestable(), findsOneWidget);
    await tester.tap(next);
    await tester.pumpAndSettle();
    await tester.tap(cancel);
    await tester.pumpAndSettle();
    expect(room.saved, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Пользователь подтвердил PNG только для текущей комнаты', (
    tester,
  ) async {
    level(100);
    await start(tester);
    await tester.tap(find.text(avatar));
    await tester.pumpAndSettle();
    expect(room.saved, isEmpty);
    await tester.tap(find.text('Применить'));
    await tester.pump();
    await tester.runAsync(() async {
      for (var i = 0; i < 60 && room.saved.isEmpty; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
        await tester.pump(const Duration(milliseconds: 20));
      }
    });
    await tester.pumpAndSettle();
    final bytes = room.saved.single.bytes;
    expect(bytes.take(8), [137, 80, 78, 71, 13, 10, 26, 10]);
    final header = ByteData.sublistView(bytes);
    expect(header.getUint32(16), 512);
    expect(header.getUint32(20), 512);
    expect(sent, isEmpty);
  });

  for (final width in [360.0, 1024.0]) {
    testWidgets(
      'Действия группы при ширине $width, отмена не отправляет сообщение',
      (tester) async {
        await tester.binding.setSurfaceSize(Size(width, 750));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        level(100);
        await start(tester);
        final titles = tester
            .widgetList<ListTile>(find.byType(ListTile))
            .map((tile) => (tile.title! as Text).data);
        final subtitles = tester
            .widgetList<ListTile>(find.byType(ListTile))
            .map((tile) => (tile.subtitle! as Text).data);
        expect(titles, ['/avatar', '/capsule']);
        expect(subtitles, [avatar, upload]);
        // AC:RL-chat-audit-december/5e — простой список команд без карточек,
        // иконок, стрелок и разделителей.
        for (final tile in tester.widgetList<ListTile>(find.byType(ListTile))) {
          expect(tile.leading, isNull);
          expect(tile.trailing, isNull);
          expect((tile.title! as Text).style?.fontFamily, 'RobotoMono');
        }
        expect(find.byType(Divider), findsNothing);
        expect(find.byIcon(Icons.chevron_right), findsNothing);
        await tester.tap(find.text(avatar));
        await tester.pumpAndSettle();
        expect(find.byType(AlertDialog), findsOneWidget);
        expect(input.text, isEmpty);
        await tester.tap(find.text('Другой вариант'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Отмена'));
        await tester.pumpAndSettle();
        expect(find.byType(AlertDialog), findsNothing);
        await tester.enterText(find.byType(TextField), '/cap');
        await tester.pumpAndSettle();
        expect(find.text('/capsule'), findsOneWidget);
        expect(find.text('/avatar'), findsNothing);
        await tester.enterText(find.byType(TextField), '/av');
        await tester.pumpAndSettle();
        expect(find.text('/avatar'), findsOneWidget);
        expect(find.text('/capsule'), findsNothing);
        await tester.enterText(find.byType(TextField), '/send');
        await tester.pumpAndSettle();
        expect(find.byType(ListTile), findsNothing);
        expect(input.text, '/send');
        expect(sent, isEmpty);
      },
    );
    testWidgets(
      'Без права менять аватарку при ширине $width видна только Капсула',
      (tester) async {
        await tester.binding.setSurfaceSize(Size(width, 750));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        level(0);
        await start(tester);
        expect(find.byType(ListTile), findsOneWidget);
        expect(find.text(avatar), findsNothing);
        expect(find.text('Нет прав на смену аватарки чата'), findsNothing);
        expect(find.byIcon(Icons.lock_outline), findsNothing);
        expect(find.byType(Divider), findsNothing);
        final tile = tester.widget<ListTile>(
          find.widgetWithText(ListTile, upload),
        );
        expect(tile.onTap, isNotNull);
        expect(sent, isEmpty);
      },
    );
  }

  // AC:RL-chat-audit-december/5a
  for (final power in [0, 100]) {
    testWidgets('Первое меню «/» дожидается прав комнаты, уровень $power', (
      tester,
    ) async {
      room.loadPowerLevels = () => level(power);
      await start(tester);
      expect(find.text(avatar), power == 0 ? findsNothing : findsOneWidget);
      expect(room.partial, isFalse);
      expect(find.text(upload), findsOneWidget);
      expect(sent, isEmpty);
    });
  }

  testWidgets('При ошибке загрузки прав остаётся только Капсула', (
    tester,
  ) async {
    room.loadPowerLevels = () => throw StateError('Ошибка локальной БД');
    await start(tester);
    expect(find.text(avatar), findsNothing);
    expect(find.text(upload), findsOneWidget);
    expect(sent, isEmpty);
  });

  testWidgets('Повторный ввод «/» учитывает новый порог смены аватарки', (
    tester,
  ) async {
    level(0, avatarThreshold: 0);
    await start(tester);
    expect(find.text(avatar), findsOneWidget);
    await tester.enterText(find.byType(TextField), '');
    await tester.pumpAndSettle();
    level(0, avatarThreshold: 50);
    await tester.enterText(find.byType(TextField), '/');
    await tester.pumpAndSettle();
    expect(find.text(avatar), findsNothing);
    expect(find.text(upload), findsOneWidget);
    expect(sent, isEmpty);
  });

  testWidgets('В личном чате с человеком меню не предлагает аватарку', (
    tester,
  ) async {
    level(100);
    client.accountData['m.direct'] = BasicEvent(
      type: 'm.direct',
      content: {
        '@friend:example.invalid': [room.id],
      },
    );
    expect(room.isDirectChat, isTrue);
    await start(tester);
    expect(find.text(avatar), findsNothing);
    expect(find.text(upload), findsOneWidget);
    expect(find.byType(ListTile), findsOneWidget);
  });

  testWidgets(
    'Загрузка открывается в текущем чате только при доступе к Капсулам',
    (tester) async {
      final opened = <String>[];
      ChatCapsules? data;
      await tester.pumpWidget(
        _wrap(
          Builder(
            builder: (context) => TextButton(
              onPressed: () => openChatCapsuleUpload(
                context,
                room,
                loader: (r) async => data,
                open: (_, target, app, path) async {
                  expect(target, same(room));
                  expect(app.appId, 'capsules');
                  opened.add(path);
                },
              ),
              child: const Text('Загрузить'),
            ),
          ),
          client,
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Загрузить'));
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pumpAndSettle();
      expect(opened, isEmpty);
      expect(
        find.text('Загрузка недоступна для этого чата или аккаунта'),
        findsOneWidget,
      );
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
      data = const ChatCapsules('capsules', []);
      await tester.tap(find.text('Загрузить'));
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pumpAndSettle();
      expect(opened, ['?room=1&upload=1']);
    },
  );

  testWidgets(
    'Выбор /capsule вызывает встроенный виджет через onCreateCapsule',
    (tester) async {
      var openedCount = 0;
      level(100);
      await tester.pumpWidget(
        _wrap(
          InputBar(
            room: room,
            keyboardType: TextInputType.multiline,
            autofocus: false,
            focusNode: focus,
            controller: input,
            decoration: const InputDecoration(),
            suggestionEmojis: const [],
            onSubmitted: sent.add,
            onChanged: (_) {},
            onCreateCapsule: () => openedCount++,
          ),
          client,
        ),
      );
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), '/cap');
      await tester.pumpAndSettle();
      expect(find.text('/capsule'), findsOneWidget);
      await tester.tap(find.text('/capsule'));
      await tester.pumpAndSettle();
      expect(openedCount, 1);
      expect(input.text, isEmpty);
      expect(sent, isEmpty);

      // Повторный вызов по Enter.
      await tester.enterText(find.byType(TextField), '/cap');
      await tester.pumpAndSettle();
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();
      expect(openedCount, 2);
      expect(input.text, isEmpty);
      expect(sent, isEmpty);
    },
  );
}

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';

import 'package:liza/pages/chat/mini_app_manager.dart';
import 'package:liza/pages/chat/mini_app_window.dart';

import '../../utils/test_client.dart';
import 'tg_widget/tg_widget_test_support.dart';

// ledger:RL-widget-expanded-window
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const bot = '@shop_bot:example.invalid';
  const desktop = MethodChannel('mixin.one/desktop_multi_window');
  const channels = MethodChannel('mixin.one/desktop_multi_window/channels');

  final manager = MiniAppManager.instance;
  late Client client;
  late Room room;
  late FakeWidgetServer server;

  setUp(() async {
    client = await prepareTestClient(loggedIn: true);
    client.rooms.clear();
    room = Room(id: '!w:example.invalid', client: client);
    client.rooms.add(room);
    server = FakeWidgetServer(verifiedBots: {bot});
    resetTgWidgetGlobals(server);
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(desktop, (call) async {
      if (call.method == 'createWindow') return 'widget-window-1';
      if (call.method == 'getAllWindows') return <Object?>[];
      if (call.method == 'getWindowDefinition') {
        return {'windowId': 'widget-window-1', 'windowArgument': ''};
      }
      return null;
    });
    messenger.setMockMethodCallHandler(channels, (call) async {
      if (call.method != 'invokeMethod') return null;
      return null;
    });

    manager.closeAll();
    manager.windowsSupported = true;
    // В приложении это делает main: без подписки на менеджер окна не сверяются.
    MiniAppWindows.instance.start();
  });

  tearDown(() async {
    manager.closeAll();
    manager.windowsSupported = false;
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(desktop, null);
    messenger.setMockMethodCallHandler(channels, null);
    tearDownTgWidgetGlobals();
    await client.dispose(closeDatabase: true);
  });

  Event widgetEvent() => Event(
    type: EventTypes.Message,
    eventId: r'$w',
    senderId: bot,
    originServerTs: DateTime.fromMillisecondsSinceEpoch(1000),
    room: room,
    content: widgetContent(
      body: 'Карточка',
      block: widgetBlockJson(
        html: '<div>Кратко</div><div class="liza-more">Подробности</div>',
        sender: bot,
        botId: bot,
        roomId: room.id,
      ),
    ),
  );

  /// Аргументы вызова так, как их пришлёт окно: валидные по сессии.
  Map<String, Object?> windowArgs(MiniAppInstance app) => {
    'app_id': app.appId,
    'content_key': app.contentKey,
    'session_id': app.interactiveSessionId,
    'account_user_id': app.accountUserId,
  };

  Future<MiniAppInstance> openWindowedWidget() async {
    manager.openWidget(widgetEvent(), title: 'Карточка');
    for (var i = 0; i < 20; i++) {
      await pumpEventQueue();
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    return manager.detachedApps.single;
  }

  test('окно виджета поднимается, RPC окна доходит до моста', () async {
    // AC:RL-widget-expanded-window/18
    final app = await openWindowedWidget();
    final document = await MiniAppWindows.instance.debugHandleHostCall(
      MethodCall('widgetDocument', windowArgs(app)),
    );
    expect(document, isA<String>());
    expect(document as String, contains('liza-expanded'));

    // Стадия движка и касание — без секрета, идут прямо в сессию.
    expect(
      await MiniAppWindows.instance.debugHandleHostCall(
        MethodCall('widgetStage', {
          ...windowArgs(app),
          'stage': 'loadStarted',
        }),
      ),
      isNull,
    );
    expect(
      await MiniAppWindows.instance.debugHandleHostCall(
        MethodCall('widgetPointer', {
          ...windowArgs(app),
          'kind': 'down',
          'pointer': 1,
          'x': 10.0,
          'y': 10.0,
          'buttons': 1,
        }),
      ),
      isNull,
    );
  });

  test('RPC окна с чужой сессией отклоняется', () async {
    // AC:RL-widget-expanded-window/18
    final app = await openWindowedWidget();
    await expectLater(
      MiniAppWindows.instance.debugHandleHostCall(
        MethodCall('widgetDocument', {
          ...windowArgs(app),
          'content_key': 'widget-expanded#999',
        }),
      ),
      throwsA(isA<StateError>()),
    );
    // Уведомления ответа не ждут: чужая сессия молча не доходит до моста,
    // иначе закрывающееся окно слало ошибки в мониторинг (#2378).
    // AC:RL-ui-crash-roots/3
    for (final method in [
      'windowVisibility',
      'widgetPointer',
      'widgetStage',
      'widgetMessage',
      'widgetEngineReady',
    ]) {
      expect(
        await MiniAppWindows.instance.debugHandleHostCall(
          MethodCall(method, {...windowArgs(app), 'session_id': 'чужая'}),
        ),
        isNull,
        reason: method,
      );
    }
  });
}

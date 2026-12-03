import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';

import 'package:liza/pages/chat/mini_app_manager.dart';

import '../../utils/test_client.dart';
import 'tg_widget/tg_widget_test_support.dart';

// ledger:RL-widget-expanded-window
void main() {
  final manager = MiniAppManager.instance;
  late Client client;
  late Room room;

  setUpAll(() async {
    client = await prepareTestClient();
    room = Room(id: '!widgets:example.invalid', client: client);
  });

  setUp(() {
    manager.closeAll();
    manager.windowsSupported = true;
  });

  tearDown(() {
    manager.closeAll();
    manager.windowsSupported = false;
  });

  Event widgetEvent(String id) => Event(
    type: EventTypes.Message,
    eventId: id,
    senderId: '@bot:example.invalid',
    originServerTs: DateTime.fromMillisecondsSinceEpoch(1000),
    room: room,
    content: widgetContent(),
  );

  test('развёрнутый виджет открывается окном ОС, когда окна доступны', () {
    // AC:RL-widget-expanded-window/1
    manager.openWidget(widgetEvent(r'$a'), title: 'Карточка');
    expect(manager.apps, isEmpty);
    final app = manager.detachedApps.single;
    expect(app.kind, MiniAppKind.widget);
    expect(app.isPageLike, isTrue);
    expect(app.detached, isTrue);
    expect(app.widgetEvent!.eventId, r'$a');
    expect(app.appUrl, r'$a');
    expect(app.appId, kWidgetExpandedAppId);
  });

  test('под пин-кодом развёрнутый виджет остаётся панелью', () {
    // AC:RL-widget-expanded-window/2
    manager.openWidget(
      widgetEvent(r'$a'),
      title: 'Карточка',
      allowDetach: false,
    );
    final app = manager.activeApp!;
    expect(app.kind, MiniAppKind.widget);
    expect(app.detached, isFalse);
    expect(manager.detachedApps, isEmpty);
  });

  test('без поддержки окон виджет остаётся панелью', () {
    manager.windowsSupported = false;
    manager.openWidget(widgetEvent(r'$a'), title: 'Карточка');
    expect(manager.activeApp!.detached, isFalse);
    expect(manager.detachedApps, isEmpty);
  });

  test('повторный разворот поднимает окно, а не открывает второе', () async {
    // AC:RL-widget-expanded-window/6
    manager.openWidget(widgetEvent(r'$a'), title: 'Карточка');
    final focus = manager.windowFocusRequests.first;
    manager.openWidget(widgetEvent(r'$a'), title: 'Карточка');
    expect(await focus.timeout(const Duration(seconds: 1)), kWidgetExpandedAppId);
    expect(manager.detachedApps, hasLength(1));
  });

  test('смена пин-кода переносит виджет между окном и панелью', () {
    // AC:RL-widget-expanded-window/7
    manager.openWidget(widgetEvent(r'$a'), title: 'Первая');
    expect(manager.detachedApps, hasLength(1));
    manager.openWidget(
      widgetEvent(r'$a'),
      title: 'Первая',
      allowDetach: false,
    );
    expect(manager.detachedApps, isEmpty);
    expect(manager.activeApp, isNotNull);
    manager.openWidget(widgetEvent(r'$a'), title: 'Первая');
    expect(manager.apps, isEmpty);
    expect(manager.detachedApps, hasLength(1));
  });

  test('другой виджет заменяет панель, а не плодит вкладки', () {
    manager.openWidget(
      widgetEvent(r'$a'),
      title: 'Первая',
      allowDetach: false,
    );
    manager.openWidget(
      widgetEvent(r'$b'),
      title: 'Вторая',
      allowDetach: false,
    );
    expect(manager.apps, hasLength(1));
    expect(manager.activeApp!.appUrl, r'$b');
    expect(manager.activeApp!.appName, 'Вторая');
    expect(manager.activeApp!.widgetEvent!.eventId, r'$b');
  });

  test('закрытие убирает и панель, и окно', () {
    // AC:RL-widget-expanded-window/9
    manager.openWidget(widgetEvent(r'$a'), title: 'Карточка');
    manager.close(kWidgetExpandedAppId);
    expect(manager.detachedApps, isEmpty);
    expect(manager.apps, isEmpty);
  });

  test('прикрепление возвращает виджет из окна в панель', () {
    // AC:RL-widget-expanded-window/10
    manager.openWidget(widgetEvent(r'$a'), title: 'Карточка');
    expect(manager.detachedApps, hasLength(1));
    manager.attach(kWidgetExpandedAppId);
    expect(manager.detachedApps, isEmpty);
    expect(manager.activeApp!.kind, MiniAppKind.widget);
    expect(manager.activeApp!.detached, isFalse);
  });
}

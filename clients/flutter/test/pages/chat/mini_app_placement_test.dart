import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/pages/chat/mini_app_manager.dart';

import '../../utils/test_client.dart';
import 'tg_widget/tg_widget_test_support.dart';

// ledger:RL-miniapp-detached-window
// LABA-3259: выбор «Прикрепить/Открепить» переживает крестик и перезапуск.
void main() {
  final manager = MiniAppManager.instance;
  late Client client;
  late Room roomA;
  late Room roomB;

  setUpAll(() async {
    client = await prepareTestClient();
    roomA = Room(id: '!a:example.invalid', client: client);
    roomB = Room(id: '!b:example.invalid', client: client);
  });

  Future<SharedPreferences> freshStore([Map<String, Object> init = const {}]) {
    SharedPreferences.setMockInitialValues(init);
    return SharedPreferences.getInstance();
  }

  setUp(() async {
    manager.closeAll();
    manager.windowsSupported = true;
    manager.loadPlacement(await freshStore());
  });

  tearDown(() {
    manager.closeAll();
    manager.windowsSupported = false;
  });

  void openApp(String appId, {Room? room, bool allowDetach = true}) =>
      manager.open(
        appUrl: 'https://$appId.example',
        appId: appId,
        appName: appId,
        room: room ?? roomA,
        allowDetach: allowDetach,
      );

  bool inPanel(String appId) => manager.apps.any((a) => a.appId == appId);
  bool inWindow(String appId) =>
      manager.detachedApps.any((a) => a.appId == appId);

  test('без выбора mini App открывается окном ОС, как раньше', () {
    openApp('app1');
    expect(inWindow('app1'), isTrue);
    expect(manager.placementOf('app1'), isNull);
  });

  test('прикрепил → крестик → открыл: панель в Лизе', () {
    // AC:RL-miniapp-detached-window/72
    openApp('app1');
    manager.attach('app1', byUser: true);
    manager.close('app1');
    openApp('app1');
    expect(inPanel('app1'), isTrue);
    expect(inWindow('app1'), isFalse);
    expect(manager.activeAppId, 'app1');
  });

  test('открепил → крестик → открыл: окно ОС', () {
    // AC:RL-miniapp-detached-window/73
    openApp('app1');
    manager.attach('app1', byUser: true);
    manager.detach('app1', byUser: true);
    manager.close('app1');
    openApp('app1');
    expect(inWindow('app1'), isTrue);
    expect(inPanel('app1'), isFalse);
  });

  test('выбор переживает перезапуск Лизы (новое чтение настроек)', () async {
    // AC:RL-miniapp-detached-window/74
    final store = await SharedPreferences.getInstance();
    manager.loadPlacement(store);
    openApp('app1');
    manager.attach('app1', byUser: true);
    manager.close('app1');
    await Future<void>.delayed(Duration.zero);
    final saved = store.getString(kMiniAppPlacementKey)!;

    manager.loadPlacement(await freshStore({kMiniAppPlacementKey: saved}));
    openApp('app1');
    expect(inPanel('app1'), isTrue);
  });

  test('выбор у каждого mini App свой; другой чат не важен', () {
    // AC:RL-miniapp-detached-window/75
    openApp('app1');
    manager.attach('app1', byUser: true);
    manager.close('app1');
    openApp('app2');
    expect(inWindow('app2'), isTrue);
    openApp('app1', room: roomB);
    expect(inPanel('app1'), isTrue);
  });

  test('запасная панель при сбое окна не запоминается', () {
    // AC:RL-miniapp-detached-window/76
    openApp('app1');
    manager.attach('app1'); // как _fallbackToPanel / сбой WindowController
    expect(inPanel('app1'), isTrue);
    expect(manager.placementOf('app1'), isNull);
    manager.close('app1');
    openApp('app1');
    expect(inWindow('app1'), isTrue);
  });

  test('пин-код: панель без потери выбора; после снятия — снова окно', () {
    // AC:RL-miniapp-detached-window/77
    openApp('app1');
    manager.attach('app1', byUser: true);
    manager.detach('app1', byUser: true);
    manager.close('app1');
    openApp('app1', allowDetach: false);
    expect(inPanel('app1'), isTrue);
    expect(manager.placementOf('app1'), isTrue);
    manager.close('app1');
    openApp('app1');
    expect(inWindow('app1'), isTrue);
  });

  test('уже открытый mini App при повторном открытии остаётся на месте', () {
    // AC:RL-miniapp-detached-window/78
    openApp('app1');
    manager.attach('app1', byUser: true);
    manager.detach('app1');
    openApp('app1');
    expect(inWindow('app1'), isTrue);
    expect(manager.placementOf('app1'), isFalse);
  });

  test('страница и виджет выбор не читают и не пишут', () {
    // AC:RL-miniapp-detached-window/79
    final event = Event(
      type: EventTypes.Message,
      eventId: r'$w',
      senderId: '@bot:example.invalid',
      originServerTs: DateTime.fromMillisecondsSinceEpoch(1000),
      room: roomA,
      content: widgetContent(),
    );
    manager.openWidget(event, title: 'Карточка');
    manager.attach(kWidgetExpandedAppId, byUser: true);
    expect(manager.placementOf(kWidgetExpandedAppId), isNull);
    manager.close(kWidgetExpandedAppId);
    manager.openWidget(event, title: 'Карточка');
    expect(inWindow(kWidgetExpandedAppId), isTrue);
  });

  test('битая запись в настройках не ломает открытие', () async {
    manager.loadPlacement(await freshStore({kMiniAppPlacementKey: '{oops'}));
    openApp('app1');
    expect(inWindow('app1'), isTrue);
  });
}

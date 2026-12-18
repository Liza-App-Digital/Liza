import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';

import 'package:liza/pages/chat/tg_widget/tg_widget_engine.dart';
import 'package:liza/pages/chat/tg_widget/tg_widget_session.dart';
import 'package:liza/pages/chat/tg_widget/tg_widget_window_bridge.dart';

import '../../../utils/test_client.dart';
import 'tg_widget_test_support.dart';

// ledger:RL-widget-expanded-window
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const bot = '@shop_bot:example.invalid';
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
  });

  tearDown(() async {
    tearDownTgWidgetGlobals();
    await client.dispose(closeDatabase: true);
  });

  Event widgetEvent({
    String html = '<div>Кратко</div><div class="liza-more">Подробности</div>',
    bool sign = true,
  }) => Event(
    type: EventTypes.Message,
    eventId: r'$w',
    senderId: bot,
    originServerTs: DateTime.fromMillisecondsSinceEpoch(1000),
    room: room,
    content: widgetContent(
      body: 'Карточка',
      block: widgetBlockJson(
        html: html,
        sender: bot,
        botId: bot,
        roomId: room.id,
        sign: sign,
      ),
    ),
  );

  WidgetWindowBridge bridgeFor(
    Event event, {
    void Function(Uri url)? openLink,
    void Function(String mxid)? openBotChat,
  }) => WidgetWindowBridge(
    event: event,
    timeline: null,
    theme: ThemeData(),
    onSend: (json) async {},
    openLinkHandler: openLink,
    openBotChatHandler: openBotChat,
  );

  String secretOf(String document) =>
      RegExp(r'"secret":"([0-9a-f]+)"').firstMatch(document)!.group(1)!;

  Map<String, Object?> configOf(String document) => jsonDecode(
    RegExp(r'var CFG = (\{.*?\});\n').firstMatch(document)!.group(1)!,
  ) as Map<String, Object?>;

  test('документ окна собирается только для проверенного виджета', () async {
    // AC:RL-widget-expanded-window/3
    final bridge = bridgeFor(widgetEvent());
    addTearDown(bridge.dispose);
    final document = await bridge.document();
    expect(document, isNotNull);
    expect(document, contains('liza-more'));
    expect(document, contains('liza-expanded'));
    final liza = (configOf(document!)['liza'] as List).cast<String>();
    expect(liza, contains('mxc'));
    // В окне виджет уже развёрнут: разворачивать из него нечего.
    expect(liza, isNot(contains('expand')));
  });

  test('непроверенный бот без «Запустить» окна не получает', () async {
    server = FakeWidgetServer();
    resetTgWidgetGlobals(server);
    final bridge = bridgeFor(widgetEvent());
    addTearDown(bridge.dispose);
    expect(await bridge.document(), isNull);
  });

  test('подпись не сошлась — окна нет', () async {
    final bridge = bridgeFor(widgetEvent(sign: false));
    addTearDown(bridge.dispose);
    expect(await bridge.document(), isNull);
  });

  test('ссылка из окна открывается только после касания', () async {
    // AC:RL-widget-expanded-window/4
    final opened = <Uri>[];
    final bridge = bridgeFor(widgetEvent(), openLink: opened.add);
    addTearDown(bridge.dispose);
    final document = (await bridge.document())!;
    final message = jsonEncode({
      't': 'openLink',
      'url': 'https://example.com/a',
      's': secretOf(document),
    });

    bridge.handleRaw(message);
    await pumpEventQueue();
    expect(opened, isEmpty, reason: 'JS не может открыть ссылку без касания');

    bridge.pointer(PointerDownEvent(pointer: 1, position: Offset.zero));
    bridge.pointer(PointerUpEvent(pointer: 1, position: Offset.zero));
    bridge.handleRaw(message);
    await pumpEventQueue();
    expect(opened, [Uri.parse('https://example.com/a')]);
  });

  test('чужие сообщения шима отбрасываются', () async {
    final opened = <Uri>[];
    final bridge = bridgeFor(widgetEvent(), openLink: opened.add);
    addTearDown(bridge.dispose);
    await bridge.document();
    bridge.handleRaw(
      jsonEncode({'t': 'openLink', 'url': 'https://evil.example/x', 's': '00'}),
    );
    await pumpEventQueue();
    expect(opened, isEmpty);
  });

  test('после dispose сессия не отвечает', () async {
    final opened = <Uri>[];
    final bridge = bridgeFor(widgetEvent(), openLink: opened.add);
    final document = (await bridge.document())!;
    final message = jsonEncode({
      't': 'openLink',
      'url': 'https://example.com/a',
      's': secretOf(document),
    });
    bridge.dispose();
    bridge.pointer(PointerDownEvent(pointer: 2, position: Offset.zero));
    bridge.pointer(PointerUpEvent(pointer: 2, position: Offset.zero));
    bridge.handleRaw(message);
    await pumpEventQueue();
    expect(opened, isEmpty);
  });

  test('рукоятка окна пересылает сообщения сессии в окно', () async {
    final sent = <String>[];
    final handle = RemoteWidgetEngineHandle((json) async => sent.add(json));
    await handle.send('{"t":"ready"}');
    expect(sent, ['{"t":"ready"}']);
    expect(await handle.snapshot(), isNull);
  });

  test('касание окна переводится в событие Flutter', () {
    expect(
      tgWidgetPointerFrom({
        'kind': 'down',
        'pointer': 7,
        'x': 1.5,
        'y': 2.5,
        'buttons': 1,
      }),
      isA<PointerDownEvent>().having((e) => e.pointer, 'pointer', 7),
    );
    expect(
      tgWidgetPointerFrom({'kind': 'move', 'pointer': 7, 'x': 3, 'y': 4}),
      isA<PointerMoveEvent>(),
    );
    expect(
      tgWidgetPointerFrom({'kind': 'up', 'pointer': 7, 'x': 3, 'y': 4}),
      isA<PointerUpEvent>(),
    );
    expect(
      tgWidgetPointerFrom({'kind': 'cancel', 'pointer': 7, 'x': 3, 'y': 4}),
      isA<PointerCancelEvent>(),
    );
    expect(tgWidgetPointerFrom({'kind': 'down', 'pointer': 7}), isNull);
    expect(tgWidgetPointerFrom({'kind': 'hover', 'pointer': 7}), isNull);
    expect(tgWidgetPointerFrom({'kind': 'down', 'x': 1, 'y': 1}), isNull);
  });

  test('копирование из окна кладёт текст в буфер обмена', () async {
    // AC:RL-widget-expanded-window/12
    final calls = <MethodCall>[];
    final messenger = TestDefaultBinaryMessengerBinding
        .instance
        .defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      calls.add(call);
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );

    final bridge = bridgeFor(widgetEvent());
    addTearDown(bridge.dispose);
    bridge.copyText('скопировано из виджета');
    await pumpEventQueue();

    final clip = calls.where((c) => c.method == 'Clipboard.setData').single;
    expect((clip.arguments as Map)['text'], 'скопировано из виджета');
  });

  test('размер и якорь виджета в окне игнорируются без падения', () {
    final bridge = bridgeFor(widgetEvent());
    addTearDown(bridge.dispose);
    bridge.onWidgetSize(1234.5);
    bridge.onResizeAnchor('top');
    bridge.onWidgetReady();
    bridge.onWidgetStopped(TgWidgetStopReason.watchdog);
    expect(bridge.debugHasSyncSubscription, isFalse);
  });

  test('mxc из окна: недоступное медиа — null, без исключения', () async {
    final bridge = bridgeFor(widgetEvent());
    addTearDown(bridge.dispose);
    final media = await bridge
        .resolveMxc(Uri.parse('mxc://example.invalid/not-there'))
        .timeout(const Duration(seconds: 20));
    expect(media, isNull);
  });

  test('перечитать состояние без таймлайна — документ тот же, отправок нет',
      () async {
    // AC:RL-widget-expanded-window/13
    final bridge = bridgeFor(widgetEvent());
    addTearDown(bridge.dispose);
    final document = (await bridge.document())!;
    final handle = _RecordingHandle();
    bridge.attachEngine(handle);
    bridge.debugRefresh();
    await pumpEventQueue();

    expect(handle.sent, isEmpty, reason: 'chat_data не менялся — шуметь нечем');
    expect((await bridge.document())!, same(document));
    expect(bridge.debugHasSyncSubscription, isTrue);
  });

  test('dispose снимает подписку на sync и глушит сессию', () async {
    // AC:RL-widget-expanded-window/14
    final bridge = bridgeFor(widgetEvent());
    final document = (await bridge.document())!;
    expect(bridge.debugHasSyncSubscription, isTrue);
    final handle = _RecordingHandle();
    bridge.attachEngine(handle);
    final secret = secretOf(document);

    bridge.dispose();

    expect(bridge.debugHasSyncSubscription, isFalse);
    bridge.handleRaw(
      jsonEncode({'t': 'haptic', 'kind': 'impact', 's': secret}),
    );
    bridge.debugRefresh();
    await pumpEventQueue();
    expect(handle.sent, isEmpty);
  });
}

/// Движок окна в тесте: запоминает всё, что сессия в него прислала.
class _RecordingHandle implements TgWidgetEngineHandle {
  final List<Map<String, Object?>> sent = [];

  @override
  Future<void> send(String json) async =>
      sent.add(jsonDecode(json) as Map<String, Object?>);

  @override
  Future<Uint8List?> snapshot() async => null;
}

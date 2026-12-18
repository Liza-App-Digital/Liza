// ignore_for_file: depend_on_referenced_packages
//
// Безпузырьковая обёртка (noBubble), 5 форматов ширины (248/280/400/680) и
// сохранность геометрии при прокрутке и парковке виджета.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';
import 'package:matrix/src/models/timeline_chunk.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/config/setting_keys.dart';
import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat/events/message.dart';
import 'package:liza/pages/chat/tg_widget/tg_widget_bubble.dart';
import 'package:liza/widgets/matrix.dart' as liza_matrix;

import '../../../utils/test_client.dart';
import 'tg_widget_test_support.dart';

class _TestMatrixState extends liza_matrix.MatrixState {
  _TestMatrixState(this._client);
  final Client _client;
  @override
  Client get client => _client;
}

const _bot = '@liza:example.invalid';

void main() {
  late Client client;
  late Room room;
  late Timeline timeline;
  late FakeWidgetServer server;

  setUp(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
    await AppSettings.init(loadWebConfigFile: false);
    client = await prepareTestClient(loggedIn: true);
    room = Room(id: '!w:example.invalid', client: client);
    timeline = Timeline(room: room, chunk: TimelineChunk(events: []));
    server = FakeWidgetServer(verifiedBots: {_bot});
    resetTgWidgetGlobals(server);
  });

  tearDown(() async {
    tearDownTgWidgetGlobals();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    await client.dispose(closeDatabase: true);
  });

  Event makeEvent(
    String id, {
    int width = 0,
    int height = 0,
    bool hasCaption = false,
    String? replyTo,
  }) {
    final block = widgetBlockJson(
      sender: _bot,
      botId: _bot,
      width: width,
      height: height,
      hasCaption: hasCaption,
    );
    final content = widgetContent(body: 'Погода', block: block);
    if (replyTo != null) {
      content['m.relates_to'] = {
        'm.in_reply_to': {'event_id': replyTo},
      };
    }
    return Event(
      type: EventTypes.Message,
      eventId: id,
      senderId: _bot,
      originServerTs: DateTime.fromMillisecondsSinceEpoch(1000),
      room: room,
      content: content,
    );
  }

  Widget wrapMessage(
    Event e, {
    required ScrollController scroll,
    double viewportWidth = 1200,
  }) => Provider<liza_matrix.MatrixState>.value(
    value: _TestMatrixState(client),
    child: MaterialApp(
      locale: const Locale('ru'),
      localizationsDelegates: L10n.localizationsDelegates,
      supportedLocales: L10n.supportedLocales,
      home: MediaQuery(
        data: MediaQueryData(size: Size(viewportWidth, 900)),
        child: Scaffold(
          body: SizedBox(
            width: viewportWidth,
            height: 900,
            child: ListView(
              controller: scroll,
              children: [
                Message(
                  e,
                  scrollController: scroll,
                  colors: const [Colors.grey, Colors.blue],
                  onSelect: (_) {},
                  onInfoTab: (_) {},
                  scrollToEventId: (_) {},
                  onSwipe: () {},
                  onMention: () {},
                  onEdit: () {},
                  enterThread: null,
                  longPressSelect: false,
                  selected: false,
                  selectedEventIds: const {},
                  timeline: timeline,
                  displayReadMarker: false,
                  highlightMarker: false,
                ),
              ],
            ),
          ),
        ),
      ),
    ),
  );

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 10; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 5)),
      );
      await tester.pump(const Duration(milliseconds: 16));
    }
  }

  Color? outerBubbleColor(WidgetTester tester) {
    final containers = tester.widgetList<Container>(
      find.ancestor(
        of: find.byType(TgWidgetBubble),
        matching: find.byType(Container),
      ),
    );
    for (final c in containers) {
      final d = c.decoration;
      if (d is BoxDecoration && d.color != null) return d.color;
    }
    return null;
  }

  testWidgets('виджет без подписи рендерится без серого пузыря (noBubble)', (
    tester,
  ) async {
    final scroll = ScrollController();
    addTearDown(scroll.dispose);
    await tester.pumpWidget(
      wrapMessage(
        makeEvent(r'$nobubble', width: 248, hasCaption: false),
        scroll: scroll,
      ),
    );
    await settle(tester);
    expect(outerBubbleColor(tester), Colors.transparent);
  });

  testWidgets('виджет с подписью или реплаем сохраняет обёртку пузыря', (
    tester,
  ) async {
    final scroll1 = ScrollController();
    final scroll2 = ScrollController();
    addTearDown(scroll1.dispose);
    addTearDown(scroll2.dispose);
    await tester.pumpWidget(
      wrapMessage(
        makeEvent(r'$captioned', width: 400, hasCaption: true),
        scroll: scroll1,
      ),
    );
    await settle(tester);
    expect(outerBubbleColor(tester), isNot(Colors.transparent));

    await tester.pumpWidget(
      wrapMessage(
        makeEvent(r'$replied', width: 400, hasCaption: false, replyTo: r'$p'),
        scroll: scroll2,
      ),
    );
    await settle(tester);
    expect(outerBubbleColor(tester), isNot(Colors.transparent));
  });

  testWidgets('форматы ширины: compact=248, wide=680 на десктопе и кламп на мобиле', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1200, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final s1 = ScrollController();
    final s2 = ScrollController();
    final s3 = ScrollController();
    addTearDown(s1.dispose);
    addTearDown(s2.dispose);
    addTearDown(s3.dispose);

    await tester.pumpWidget(
      wrapMessage(
        makeEvent(r'$compact', width: 248, hasCaption: false),
        scroll: s1,
        viewportWidth: 1200,
      ),
    );
    await settle(tester);
    expect(
      tester.getSize(find.byKey(const ValueKey('tg-widget-area'))).width,
      closeTo(248, 0.5),
    );

    await tester.pumpWidget(
      wrapMessage(
        makeEvent(r'$wide', width: 680, hasCaption: false),
        scroll: s2,
        viewportWidth: 1200,
      ),
    );
    await settle(tester);
    final wideDesktop = tester
        .getSize(find.byKey(const ValueKey('tg-widget-area')))
        .width;
    expect(wideDesktop, greaterThan(570));
    expect(wideDesktop, lessThanOrEqualTo(680));

    tester.view.physicalSize = const Size(360, 800);
    await tester.pumpWidget(
      wrapMessage(
        makeEvent(r'$wide_mob', width: 680, hasCaption: false),
        scroll: s3,
        viewportWidth: 360,
      ),
    );
    await settle(tester);
    final wideMobile = tester
        .getSize(find.byKey(const ValueKey('tg-widget-area')))
        .width;
    expect(wideMobile, lessThanOrEqualTo(360));
    expect(wideMobile, greaterThan(200));
  });

  testWidgets('после прокрутки и повторного монтирования ширина и высота не схлопываются', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1000, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final ev = makeEvent(r'$scroll_stable', width: 400, height: 0);
    final controller = ScrollController();
    addTearDown(controller.dispose);

    Widget buildList() => MaterialApp(
      locale: const Locale('ru'),
      localizationsDelegates: L10n.localizationsDelegates,
      supportedLocales: L10n.supportedLocales,
      home: Scaffold(
        body: ListView(
          controller: controller,
          children: [
            Align(
              alignment: Alignment.topLeft,
              child: TgWidgetBubble(
                key: ValueKey(ev.eventId),
                event: ev,
                timeline: timeline,
                ownMessage: false,
                textColor: Colors.black,
                linkColor: Colors.blue,
              ),
            ),
            const SizedBox(height: 2500),
          ],
        ),
      ),
    );

    await tester.pumpWidget(buildList());
    await settle(tester);
    // Сообщаем измеренную высоту контента.
    FakeEngines.live.single.emit({'t': 'size', 'h': 260});
    await tester.pump();
    final before = tester.getSize(find.byKey(const ValueKey('tg-widget-area')));
    expect(before.width, closeTo(400, 0.5));
    expect(before.height, closeTo(260, 0.5));

    // Прокручиваем далеко вниз (виджет уходит с экрана) и возвращаемся.
    controller.jumpTo(2000);
    await settle(tester);
    controller.jumpTo(0);
    await tester.pump();
    final after = tester.getSize(find.byKey(const ValueKey('tg-widget-area')));
    expect(after.width, closeTo(400, 0.5));
    expect(after.height, closeTo(260, 0.5));
  });
}

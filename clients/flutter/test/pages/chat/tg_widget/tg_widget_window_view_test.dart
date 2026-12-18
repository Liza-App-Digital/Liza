import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat/tg_widget/tg_widget_engine.dart';
import 'package:liza/pages/chat/tg_widget/tg_widget_window_view.dart';

import 'tg_widget_test_support.dart';

// ledger:RL-widget-expanded-window
class _FakeHost implements TgWidgetWindowHost {
  _FakeHost({this.document = '<div>w</div>', this.fail = false});

  final String? document;
  final bool fail;
  int documentRequests = 0;
  bool ready = false;
  final List<String> messages = [];
  final List<Map<String, Object?>> pointers = [];
  final List<String> stages = [];

  @override
  Future<String?> fetchWidgetDocument() async {
    documentRequests++;
    if (fail) throw StateError('нет документа');
    return document;
  }

  @override
  Future<void> widgetEngineReady() async => ready = true;

  @override
  Future<void> widgetMessage(String raw) async => messages.add(raw);

  @override
  Future<void> widgetPointer(Map<String, Object?> pointer) async =>
      pointers.add(pointer);

  @override
  Future<void> widgetStage(String stage) async => stages.add(stage);
}

void main() {
  setUp(FakeEngines.install);
  tearDown(FakeEngines.uninstall);

  Future<void> pumpView(
    WidgetTester tester,
    _FakeHost host,
    TgWidgetWindowController controller,
  ) async {
    await tester.pumpWidget(
    MaterialApp(
      localizationsDelegates: L10n.localizationsDelegates,
      supportedLocales: L10n.supportedLocales,
      locale: const Locale('ru'),
        home: Scaffold(
          body: TgWidgetWindowView(host: host, controller: controller),
        ),
      ),
    );
    // Локализации грузятся отложенно (use-deferred-loading) — их Timer
    // срабатывает только с продвижением времени.
    await tester.pumpAndSettle();
  }

  testWidgets('окно просит документ и строит движок на всю высоту', (
    tester,
  ) async {
    // AC:RL-widget-expanded-window/3
    final host = _FakeHost(document: '<div class="liza-more">тут</div>');
    final controller = TgWidgetWindowController();
    await pumpView(tester, host, controller);
    await tester.pump();

    expect(host.documentRequests, 1);
    expect(FakeEngines.created, hasLength(1));
    expect(FakeEngines.created.single.config.scrollable, isTrue);
    expect(FakeEngines.created.single.config.document, host.document);
    expect(host.ready, isTrue);
  });

  testWidgets('сообщения движка окна уходят в главное окно', (tester) async {
    // AC:RL-widget-expanded-window/8
    final host = _FakeHost();
    final controller = TgWidgetWindowController();
    await pumpView(tester, host, controller);
    await tester.pump();

    FakeEngines.created.single.config.onMessage('{"t":"ready"}');
    await tester.pump();
    expect(host.messages, ['{"t":"ready"}']);
    expect(host.stages, isNotEmpty);

    await tester.pump();
    expect(host.stages, containsAllInOrder([
      TgWidgetEngineStage.created,
      TgWidgetEngineStage.loadStarted,
    ]));
  });

  testWidgets('касания фильтруются: down, move за порогом, up', (tester) async {
    // AC:RL-widget-expanded-window/5
    final host = _FakeHost();
    final controller = TgWidgetWindowController();
    await pumpView(tester, host, controller);
    await tester.pump();

    final config = FakeEngines.created.single.config;
    hostTapTo(config.onPointer, at: const Offset(10, 10));
    await tester.pump();
    expect(host.pointers.map((p) => p['kind']), ['down', 'up']);

    host.pointers.clear();
    config.onPointer(PointerDownEvent(pointer: 90, position: const Offset(5, 5)));
    config.onPointer(
      PointerMoveEvent(pointer: 90, position: const Offset(5, 7)),
    );
    config.onPointer(
      PointerMoveEvent(pointer: 90, position: const Offset(5, 90)),
    );
    config.onPointer(
      PointerMoveEvent(pointer: 90, position: const Offset(5, 120)),
    );
    config.onPointer(PointerUpEvent(pointer: 90, position: const Offset(5, 120)));
    await tester.pump();
    expect(host.pointers.map((p) => p['kind']), ['down', 'move', 'up']);
  });

  testWidgets('сообщение из главного окна доходит до движка', (tester) async {
    // AC:RL-widget-expanded-window/8
    final host = _FakeHost();
    final controller = TgWidgetWindowController();
    await pumpView(tester, host, controller);
    await tester.pump();

    await controller.send('{"t":"theme"}');
    expect(FakeEngines.live.single.sent, [
      {'t': 'theme'},
    ]);
  });

  testWidgets('без документа окно пишет, что виджета нет', (tester) async {
    final host = _FakeHost(fail: true);
    final controller = TgWidgetWindowController();
    await pumpView(tester, host, controller);
    // Отказ виден только после серии ретраев старта канала.
    await tester.pump(const Duration(seconds: 3));

    expect(find.byKey(const ValueKey('tg-widget-window-note')), findsOneWidget);
    expect(FakeEngines.created, isEmpty);
  });
}

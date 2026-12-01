// ledger:RL-selection-clear-unregister-cme

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

// GlitchTip #2115/#2128 (Windows 3781/3783, macOS 3814): ConcurrentModificationError
// в MultiSelectableSelectionContainerDelegate._flushInactiveSelections. Пока у
// выделения есть только один край, фреймворк рассылает ClearSelectionEvent через
// `selectables.where(...).forEach(...)`. Если получатель в ответ снимается с
// регистрации, `selectables.removeAt` срабатывает во время обхода. Flutter 3.41.9
// падает именно здесь. В 3.47 обход идёт по индексу, ошибки нет.
//
// Тест воспроизводит механизм на реплике. Сам виджет, который у нас так себя ведёт,
// в продовом стеке не назван: стек GlitchTip целиком внутри фреймворка.

void main() {
  testWidgets(
    'AC:RL-selection-clear-unregister-cme/1 — уход Selectable с регистрации во время '
    'очистки выделения не бросает ConcurrentModificationError',
    (tester) async {
      final probe = _UnregisterOnClear.createProbe();
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SelectionArea(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _UnregisterOnClear(probe: probe),
                  const Text('первое сообщение ленты'),
                  const Text('второе сообщение ленты'),
                ],
              ),
            ),
          ),
        ),
      );

      final errors = <FlutterErrorDetails>[];
      final previous = FlutterError.onError;
      FlutterError.onError = errors.add;
      addTearDown(() => FlutterError.onError = previous);

      final target = tester.getTopLeft(find.text('второе сообщение ленты'));
      final gesture = await tester.startGesture(
        target + const Offset(2, 5),
        kind: PointerDeviceKind.mouse,
      );
      await tester.pump();
      await gesture.moveBy(const Offset(60, 0));
      await tester.pump();
      await gesture.up();
      await tester.pump();
      FlutterError.onError = previous;

      // Путь действительно пройден: реплика получила очистку и ушла с регистрации.
      expect(probe.cleared, isTrue);
      expect(
        errors.map((e) => e.exception),
        isNot(contains(isA<ConcurrentModificationError>())),
      );
      expect(tester.takeException(), isNull);
    },
  );
}

class _Probe {
  bool cleared = false;
}

/// Selectable, который при первой очистке выделения сам снимается с регистрации
/// (так ведёт себя дочерний контейнер, у которого при очистке пропадает контент).
class _UnregisterOnClear extends LeafRenderObjectWidget {
  const _UnregisterOnClear({required this.probe});

  final _Probe probe;

  static _Probe createProbe() => _Probe();

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderUnregisterOnClear(probe, SelectionContainer.maybeOf(context));

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderUnregisterOnClear renderObject,
  ) {
    if (!renderObject.probe.cleared) {
      renderObject.registrar = SelectionContainer.maybeOf(context);
    }
  }
}

class _RenderUnregisterOnClear extends RenderBox
    with Selectable, SelectionRegistrant, ChangeNotifier {
  _RenderUnregisterOnClear(this.probe, SelectionRegistrar? registrar) {
    this.registrar = registrar;
  }

  final _Probe probe;

  @override
  void performLayout() => size = const Size(200, 20);

  @override
  SelectionResult dispatchSelectionEvent(SelectionEvent event) {
    if (event is ClearSelectionEvent && !probe.cleared) {
      probe.cleared = true;
      registrar = null;
      return SelectionResult.none;
    }
    if (event is SelectionEdgeUpdateEvent) return SelectionResult.next;
    return SelectionResult.none;
  }

  @override
  SelectionGeometry get value =>
      const SelectionGeometry(status: SelectionStatus.none, hasContent: true);

  @override
  List<Rect> get boundingBoxes => [Offset.zero & size];

  @override
  int get contentLength => 0;

  @override
  SelectedContent? getSelectedContent() => null;

  @override
  SelectedContentRange? getSelection() => null;

  @override
  void pushHandleLayers(LayerLink? startHandle, LayerLink? endHandle) {}

  @override
  void dispose() {
    registrar = null;
    super.dispose();
  }
}

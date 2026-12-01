import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import 'package:liza/pages/chat/events/message_content.dart';

// Десктопный страж D2 (Flutter 3.47.9) на НАСТОЯЩЕМ бинаре macOS/Windows, сервер не нужен.
// Проверяет то, что host-тесты не видят:
//  - рендерер: Impeller выключен (`macos/Runner/Info.plist` FLTEnableImpeller=false,
//    `windows/runner/main.cpp` ImpellerSwitch::Disabled). `isShaderFilterSupported`
//    в движке равен флагу Impeller (sky_engine painting.dart);
//  - выделение мышью через несколько сообщений: протяжка от первого пузыря к третьему
//    захватывает текст всех трёх, а циклы «выделил → очистил» не бросают исключений
//    (класс #2115/#2128 — CME в `_flushInactiveSelections` при очистке).
// Пузыри — прод-виджет `CornerTimeLayout` (как в ленте), без Matrix Client.
// Windows-прогон — `scripts/windows-vm/pilot-selection-drag.sh`: release-приложение из этого
// файла, шаги пишутся в `LIZA_PILOT_RESULT`, а третий тест ждёт НАСТОЯЩУЮ мышь ОС — её ведёт
// пробник пилота (SetCursorPos + mouse_event) по координатам из строки `ready-for-mouse`.
//
// ledger:RL-selection-clear-unregister-cme

const _texts = [
  'Первое сообщение для проверки выделения',
  'Второе сообщение посередине ленты',
  'Третье сообщение внизу',
];

Widget _bubble(int i) => Padding(
  padding: const EdgeInsets.symmetric(vertical: 6),
  child: Align(
    alignment: Alignment.topLeft,
    child: Material(
      color: const Color(0xFF4C4B7A),
      child: CornerTimeLayout(
        content: Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 2),
          child: Text(
            _texts[i],
            key: ValueKey('msg$i'),
            style: const TextStyle(fontSize: 16, color: Colors.white),
          ),
        ),
        time: const Text(
          '12:09',
          style: TextStyle(fontSize: 11, color: Colors.white),
        ),
      ),
    ),
  ),
);

final _resultPath = Platform.environment['LIZA_PILOT_RESULT'];

void _step(String message) {
  debugPrint('selection-drag: $message');
  if (_resultPath != null) {
    File(_resultPath!).writeAsStringSync('$message\n', mode: FileMode.append);
  }
}

Future<void> _reported(String name, Future<void> Function() body) async {
  try {
    await body();
    _step('$name OK');
  } catch (e) {
    _step('$name FAIL: $e');
    rethrow;
  }
}

Widget _feed(void Function(String?) onSelected) => MaterialApp(
  home: Scaffold(
    body: SelectionArea(
      onSelectionChanged: (c) => onSelected(c?.plainText),
      child: ListView(
        padding: const EdgeInsets.all(16),
        children: [for (var i = 0; i < _texts.length; i++) _bubble(i)],
      ),
    ),
  ),
);

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  tearDownAll(() => _step('done'));

  // AC:RL-selection-clear-unregister-cme/8
  testWidgets(
    'рендерер десктопа — Skia, Impeller выключен',
    (tester) => _reported('IMPELLER-OFF', () async {
      expect(
        ui.ImageFilter.isShaderFilterSupported,
        isFalse,
        reason: 'Impeller включён на ${Platform.operatingSystem}',
      );
    }),
    skip: !(Platform.isWindows || Platform.isMacOS),
  );

  // AC:RL-selection-clear-unregister-cme/9
  testWidgets(
    'выделение мышью через три сообщения и очистка без исключений',
    (tester) => _reported('DRAG-SYNTH', () => _synthDrag(tester)),
  );

  // Только в пилоте VM: ждём реальную мышь ОС (её ведёт пробник), без неё тест не нужен.
  testWidgets(
    'настоящая мышь ОС выделяет три сообщения',
    (tester) => _reported('DRAG-OSMOUSE', () async {
      binding.shouldPropagateDevicePointerEvents = true;
      String? selected;
      await tester.pumpWidget(_feed((t) => selected = t));
      await tester.pumpAndSettle();
      final dpr = tester.view.devicePixelRatio;
      final a =
          tester.getTopLeft(find.byKey(const ValueKey('msg0'))) +
          const Offset(2, 4);
      final b =
          tester.getBottomRight(find.byKey(const ValueKey('msg2'))) -
          const Offset(2, 4);
      _step(
        'ready-for-mouse ${(a.dx * dpr).round()} ${(a.dy * dpr).round()} '
        '${(b.dx * dpr).round()} ${(b.dy * dpr).round()}',
      );
      for (var i = 0; i < 1200; i++) {
        await tester.pump(const Duration(milliseconds: 100));
        if (_texts.every((t) => (selected ?? '').contains(t.substring(0, 6)))) {
          break;
        }
      }
      for (final t in _texts) {
        expect(selected, contains(t.substring(0, 6)));
      }
      expect(tester.takeException(), isNull);
    }),
    skip: _resultPath == null,
  );
}

Future<void> _synthDrag(WidgetTester tester) async {
  String? selected;
  await tester.pumpWidget(_feed((t) => selected = t));
  await tester.pumpAndSettle();

  final from = tester.getTopLeft(find.byKey(const ValueKey('msg0')));
  final to = tester.getBottomRight(find.byKey(const ValueKey('msg2')));
  final empty =
      tester.getBottomRight(find.byType(ListView)) - const Offset(8, 8);

  for (var round = 0; round < 5; round++) {
    final g = await tester.startGesture(
      from + const Offset(2, 4),
      kind: PointerDeviceKind.mouse,
      buttons: kPrimaryMouseButton,
    );
    await tester.pump();
    // Шагами, как рука: каждый шаг — новый край выделения и очистка неактивных.
    for (var s = 1; s <= 10; s++) {
      await g.moveTo(Offset.lerp(from, to - const Offset(2, 4), s / 10)!);
      await tester.pump(const Duration(milliseconds: 16));
    }
    await g.up();
    await tester.pumpAndSettle();

    for (final t in _texts) {
      expect(selected, contains(t.substring(0, 6)), reason: 'раунд $round');
    }
    expect(tester.takeException(), isNull, reason: 'раунд $round');

    // Клик в пустое место ленты — очистка выделения.
    await tester.tapAt(empty, kind: PointerDeviceKind.mouse);
    await tester.pumpAndSettle();
    expect(selected ?? '', isEmpty, reason: 'раунд $round: не очистилось');
    expect(tester.takeException(), isNull, reason: 'раунд $round');
  }
}

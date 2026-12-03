// Device-flow: порядок вкладок списка чатов меняется зажатием+перетаскиванием
// на РЕАЛЬНОМ экране (ledger:RL-chat-list-filter-reorder).
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:liza/main.dart' as app;

import 'liza_flows.dart';

List<String> _order(WidgetTester tester) {
  final chips = tester.widgetList<FilterChip>(find.byType(FilterChip));
  final e = [
    for (final c in chips)
      (
        c.label is Text ? (c.label as Text).data! : '?',
        tester.getTopLeft(find.byWidget(c)).dx,
      ),
  ]..sort((a, b) => a.$2.compareTo(b.$2));
  return [for (final x in e) x.$1];
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  for (final kind in [PointerDeviceKind.touch]) {
    testWidgets('перестановка вкладок на живом экране ($kind)', (tester) async {
      app.main();
      await tester.ensureLizaHome();
      await tester.waitUntil(find.byType(FilterChip));
      final before = _order(tester);
      // ignore: avoid_print
      print('FLOW before=$before');
      final from = find.text(before[2]);
      final target = tester.getTopLeft(find.text(before[1])) +
          const Offset(-4, 8);
      final g = await tester.startGesture(tester.getCenter(from), kind: kind);
      await tester.pump(kLongPressTimeout + const Duration(milliseconds: 150));
      final s = tester.getCenter(from);
      for (var i = 1; i <= 10; i++) {
        await g.moveTo(Offset.lerp(s, target, i / 10)!);
        await tester.pump(const Duration(milliseconds: 16));
      }
      await g.up();
      await tester.pumpAndSettle(const Duration(milliseconds: 200));
      final after = _order(tester);
      // ignore: avoid_print
      print('FLOW after=$after');
      expect(after, isNot(before), reason: 'порядок вкладок не изменился');
    });
  }
}

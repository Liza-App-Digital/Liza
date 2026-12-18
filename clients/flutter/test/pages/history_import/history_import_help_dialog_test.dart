import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/history_import/history_import_help_dialog.dart';

void main() {
  for (final (width, height, scale, closeKey) in [
    (960.0, 600.0, 1.0, LogicalKeyboardKey.enter),
    (320.0, 340.0, 1.3, LogicalKeyboardKey.escape),
  ]) {
    testWidgets('Справка помещается на ширине ${width.toInt()}', (
      tester,
    ) async {
      tester.view.physicalSize = Size(width, height);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        MaterialApp(
          locale: const Locale('ru'),
          localizationsDelegates: L10n.localizationsDelegates,
          supportedLocales: L10n.supportedLocales,
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(
              context,
            ).copyWith(textScaler: TextScaler.linear(scale)),
            child: child!,
          ),
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () => HistoryImportHelpDialog.open(context),
                child: const Text('Открыть справку'),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Открыть справку'));
      await tester.pumpAndSettle();

      final surface = find
          .descendant(
            of: find.byType(AlertDialog),
            matching: find.byType(Material),
          )
          .first;
      final bounds = tester.getRect(surface);
      expect(bounds.width, lessThanOrEqualTo(440));
      expect(bounds.left, greaterThanOrEqualTo(12));
      expect(bounds.right, lessThanOrEqualTo(width - 12));
      expect(find.text('Между какими группами'), findsOneWidget);
      expect(find.text('Кто может импортировать'), findsOneWidget);
      expect(find.textContaining('Состав целевой группы'), findsNothing);
      expect(find.textContaining('состоять в исходной'), findsNothing);
      expect(find.text('Закрыть').hitTestable(), findsOneWidget);
      expect(tester.takeException(), isNull);

      await tester.sendKeyEvent(closeKey);
      await tester.pumpAndSettle();
      expect(find.byType(HistoryImportHelpDialog), findsNothing);
    });
  }
}

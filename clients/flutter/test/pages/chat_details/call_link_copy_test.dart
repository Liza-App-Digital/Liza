// ledger:RL-call-link-copy
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat_details/chat_details_view.dart';

void main() {
  const url = 'https://telemost.360.yandex.ru/j/3144162634';
  final copied = <String?>[];

  setUp(() {
    copied.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
          if (call.method == 'Clipboard.setData') {
            copied.add((call.arguments as Map)['text'] as String?);
          }
          return null;
        });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null);
  });

  // Узкий экран телефона (320dp) — длинный URL не должен вытеснить иконку.
  Future<void> pumpRow(WidgetTester tester) async {
    tester.view.physicalSize = const Size(320, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        locale: const Locale('ru'),
        home: const Scaffold(body: CallLinkRow(url: url)),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets(
    'AC:RL-call-link-copy/1 иконка копирования видна, с подсказкой «Копировать ссылку»',
    (tester) async {
      await pumpRow(tester);
      final button = find.widgetWithIcon(IconButton, Icons.copy_outlined);
      expect(button, findsOneWidget);
      expect(tester.widget<IconButton>(button).tooltip, 'Копировать ссылку');
      final rect = tester.getRect(button);
      expect(rect.left, greaterThanOrEqualTo(0));
      expect(rect.right, lessThan(tester.getRect(find.text(url)).left + 1));
      expect(rect.width, greaterThanOrEqualTo(40));
    },
  );

  testWidgets(
    'AC:RL-call-link-copy/2 AC:RL-call-link-copy/3 тап по иконке кладёт в буфер ровно URL и показывает снекбар',
    (tester) async {
      await pumpRow(tester);
      await tester.tap(find.byIcon(Icons.copy_outlined));
      await tester.pump();
      expect(copied, [url]);
      expect(find.text('Скопировано в буфер обмена'), findsOneWidget);
    },
  );

  testWidgets('AC:RL-call-link-copy/4 тап по тексту ссылки буфер не трогает', (
    tester,
  ) async {
    await pumpRow(tester);
    expect(find.text(url), findsOneWidget);
    // Тап открывает ссылку через UrlLauncher; в тесте платформенного
    // браузера нет — важно, что копирования не произошло.
    await tester.tap(find.text(url));
    await tester.pump();
    expect(copied, isEmpty);
    expect(find.text('Скопировано в буфер обмена'), findsNothing);
  });
}

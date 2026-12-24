import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:liza/config/themes.dart';
import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat_details/chat_details_view.dart';
import 'package:liza/widgets/app_toast.dart';
import 'package:liza/widgets/copy_toast.dart';

void main() {
  setUp(() {
    AppToastAnchorRegistry.resetForTesting();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
          return null;
        });
  });

  tearDown(() {
    dismissActiveAppToast();
    AppToastAnchorRegistry.resetForTesting();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null);
  });

  testWidgets(
    'showCopyToast показывается над полем ввода с отступом 12 px, не блокирует ввод и гаснет за ~1.5 с',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      final textController = TextEditingController();
      addTearDown(textController.dispose);
      late BuildContext hostContext;

      await tester.pumpWidget(
        MaterialApp(
          locale: const Locale('ru'),
          localizationsDelegates: L10n.localizationsDelegates,
          supportedLocales: L10n.supportedLocales,
          theme: ThemeData(
            useMaterial3: true,
            snackBarTheme: const SnackBarThemeData(
              showCloseIcon: true,
              behavior: SnackBarBehavior.floating,
              width: LizaThemes.columnWidth * 1.5,
            ),
          ),
          home: Scaffold(
            body: Builder(
              builder: (context) {
                hostContext = context;
                return Column(
                  children: [
                    const Expanded(child: SizedBox.shrink()),
                    Padding(
                      padding: const EdgeInsets.all(12),
                      child: AppToastAnchor.composer(
                        child: TextField(
                          key: const ValueKey('bottom_composer'),
                          controller: textController,
                        ),
                      ),
                    ),
                  ],
                );
              },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      showCopyToast(hostContext, 'Ссылка скопирована');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      final pill = find.byKey(const ValueKey('copy_toast_pill'));
      expect(pill, findsOneWidget);
      expect(find.text('Ссылка скопирована'), findsOneWidget);
      expect(find.byType(SnackBar), findsNothing);
      expect(find.byIcon(Icons.close), findsNothing);

      final pillRect = tester.getRect(pill);
      final composerRect = tester.getRect(
        find.byKey(const ValueKey('bottom_composer')),
      );
      // Плашка ровно на 12 px выше верхнего края поля ввода, без перекрытия.
      expect(
        composerRect.top - pillRect.bottom,
        moreOrLessEquals(appToastComposerGap, epsilon: 1.0),
      );
      expect(pillRect.overlaps(composerRect), isFalse);

      // Поле ввода доступно сразу, пока тост ещё на экране.
      await tester.tap(find.byKey(const ValueKey('bottom_composer')));
      await tester.enterText(
        find.byKey(const ValueKey('bottom_composer')),
        'https://example.org/call',
      );
      await tester.pump();
      expect(textController.text, 'https://example.org/call');

      // Через ~1.5 с + анимация скрытия тост исчезает сам.
      await tester.pump(const Duration(milliseconds: 1400));
      await tester.pump(const Duration(milliseconds: 250));
      expect(pill, findsNothing);
      expect(find.text('Ссылка скопирована'), findsNothing);
    },
  );

  testWidgets('повторный showCopyToast заменяет предыдущий без очереди', (
    tester,
  ) async {
    late BuildContext hostContext;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) {
              hostContext = context;
              return const SizedBox.shrink();
            },
          ),
        ),
      ),
    );
    await tester.pump();

    showCopyToast(hostContext, 'Первое');
    await tester.pump();
    expect(find.text('Первое'), findsOneWidget);

    showCopyToast(hostContext, 'Второе');
    await tester.pump();
    expect(find.text('Первое'), findsNothing);
    expect(find.text('Второе'), findsOneWidget);

    await tester.pump(const Duration(milliseconds: 1700));
    await tester.pumpAndSettle();
    expect(find.text('Второе'), findsNothing);
  });

  testWidgets(
    'CallLinkRow копирует ссылку и показывает единый пилл вместо нижнего SnackBar',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        const MaterialApp(
          locale: Locale('ru'),
          localizationsDelegates: L10n.localizationsDelegates,
          supportedLocales: L10n.supportedLocales,
          home: Scaffold(
            body: CallLinkRow(url: 'https://telemost.example.invalid/j/123'),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byIcon(Icons.copy_outlined));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      final pill = find.byKey(const ValueKey('copy_toast_pill'));
      expect(pill, findsOneWidget);
      expect(find.text('Скопировано в буфер обмена'), findsOneWidget);
      expect(find.byType(SnackBar), findsNothing);
      // Без композера на экране плашка внизу с отступом 24 px от края.
      expect(
        800 - tester.getRect(pill).bottom,
        moreOrLessEquals(appToastBottomGap, epsilon: 1.0),
      );
    },
  );
}

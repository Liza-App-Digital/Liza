import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:liza/config/themes.dart';
import 'package:liza/widgets/app_toast.dart';

void main() {
  setUp(AppToastAnchorRegistry.resetForTesting);
  tearDown(() {
    dismissActiveAppToast();
    AppToastAnchorRegistry.resetForTesting();
  });

  const allPlatforms = TargetPlatformVariant({
    TargetPlatform.iOS,
    TargetPlatform.android,
    TargetPlatform.macOS,
    TargetPlatform.windows,
  });

  testWidgets(
    'showAppToast рендерит success/info/error пиллы на 12 px выше поля ввода, по центру колонки чата',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      late BuildContext hostContext;
      final replyOpen = ValueNotifier<bool>(false);
      addTearDown(replyOpen.dispose);

      await tester.pumpWidget(
        MaterialApp(
          themeMode: ThemeMode.dark,
          darkTheme: ThemeData(
            useMaterial3: true,
            colorScheme: ColorScheme.fromSeed(
              brightness: Brightness.dark,
              seedColor: Colors.deepPurple,
            ),
          ),
          home: Scaffold(
            body: Row(
              children: [
                // Имитация левого сайдбара (444 px)
                const SizedBox(width: 444),
                Expanded(
                  child: AppToastAnchor.contentPane(
                    child: Builder(
                      builder: (context) {
                        hostContext = context;
                        return Column(
                          children: [
                            const Expanded(child: SizedBox.shrink()),
                            Padding(
                              padding: const EdgeInsets.all(12),
                              child: AppToastAnchor.composer(
                                child: ValueListenableBuilder<bool>(
                                  valueListenable: replyOpen,
                                  builder: (_, open, _) => Column(
                                    key: const ValueKey('composer_box'),
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      if (open)
                                        const SizedBox(
                                          height: 48,
                                          child: Text('Ответ на сообщение'),
                                        ),
                                      const TextField(
                                        key: ValueKey('composer'),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                          ],
                        );
                      },
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final composerRect = tester.getRect(
        find.byKey(const ValueKey('composer_box')),
      );

      for (final (tone, icon, msg) in [
        (AppToastTone.success, Icons.check_rounded, 'Контакт приглашён'),
        (AppToastTone.info, Icons.info_outline_rounded, 'Опрос закрыт'),
        (AppToastTone.error, Icons.error_outline_rounded, 'Нет доступа'),
      ]) {
        showAppToast(hostContext, msg, tone: tone);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));

        final pillFinder = find.byType(AppToastPill);
        expect(pillFinder, findsOneWidget);
        expect(find.text(msg), findsOneWidget);
        expect(find.byIcon(icon), findsOneWidget);
        expect(find.byType(SnackBar), findsNothing);

        final rect = tester.getRect(pillFinder);
        // Ровно на 12 px выше композера, не перекрывает поле ввода.
        expect(
          composerRect.top - rect.bottom,
          moreOrLessEquals(appToastComposerGap, epsilon: 1.0),
        );
        expect(rect.overlaps(composerRect), isFalse);
        expect(rect.width, lessThanOrEqualTo(420));
        // Центрирование строго по правой колонке чата (не лезет на левый сайдбар 444 px).
        expect(rect.left, greaterThan(444));
        expect(
          rect.center.dx,
          moreOrLessEquals(composerRect.center.dx, epsilon: 1.0),
        );

        if (tone == AppToastTone.error) {
          final material = tester.widget<Material>(
            find.descendant(of: pillFinder, matching: find.byType(Material)),
          );
          final scheme = Theme.of(hostContext).colorScheme;
          expect(material.color, scheme.errorContainer);
        }
      }

      // При открытии панели ответа плашка динамически поднимается выше, сохраняя 12 px.
      replyOpen.value = true;
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      final tallerComposer = tester.getRect(
        find.byKey(const ValueKey('composer_box')),
      );
      final liftedPill = tester.getRect(find.byType(AppToastPill));
      expect(tallerComposer.top, lessThan(composerRect.top));
      expect(
        tallerComposer.top - liftedPill.bottom,
        moreOrLessEquals(appToastComposerGap, epsilon: 1.0),
      );

      // Ошибка держится дольше успеха (~3.5 с) и затем скрывается сама.
      await tester.pump(const Duration(milliseconds: 2200));
      expect(find.text('Нет доступа'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 1600));
      await tester.pumpAndSettle();
      expect(find.byType(AppToastPill), findsNothing);
    },
    variant: allPlatforms,
  );

  testWidgets(
    'на экране без композера (приглашения/настройки) плашка в 24 px от низа по центру правой колонки',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      late BuildContext paneContext;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Row(
              children: [
                const SizedBox(width: 444),
                Expanded(
                  child: AppToastAnchor.contentPane(
                    child: Builder(
                      builder: (ctx) {
                        paneContext = ctx;
                        return const SizedBox.expand();
                      },
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      showAppToast(
        paneContext,
        'Контакт был приглашен в группу',
        tone: AppToastTone.success,
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      final rect = tester.getRect(find.byType(AppToastPill));
      expect(
        800 - rect.bottom,
        moreOrLessEquals(appToastBottomGap, epsilon: 1.0),
      );
      // Центр правой колонки: 444 + (1280 - 444)/2 = 862
      expect(rect.center.dx, moreOrLessEquals(862.0, epsilon: 1.0));

      await tester.pump(const Duration(milliseconds: 2300));
      await tester.pumpAndSettle();
      expect(find.byType(AppToastPill), findsNothing);
    },
    variant: allPlatforms,
  );

  testWidgets(
    'AppToastMessenger переживает Navigator.pop() и показывает тост на корневом Overlay',
    (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => ElevatedButton(
                onPressed: () {
                  Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (pageCtx) => Scaffold(
                        body: ElevatedButton(
                          onPressed: () {
                            final toast = AppToastMessenger.of(pageCtx);
                            Navigator.of(pageCtx).pop();
                            toast.show(
                              'Сохранено после закрытия',
                              tone: AppToastTone.success,
                            );
                          },
                          child: const Text('save_and_pop'),
                        ),
                      ),
                    ),
                  );
                },
                child: const Text('open'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('save_and_pop'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));

      expect(find.byType(AppToastPill), findsOneWidget);
      expect(find.text('Сохранено после закрытия'), findsOneWidget);
      expect(find.byType(SnackBar), findsNothing);

      await tester.pump(const Duration(milliseconds: 2300));
      await tester.pumpAndSettle();
      expect(find.byType(AppToastPill), findsNothing);
    },
    variant: allPlatforms,
  );

  testWidgets(
    'snackBarTheme в LizaThemes использует компактный тёмный/светлый пилл без крестика для нижних плашек',
    (tester) async {
      for (final (size, expectedWidth) in [
        (const Size(1280, 800), 420.0),
        (const Size(390, 844), null),
      ]) {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        late ThemeData built;
        await tester.pumpWidget(
          MaterialApp(
            home: Builder(
              builder: (context) {
                built = LizaThemes.buildTheme(context, Brightness.dark);
                return const SizedBox.shrink();
              },
            ),
          ),
        );
        final sb = built.snackBarTheme;
        expect(sb.behavior, SnackBarBehavior.floating);
        expect(sb.showCloseIcon, isFalse);
        expect(sb.backgroundColor, built.colorScheme.surfaceContainerHighest);
        expect(sb.width, expectedWidth);
      }
      addTearDown(tester.view.reset);
    },
  );

  test(
    'в lib/ не осталось неинтерактивных showSnackBar (кроме разрешённых 4 мест и fallback)',
    () {
      const allowed = {
        'lib/pages/chat/send_file_dialog.dart',
        'lib/pages/chat_list/chat_list.dart',
        'lib/utils/backup_nudge.dart',
        'lib/widgets/app_toast.dart',
        'lib/widgets/update_read_only_bar.dart',
      };
      final unexpected = <String>[];
      for (final entity in Directory('lib').listSync(recursive: true)) {
        if (entity is! File || !entity.path.endsWith('.dart')) continue;
        final rel = entity.path.replaceAll('\\', '/');
        final content = entity.readAsStringSync();
        if (content.contains('showSnackBar(') && !allowed.contains(rel)) {
          unexpected.add(rel);
        }
      }
      expect(unexpected, isEmpty);
    },
  );
}

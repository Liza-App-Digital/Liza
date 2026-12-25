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
    'когда поверх чата открыт другой экран (Детали/Приглашение), скрытый композер в стеке не поднимает плашку',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      late BuildContext detailsContext;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Column(
              children: [
                const Expanded(child: SizedBox.shrink()),
                Builder(
                  builder: (chatCtx) => ElevatedButton(
                    onPressed: () {
                      Navigator.of(chatCtx).push(
                        MaterialPageRoute<void>(
                          builder: (ctx) {
                            detailsContext = ctx;
                            return const Scaffold(body: Text('Детали чата'));
                          },
                        ),
                      );
                    },
                    child: const Text('open_details'),
                  ),
                ),
                const Padding(
                  padding: EdgeInsets.all(12),
                  child: AppToastAnchor.composer(
                    child: SizedBox(height: 110, width: 600),
                  ),
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('open_details'));
      await tester.pumpAndSettle();

      showAppToast(
        detailsContext,
        'Ссылка скопирована',
        tone: AppToastTone.success,
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      final rect = tester.getRect(find.byType(AppToastPill));
      // Не на высоте скрытого композера (110+12+12 = 134 px), а ровно 24 px от низа!
      expect(
        800 - rect.bottom,
        moreOrLessEquals(appToastBottomGap, epsilon: 1.0),
      );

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

  testWidgets(
    'showAppProgressToast парит на 12 px выше поля ввода, обновляет текст без пересоздания и безопасно закрывается',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      late BuildContext hostContext;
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
                const SizedBox(width: 444),
                Expanded(
                  child: AppToastAnchor.contentPane(
                    child: Builder(
                      builder: (context) {
                        hostContext = context;
                        return Column(
                          children: const [
                            Expanded(child: SizedBox.shrink()),
                            Padding(
                              padding: EdgeInsets.all(12),
                              child: AppToastAnchor.composer(
                                child: SizedBox(
                                  key: ValueKey('progress_composer'),
                                  height: 56,
                                  width: double.infinity,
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
        find.byKey(const ValueKey('progress_composer')),
      );
      final handle = showAppProgressToast(
        overlay: Overlay.maybeOf(hostContext, rootOverlay: true),
        fallbackMessenger: ScaffoldMessenger.maybeOf(hostContext),
        initialMessage: 'Подготовка к отправке вложения...',
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      expect(find.byType(SnackBar), findsNothing);
      expect(find.byType(AppToastPill), findsOneWidget);
      expect(find.byType(CircularProgressIndicator), findsOneWidget);
      expect(find.text('Подготовка к отправке вложения...'), findsOneWidget);

      final pillRect = tester.getRect(find.byType(AppToastPill));
      expect(
        composerRect.top - pillRect.bottom,
        moreOrLessEquals(appToastComposerGap, epsilon: 1.0),
      );
      expect(pillRect.overlaps(composerRect), isFalse);
      expect(pillRect.left, greaterThan(444));
      expect(
        pillRect.center.dx,
        moreOrLessEquals(composerRect.center.dx, epsilon: 1.0),
      );

      // Обновление текста не пересоздаёт Element плашки.
      final firstElement = find.byType(AppToastPill).evaluate().single;
      handle.update('Отправка 2 из 4...');
      await tester.pump();
      final afterElement = find.byType(AppToastPill).evaluate().single;
      expect(identical(firstElement, afterElement), isTrue);
      expect(find.text('Отправка 2 из 4...'), findsOneWidget);

      // Если прогресс уже заменили тостом ошибки, старый dismiss() не стирает ошибку.
      showAppToast(
        hostContext,
        'Не удалось отправить',
        tone: AppToastTone.error,
      );
      await tester.pump();
      handle.dismiss();
      await tester.pump();
      expect(find.text('Не удалось отправить'), findsOneWidget);

      // Чистый новый прогресс-тост снимается своим dismiss() сразу.
      final second = showAppProgressToast(
        overlay: Overlay.maybeOf(hostContext, rootOverlay: true),
        initialMessage: 'Сжатие видео 50%',
      );
      await tester.pump();
      expect(find.text('Сжатие видео 50%'), findsOneWidget);
      second.dismiss();
      await tester.pump();
      expect(find.byType(AppToastPill), findsNothing);
    },
    variant: allPlatforms,
  );

  testWidgets(
    'интерактивный AppToast с кнопкой действия парит над композером, не блокирует клики вокруг, срабатывает по тапу и гаснет сам',
    (tester) async {
      tester.view.physicalSize = const Size(375, 667);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      late BuildContext hostContext;
      var actionTaps = 0;
      var backgroundTaps = 0;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) {
                hostContext = context;
                return Column(
                  children: [
                    Expanded(
                      child: Align(
                        alignment: Alignment.topLeft,
                        child: TextButton(
                          key: const ValueKey('bg_btn'),
                          onPressed: () => backgroundTaps++,
                          child: const Text('фон'),
                        ),
                      ),
                    ),
                    const Padding(
                      padding: EdgeInsets.all(12),
                      child: AppToastAnchor.composer(
                        child: SizedBox(
                          key: ValueKey('action_composer'),
                          height: 56,
                          width: double.infinity,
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

      final composerRect = tester.getRect(
        find.byKey(const ValueKey('action_composer')),
      );

      // Проверяем длинный реальный текст бэкап-напоминания на узком 375 px экране (без overflow).
      showAppToast(
        hostContext,
        'Сохраните ключ восстановления — без него зашифрованные чаты не прочитать на новом устройстве.',
        tone: AppToastTone.info,
        actionLabel: 'Сохранить ключ',
        onAction: () => actionTaps++,
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      final pillFinder = find.byType(AppToastPill);
      expect(pillFinder, findsOneWidget);
      expect(find.byType(SnackBar), findsNothing);
      final pillRect = tester.getRect(pillFinder);
      expect(
        composerRect.top - pillRect.bottom,
        moreOrLessEquals(appToastComposerGap, epsilon: 1.0),
      );
      expect(pillRect.overlaps(composerRect), isFalse);

      // Клик по фоновому элементу проходит свободно.
      await tester.tap(find.byKey(const ValueKey('bg_btn')));
      expect(backgroundTaps, 1);

      // Клик по кнопке действия вызывает callback и сразу закрывает плашку.
      await tester.tap(
        find.descendant(of: pillFinder, matching: find.text('Сохранить ключ')),
      );
      await tester.pump();
      expect(actionTaps, 1);
      expect(find.byType(AppToastPill), findsNothing);

      // Без клика плашка с кнопкой всё равно гаснет сама через appToastActionDuration.
      showAppToast(
        hostContext,
        'Чат перемещён в архив',
        tone: AppToastTone.info,
        actionLabel: 'Архив',
        onAction: () => actionTaps++,
      );
      await tester.pump();
      await tester.pump(const Duration(seconds: 2));
      expect(find.byType(AppToastPill), findsOneWidget);
      await tester.pump(const Duration(seconds: 3));
      await tester.pumpAndSettle();
      expect(find.byType(AppToastPill), findsNothing);
      expect(actionTaps, 1);
    },
    variant: allPlatforms,
  );

  test(
    'в lib/ не осталось ни одного showSnackBar кроме no-Overlay fallback в app_toast.dart',
    () {
      const allowed = {'lib/widgets/app_toast.dart'};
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

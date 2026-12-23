// Плашка с кнопкой гаснет сама. С Flutter 3.47 SnackBar с action по умолчанию
// висит до нажатия (`persist = action != null`): «Чат перемещён в архив»
// перекрывала поле ввода в открытом чате (жалоба 21.12, сборка 3836).
//
// ledger:RL-personal-archive
// guard.render:real-widget

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat_list/chat_list.dart';

void main() {
  Future<void> showBar(WidgetTester tester) async {
    late BuildContext listContext;
    final router = GoRouter(
      initialLocation: '/rooms',
      routes: [
        GoRoute(
          path: '/rooms',
          builder: (context, _) {
            listContext = context;
            return const Scaffold(body: Text('список'));
          },
        ),
        GoRoute(
          path: '/chat',
          builder: (_, _) => const Scaffold(body: Text('чат')),
        ),
        GoRoute(
          path: '/rooms/archive',
          builder: (_, _) => const Scaffold(body: Text('экран архива')),
        ),
      ],
    );
    await tester.pumpWidget(
      MaterialApp.router(
        locale: const Locale('ru'),
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        routerConfig: router,
      ),
    );
    await tester.pumpAndSettle();
    showChatArchivedSnackBar(listContext);
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('Чат перемещён в архив'), findsOneWidget);
    // Сразу открыли чат — список размонтирован, плашка ещё видна.
    router.go('/chat');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text('список'), findsNothing);
  }

  testWidgets('AC:RL-personal-archive/13 плашка архива гаснет сама', (
    tester,
  ) async {
    await showBar(tester);
    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();
    expect(find.text('Чат перемещён в архив'), findsNothing);
  });

  testWidgets('AC:RL-personal-archive/13 кнопка «Архив» работает и после ухода '
      'со списка', (tester) async {
    await showBar(tester);
    await tester.tap(find.widgetWithText(SnackBarAction, 'Архив'));
    await tester.pumpAndSettle();
    expect(find.text('экран архива'), findsOneWidget);
  });

  test(
    'AC:RL-personal-archive/13 у каждой плашки с кнопкой persist задан явно',
    () {
      final missing = <String>[];
      var found = 0;
      for (final file in Directory('lib').listSync(recursive: true)) {
        if (file is! File || !file.path.endsWith('.dart')) continue;
        final parts = file.readAsStringSync().split(RegExp(r'\bSnackBar\('));
        for (final part in parts.skip(1)) {
          // Тело вызова — до парной закрывающей скобки.
          var depth = 1, end = 0;
          while (depth > 0 && end < part.length) {
            if (part[end] == '(') depth++;
            if (part[end] == ')') depth--;
            end++;
          }
          final body = part.substring(0, end);
          if (!body.contains('SnackBarAction(')) continue;
          found++;
          if (!body.contains('persist:')) missing.add(file.path);
        }
      }
      expect(found, greaterThanOrEqualTo(3));
      expect(missing, isEmpty);
    },
  );
}

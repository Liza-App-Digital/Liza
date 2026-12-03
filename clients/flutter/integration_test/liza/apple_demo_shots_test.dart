// ВРЕМЕННЫЙ (не коммитить): кадры 03–10 гайда для Apple на настоящем клиенте
// (macOS, APP_ENV=local) против локального стека с засеянными демо-данными
// (/tmp/apple-demo/seed_local.py). Каждый кадр — в своём try/catch.
//
// Запуск:
//  flutter test integration_test/liza/apple_demo_shots_test.dart -d macos \
//    --dart-define=APP_ENV=local --dart-define=E2E_USER1=demoreview \
//    --dart-define=E2E_PASS1=demopass-local-1 \
//    --dart-define=DEMO_TEAM=<roomId> --dart-define=DEMO_DM=<roomId>
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:integration_test/integration_test.dart';

import 'package:liza/main.dart' as app;
import 'package:liza/pages/chat_list/chat_list_body.dart';

import 'liza_flows.dart';

const _team = String.fromEnvironment('DEMO_TEAM');
const _books = String.fromEnvironment('DEMO_BOOKS');

Future<void> _settle(WidgetTester t, [int ms = 1500]) async {
  final end = DateTime.now().add(Duration(milliseconds: ms));
  while (DateTime.now().isBefore(end)) {
    await t.pump(const Duration(milliseconds: 100));
  }
}

GoRouter? _router;

Future<void> snapCandidate(WidgetTester t, String key) async {
  await _settle(t, 600);
  final boundary = t.firstRenderObject<RenderRepaintBoundary>(
    find.byType(RepaintBoundary),
  );
  final image = await boundary.toImage(pixelRatio: t.view.devicePixelRatio);
  final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
  final dir = Directory('/tmp/apple-demo/shots')..createSync(recursive: true);
  File('${dir.path}/$key.png').writeAsBytesSync(bytes!.buffer.asUint8List());
  // ignore: avoid_print
  print('SHOT $key');
}

Future<void> _go(WidgetTester t, String path) async {
  _router!.go(path);
  await _settle(t, 3000);
}

Future<void> _step(String name, Future<void> Function() body) async {
  try {
    await body();
  } catch (e) {
    // ignore: avoid_print
    print('APPLE-SHOT FAIL $name: $e');
  }
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('кадры 03–10', (tester) async {
    app.main();
    await tester.ensureLizaHome();
    await _settle(tester, 6000);
    _router = GoRouter.of(tester.element(find.byType(ChatListViewBody).first));

    await _step('03', () async {
      await snapCandidate(tester, 'apple__03-chat-list');
    });

    await _step('04', () async {
      await _go(tester, '/rooms/$_team');
      await _settle(tester, 3000);
      await snapCandidate(tester, 'apple__04-group');
    });

    await _step('08', () async {
      final msg = find.textContaining('Посмотрела', findRichText: true);
      final target = msg.evaluate().isNotEmpty
          ? msg
          : find.textContaining('.', findRichText: true);
      await tester.longPress(target.first);
      await _settle(tester, 3000);
      await snapCandidate(tester, 'apple__08-report-menu');
      await tester.tapAt(const Offset(5, 5));
      await _settle(tester, 800);
    });

    await _step('09', () async {
      await _go(tester, '/rooms/$_team/details/members');
      await snapCandidate(tester, 'apple__09a-members');
      final anna = find.textContaining('Ольга');
      final who = anna.evaluate().isNotEmpty
          ? anna
          : find.textContaining('(демо)');
      await tester.tap(who.first, warnIfMissed: false);
      await _settle(tester, 1500);
      await snapCandidate(tester, 'apple__09-block');
    });

    await _step('10', () async {
      await _go(tester, '/rooms/settings/security');
      await snapCandidate(tester, 'apple__10a-security');
      await tester.tap(find.text('Удалить аккаунт').first);
      await _settle(tester, 1500);
      await snapCandidate(tester, 'apple__10-delete');
      final cancel = find.text('Отмена');
      if (cancel.evaluate().isNotEmpty) {
        await tester.tap(cancel.first);
        await _settle(tester, 500);
      }
    });

    await _step('10b', () async {
      await _go(tester, '/rooms/settings/security/ignorelist');
      await snapCandidate(tester, 'apple__09b-blocked-list');
    });
  });
}

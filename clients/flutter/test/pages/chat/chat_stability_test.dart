// ledger:RL-ui-crash-roots — живые падения из мониторинга (LABA-3005).
import 'dart:io';
import 'dart:typed_data';

import 'package:cross_file/cross_file.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/config/setting_keys.dart';
import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat/events/message_context_menu.dart';
import 'package:liza/pages/chat/send_file_dialog.dart';
import 'package:liza/widgets/liza_app.dart';

import '../../utils/test_client.dart';

void main() {
  // AC:RL-ui-crash-roots/5
  test('стражи стабильности идут в блокирующем CI', () {
    final ci = File('../../.gitlab-ci.yml').readAsStringSync();
    final start = ci.indexOf('\nflutter-test-stability:');
    expect(start, greaterThan(0));
    final job = ci.substring(start, ci.indexOf('# ═', start));
    expect(job, isNot(contains('allow_failure')));
    for (final path in [
      'test/utils/app_exit/',
      'test/ratchet/',
      'test/native/ios_uiscene_lifecycle_test.dart',
      'test/utils/database_cipher_bootloop_test.dart',
      'test/pages/chat/chat_stability_test.dart',
      'test/pages/chat/mini_app_window_widget_rpc_test.dart',
    ]) {
      expect(job, contains(path), reason: path);
    }
  });

  // AC:RL-ui-crash-roots/1
  test('снимок пузыря любой высоты помещается в 8192 px', () {
    const long = Size(570, 29382);
    for (final dpr in [1.0, 1.25, 2.0, 3.0]) {
      final ratio = snapshotPixelRatio(long, dpr);
      expect(long.longestSide * ratio, lessThanOrEqualTo(8192.0 + 1e-6));
      expect(ratio, lessThanOrEqualTo(dpr));
    }
    expect(snapshotPixelRatio(const Size(300, 80), 2), 2);
  });

  // AC:RL-ui-crash-roots/4
  testWidgets('чат сняли, пока открыт диалог отправки — без падения', (
    tester,
  ) async {
    final client = await tester.runAsync(
      () => prepareTestClient(loggedIn: true),
    );
    final room = Room(id: '!gone:example.invalid', client: client!);
    final chatAlive = ValueNotifier(true);
    BuildContext? outer;
    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('ru'),
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        home: Scaffold(
          body: ValueListenableBuilder(
            valueListenable: chatAlive,
            builder: (_, alive, _) => alive
                ? Builder(
                    builder: (context) {
                      outer = context;
                      return const SizedBox.shrink();
                    },
                  )
                : const SizedBox.shrink(),
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump(const Duration(milliseconds: 500));
    final chatContext = outer!;
    showDialog<void>(
      context: chatContext,
      builder: (_) => SendFileDialog(
        room: room,
        files: [
          XFile.fromData(
            Uint8List.fromList(List<int>.filled(64, 7)),
            mimeType: 'application/pdf',
            path: 'a.pdf',
            name: 'a.pdf',
          ),
        ],
        outerContext: chatContext,
        threadLastEventId: null,
        threadRootEventId: null,
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));

    chatAlive.value = false;
    await tester.pump();
    final l10n = await tester.runAsync(
      () => L10n.delegate.load(const Locale('ru')),
    );
    await tester.tap(find.text(l10n!.send));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(tester.takeException(), isNull);
    await tester.pump(const Duration(seconds: 2));
    await tester.runAsync(() => client.dispose(closeDatabase: true));
  });

  // AC:RL-ui-crash-roots/2 — оверлеи стоят вне Scaffold; без общего Material
  // наведение мыши на InkWell бросает (#2006).
  testWidgets('InkWell без своего Material под LizaApp не бросает', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final store = await AppSettings.init();
    final client = await tester.runAsync(
      () => prepareTestClient(loggedIn: true),
    );
    await tester.pumpWidget(
      LizaApp(
        clients: [client!],
        store: store,
        testWidget: Center(
          child: InkWell(
            onTap: () {},
            child: const SizedBox(width: 40, height: 40),
          ),
        ),
      ),
    );
    for (var i = 0; i < 4; i++) {
      await tester.pump(const Duration(milliseconds: 500));
    }
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    await mouse.moveTo(tester.getCenter(find.byType(InkWell)));
    await tester.pump();
    expect(tester.takeException(), isNull);
    await mouse.removePointer();
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(minutes: 1));
  });
}

// ledger:RL-update-direct-download
//
// LABA-3218: инструкция обновления под устройство и прямая загрузка в окне
// обновления — на РЕАЛЬНОМ UpdateGate (подменены только контроллер, платформа
// и url_launcher).
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
// ignore: depend_on_referenced_packages
import 'package:url_launcher_platform_interface/link.dart';
// ignore: depend_on_referenced_packages
import 'package:url_launcher_platform_interface/url_launcher_platform_interface.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/utils/update_policy.dart';
import 'package:liza/widgets/update_gate.dart';

class _FakeLauncher extends UrlLauncherPlatform {
  final launched = <String>[];

  @override
  LinkDelegate? get linkDelegate => null;

  @override
  Future<bool> canLaunch(String url) async => true;

  @override
  Future<bool> launchUrl(String url, LaunchOptions options) async {
    launched.add(url);
    return true;
  }
}

UpdatePolicy _policy(UpdateStage stage, {String? download}) => UpdatePolicy(
  stage: stage,
  latestBuild: 3780,
  updateUrl: 'https://disk.test/folder',
  downloadUrl: download,
  deadlineAt: DateTime.utc(2026, 11, 8, 12),
  serverNow: DateTime.utc(2026, 11, 2, 12),
);

void main() {
  late UpdatePolicyController controller;
  late _FakeLauncher launcher;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    controller = UpdatePolicyController(await SharedPreferences.getInstance());
    UpdatePolicyController.current.value = UpdatePolicy.none;
    launcher = _FakeLauncher();
    UrlLauncherPlatform.instance = launcher;
  });

  tearDown(() => UpdatePolicyController.current.value = UpdatePolicy.none);

  Future<void> show(
    WidgetTester tester,
    UpdatePlatform platform,
    UpdateStage stage, {
    String? download,
  }) async {
    // Экран прокручивается; в тесте даём высоту, чтобы кнопки были под тапом.
    tester.view.physicalSize = const Size(800, 2000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    // Мягкий экран показывается раз в сутки — каждому показу своя память.
    SharedPreferences.setMockInitialValues({});
    controller = UpdatePolicyController(await SharedPreferences.getInstance());
    UpdatePolicyController.current.value = UpdatePolicy.none;
    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('ru'),
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        home: UpdateGate(
          key: UniqueKey(),
          controller: controller,
          hasActiveCall: () => false,
          platform: platform,
          child: const Scaffold(body: SizedBox()),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await controller.applyFetched(_policy(stage, download: download), 3771);
    // Не pumpAndSettle: пока экран виден, идёт периодический опрос «занят».
    await tester.pump();
  }

  const markers = {
    UpdatePlatform.android: 'разрешите установку',
    UpdatePlatform.windows: 'Windows защитила компьютер',
    UpdatePlatform.apple: 'TestFlight',
  };

  // AC:RL-update-direct-download/1
  // AC:RL-update-direct-download/2
  // AC:RL-update-direct-download/3
  testWidgets('∀ платформ × этапов: видна инструкция ТОЛЬКО своей платформы', (
    tester,
  ) async {
    for (final platform in markers.keys) {
      for (final stage in [UpdateStage.soft, UpdateStage.hard]) {
        await show(tester, platform, stage);
        for (final entry in markers.entries) {
          final text = find.textContaining(entry.value, findRichText: true);
          expect(
            text,
            entry.key == platform ? findsWidgets : findsNothing,
            reason: '${platform.name}/${stage.name} marker ${entry.key.name}',
          );
        }
        expect(
          find.byKey(Key('update_instructions_${platform.name}')),
          findsOneWidget,
        );
        UpdatePolicyController.current.value = UpdatePolicy.none;
        await tester.pump();
      }
    }
  });

  // AC:RL-update-direct-download/4
  test('тексты инструкций есть на русском и английском', () {
    const keys = [
      'updateStepsTitle',
      'updateStepsAndroid1',
      'updateStepsAndroid2',
      'updateStepsAndroid3',
      'updateStepsWindows1',
      'updateStepsWindows2',
      'updateStepsWindows3',
      'updateStepsApple1',
      'updateStepsApple2',
      'updateDownloadStarted',
    ];
    final ru =
        jsonDecode(File('lib/l10n/intl_ru.arb').readAsStringSync())
            as Map<String, dynamic>;
    final en =
        jsonDecode(File('lib/l10n/intl_en.arb').readAsStringSync())
            as Map<String, dynamic>;
    for (final k in keys) {
      expect((ru[k] as String?)?.trim(), isNotEmpty, reason: 'ru $k');
      expect((en[k] as String?)?.trim(), isNotEmpty, reason: 'en $k');
      expect(ru[k], isNot(en[k]), reason: '$k не переведён');
    }
  });

  // AC:RL-update-direct-download/5
  // AC:RL-update-direct-download/6
  for (final platform in [UpdatePlatform.android, UpdatePlatform.windows]) {
    testWidgets('${platform.name}: «Обновить» качает файл и пишет подсказку', (
      tester,
    ) async {
      final url = 'https://versions.test/download/${platform.name}';
      await show(tester, platform, UpdateStage.hard, download: url);
      expect(find.byKey(const Key('update_gate_download_hint')), findsNothing);
      await tester.tap(find.byKey(const Key('update_gate_update')));
      await tester.pump();
      expect(launcher.launched, [url]);
      expect(
        find.text('Файл скачивается — когда загрузится, откройте его.'),
        findsOneWidget,
      );
    });
  }

  // AC:RL-update-direct-download/7
  testWidgets(
    'Apple: «Обновить» открывает ссылку обновления, без подсказки загрузки',
    (tester) async {
      await show(
        tester,
        UpdatePlatform.apple,
        UpdateStage.hard,
        download: 'https://versions.test/download/ios',
      );
      await tester.tap(find.byKey(const Key('update_gate_update')));
      await tester.pump();
      expect(launcher.launched, ['https://disk.test/folder']);
      expect(find.byKey(const Key('update_gate_download_hint')), findsNothing);
    },
  );

  // AC:RL-update-direct-download/8
  testWidgets('Android без download_url (старый сервер) — прежняя ссылка', (
    tester,
  ) async {
    await show(tester, UpdatePlatform.android, UpdateStage.soft);
    await tester.tap(find.byKey(const Key('update_gate_update')));
    await tester.pump();
    expect(launcher.launched, ['https://disk.test/folder']);
  });
}

// ledger:RL-etalon-client-points
import 'dart:convert';

import 'package:flutter/material.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/utils/journey.dart';
import 'package:liza/utils/update_policy.dart';
import 'package:liza/utils/voice_recording_guard.dart';
import 'package:liza/widgets/update_gate.dart';

import 'media_qoe_test_support.dart';

const _updateFields = {
  'attempt_id', 'kind', 'outcome', 'ts_ms', 'net', //
  'from_build', 'to_build', 'mandatory', 'prompt_age_ms',
};

UpdatePolicy _policy(UpdateStage stage) => UpdatePolicy(
  stage: stage,
  latestBuild: 3780,
  updateUrl: 'https://apk.test/liza.apk',
  softAt: DateTime.utc(2026, 11, 1, 12),
  deadlineAt: DateTime.utc(2026, 11, 8, 12),
  serverNow: DateTime.utc(2026, 11, 2, 12),
);

void main() {
  late RecordingSink sink;
  var local = DateTime.utc(2026, 11, 2, 12);

  setUp(() {
    sink = RecordingSink();
    Journey.sink = sink;
    Journey.resetForTest();
    UpdatePolicyController.resetJourneyForTest();
    UpdatePolicyController.current.value = UpdatePolicy.none;
    VoiceRecordingGuard.notifier.value = null;
    local = DateTime.utc(2026, 11, 2, 12);
  });

  tearDown(() {
    Journey.sink = null;
    UpdatePolicyController.current.value = UpdatePolicy.none;
  });

  Future<UpdatePolicyController> controller([
    Map<String, Object> prefs = const {},
  ]) async {
    SharedPreferences.setMockInitialValues(prefs);
    return UpdatePolicyController(
      await SharedPreferences.getInstance(),
      clock: () => local,
    );
  }

  List<Map<String, Object>> updates() =>
      sink.finishes.where((e) => e['kind'] == 'app_update').toList();

  test('prompted запоминает ожидание; новая сборка ≥ to → updated', () async {
    var c = await controller();
    await c.applyFetched(_policy(UpdateStage.soft), 3771);
    c.journeyPrompted(mandatory: false);
    final prompted = updates().single;
    expect(prompted['outcome'], 'prompted');
    expect(prompted['from_build'], 3771);
    expect(prompted['to_build'], 3780);
    expect(prompted['mandatory'], false);
    expect(prompted['prompt_age_ms'], const Duration(days: 1).inMilliseconds);
    // AC:RL-etalon-client-points/2
    expect(_updateFields.containsAll(prompted.keys), isTrue);

    final prefs = await SharedPreferences.getInstance();
    final saved = prefs.getString(UpdatePolicyController.journeyPendingKey);
    expect(saved, isNotNull);

    // «Перезапуск» новой сборкой через 3 часа.
    local = local.add(const Duration(hours: 3));
    c = await controller({UpdatePolicyController.journeyPendingKey: saved!});
    await c.applyUnavailable(3780);
    final updated = updates().last;
    expect(updated['outcome'], 'updated');
    expect(updated['from_build'], 3771);
    expect(updated['to_build'], 3780);
    expect(updated['prompt_age_ms'], const Duration(hours: 3).inMilliseconds);
    expect(
      (await SharedPreferences.getInstance()).getString(
        UpdatePolicyController.journeyPendingKey,
      ),
      isNull,
    );
  });

  test('сборка ниже ожидаемой — updated нет, ожидание живо', () async {
    final pending = jsonEncode({'from': 3771, 'to': 3780, 'at': 0});
    final c = await controller({
      UpdatePolicyController.journeyPendingKey: pending,
    });
    await c.applyFetched(_policy(UpdateStage.soft), 3775);
    expect(updates(), isEmpty);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString(UpdatePolicyController.journeyPendingKey), pending);
  });

  test('повторный показ не сдвигает время первого показа', () async {
    final c = await controller();
    await c.applyFetched(_policy(UpdateStage.soft), 3771);
    c.journeyPrompted(mandatory: false);
    local = local.add(const Duration(hours: 5));
    c.journeyPrompted(mandatory: false);
    final prefs = await SharedPreferences.getInstance();
    final pending =
        jsonDecode(prefs.getString(UpdatePolicyController.journeyPendingKey)!)
            as Map<String, dynamic>;
    expect(pending['at'], DateTime.utc(2026, 11, 2, 12).millisecondsSinceEpoch);
  });

  test('blocked — один раз за запуск, сколько бы ни опрашивали', () async {
    final c = await controller();
    await c.applyFetched(_policy(UpdateStage.hard), 3771);
    await c.applyFetched(_policy(UpdateStage.hard), 3771);
    final blocked = updates().where((e) => e['outcome'] == 'blocked');
    expect(blocked, hasLength(1));
    expect(blocked.single['mandatory'], true);
  });

  test('плашка: один prompted за запуск на этап и сборку', () async {
    final c = await controller();
    await c.applyFetched(_policy(UpdateStage.announce), 3771);
    c.journeyBannerPrompted();
    c.journeyBannerPrompted();
    expect(updates(), hasLength(1));
  });

  // AC:RL-etalon-client-points/1
  test('record-only: в приёмник не уходит ни одной открытой записи', () async {
    final c = await controller();
    await c.applyFetched(_policy(UpdateStage.hard), 3771);
    c.journeyPrompted(mandatory: true);
    c.journeyDeferred(mandatory: true);
    expect(sink.opens, isEmpty);
  });

  group('экран обновления', () {
    late UpdatePolicyController c;

    Future<void> pumpGate(WidgetTester tester) async {
      c = await controller();
      await tester.pumpWidget(
        MaterialApp(
          locale: const Locale('ru'),
          localizationsDelegates: L10n.localizationsDelegates,
          supportedLocales: L10n.supportedLocales,
          home: UpdateGate(
            controller: c,
            hasActiveCall: () => false,
            platform: UpdatePlatform.other,
            child: const Scaffold(body: TextField(key: Key('composer'))),
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    testWidgets('prompted один раз на показ, не на каждый rebuild', (
      tester,
    ) async {
      await pumpGate(tester);
      await c.applyFetched(_policy(UpdateStage.hard), 3771);
      await tester.pump();
      expect(find.byKey(const Key('update_gate_hard')), findsOneWidget);
      // Повторные ответы сервера и перерисовки — тот же показ.
      await c.applyFetched(_policy(UpdateStage.hard), 3771);
      await tester.pump();
      await tester.tap(find.byKey(const Key('update_gate_help')));
      await tester.pump();
      final prompted = updates().where((e) => e['outcome'] == 'prompted');
      expect(prompted, hasLength(1));
      expect(prompted.single['mandatory'], true);

      await tester.tap(find.byKey(const Key('update_gate_view_chats')));
      await tester.pump();
      expect(updates().last['outcome'], 'deferred');
      expect(updates().last['mandatory'], true);
    });

    testWidgets('«Позже» на мягком — deferred', (tester) async {
      await pumpGate(tester);
      await c.applyFetched(_policy(UpdateStage.soft), 3771);
      await tester.pump();
      await tester.tap(find.byKey(const Key('update_gate_later')));
      await tester.pumpAndSettle();
      expect(updates().map((e) => e['outcome']), ['prompted', 'deferred']);
      expect(updates().last['mandatory'], false);
    });
  });
}

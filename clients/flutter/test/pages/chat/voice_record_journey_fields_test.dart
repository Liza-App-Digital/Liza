// «Эталон» VOICE-RECORD: поля целостности записи, заявленные в серверной схеме
// (etalon_protocol.KINDS['voice_record']) — rms_silent, first_level_ms,
// interruptions. Без них тихий «пшик» на Android/Web неотличим от нормы (F13
// плана LABA-3012).
//
// ledger:RL-voice-record-journey-fields

// ignore_for_file: depend_on_referenced_packages

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:matrix/matrix.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:record/record.dart';
import 'package:wakelock_plus/wakelock_plus.dart';
import 'package:wakelock_plus_platform_interface/wakelock_plus_platform_interface.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat/recording_view_model.dart';
import 'package:liza/pages/chat/scheduled_media_retry.dart';
import 'package:liza/utils/journey.dart';
import 'package:liza/utils/media_qoe_session.dart';
import 'package:liza/utils/voice_file_probe.dart';
import 'package:liza/utils/voice_recording_guard.dart';
import '../../utils/test_client.dart';

class _Recorder implements AudioRecorder {
  _Recorder(this.level);

  /// Текущий уровень в dBFS — тест меняет его посреди записи.
  double level;
  int stopCalls = 0;

  @override
  Future<bool> hasPermission() async => true;

  @override
  Future<bool> isEncoderSupported(AudioEncoder encoder) async => true;

  @override
  Future<void> start(RecordConfig config, {required String path}) async {}

  @override
  Future<String?> stop() async {
    stopCalls++;
    return '/tmp/recording1.m4a';
  }

  @override
  Future<void> cancel() async {}

  @override
  Future<Amplitude> getAmplitude() async =>
      Amplitude(current: level, max: level);

  @override
  Future<void> dispose() async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Sink implements MediaQoeSink {
  final done = <Map<String, Object>>[];

  @override
  void opened(Map<String, Object> event) {}

  @override
  void finished(Map<String, Object> event) => done.add(event);

  @override
  void dropped(String attemptId) {}
}

class _FakeWakelock extends WakelockPlusPlatformInterface
    with MockPlatformInterfaceMixin {
  @override
  Future<void> toggle({required bool enable}) async {}

  @override
  Future<bool> get enabled async => false;
}

class _FakePathProvider extends PathProviderPlatform
    with MockPlatformInterfaceMixin {
  @override
  Future<String?> getTemporaryPath() async => '/tmp';
}

void main() {
  group('VoiceLevelStats', () {
    test('AC-1: first_level_ms — время первого тика выше порога, '
        '∀ {сразу, с задержкой, никогда}', () {
      // AC:RL-voice-record-journey-fields/1
      final immediate = VoiceLevelStats()..add(-30, 100);
      expect(immediate.fields['first_level_ms'], 100);

      final delayed = VoiceLevelStats();
      for (var t = 100; t <= 1500; t += 100) {
        delayed.add(t < 800 ? -160 : -40, t);
      }
      expect(delayed.fields['first_level_ms'], 800);

      final never = VoiceLevelStats();
      for (var t = 100; t <= 1500; t += 100) {
        never.add(-160, t);
      }
      expect(never.fields.containsKey('first_level_ms'), isFalse);
    });

    test('AC-2: rms_silent — true только если за ≥1 с ни одного тика выше '
        'порога; короче секунды поле не шлём', () {
      // AC:RL-voice-record-journey-fields/2
      VoiceLevelStats feed(List<double> levels) {
        final s = VoiceLevelStats();
        for (var i = 0; i < levels.length; i++) {
          s.add(levels[i], (i + 1) * 100);
        }
        return s;
      }

      expect(feed(List.filled(10, -160)).fields['rms_silent'], isTrue);
      // Мёртвый вход с шумом АЦП около -90 — тоже тишина.
      expect(feed(List.filled(30, -90)).fields['rms_silent'], isTrue);
      expect(
        feed([...List.filled(29, -160), -45]).fields['rms_silent'],
        isFalse,
      );
      expect(
        feed(List.filled(9, -160)).fields.containsKey('rms_silent'),
        isFalse,
      );
      // NaN/∞ от плагина — не «уровень».
      expect(
        feed([
          ...List.filled(10, double.nan),
          double.infinity,
        ]).fields['rms_silent'],
        isTrue,
      );
    });
  });

  group('RecordingViewModel → журнал voice_record', () {
    late Room room;
    late _Sink sink;

    setUpAll(() async {
      wakelockPlusPlatformInstance = _FakeWakelock();
      PathProviderPlatform.instance = _FakePathProvider();
      room = Room(
        id: '!voice:example.invalid',
        client: await prepareTestClient(loggedIn: true),
      );
    });

    setUp(() {
      Journey.resetForTest();
      sink = _Sink();
      Journey.sink = sink;
    });

    tearDown(() {
      Journey.sink = null;
      VoiceRecordingGuard.notifier.value = null;
    });

    Future<RecordingViewModelState> pumpModel(
      WidgetTester tester,
      _Recorder recorder,
    ) async {
      late RecordingViewModelState state;
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: L10n.localizationsDelegates,
          supportedLocales: L10n.supportedLocales,
          locale: const Locale('ru'),
          home: Scaffold(
            body: RecordingViewModel(
              createRecorder: () => recorder,
              probeFile: (_) async => VoiceFileInfo(
                codec: 'mp4a',
                duration: const Duration(seconds: 3),
                sampleRate: 44100,
                channels: 1,
                sizeBytes: 30000,
              ),
              builder: (context, s) {
                state = s;
                return Text(s.isRecording ? 'recording' : 'idle');
              },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      return state;
    }

    Future<Map<String, Object>> recordAndSend(
      WidgetTester tester,
      RecordingViewModelState state,
      _Recorder recorder, {
      required Future<void> Function() during,
    }) async {
      await tester.runAsync(() => state.startRecording(room.client));
      await tester.pump();
      await tester.runAsync(during);
      await tester.runAsync(() async {
        state.stopAndSend((_, _, _, _) async {});
        await Future<void>.delayed(const Duration(milliseconds: 50));
      });
      await tester.pump();
      final events = sink.done
          .where((e) => e['kind'] == 'voice_record')
          .toList();
      expect(events, hasLength(1));
      return events.single;
    }

    // ledger:RL-scheduled-messages
    testWidgets('отмена retry сохраняет голос и исходную операцию очереди', (
      tester,
    ) async {
      final recorder = _Recorder(-35);
      final state = await pumpModel(tester, recorder);
      await tester.runAsync(() => state.startRecording(room.client));
      var attempts = 0;
      late Future<void> firstSend;
      await tester.runAsync(() async {
        firstSend = state.stopAndSend((path, _, _, _) async {
          attempts++;
          if (attempts > 1) return;
          final saved = await retryScheduledMedia(state.context, () async {
            throw StateError('offline');
          });
          if (!saved) throw StateError('scheduled_voice_not_confirmed');
        });
        await Future<void>.delayed(const Duration(milliseconds: 50));
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      await tester.tap(find.text(L10n.of(state.context).cancel));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      await tester.runAsync(() => firstSend);
      expect(state.hasPendingSend, isTrue);
      expect(state.isRecording, isTrue);
      expect(state.isSending, isFalse);
      await tester.runAsync(
        () => state.stopAndSend((_, _, _, _) async {
          fail('Повтор должен сохранить исходный callback/ID очереди');
        }),
      );
      await tester.pump();
      expect(attempts, 2);
      expect(recorder.stopCalls, 1);
      expect(state.hasPendingSend, isFalse);
      expect(state.isRecording, isFalse);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('AC-3: отправленная запись несёт first_level_ms, '
        'rms_silent=false и interruptions по числу уходов в фон', (
      tester,
    ) async {
      // AC:RL-voice-record-journey-fields/3
      final recorder = _Recorder(-160);
      final state = await pumpModel(tester, recorder);
      final event = await recordAndSend(
        tester,
        state,
        recorder,
        during: () async {
          await Future<void>.delayed(const Duration(milliseconds: 450));
          recorder.level = -35;
          state.didChangeAppLifecycleState(AppLifecycleState.inactive);
          state.didChangeAppLifecycleState(AppLifecycleState.paused);
          state.didChangeAppLifecycleState(AppLifecycleState.resumed);
          state.didChangeAppLifecycleState(AppLifecycleState.paused);
          state.didChangeAppLifecycleState(AppLifecycleState.resumed);
          await Future<void>.delayed(const Duration(milliseconds: 900));
        },
      );

      expect(event['outcome'], 'sent');
      expect(event['interruptions'], 2);
      expect(event['rms_silent'], isFalse);
      final first = event['first_level_ms'] as int;
      expect(first, greaterThanOrEqualTo(300));
      expect(first, lessThan(1300));
    });

    testWidgets('AC-4: запись, где микрофон молчал всю дорогу — '
        'rms_silent=true, first_level_ms нет, interruptions=0', (tester) async {
      // AC:RL-voice-record-journey-fields/4
      final recorder = _Recorder(-160);
      final state = await pumpModel(tester, recorder);
      final event = await recordAndSend(
        tester,
        state,
        recorder,
        during: () => Future<void>.delayed(const Duration(milliseconds: 1400)),
      );

      expect(event['rms_silent'], isTrue);
      expect(event.containsKey('first_level_ms'), isFalse);
      expect(event['interruptions'], 0);
    });

    testWidgets('AC-5: уход в фон до старта и после отправки не считается; '
        'отмена несёт счётчик', (tester) async {
      // AC:RL-voice-record-journey-fields/5
      final recorder = _Recorder(-40);
      final state = await pumpModel(tester, recorder);
      state.didChangeAppLifecycleState(AppLifecycleState.paused);

      await tester.runAsync(() => state.startRecording(room.client));
      await tester.pump();
      state.didChangeAppLifecycleState(AppLifecycleState.paused);
      state.cancel();
      await tester.pump();
      state.didChangeAppLifecycleState(AppLifecycleState.paused);

      final event = sink.done.single;
      expect(event['outcome'], 'canceled');
      expect(event['interruptions'], 1);
    });
  });
}

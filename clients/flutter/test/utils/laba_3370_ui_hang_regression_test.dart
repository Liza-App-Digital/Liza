// ignore_for_file: depend_on_referenced_packages

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';
// ignore: implementation_imports
import 'package:matrix/src/models/timeline_chunk.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat/scheduled_messages_page.dart';
import 'package:liza/utils/app_exit/app_exit_tracker.dart';
import 'package:liza/utils/file_logger.dart';
import 'package:liza/utils/read_marker_target.dart';
import 'package:liza/utils/scheduled_messages.dart';
import 'package:liza/utils/screen_lock_state.dart';
import 'package:liza/utils/ui_responsiveness_monitor.dart';

import 'test_client.dart';

class _FakeScheduledService extends ScheduledMessages {
  _FakeScheduledService(super.room);

  int countCalls = 0;
  int listCalls = 0;
  int returnedCount = 2;

  @override
  Future<int> count() async {
    countCalls++;
    return returnedCount;
  }

  @override
  Future<List<ScheduledMessage>> list() async {
    listCalls++;
    return [
      ScheduledMessage(
        id: 's1',
        version: 1,
        status: 'pending',
        type: EventTypes.Message,
        content: {'msgtype': 'm.text', 'body': 'scheduled'},
        sendAt: DateTime.now().add(const Duration(hours: 1)).millisecondsSinceEpoch,
      ),
    ];
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('LABA-3370 A5 — UiResponsivenessMonitor (сон vs активное зависание)', () {
    setUp(() {
      ScreenLockState.reset();
      UiResponsivenessMonitor.instance.resetForTest();
    });

    tearDown(() {
      UiResponsivenessMonitor.instance.resetForTest();
      ScreenLockState.reset();
    });

    test('различает все классы пауз >= 5 с и обновляет Sentry scope tags', () {
      var monoMs = 0;
      var wallMs = 1700000000000;
      final scopeUpdates = <Map<String, String>>[];
      final pauses = <UiPauseRecord>[];

      final monitor = UiResponsivenessMonitor.instance;
      monitor.monotonicClockMs = () => monoMs;
      monitor.wallClock = () => DateTime.fromMillisecondsSinceEpoch(wallMs);
      monitor.scopeTagWriter = scopeUpdates.add;
      monitor.onPauseRecorded = pauses.add;

      monitor.start(desktop: true, bindWidgets: false, startTimer: false);
      monitor.onLifecycleChanged(AppLifecycleState.resumed);
      expect(scopeUpdates.last['liza.ui_lifecycle'], 'resumed');
      expect(scopeUpdates.last['liza.screen_locked'], 'false');

      // 1. Нормальный активный тик (500 мс) — добавляется в activeUsageMs.
      monoMs += 500;
      wallMs += 500;
      expect(monitor.evaluateTick(), isNull);
      expect(monitor.snapshot().activeUsageMs, 500);

      // 2. Настоящее зависание активного UI (5400 мс без дрейфа часов).
      monoMs += 5400;
      wallMs += 5400;
      final activeHang = monitor.evaluateTick();
      expect(activeHang?.classification, UiPauseClass.activeHang);
      expect(activeHang?.durationMs, 5400);

      // 3. Сон ОС: настенные часы прыгнули на 60 с при 100 мс монотонных.
      monoMs += 100;
      wallMs += 60000;
      final sleepPause = monitor.evaluateTick();
      expect(sleepPause?.classification, UiPauseClass.sleepResume);

      // 4. Пробуждение (postWake grace window 15 с).
      ScreenLockState.notifyWake();
      expect(scopeUpdates.last['liza.post_wake'], 'true');
      monoMs += 5100;
      wallMs += 5100;
      final postWakePause = monitor.evaluateTick();
      expect(postWakePause?.classification, UiPauseClass.postWake);

      // 5. Выход из post-wake нормальными тиками + десктопное окно без фокуса -> inactiveVisible.
      for (var i = 0; i < 40; i++) {
        monoMs += 500;
        wallMs += 500;
        expect(monitor.evaluateTick(), isNull);
      }
      monitor.onLifecycleChanged(AppLifecycleState.inactive);
      monoMs += 5200;
      wallMs += 5200;
      final inactivePause = monitor.evaluateTick();
      expect(inactivePause?.classification, UiPauseClass.inactiveVisible);

      // 6. Скрытое окно / фон -> backgroundPause.
      monitor.onLifecycleChanged(AppLifecycleState.hidden);
      monoMs += 6000;
      wallMs += 6000;
      final bgPause = monitor.evaluateTick();
      expect(bgPause?.classification, UiPauseClass.backgroundPause);

      final snap = monitor.snapshot();
      expect(snap.activeHangCount, 1);
      expect(snap.maxActivePauseMs, 5400);
      expect(snap.sleepOrBackgroundCount, greaterThanOrEqualTo(3));
      expect(pauses, isNotEmpty);
    });

    test('на iOS inactive классифицируется как backgroundPause, а не activeHang', () {
      final cls = UiResponsivenessMonitor.classifyPause(
        lifecycle: AppLifecycleState.inactive,
        isDesktop: false,
        screenLocked: false,
        systemSleeping: false,
        inPostWakeWindow: false,
        monotonicDeltaMs: 5500,
        wallDeltaMs: 5500,
      );
      expect(cls, UiPauseClass.backgroundPause);
    });
  });

  group('LABA-3370 A3 — Async FileLogger & AppExitTracker dedup', () {
    test(
      'FileLogger пишет асинхронно, изолирует ошибку зеркала и синхронизирует readLogsText/tailText/logXFiles',
      () async {
        final tempDir = await Directory.systemTemp.createTemp('liza_logger_');
        addTearDown(() async {
          await FileLogger.instance.resetForTest();
          if (await tempDir.exists()) await tempDir.delete(recursive: true);
        });

        final primary = File('${tempDir.path}/liza.log');
        // Делаем путь зеркала директорией — запись в него гарантированно упадёт.
        final brokenDocs = Directory('${tempDir.path}/broken_docs');
        await brokenDocs.create();

        FileLogger.instance.initForTest(
          logFile: primary,
          docsLogFile: File(brokenDocs.path),
        );

        FileLogger.instance.log('INFO', 'first-line');
        FileLogger.instance.log('WARN', 'second-line');

        final text = await FileLogger.instance.readLogsText();
        expect(text, contains('first-line'));
        expect(text, contains('second-line'));

        final tail = await FileLogger.instance.tailText(4096);
        expect(tail, contains('second-line'));

        final xfiles = await FileLogger.instance.logXFiles();
        expect(xfiles.map((f) => f.path), contains(primary.path));
      },
    );

    test(
      'AppExitTracker не пишет лишний раз на диск при неизменном fg, но сбрасывает clean на resumed',
      () async {
        final tempDir = await Directory.systemTemp.createTemp('liza_exit_');
        addTearDown(() async {
          if (await tempDir.exists()) await tempDir.delete(recursive: true);
        });
        final file = File('${tempDir.path}/exit.json');
        final tracker = AppExitTracker(file);
        tracker.begin(build: 3843);

        final beforeStat = await file.stat();
        // Повторный вызов foreground(true) при fg уже == true — no-op.
        tracker.foreground(true);
        final sameStat = await file.stat();
        expect(sameStat.modified, beforeStat.modified);

        // clean() → resumed должен записать снятие clean даже при fg == true!
        tracker.clean();
        tracker.foreground(true, resumed: true);
        final content = await file.readAsString();
        expect(content, isNot(contains('"clean":true')));
      },
    );

    test(
      'FileLogger учитывает UTF-8 байты для кириллицы при лимите очереди и не роняет процесс',
      () async {
        final tempDir = await Directory.systemTemp.createTemp('liza_cyr_');
        addTearDown(() async {
          await FileLogger.instance.resetForTest();
          if (await tempDir.exists()) await tempDir.delete(recursive: true);
        });
        final primary = File('${tempDir.path}/liza.log');
        FileLogger.instance.initForTest(logFile: primary);

        // Кириллица: 2 байта UTF-8 на символ; 1.1M символов > 2 MiB UTF-8 cap.
        final cyrLine = 'Ж' * 400000;
        FileLogger.instance.log('INFO', cyrLine);
        FileLogger.instance.log('INFO', cyrLine);
        FileLogger.instance.log('INFO', cyrLine);
        await FileLogger.instance.flush();

        final size = await primary.length();
        expect(
          size,
          lessThanOrEqualTo(2 * 1024 * 1024),
          reason: 'UTF-8 квота буфера не должна пропускать кириллицу выше 2 MiB',
        );
      },
    );

    test(
      'UiResponsivenessMonitor сбрасывает liza.post_wake после 15с без смены lifecycle '
      'и не путает возврат из фона в середине тика с activeHang',
      () {
        var monoMs = 1000;
        var wallMs = 1700000000000;
        var lastTags = <String, String>{};
        final monitor = UiResponsivenessMonitor.instance;
        monitor.resetForTest();
        monitor.monotonicClockMs = () => monoMs;
        monitor.wallClock = () => DateTime.fromMillisecondsSinceEpoch(wallMs);
        monitor.scopeTagWriter = (tags) => lastTags = Map.of(tags);
        monitor.start(desktop: true, bindWidgets: false, startTimer: false);
        monitor.onLifecycleChanged(AppLifecycleState.resumed);

        // 1. Sleep → wake → истечение 15 с без изменений lifecycle.
        ScreenLockState.notifySleep();
        monoMs += 500;
        wallMs += 30000;
        final sleepRec = monitor.evaluateTick();
        expect(sleepRec?.classification, UiPauseClass.sleepResume);

        ScreenLockState.notifyWake();
        expect(lastTags['liza.post_wake'], 'true');

        // Истекает 16 секунд обычных тиков без единого события lifecycle.
        for (var i = 0; i < 32; i++) {
          monoMs += 500;
          wallMs += 500;
          monitor.evaluateTick();
        }
        expect(
          lastTags['liza.post_wake'],
          'false',
          reason: 'тег liza.post_wake обязан сброситься после истечения 15 с',
        );

        // 2. Уход в paused и возврат в resumed ДО срабатывания отложенного тика:
        // это backgroundPause, НЕ activeHang!
        monitor.onLifecycleChanged(AppLifecycleState.paused);
        monoMs += 6000;
        wallMs += 6000;
        monitor.onLifecycleChanged(AppLifecycleState.resumed);
        final bgResumeRec = monitor.evaluateTick();
        expect(bgResumeRec?.classification, UiPauseClass.backgroundPause);
        expect(monitor.snapshot().activeHangCount, 0);
      },
    );

    test(
      'UiResponsivenessMonitor сохраняет накопленные активные часы и зависания '
      'в SharedPreferences и отдаёт их через takePersisted после перезапуска',
      () async {
        SharedPreferences.setMockInitialValues({});
        final prefs = await SharedPreferences.getInstance();
        var monoMs = 1000;
        var wallMs = 1700000000000;
        final monitor = UiResponsivenessMonitor.instance;
        monitor.resetForTest();
        monitor.monotonicClockMs = () => monoMs;
        monitor.wallClock = () => DateTime.fromMillisecondsSinceEpoch(wallMs);
        monitor.scopeTagWriter = (_) {};
        monitor.start(desktop: true, bindWidgets: false, startTimer: false);
        monitor.onLifecycleChanged(AppLifecycleState.resumed);

        // 2 с активной работы + 1 активное зависание на 6 с.
        for (var i = 0; i < 4; i++) {
          monoMs += 500;
          wallMs += 500;
          monitor.evaluateTick();
        }
        monoMs += 6000;
        wallMs += 6000;
        monitor.evaluateTick();
        await monitor.persistMetrics(prefs);

        // Имитация перезапуска процесса: память монитора сброшена, но
        // takePersisted достаёт накопленную статистику для health-heartbeat!
        monitor.resetForTest();
        final taken = await UiResponsivenessMonitor.takePersisted(prefs);
        expect(taken.activeUsageMs, 2000);
        expect(taken.activeHangCount, 1);
        expect(taken.maxActivePauseMs, 6000);

        // Повторный takePersisted после отправки heartbeat — нули.
        final after = await UiResponsivenessMonitor.takePersisted(prefs);
        expect(after.activeUsageMs, 0);
        expect(after.activeHangCount, 0);
      },
    );
  });

  group('LABA-3370 A2 — TimelineReadDataVersion без полной JSON-сериализации', () {
    test(
      'быстро обрабатывает 1000 событий на UI-потоке и ловит скрытые изменения контента/статуса/порядка',
      () async {
        final client = await prepareTestClient(loggedIn: true);
        addTearDown(() => client.dispose(closeDatabase: true));
        final room = Room(id: '!perf:example.invalid', client: client);
        final events = List.generate(
          1000,
          (i) => Event(
            eventId: '\$ev_$i',
            type: EventTypes.Message,
            senderId: '@u:example.invalid',
            originServerTs: DateTime.fromMillisecondsSinceEpoch(1000 + i),
            content: {
              'msgtype': 'm.text',
              'body': 'Длинное сообщение #$i с текстом и метаданными для проверки',
              'm.mentions': {'user_ids': ['@a:example.invalid']},
            },
            room: room,
            status: EventStatus.synced,
          ),
        );
        final timeline = Timeline(
          room: room,
          chunk: TimelineChunk(events: events),
        );
        final version = TimelineReadDataVersion();

        final watch = Stopwatch()..start();
        expect(version.update(timeline), isFalse);
        expect(version.update(timeline), isFalse);
        watch.stop();
        // Два полных прохода по 1000 событий обязаны быть быстрыми (<< 500 мс).
        expect(watch.elapsedMilliseconds, lessThan(500));

        // Смена контента при прежнем eventId детектируется.
        events[500].content['body'] = 'расшифрованный текст';
        expect(version.update(timeline), isTrue);
        expect(version.update(timeline), isFalse);

        // Смена порядка детектируется.
        final moved = events.removeAt(0);
        events.insert(1, moved);
        expect(version.update(timeline), isTrue);
      },
    );

    test(
      'не коллидирует на смешанных ASCII/UTF-16 строках (A\\u4243 vs \\u4341B), '
      'ловит глубину >16 и поля redacts/roomId',
      () async {
        final client = await prepareTestClient(loggedIn: true);
        addTearDown(() => client.dispose(closeDatabase: true));
        final roomA = Room(id: '!roomA:example.invalid', client: client);
        final roomB = Room(id: '!roomB:example.invalid', client: client);

        final e1 = Event(
          eventId: r'$c1',
          type: EventTypes.Message,
          senderId: '@u:example.invalid',
          originServerTs: DateTime.fromMillisecondsSinceEpoch(1000),
          content: {'msgtype': 'm.text', 'body': 'A\u4243'},
          room: roomA,
          status: EventStatus.synced,
        );
        final e2 = Event(
          eventId: r'$c1',
          type: EventTypes.Message,
          senderId: '@u:example.invalid',
          originServerTs: DateTime.fromMillisecondsSinceEpoch(1000),
          content: {'msgtype': 'm.text', 'body': '\u4341B'},
          room: roomA,
          status: EventStatus.synced,
        );
        expect(
          TimelineReadDataVersion.digestEventForTest(e1),
          isNot(TimelineReadDataVersion.digestEventForTest(e2)),
        );

        // Глубокая вложенность (>16 уровней) не коллидирует.
        Map<String, Object?> deep(String leaf) {
          var m = <String, Object?>{'leaf': leaf};
          for (var i = 0; i < 20; i++) {
            m = <String, Object?>{'n': m};
          }
          return m;
        }

        final d1 = Event(
          eventId: r'$d1',
          type: EventTypes.Message,
          senderId: '@u:example.invalid',
          originServerTs: DateTime.fromMillisecondsSinceEpoch(1000),
          content: deep('alpha'),
          room: roomA,
          status: EventStatus.synced,
        );
        final d2 = Event(
          eventId: r'$d1',
          type: EventTypes.Message,
          senderId: '@u:example.invalid',
          originServerTs: DateTime.fromMillisecondsSinceEpoch(1000),
          content: deep('beta'),
          room: roomA,
          status: EventStatus.synced,
        );
        expect(
          TimelineReadDataVersion.digestEventForTest(d1),
          isNot(TimelineReadDataVersion.digestEventForTest(d2)),
        );

        // Смена roomId и redacts ловится.
        final r1 = Event(
          eventId: r'$r1',
          type: EventTypes.Redaction,
          senderId: '@u:example.invalid',
          originServerTs: DateTime.fromMillisecondsSinceEpoch(1000),
          content: const {},
          redacts: r'$target1',
          room: roomA,
          status: EventStatus.synced,
        );
        final r2 = Event(
          eventId: r'$r1',
          type: EventTypes.Redaction,
          senderId: '@u:example.invalid',
          originServerTs: DateTime.fromMillisecondsSinceEpoch(1000),
          content: const {},
          redacts: r'$target2',
          room: roomB,
          status: EventStatus.synced,
        );
        expect(
          TimelineReadDataVersion.digestEventForTest(r1),
          isNot(TimelineReadDataVersion.digestEventForTest(r2)),
        );
      },
    );
  });

  group('LABA-3370 A1 — Нативные плагины iOS/macOS не блокируют main thread', () {
    test('iOS ClipboardImagesPlugin не вызывает UIPasteboard.general.hasImages в canPerformAction и кодирует images в фоне', () {
      final swift = File(
        'ios/Runner/ClipboardImagesPlugin.swift',
      ).readAsStringSync();
      final canPerformStart = swift.indexOf('let newCanPerformBlock');
      final pasteStart = swift.indexOf('let newPasteBlock');
      expect(canPerformStart, greaterThan(0));
      expect(pasteStart, greaterThan(canPerformStart));
      final canPerformBody = swift.substring(canPerformStart, pasteStart);
      expect(canPerformBody, isNot(contains('UIPasteboard.general.hasImages')));

      final handleStart = swift.indexOf('case "images":');
      final handleEnd = swift.indexOf('case "setNativeImagePasteEnabled":');
      final handleBody = swift.substring(handleStart, handleEnd);
      expect(handleBody, contains('DispatchQueue.global(qos: .userInitiated).async'));
    });

    test('macOS ClipboardImagesPlugin и iOS LizaStorageChannel выносят тяжёлую работу в фон', () {
      final macSwift = File(
        'macos/Runner/ClipboardImagesPlugin.swift',
      ).readAsStringSync();
      expect(macSwift, contains('DispatchQueue.global(qos: .userInitiated).async'));
      expect(macSwift, contains('let snapshot = payloads'));

      final macApnsSwift = File(
        'macos/Runner/MacApnsPushPlugin.swift',
      ).readAsStringSync();
      expect(macApnsSwift, contains('"onSystemSleep"'));
      expect(macApnsSwift, contains('"onSystemWake"'));

      final iosAppDelegate = File(
        'ios/Runner/AppDelegate.swift',
      ).readAsStringSync();
      final storageIdx = iosAppDelegate.indexOf('LizaStorageChannel');
      expect(storageIdx, greaterThan(0));
      final storageSlice = iosAppDelegate.substring(storageIdx, storageIdx + 1200);
      expect(storageSlice, contains('DispatchQueue.global(qos: .utility).async'));
    });
  });

  group('LABA-3370 A4 — Scheduled polling останавливается в фоне', () {
    testWidgets(
      'ScheduledQueueButton останавливает 15с таймер в hidden и обновляется при resumed',
      (tester) async {
        final client = await tester.runAsync(
          () => prepareTestClient(loggedIn: true),
        );
        final room = Room(id: '!sched:example.invalid', client: client!);
        final service = _FakeScheduledService(room);

        await tester.pumpWidget(
          MaterialApp(
            locale: const Locale('ru'),
            localizationsDelegates: L10n.localizationsDelegates,
            supportedLocales: L10n.supportedLocales,
            home: Scaffold(
              body: ScheduledQueueButton(room: room, service: service),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(service.countCalls, 1);

        // В фоне/скрытом состоянии таймер 15с не должен дёргать сервер.
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
        await tester.pump(const Duration(seconds: 45));
        expect(service.countCalls, 1);

        // При возврате в resumed — немедленный один refresh и возобновление.
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        await tester.pump();
        expect(service.countCalls, 2);

        await tester.pump(const Duration(seconds: 15));
        expect(service.countCalls, 3);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.runAsync(() => client.dispose(closeDatabase: true));
      },
    );

    testWidgets(
      'ScheduledMessagesPage останавливает 5с таймер в paused и обновляется при resumed',
      (tester) async {
        final client = await tester.runAsync(
          () => prepareTestClient(loggedIn: true),
        );
        final room = Room(id: '!sched2:example.invalid', client: client!);
        final service = _FakeScheduledService(room);

        await tester.pumpWidget(
          MaterialApp(
            locale: const Locale('ru'),
            localizationsDelegates: L10n.localizationsDelegates,
            supportedLocales: L10n.supportedLocales,
            home: ScheduledMessagesPage(room: room, service: service),
          ),
        );
        await tester.pumpAndSettle();
        expect(service.listCalls, 1);

        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
        await tester.pump(const Duration(seconds: 20));
        expect(service.listCalls, 1);

        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        await tester.pump();
        expect(service.listCalls, 2);

        await tester.pump(const Duration(seconds: 5));
        expect(service.listCalls, 3);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.runAsync(() => client.dispose(closeDatabase: true));
      },
    );
  });
}

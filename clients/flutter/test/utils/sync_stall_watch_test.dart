// ledger:RL-sync-stall-native-stack
//
// Инцидент 18.12 (Новокшонов): ~5 ч «Ожидание сервера» на LTE — Dart-соединения
// не доходили до шлюза, нативные запросы iOS к тому же хосту проходили.
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/utils/app_foreground_clock.dart';
import 'package:liza/utils/http_stack.dart';
import 'package:liza/utils/journey.dart';
import 'package:liza/utils/media_qoe_session.dart';
import 'package:liza/utils/sync_stall_watch.dart';

import 'media_qoe_test_support.dart';

void main() {
  late RecordingSink sink;
  late int now;
  late StreamController<SyncStatusUpdate> statuses;
  late SyncStallWatch watch;
  late bool foreground;
  late int switches;

  void at(int seconds) {
    now += seconds * 1000;
    watch.check();
  }

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    HttpStackState.nativeSupportedOverride = true;
    HttpStackState.notifier.value = HttpStack.native;
    sink = RecordingSink();
    Journey.sink = sink;
    Journey.resetForTest();
    AppForegroundClock.resetForTest();
    MediaQoe.net = 'mobile';
    now = 1797600000000;
    Journey.clock = () => now;
    statuses = StreamController<SyncStatusUpdate>(sync: true);
    foreground = true;
    switches = 0;
    watch = SyncStallWatch(
      statuses: statuses.stream,
      isActive: () => true,
      isForeground: () => foreground,
      onSwitchStack: () => switches++,
      tick: const Duration(days: 1),
    )..start();
  });

  tearDown(() {
    watch.dispose();
    statuses.close();
    Journey.sink = null;
    Journey.clock = () => DateTime.now().millisecondsSinceEpoch;
    HttpStackState.resetForTest();
    MediaQoe.net = 'unknown';
  });

  test(
    'AC:RL-sync-stall-native-stack/1 — минута без sync на экране → stalled',
    () {
      statuses.add(const SyncStatusUpdate(SyncStatus.finished));
      at(59);
      expect(SyncStallWatch.stalled.value, isFalse);
      at(1);
      expect(SyncStallWatch.stalled.value, isTrue);
      expect(sink.opens.single['kind'], 'sync_stall');
      expect(sink.opens.single['outcome'], 'abandoned_unknown');
      expect(sink.opens.single['stack_start'], 'native');
      statuses.add(const SyncStatusUpdate(SyncStatus.finished));
      expect(SyncStallWatch.stalled.value, isFalse);
    },
  );

  test('AC:RL-sync-stall-native-stack/2 — каждые 90 с простоя другой стек, '
      'не больше двух раз; выигравший запоминается', () async {
    for (var i = 0; i < 9; i++) {
      statuses.add(
        SyncStatusUpdate(
          SyncStatus.error,
          error: SdkError(exception: TimeoutException('sync')),
        ),
      );
      at(10);
    }
    expect(switches, 1);
    expect(HttpStackState.current, HttpStack.dart);
    at(89);
    expect(switches, 1);
    at(1);
    expect(switches, 2);
    expect(HttpStackState.current, HttpStack.native);
    at(600);
    expect(switches, 2, reason: 'больше двух переключений за эпизод нет');

    // Sync прошёл после первого переключения обратно — пишем итог.
    HttpStackState.toggle();
    statuses.add(const SyncStatusUpdate(SyncStatus.finished));
    final done = sink.finishes.single;
    expect(done['outcome'], 'recovered');
    expect(done['stack_start'], 'native');
    expect(done['stack'], 'dart');
    expect(done['switches'], 2);
    expect(done['errors'], 9);
    expect(done['err_class'], 'timeout');
    expect(done['first_sync'], isTrue);
    expect(done['stall_ms'], 780000);
    await Future<void>.delayed(Duration.zero);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString(HttpStackState.prefsKey), 'dart');
  });

  test('AC:RL-sync-stall-native-stack/3 — фон закрывает эпизод unresolved, '
      'фоновое время не считается', () {
    at(70);
    expect(SyncStallWatch.stalled.value, isTrue);
    foreground = false;
    watch.onBackground();
    expect(sink.finishes.single['outcome'], 'unresolved');
    expect(SyncStallWatch.stalled.value, isFalse);
    at(3600);
    expect(sink.opens, hasLength(1), reason: 'в фоне эпизод не открывается');
    foreground = true;
    watch.onForeground();
    at(50);
    expect(SyncStallWatch.stalled.value, isFalse);
    at(10);
    expect(SyncStallWatch.stalled.value, isTrue);
  });

  test('AC:RL-sync-stall-native-stack/4 — без сети стек не переключаем', () {
    MediaQoe.net = 'none';
    at(60);
    at(200);
    expect(SyncStallWatch.stalled.value, isTrue);
    expect(switches, 0);
    expect(HttpStackState.current, HttpStack.native);
  });

  test('AC:RL-sync-stall-native-stack/4 — где нативного стека нет '
      '(Android/Web), только статус и событие', () {
    HttpStackState.nativeSupportedOverride = false;
    HttpStackState.notifier.value = HttpStack.dart;
    at(400);
    expect(SyncStallWatch.stalled.value, isTrue);
    expect(switches, 0);
  });

  group('HttpStackState', () {
    test('AC:RL-sync-stall-native-stack/5 — стартовый стек: прошлый удачный, '
        'иначе нативный', () async {
      SharedPreferences.setMockInitialValues({});
      HttpStackState.resetForTest();
      HttpStackState.nativeSupportedOverride = true;
      await HttpStackState.load();
      expect(HttpStackState.current, HttpStack.native);

      SharedPreferences.setMockInitialValues({HttpStackState.prefsKey: 'dart'});
      HttpStackState.resetForTest();
      HttpStackState.nativeSupportedOverride = true;
      await HttpStackState.load();
      expect(HttpStackState.current, HttpStack.dart);

      HttpStackState.nativeSupportedOverride = false;
      await HttpStackState.load();
      expect(HttpStackState.current, HttpStack.dart);
      expect(HttpStackState.toggle(), isNull);
    });
  });
}

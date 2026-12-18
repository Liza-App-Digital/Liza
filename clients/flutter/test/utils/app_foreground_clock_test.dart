import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:liza/utils/app_foreground_clock.dart';

/// ledger:RL-laba3012-voice-send
void main() {
  late DateTime t;
  setUp(() {
    AppForegroundClock.resetForTest();
    t = DateTime(2026, 12, 11, 12);
    AppForegroundClock.now = () => t;
  });
  tearDown(AppForegroundClock.resetForTest);

  test('сон посреди попытки виден на итоге и вычитается из времени на экране', () {
    final m = AppForegroundClock.mark();
    t = t.add(const Duration(seconds: 10));
    AppForegroundClock.onStateChange(AppLifecycleState.paused);
    t = t.add(const Duration(seconds: 40));
    AppForegroundClock.onStateChange(AppLifecycleState.resumed);
    t = t.add(const Duration(seconds: 5));
    expect(m.bgDuring, isTrue);
    expect(m.bgMs, 40000);
    expect(m.elapsedMs, 55000);
    expect(m.foregroundMs, 15000);
  });

  test('без ухода в фон — bgDuring false, bgMs 0', () {
    final m = AppForegroundClock.mark();
    t = t.add(const Duration(seconds: 3));
    AppForegroundClock.onStateChange(AppLifecycleState.inactive);
    expect(m.bgDuring, isFalse);
    expect(m.bgMs, 0);
  });

  test('отметка, снятая в фоне, считает текущий сон', () {
    AppForegroundClock.onStateChange(AppLifecycleState.paused);
    final m = AppForegroundClock.mark();
    t = t.add(const Duration(seconds: 7));
    expect(m.bgDuring, isTrue);
    expect(m.bgMs, 7000);
    expect(m.foregroundMs, 0);
  });
}

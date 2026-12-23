// ledger:RL-sync-stall-native-stack
//
// Инцидент 18.12 (Новокшонов): ~5 ч «Ожидание сервера» на LTE — Dart-соединения
// не доходили до шлюза, нативные запросы iOS к тому же хосту проходили.
import 'dart:async';

import 'package:flutter/widgets.dart' show AppLifecycleState;

import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/utils/app_foreground_clock.dart';
import 'package:liza/utils/http_stack.dart';
import 'package:liza/utils/journey.dart';
import 'package:liza/utils/media_qoe_session.dart';
import 'package:liza/utils/net_snapshot.dart';
import 'package:liza/utils/sync_stall_watch.dart';

import 'media_qoe_test_support.dart';

NetSnapshot _shot({
  String ru = 'ok',
  String world = 'ok',
  String home = 'ok',
}) => NetSnapshot(
  ipRu: ru,
  ipWorld: world,
  ipHomeA: home,
  ipHomeB: home,
  dnsHome: 'ok',
  dnsOther: 'ok',
  tlsHome: home == 'ok' ? 'ok' : 'skipped',
  tlsAlias: 'skipped',
  ipFamily: 'v4',
);

void main() {
  late RecordingSink sink;
  late int now;
  late StreamController<SyncStatusUpdate> statuses;
  late SyncStallWatch watch;
  late bool onScreen;
  late int switches;
  late List<HttpStack> probed;
  late bool otherStackWorks;
  late NetSnapshot? shot;
  Completer<NetSnapshot?>? pending;
  Completer<Set<String>?>? hold;
  late Set<String>? address;

  /// Живое время: сторож тикает раз в 10 с.
  Future<void> run(int seconds) async {
    for (var i = 0; i < seconds ~/ 10; i++) {
      now += 10000;
      watch.check();
      await Future<void>.delayed(Duration.zero);
    }
  }

  void screen(bool on) {
    onScreen = on;
    watch.onLifecycle();
  }

  void netError() => statuses.add(
    SyncStatusUpdate(
      SyncStatus.error,
      error: SdkError(exception: TimeoutException('sync')),
    ),
  );

  Future<void> settle() => Future<void>.delayed(Duration.zero);

  void ok() => statuses.add(const SyncStatusUpdate(SyncStatus.finished));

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
    onScreen = true;
    switches = 0;
    probed = [];
    otherStackWorks = true;
    shot = null;
    pending = null;
    hold = null;
    address = {'10.0.0.1'};
    watch = SyncStallWatch(
      statuses: statuses.stream,
      isActive: () => true,
      isOnScreen: () => onScreen,
      onSwitchStack: () => switches++,
      probeStack: (stack) async {
        probed.add(stack);
        return otherStackWorks;
      },
      probeReach: () async => 'home_down',
      takeSnapshot: () async => pending == null ? shot : await pending!.future,
      netSignature: () async => hold == null ? address : await hold!.future,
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

  test('AC:RL-sync-stall-native-stack/1 AC:RL-sync-stall-native-stack/12 — '
      'минута без sync на экране → эпизод с причиной; причина есть и в записи '
      'на случай смерти процесса', () async {
    ok();
    await run(50);
    expect(sink.opens, isEmpty);
    await run(10);
    expect(sink.opens.first['kind'], 'sync_stall');
    expect(sink.opens.first['stack_start'], 'native');
    expect(sink.opens.last['outcome'], 'abandoned_unknown');
    expect(sink.opens.last['reach'], 'home_down');
    ok();
    await settle();
    expect(sink.finishes.single['outcome'], 'recovered');
    expect(sink.finishes.single['reach'], 'home_down');
    expect(sink.finishes.single['stall_ms'], 60000);
  });

  test('AC:RL-sync-stall-native-stack/2 — другой стек проходит → переходим, '
      'не больше двух раз; выигравший запоминается', () async {
    for (var i = 0; i < 9; i++) {
      await run(10);
      netError();
    }
    expect(switches, 1);
    expect(HttpStackState.current, HttpStack.dart);
    await run(80);
    expect(switches, 1);
    await run(10);
    expect(switches, 2);
    expect(HttpStackState.current, HttpStack.native);
    await run(600);
    expect(switches, 2, reason: 'больше двух переключений за эпизод нет');

    HttpStackState.toggle();
    ok();
    await settle();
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

  test('AC:RL-sync-stall-native-stack/13 — другой стек тоже не проходит (сеть '
      'мертва) → остаёмся на своём, вернувшаяся сеть чужой стек не '
      'закрепляет', () async {
    otherStackWorks = false;
    await run(300);
    expect(probed.toSet(), {HttpStack.dart});
    expect(switches, 0);
    expect(HttpStackState.current, HttpStack.native);
    ok();
    await Future<void>.delayed(Duration.zero);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString(HttpStackState.prefsKey), 'native');
  });

  test('AC:RL-sync-stall-native-stack/3 — сон в фоне простоем не '
      'считается', () async {
    ok();
    screen(false);
    now += 3600 * 1000;
    watch.check();
    expect(sink.opens, isEmpty);
    screen(true);
    // Хвост запроса, усыплённого вместе с процессом.
    netError();
    await run(50);
    expect(sink.opens, isEmpty);

    // Процесс уснул без события lifecycle: дыра между тиками — не экран.
    ok();
    now += 3600 * 1000;
    watch.check();
    expect(sink.opens, isEmpty);
  });

  test('AC:RL-sync-stall-native-stack/14 — короткие окна между уходами в фон '
      'складываются (сбой 22.12, 09:47–09:52)', () async {
    ok();
    for (var i = 0; i < 3; i++) {
      expect(sink.opens, isEmpty);
      await run(20);
      netError();
      screen(false);
      now += 30000;
      screen(true);
    }
    expect(sink.opens, isNotEmpty);
    await run(10);
    // Ушёл надолго и вернулся — прошлый заход закончился ничем.
    screen(false);
    now += SyncStallWatch.awayLimit.inMilliseconds + 1;
    screen(true);
    expect(sink.finishes.single['outcome'], 'unresolved');
    expect(sink.finishes.single['stall_ms'], 70000);
  });

  test('AC:RL-sync-stall-native-stack/14 — короткие окна без сетевых ошибок '
      '(здоровый long-poll) простоем не становятся', () async {
    ok();
    for (var i = 0; i < 6; i++) {
      await run(20);
      screen(false);
      now += 30000;
      screen(true);
    }
    expect(sink.opens, isEmpty);
  });

  test('AC:RL-sync-stall-native-stack/3 — на телефоне экран = resumed; запуск '
      'в фоне и hidden — нет; на компьютере решает appForeground', () {
    bool phone(AppLifecycleState? s) =>
        isAppOnScreen(s, isMobile: true, appForeground: true);
    expect(phone(AppLifecycleState.resumed), isTrue);
    for (final s in [
      null,
      AppLifecycleState.hidden,
      AppLifecycleState.inactive,
      AppLifecycleState.paused,
      AppLifecycleState.detached,
    ]) {
      expect(phone(s), isFalse, reason: '$s');
    }
    expect(isAppOnScreen(null, isMobile: false, appForeground: true), isTrue);
  });

  test('AC:RL-sync-stall-native-stack/4 — без сети стек не меняем', () async {
    MediaQoe.net = 'none';
    await run(300);
    expect(sink.opens, isNotEmpty);
    expect(probed, isEmpty);
    expect(switches, 0);
  });

  test('AC:RL-sync-stall-native-stack/4 — где нативного стека нет '
      '(Android/Web), только событие', () async {
    HttpStackState.nativeSupportedOverride = false;
    HttpStackState.notifier.value = HttpStack.dart;
    await run(400);
    expect(sink.opens, isNotEmpty);
    expect(probed, isEmpty);
    expect(switches, 0);
  });

  test(
    'AC:RL-sync-stall-native-stack/17 — снимок сети в начале и раз в минуту; '
    'первый целиком, дальше — последний вывод; есть и в открытой '
    'записи',
    () async {
      shot = _shot(ru: 'timeout', world: 'timeout', home: 'timeout');
      await run(60);
      expect(sink.opens.last['verdict'], 'no_internet');
      expect(sink.opens.last['outcome'], 'abandoned_unknown');
      shot = _shot(world: 'timeout', home: 'timeout');
      await run(60);
      expect(sink.opens.last['verdict'], 'no_internet');
      expect(sink.opens.last['verdict_last'], 'whitelist');
      expect(sink.opens.last['snapshots'], 2);
      await run(1200);
      expect(sink.opens.last['snapshots'], SyncStallWatch.maxSnapshots);
    },
  );

  test('AC:RL-sync-stall-native-stack/17 — снимок опоздал к концу простоя → '
      'у следующего простоя подробности свои', () async {
    final late = pending = Completer<NetSnapshot?>();
    final signature = hold = Completer<Set<String>?>();
    await run(60);
    ok();
    late.complete(_shot(home: 'timeout'));
    await settle();
    signature.complete(address);
    await settle();
    pending = null;
    hold = null;
    shot = _shot(ru: 'timeout', world: 'timeout', home: 'timeout');
    await run(60);
    expect(sink.opens.last['snapshots'], 1);
    expect(sink.opens.last['verdict'], 'no_internet');
  });

  for (final (by, change) in <(String, void Function())>[
    ('same', () {}),
    ('ip_change', () => address = {'10.0.0.2'}),
    ('net_type', () => MediaQoe.net = 'wifi'),
    ('unknown', () => address = null),
  ]) {
    test('AC:RL-sync-stall-native-stack/18 — что вернуло связь: $by', () async {
      await run(60);
      change();
      ok();
      await settle();
      expect(sink.finishes.single['recovered_by'], by);
    });
  }

  test('AC:RL-sync-stall-native-stack/18 — что вернуло связь: stack', () async {
    await run(90);
    ok();
    await settle();
    expect(sink.finishes.single['recovered_by'], 'stack');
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

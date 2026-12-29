// Страж LABA-3008: у неактивной Лизы на Mac APNs-баннер рисует сама система
// (`willPresent` не зовётся), а локальный из /sync опережал его на 0,8–2 с —
// на одно сообщение два баннера и два звука. Локальный путь теперь уступает
// системному: ждёт его до `systemBannerWait`.
//
// ledger:RL-macos-push-wait-system-banner

import 'dart:async';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/utils/apns_push_service.dart';
import 'package:liza/utils/background_push.dart';
import 'package:liza/utils/journey.dart';
import 'package:liza/utils/journey_points.dart';
import 'package:liza/utils/push_acks.dart';

import 'test_client.dart';

const _client = 'Liza';
const _second = 'Second';
const _event = r'$evt:synapse.liza.laba.prodamus.tech';

/// Один вызов ожидания под фиктивными часами.
class _Run {
  _Run(
    this.push, {
    Duration? apnsAfter,
    bool encrypted = false,
    bool active = false,
    String eventId = _event,
    String clientName = _client,
    DateTime? now,
    FakeAsync? clock,
  }) {
    final async = clock ?? FakeAsync();
    async.run((a) {
      var shown = false;
      if (apnsAfter != null) {
        Future<void>.delayed(apnsAfter, () => shown = true);
      }
      push
          .awaitSystemBanner(
            eventId,
            clientName: clientName,
            encrypted: encrypted,
            now: now,
            appActive: () async => active,
            lookup: (_) async => shown,
          )
          .then((v) {
            result = v;
            took = a.elapsed;
          });
      for (var i = 0; i < 100 && result == null; i++) {
        a.elapse(const Duration(milliseconds: 100));
        onTick?.call();
      }
      // Подтверждение в Центре уведомлений идёт после решения; журнал
      // исходов обязан дописаться под теми же часами.
      a.elapse(const Duration(seconds: 3));
      a.flushMicrotasks();
    });
  }

  static void Function()? onTick;

  final BackgroundPush push;
  bool? result;
  Duration took = Duration.zero;
}

BackgroundPush _push() =>
    BackgroundPush.forTest(const [])..pusherRegisteredByClient[_client] = true;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() => _Run.onTick = null);
  setUp(() => SharedPreferences.setMockInitialValues({}));

  Future<List<Object?>> outcomes(String event) async => [
    for (final a in await PushAckLog.instance.read())
      if (a['e'] == pushAckHash(event)) a['o'],
  ];

  test('AC-10: payload без alert системный баннер не рисует → показывает '
      'локальный путь', () async {
    // AC:RL-macos-push-wait-system-banner/10
    final client = await prepareTestClient(loggedIn: true, clientName: _client);
    addTearDown(client.dispose);
    final push = BackgroundPush.forTest([client]);
    Map<String, dynamic> raw(String id, Map<String, dynamic> aps) => {
      'room_id': '!r:s',
      'event_id': id,
      'client_name': _client,
      'aps': aps,
    };
    for (final (id, aps) in [
      (r'$silent', <String, dynamic>{'sound': 'liza_ding.aiff'}),
      (
        r'$loud',
        <String, dynamic>{
          'alert': {'loc-key': 'MSG_FROM_USER'},
        },
      ),
    ]) {
      await push.handleApnsMessage(
        raw(id, aps),
        deliver: (_) async {},
        report: (_, _) {},
      );
    }
    expect(push.isNativelyReceived(r'$silent'), isFalse);
    expect(push.isNativelyReceived(r'$loud'), isTrue);
  });

  test('AC-11: баннер найден в Центре уведомлений → systemShown; только '
      'callback → yieldedUnconfirmed; не дождались → waitTimeout', () async {
    // AC:RL-macos-push-wait-system-banner/11
    // Реальные часы: журнал исходов дописывается вне фиктивной зоны.
    Future<bool> wait(
      BackgroundPush push,
      String id,
      Future<bool> Function(String) lookup,
    ) => push.awaitSystemBanner(
      id,
      clientName: _client,
      encrypted: false,
      appActive: () async => false,
      lookup: lookup,
    );
    Future<void> settle(int ms) =>
        Future<void>.delayed(Duration(milliseconds: ms));

    expect(await wait(_push(), r'$center', (_) async => true), isTrue);
    await settle(50);
    expect(await outcomes(r'$center'), ['systemShown']);

    expect(await wait(_push(), r'$timeout', (_) async => false), isFalse);
    expect(await outcomes(r'$timeout'), ['waitTimeout']);

    final push = _push()
      ..markNativelyReceived(r'$callback', clientName: _client);
    expect(await wait(push, r'$callback', (_) async => false), isTrue);
    await settle(2300);
    expect(await outcomes(r'$callback'), ['yieldedUnconfirmed']);
  });

  test('AC-12: пачка одновременных ожиданий — один промах, а не по числу '
      'событий', () {
    // AC:RL-macos-push-wait-system-banner/12
    final push = _push();
    FakeAsync().run((a) {
      for (var i = 0; i < BackgroundPush.systemBannerMissLimit; i++) {
        push.awaitSystemBanner(
          '\$burst$i',
          clientName: _client,
          encrypted: false,
          appActive: () async => false,
          lookup: (_) async => false,
        );
      }
      a.elapse(const Duration(seconds: 10));
    });
    expect(_Run(push, eventId: r'$next').took.inSeconds, 5);
  });

  test('AC-13: гейт willPresent после выхода из ожидания всё ещё отдаёт '
      'баннер нативу', () {
    // AC:RL-macos-push-wait-system-banner/13
    final push = _push();
    _Run(push, apnsAfter: const Duration(seconds: 1));
    expect(
      push.nativeBannerGateFor(
        ApnsBannerDecision.show,
        _event,
        clientName: _client,
      ),
      NativeBannerGate.banner,
    );
  });

  test('AC-14: проекция — одна запись на событие, худший исход; E2EE и '
      'время ожидания доезжают', () {
    // AC:RL-macos-push-wait-system-banner/14
    final h = pushAckHash(_event);
    final events = projectPushAcks(
      nativeJournal: const [],
      local: [
        {'e': h, 'o': 'shown', 't': 10},
        {'e': h, 'o': 'doubleBanner', 't': 11, 'x': true},
        {'e': pushAckHash('a'), 'o': 'systemShown', 't': 12, 'w': 900},
        {'e': pushAckHash('b'), 'o': 'yieldedUnconfirmed', 't': 13},
        {'e': pushAckHash('c'), 'o': 'waitTimeout', 't': 14, 'w': 5000},
        {'e': pushAckHash('d'), 'o': 'retractMissed', 't': 15},
      ],
      since: 0,
      nativeVia: 'apns',
      nse: false,
    );
    expect(events.map((e) => e.outcome).toList(), [
      'double_banner',
      'shown',
      'system_unconfirmed',
      'wait_timeout',
      'retract_missed',
    ]);
    expect(events[0].fields['e2ee'], isTrue);
    // Исход, которого нет в словаре дневника, `Journey.record` молча выбросит
    // (так параллельный коммит 031988c17 уже отключил `double_banner`).
    expect(
      Journey.outcomes['push_ack'],
      containsAll(events.map((e) => e.outcome)),
    );
    expect(events[1].fields['via'], 'apns');
    expect(events[1].fields['wait_ms'], 900);
    final decoded = PushAckLog.decode(
      '[{"e":"$h","o":"waitTimeout","t":1,"w":5000,"x":false}]',
    );
    expect(decoded.single['w'], 5000);
    expect(decoded.single['x'], false);
  });

  for (final ms in [800, 2000, 4900]) {
    test('AC-1: APNs через $ms мс → локальный баннер не нужен', () {
      // AC:RL-macos-push-wait-system-banner/1
      final run = _Run(_push(), apnsAfter: Duration(milliseconds: ms));
      expect(run.result, isTrue);
    });
  }

  test('AC-2: APNs не пришёл → локальный через 5 с', () {
    // AC:RL-macos-push-wait-system-banner/2
    final run = _Run(_push());
    expect(run.result, isFalse);
    expect(run.took.inMilliseconds, inInclusiveRange(5000, 5200));
  });

  test('AC-3: активное приложение или нет pusher — без задержки; E2EE у '
      'неактивного Mac ждёт системный баннер', () {
    // AC:RL-macos-push-wait-system-banner/3
    for (final run in [
      _Run(_push(), active: true),
      _Run(BackgroundPush.forTest(const [])),
    ]) {
      expect(run.result, isFalse);
      expect(run.took, lessThan(const Duration(milliseconds: 200)));
    }
    final encWait = _Run(
      _push(),
      encrypted: true,
      apnsAfter: const Duration(milliseconds: 800),
      eventId: r'$enc_apns',
    );
    expect(encWait.result, isTrue);
    expect(
      encWait.push.waitSkipReason(r'$enc_apns', clientName: _client),
      isNull,
    );
  });

  test('AC-4: Лизу активировали во время ожидания → баннер отдаёт натив', () {
    // AC:RL-macos-push-wait-system-banner/4
    final push = _push();
    NativeBannerGate? gate;
    _Run.onTick = () => gate ??= push.nativeBannerGateFor(
      ApnsBannerDecision.show,
      _event,
      clientName: _client,
    );
    final run = _Run(push);
    expect(gate, NativeBannerGate.banner);
    expect(run.result, isTrue);
    // Без ожидания прежний ответ: баннер нарисует локальный путь.
    expect(
      push.nativeBannerGateFor(ApnsBannerDecision.show, r'$other'),
      NativeBannerGate.silent,
    );
  });

  test(
    'AC-7: после пяти промахов не ждём, быстрый баннер возвращает',
    () async {
      // AC:RL-macos-push-wait-system-banner/7
      final client = await prepareTestClient(
        loggedIn: true,
        clientName: _client,
      );
      addTearDown(client.dispose);
      final push = BackgroundPush.forTest([client])
        ..pusherRegisteredByClient[_client] = true;
      for (var i = 0; i < BackgroundPush.systemBannerMissLimit; i++) {
        _Run(push, eventId: '\$miss$i');
      }
      final skipped = _Run(push, eventId: r'$sixth');
      expect(skipped.result, isFalse);
      expect(skipped.took, lessThan(const Duration(milliseconds: 200)));

      // APNs опять уложился в окно после локального баннера — снова ждём.
      final now = DateTime(2026, 12, 14, 12);
      final reservation = push.markLocallyShown(r'$fast', clientName: _client);
      push.markLocalSubmitted(r'$fast', reservation: reservation, now: now);
      await push.handleApnsMessage(
        {'room_id': '!r:s', 'event_id': r'$fast', 'client_name': _client},
        now: now.add(const Duration(seconds: 2)),
        deliver: (_) async {},
        report: (_, _) {},
      );
      expect(_Run(push, eventId: r'$again').took.inSeconds, 5);
    },
  );

  test('датчик: двойной баннер уходит в push_ack отдельным исходом', () {
    final events = projectPushAcks(
      nativeJournal: const [],
      local: [
        {'e': pushAckHash(_event), 'o': 'doubleBanner', 't': 10},
      ],
      since: 0,
      nativeVia: 'apns',
      nse: true,
    );
    expect(events.single.outcome, 'double_banner');
    expect(
      PushAckLog.decode(
        '[{"e":"${pushAckHash(_event)}",'
        '"o":"doubleBanner","t":1}]',
      ),
      hasLength(1),
    );
  });

  test(
    'AC-24: причина пропуска ожидания — по каждой ветке; ждали → без причины',
    () {
      // AC:RL-macos-push-wait-system-banner/24
      final noPusher = BackgroundPush.forTest(const []);
      _Run(noPusher, eventId: r'$np');
      expect(noPusher.waitSkipReason(r'$np', clientName: _client), 'no_pusher');

      final active = _Run(_push(), active: true, eventId: r'$act');
      expect(
        active.push.waitSkipReason(r'$act', clientName: _client),
        'active',
      );

      // Ждали сколько положено и не дождались — это waitTimeout, не пропуск.
      final waited = _Run(_push(), eventId: r'$w');
      expect(waited.push.waitSkipReason(r'$w', clientName: _client), isNull);

      // E2EE тоже ждёт системный баннер; не дождались → без skip.
      final encWaited = _Run(_push(), encrypted: true, eventId: r'$enc');
      expect(
        encWaited.push.waitSkipReason(r'$enc', clientName: _client),
        isNull,
      );

      // Нашли системный баннер сразу — уступили, пропуска нет даже у E2EE.
      final yielded = _Run(
        _push()..markNativelyReceived(r'$y', clientName: _client),
        encrypted: true,
        eventId: r'$y',
      );
      expect(yielded.result, isTrue);
      expect(yielded.push.waitSkipReason(r'$y', clientName: _client), isNull);
    },
  );

  test(
    'P-08: промахи изолированы по аккаунту и после cooldown идёт проба',
    () async {
      final push = BackgroundPush.forTest(const [])
        ..pusherRegisteredByClient[_client] = true
        ..pusherRegisteredByClient[_second] = true;

      for (var i = 0; i < BackgroundPush.systemBannerMissLimit; i++) {
        _Run(push, eventId: '\$m$i');
      }
      // Первый аккаунт в miss_limit-cooldown, второй — всё ещё ждёт.
      final skipped = _Run(push, eventId: r'$m_skip');
      expect(skipped.result, isFalse);
      expect(skipped.took, lessThan(const Duration(milliseconds: 200)));
      expect(
        push.waitSkipReason(r'$m_skip', clientName: _client),
        'miss_limit',
      );

      var secondWaited = false;
      final future = push.awaitSystemBanner(
        r'$second_evt',
        clientName: _second,
        encrypted: true,
        appActive: () async => false,
        lookup: (_) async {
          secondWaited = true;
          return true;
        },
      );
      expect(await future, isTrue);
      expect(secondWaited, isTrue);

      // После истечения cooldown (6 мин) первый аккаунт делает контрольную пробу.
      final probed = await push.awaitSystemBanner(
        r'$probe_evt',
        clientName: _client,
        encrypted: true,
        now: DateTime.now().add(const Duration(minutes: 6)),
        appActive: () async => false,
        lookup: (_) async => true,
      );
      expect(probed, isTrue);
      expect(push.waitSkipReason(r'$probe_evt', clientName: _client), isNull);
    },
  );

  test('активное окно не расходует контрольную пробу после cooldown', () {
    final push = _push();
    final start = DateTime(2026, 12, 28, 12);
    for (var i = 0; i < BackgroundPush.systemBannerMissLimit; i++) {
      _Run(push, eventId: '\$miss-active-$i', now: start);
    }
    final probeAt = start.add(const Duration(minutes: 6));
    final active = _Run(
      push,
      eventId: r'$active-probe',
      active: true,
      now: probeAt,
    );
    expect(active.result, isFalse);
    expect(active.took, lessThan(const Duration(milliseconds: 200)));
    expect(
      push.waitSkipReason(r'$active-probe', clientName: _client),
      'active',
    );

    final results = <String, bool>{};
    FakeAsync().run((clock) {
      for (final eventId in [r'$probe-first', r'$probe-second']) {
        push
            .awaitSystemBanner(
              eventId,
              clientName: _client,
              encrypted: true,
              now: probeAt,
              appActive: () async => false,
              lookup: (_) async => false,
            )
            .then((result) => results[eventId] = result);
      }
      clock.elapse(const Duration(milliseconds: 100));
      expect(results, {r'$probe-second': false});
      clock.elapse(const Duration(seconds: 5));
      expect(results, {r'$probe-first': false, r'$probe-second': false});
    });
    expect(push.waitSkipReason(r'$probe-first', clientName: _client), isNull);
    expect(
      push.waitSkipReason(r'$probe-second', clientName: _client),
      'miss_limit',
    );
  });

  test(
    'общий event ID не смешивает время ожидания и skip двух аккаунтов',
    () async {
      final first = await prepareTestClient(
        loggedIn: true,
        clientName: _client,
      );
      final second = await prepareTestClient(
        loggedIn: true,
        clientName: _second,
      );
      addTearDown(first.dispose);
      addTearDown(second.dispose);
      final push = BackgroundPush.forTest([first, second])
        ..pusherRegisteredByClient[_client] = true
        ..pusherRegisteredByClient[_second] = true;
      final start = DateTime(2026, 12, 28, 12);
      for (var i = 0; i < BackgroundPush.systemBannerMissLimit; i++) {
        _Run(
          push,
          eventId: '\$second-miss-$i',
          clientName: _second,
          now: start,
        );
      }
      final sharedAt = start.add(const Duration(minutes: 1));
      const shared = r'$same-event';
      expect(_Run(push, eventId: shared, now: sharedAt).took.inSeconds, 5);
      expect(
        _Run(push, eventId: shared, clientName: _second, now: sharedAt).took,
        lessThan(const Duration(milliseconds: 200)),
      );
      expect(push.waitSkipReason(shared, clientName: _client), isNull);
      expect(push.waitSkipReason(shared, clientName: _second), 'miss_limit');

      await push.handleApnsMessage(
        {'room_id': '!shared:s', 'event_id': shared, 'client_name': _second},
        now: sharedAt.add(const Duration(seconds: 2)),
        deliver: (_) async {},
      );
      expect(push.isNativelyReceived(shared, clientName: _client), isFalse);
      expect(push.isNativelyReceived(shared, clientName: _second), isTrue);
      _Run(
        push,
        clientName: _second,
        eventId: r'$second-later',
        now: sharedAt.add(const Duration(seconds: 3)),
      );
      expect(
        push.waitSkipReason(r'$second-later', clientName: _second),
        'miss_limit',
      );
    },
  );

  test('logout отделяет поздний ответ шторки от новой сессии аккаунта', () {
    final push = _push()..pusherRegisteredByClient[_second] = true;
    bool? oldWait, newWait;
    FakeAsync().run((clock) {
      final oldLookup = Completer<bool>();
      Future<bool> wait(Future<bool> Function(String) lookup) =>
          push.awaitSystemBanner(
            _event,
            clientName: _client,
            encrypted: false,
            appActive: () async => false,
            lookup: lookup,
          );
      wait((_) => oldLookup.future).then((value) => oldWait = value);
      clock.flushMicrotasks();
      expect(
        push.nativeBannerGateFor(
          ApnsBannerDecision.show,
          _event,
          clientName: _second,
        ),
        NativeBannerGate.silent,
      );
      push.markNativelyReceived(_event, clientName: _second);

      push.clearSystemBannerState(_client);
      expect(
        push.nativeBannerGateFor(
          ApnsBannerDecision.show,
          _event,
          clientName: _client,
        ),
        NativeBannerGate.silent,
      );
      push.pusherRegisteredByClient[_client] = true;
      wait((_) async => false).then((value) => newWait = value);
      oldLookup.complete(true);
      clock.flushMicrotasks();

      expect(oldWait, isFalse);
      expect(newWait, isNull);
      expect(push.isNativelyReceived(_event, clientName: _client), isFalse);
      expect(push.isNativelyReceived(_event, clientName: _second), isTrue);
      clock.elapse(const Duration(seconds: 5));
      expect(newWait, isFalse);
    });
  });

  test('AC-24: причина доезжает до push_ack, мусор отбрасывается', () {
    // AC:RL-macos-push-wait-system-banner/24
    final h = pushAckHash(_event);
    final events = projectPushAcks(
      nativeJournal: const [],
      local: [
        {'e': h, 'o': 'doubleBanner', 't': 10, 'x': true, 'k': 'encrypted'},
      ],
      since: 0,
      nativeVia: 'apns',
      nse: false,
    );
    expect(events.single.fields['skip'], 'encrypted');
    expect(
      PushAckLog.decode(
        '[{"e":"$h","o":"doubleBanner","t":1,"k":"секрет"}]',
      ).single.containsKey('k'),
      isFalse,
    );
  });
}

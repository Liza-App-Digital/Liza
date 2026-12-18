// ledger:RL-etalon-client-points
import 'dart:io';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:liza/utils/journey.dart';
import 'package:liza/utils/media_qoe_reporter.dart';

import 'media_qoe_test_support.dart';

/// Исходы по типам из серверной схемы `etalon_protocol.KINDS`.
Map<String, Set<String>> _serverOutcomes() {
  final source = File(
    '../../servers/liza-bot-api/adapter/etalon_protocol.py',
  ).readAsStringSync();
  final kinds = RegExp(
    r'"([a-z_]+)": \(\s*\{([^}]*)\}',
  ).allMatches(source.substring(source.indexOf('KINDS = {')));
  return {
    for (final m in kinds)
      m.group(1)!: RegExp(
        r'"([a-z_]+)"',
      ).allMatches(m.group(2)!).map((o) => o.group(1)!).toSet(),
  };
}

void main() {
  late RecordingSink sink;

  setUp(() {
    sink = RecordingSink();
    Journey.sink = sink;
    Journey.resetForTest();
  });

  tearDown(() => Journey.sink = null);

  test('AC:RL-etalon-client-points/2 — исходы клиента ⊆ серверной схеме', () {
    final server = _serverOutcomes();
    expect(server.keys, containsAll(Journey.outcomes.keys));
    for (final e in Journey.outcomes.entries) {
      expect(server[e.key], containsAll(e.value), reason: e.key);
      expect(
        e.value.contains('abandoned_unknown'),
        server[e.key]!.contains('abandoned_unknown'),
        reason: '${e.key}: record-only на клиенте ⇔ на сервере',
      );
    }
    // AC:RL-etalon-unread-dot/12 — новые исходы датчика точки сервер принимает:
    // иначе событие отбрасывается, а датчик молча слепнет.
    expect(
      server['unread_dot'],
      containsAll(<String>{
        'read_counter_stuck',
        'read_receipt_missing',
        'read_expired',
      }),
    );
  });

  group('AC:RL-etalon-client-points/1 — record-only типы', () {
    for (final kind in [
      'utd',
      'push_ack',
      'app_update',
      'unread_jump',
      'census',
    ]) {
      test('$kind: start не открывает запись abandoned_unknown', () {
        expect(Journey.recordOnly, contains(kind));
        final a = Journey.start(kind)..stage('wait');
        a.finish(Journey.outcomes[kind]!.first);
        expect(sink.opens, isEmpty);
        expect(sink.finishes, isEmpty, reason: 'инертная попытка');
      });
    }
  });

  test(
    'исход вне списка типа не уходит на сервер, открытая запись снимается',
    () {
      final a = Journey.start('msg_send');
      a.finish('exploded');
      expect(sink.finishes, isEmpty);
      expect(sink.drops, [a.attemptId]);
      Journey.record('push_ack', 'abandoned_unknown');
      Journey.record('selfie', 'ok');
      expect(sink.finishes, isEmpty);
    },
  );

  test('AC:RL-etalon-client-points/8 — потолки массовых типов на запуск', () {
    for (var i = 0; i < 200; i++) {
      Journey.record('utd', 'unexpected');
      Journey.record('avatar', 'letter_stuck');
    }
    expect(sink.finishes.where((e) => e['kind'] == 'utd'), hasLength(20));
    expect(sink.finishes.where((e) => e['kind'] == 'avatar'), hasLength(150));
  });

  test('push_ack с тем же attempt_id — один и тот же ключ дедупа', () {
    final id = 'a' * 32;
    Journey.record('push_ack', 'shown', const {}, id);
    Journey.record('push_ack', 'shown', const {}, id);
    expect(sink.finishes.map((e) => e['attempt_id']).toSet(), {id});
  });

  test(
    'AC:RL-etalon-client-points/10 — сбой приёмника не доходит до вызова',
    () {
      Journey.sink = ThrowingSink();
      expect(
        () => Journey.start('audio_play').finish('playing'),
        returnsNormally,
      );
      expect(() => Journey.record('utd', 'expected'), returnsNormally);
    },
  );

  test('реестр ожиданий: один таймер, истечение по дедлайну, снятие', () {
    fakeAsync((async) {
      var now = 0;
      Journey.clock = () => now;
      final expired = <String>[];
      final pending = JourneyPending<int>(
        ttl: const Duration(seconds: 30),
        onExpire: (key, _) => expired.add(key),
        maxEntries: 2,
      );
      expect(pending.put('t1', 1), isTrue);
      expect(pending.put('t2', 2), isTrue);
      expect(pending.put('t3', 3), isFalse, reason: 'потолок реестра');
      expect(pending.take('t2'), 2);
      now = 31000;
      async.elapse(const Duration(seconds: 10));
      expect(expired, ['t1']);
      expect(pending.isEmpty, isTrue);
      expect(async.periodicTimerCount, 0, reason: 'таймер гаснет на пустом');
      Journey.clock = () => DateTime.now().millisecondsSinceEpoch;
    });
  });

  test(
    'AC:RL-etalon-client-points/3 — в модели Windows нет имени компьютера',
    () {
      expect(
        mediaQoeModel({
          'computerName': 'DESKTOP-IVANOV',
          'productName': 'Windows 11 Pro',
        }),
        '',
      );
      expect(mediaQoeModel({'model': 'iPhone15,2'}), 'iPhone15,2');
      expect(
        mediaQoeModel({'modelName': 'Mac16,1', 'computerName': 'MacBook Саши'}),
        'Mac16,1',
      );
    },
  );
}

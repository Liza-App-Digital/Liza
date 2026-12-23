// ledger:RL-upload-stall-guard
//
// Двухточечная проба доступности (`reach`): наш сервер + чужая инфраструктура,
// кэш 60 с, одна проба за раз, на Web — unknown.
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'package:liza/utils/reach_probe.dart';

void main() {
  final hs = Uri.parse('https://hs.example');
  var calls = 0;

  void transport({required bool home, required bool other}) {
    ReachProbe.clientFactory = () => MockClient((request) async {
      calls++;
      final ok = request.url.host == 'hs.example' ? home : other;
      if (!ok) throw http.ClientException('Connection refused');
      return http.Response('{}', 200);
    });
  }

  setUp(() {
    ReachProbe.resetForTest();
    ReachProbe.webOverride = false;
    calls = 0;
  });
  tearDown(ReachProbe.resetForTest);

  test('AC:RL-upload-stall-guard/9 — исходы пробы', () async {
    final cases = {
      (true, true): 'both_ok',
      (false, true): 'home_down',
      (false, false): 'all_down',
      (true, false): 'unknown',
    };
    for (final MapEntry(key: (home, other), :value) in cases.entries) {
      ReachProbe.resetForTest();
      ReachProbe.webOverride = false;
      transport(home: home, other: other);
      expect(await ReachProbe.check(hs), value, reason: '$home/$other');
    }
  });

  test('AC:RL-sync-stall-native-stack/12 — посторонний адрес не наш: на наших '
      'IP проба не отличит «нет интернета» от «не отвечаем мы»', () {
    final host = ReachProbe.external.host;
    for (final ours in ['liza.ru', 'laba.pro', 'prodamus']) {
      expect(host, isNot(contains(ours)));
    }
  });

  test('кэш 60 с и одна проба за раз', () async {
    var now = 0;
    ReachProbe.clock = () => now;
    transport(home: false, other: false);
    final a = ReachProbe.check(hs);
    final b = ReachProbe.check(hs);
    expect(await a, 'all_down');
    expect(await b, 'all_down');
    expect(calls, 2, reason: 'две точки — один раз');
    now = 59000;
    expect(await ReachProbe.check(hs), 'all_down');
    expect(calls, 2);
    now = 61000;
    transport(home: true, other: true);
    expect(await ReachProbe.check(hs), 'both_ok');
  });

  test('Web — unknown без запросов', () async {
    ReachProbe.webOverride = true;
    transport(home: true, other: true);
    expect(await ReachProbe.check(hs), 'unknown');
    expect(calls, 0);
  });
}

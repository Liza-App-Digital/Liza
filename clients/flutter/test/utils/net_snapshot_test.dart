import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:liza/utils/net_snapshot.dart';

/// ledger:RL-sync-stall-native-stack
///
/// 22.12: причину сбоя назвать не смогли — не хватило данных. Каждая версия
/// обязана давать свой вывод.
void main() {
  NetSnapshot shot({
    String ru = 'ok',
    String world = 'ok',
    String a = 'ok',
    String b = 'ok',
    String dns = 'ok',
    String tls = 'ok',
    String alias = 'skipped',
    String family = 'v4',
  }) => NetSnapshot(
    ipRu: ru,
    ipWorld: world,
    ipHomeA: a,
    ipHomeB: b,
    dnsHome: dns,
    dnsOther: 'ok',
    tlsHome: tls,
    tlsAlias: alias,
    ipFamily: family,
  );

  const x = 'timeout';
  final cases = <String, NetSnapshot>{
    'no_link': shot(ru: x, world: x, a: x, b: x, family: 'none'),
    'no_internet': shot(ru: x, world: x, a: x, b: x),
    'whitelist': shot(world: x, a: x, b: x),
    'home_ip': shot(a: x, b: x),
    'home_ip_partial': shot(a: x),
    'dns': shot(dns: 'fail'),
    'dns_foreign': shot(dns: 'foreign'),
    'home_name': shot(tls: x, alias: 'ok'),
    'home_tls': shot(tls: x, alias: x),
    'net_ok': shot(),
    // По IPv4-адресам из сети «только IPv6» судить нельзя.
    'unknown': shot(ru: x, world: x, a: x, b: x, family: 'v6'),
  };

  test('AC:RL-sync-stall-native-stack/17 — у каждой версии свой вывод', () {
    expect(cases.keys.toSet(), NetSnapshot.verdicts);
    for (final MapEntry(key: name, value: s) in cases.entries) {
      expect(s.verdict, name);
    }
  });

  test('AC:RL-sync-stall-native-stack/19 — значения клиента есть в схеме '
      'сервера, IP телефона в полях нет', () {
    final server = File(
      '../../servers/liza-bot-api/adapter/etalon_protocol.py',
    ).readAsStringSync();
    for (final v in NetSnapshot.verdicts) {
      expect(server, contains('"$v"'));
    }
    for (final s in cases.values) {
      for (final key in s.toFields().keys) {
        expect(server, contains('"$key"'));
      }
    }
    expect(shot().toFields().values.join(' '), isNot(contains('.')));
  });

  test('AC:RL-sync-stall-native-stack/17 — снимок целиком: закрыт один адрес '
      'и имя → TLS идёт на живой адрес, потом с запасным именем', () async {
    final tls = <String>[];
    NetSnapshotProbe.tcpOverride = (ip) async => const {
      '77.88.8.8': 'refused',
      '8.8.8.8': 'unreachable',
      '45.12.230.196': 'timeout',
      '136.234.74.214': 'ok',
    }[ip]!;
    NetSnapshotProbe.dnsOverride = (host) async =>
        host == 'ya.ru' ? 'timeout' : 'ok';
    NetSnapshotProbe.tlsOverride = (ip, name) async {
      tls.add('$ip $name');
      return name == 'prod.hc.liza.ru' ? 'ok' : 'timeout';
    };
    addTearDown(() {
      NetSnapshotProbe.tcpOverride = null;
      NetSnapshotProbe.dnsOverride = null;
      NetSnapshotProbe.tlsOverride = null;
    });
    final s = await NetSnapshotProbe.take(
      Uri.parse('https://synapse.liza.laba.prodamus.tech'),
    );
    expect(s!.verdict, 'home_name');
    expect(
      [s.ipRu, s.ipWorld, s.ipHomeA, s.ipHomeB, s.dnsHome, s.dnsOther],
      ['refused', 'unreachable', 'timeout', 'ok', 'ok', 'timeout'],
    );
    expect(tls, [
      '136.234.74.214 synapse.liza.laba.prodamus.tech',
      '136.234.74.214 prod.hc.liza.ru',
    ]);
    expect(
      await NetSnapshotProbe.take(Uri.parse('http://localhost:8008')),
      isNull,
    );
  });

  test('семейство адресов', () {
    expect(NetSnapshotProbe.ipFamilyOf(null), 'unknown');
    expect(NetSnapshotProbe.ipFamilyOf({}), 'none');
    expect(NetSnapshotProbe.ipFamilyOf({'fd00::1'}), 'none');
    expect(NetSnapshotProbe.ipFamilyOf({'10.1.1.1', 'fd00::1'}), 'v4');
    expect(NetSnapshotProbe.ipFamilyOf({'2a00::1'}), 'v6');
    expect(NetSnapshotProbe.ipFamilyOf({'10.1.1.1', '2a00::1'}), 'both');
  });

  test('исход соединения: таймаут, отказ, нет маршрута', () {
    String of(int code) => NetSnapshotProbe.outcomeOf(
      SocketException('x', osError: OSError('', code)),
    );
    expect(NetSnapshotProbe.outcomeOf(TimeoutException('')), 'timeout');
    expect(
      NetSnapshotProbe.outcomeOf(
        const SocketException('Connection timed out, host: x'),
      ),
      'timeout',
    );
    expect([of(61), of(111)], everyElement('refused'));
    expect([of(51), of(65), of(101)], everyElement('unreachable'));
  });

  test('TLS молчит при живом TCP → timeout, а не ok', () async {
    final silent = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    silent.listen((s) => s.listen((_) {}, onError: (_) {}));
    addTearDown(silent.close);
    expect(
      await NetSnapshotProbe.tls('127.0.0.1', 'x.example', port: silent.port),
      'timeout',
    );
  });
}

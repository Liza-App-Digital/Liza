import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'package:matrix/matrix.dart' show Logs;

import 'package:liza/config/app_config.dart';
import 'package:liza/utils/failover_routing_http_client.dart';
import 'package:liza/utils/media_qoe_session.dart';
import 'package:liza/utils/reach_probe.dart';

/// Снимок сети во время простоя sync — чтобы назвать причину, а не гадать.
///
/// 22.12 у человека дважды по 4–5 минут не проходило ничего, и данных хватило
/// только на «до сервера не дошло». Снимок разводит версии: нет интернета,
/// сломан DNS, оператор пускает только в белый список, закрыты именно наши IP,
/// TLS рвётся по имени сайта, либо сеть исправна и встала сама Лиза.
///
/// Пробы — только установка соединения, без данных о человеке. IP телефона не
/// отправляется и не пишется в журнал: сравнивается в памяти.
class NetSnapshot {
  const NetSnapshot({
    required this.ipRu,
    required this.ipWorld,
    required this.ipHomeA,
    required this.ipHomeB,
    required this.dnsHome,
    required this.dnsOther,
    required this.tlsHome,
    required this.tlsAlias,
    required this.ipFamily,
  });

  /// TCP по голому IP, без DNS: российский адрес из белых списков, зарубежный,
  /// два адреса нашего входа. `ok | timeout | refused | unreachable | fail`.
  final String ipRu;
  final String ipWorld;
  final String ipHomeA;
  final String ipHomeB;

  /// `ok | foreign | fail | timeout`; foreign — имя ведёт не на наш вход.
  final String dnsHome;
  final String dnsOther;

  /// TLS на наш IP с обычным и с запасным именем; `skipped` — проверять нечего.
  final String tlsHome;
  final String tlsAlias;

  /// Адреса интерфейсов телефона: `v4 | v6 | both | none | unknown`.
  final String ipFamily;

  static const verdicts = {
    'no_link',
    'no_internet',
    'dns',
    'dns_foreign',
    'whitelist',
    'home_ip',
    'home_ip_partial', //
    'home_tls', 'home_name', 'net_ok', 'unknown',
  };

  String get verdict {
    final homeUp = ipHomeA == 'ok' || ipHomeB == 'ok';
    final homeAll = ipHomeA == 'ok' && ipHomeB == 'ok';
    if (!homeUp) {
      if (ipFamily == 'none') return 'no_link';
      // В сети только IPv6 проба по IPv4-адресу ничего не доказывает.
      if (ipFamily == 'v6') return 'unknown';
      if (ipRu != 'ok' && ipWorld != 'ok') return 'no_internet';
      if (ipRu == 'ok' && ipWorld != 'ok') return 'whitelist';
      return 'home_ip';
    }
    if (dnsHome == 'fail' || dnsHome == 'timeout') return 'dns';
    if (tlsHome != 'ok') return tlsAlias == 'ok' ? 'home_name' : 'home_tls';
    // Имя ведёт не на наш адрес: VPN, роутер с подменой, NAT64 или перехват.
    // Пробы шли на настоящий адрес, поэтому сам обрыв этим ещё не доказан.
    if (dnsHome == 'foreign') return 'dns_foreign';
    return homeAll ? 'net_ok' : 'home_ip_partial';
  }

  Map<String, Object> toFields() => {
    'verdict': verdict,
    'ip_ru': ipRu,
    'ip_world': ipWorld,
    'ip_home_a': ipHomeA,
    'ip_home_b': ipHomeB,
    'dns_home': dnsHome,
    'dns_other': dnsOther,
    'tls_home': tlsHome,
    'tls_alias': tlsAlias,
    'ip_family': ipFamily,
  };
}

abstract final class NetSnapshotProbe {
  static const timeout = Duration(seconds: 5);

  /// Публичные DNS Яндекса и Google: слушают 443, живут на постоянных IP.
  static const ruIp = '77.88.8.8';
  static const worldIp = '8.8.8.8';

  /// Подмена соединений в тестах: снимок собирается настоящим [take].
  @visibleForTesting
  static Future<String> Function(String ip)? tcpOverride;
  @visibleForTesting
  static Future<String> Function(String host)? dnsOverride;
  @visibleForTesting
  static Future<String> Function(String ip, String name)? tlsOverride;

  /// null — снимать нечего: Web или локальный сервер разработчика.
  static Future<NetSnapshot?> take(Uri? homeserver) async {
    if (kIsWeb || homeserver == null) return null;
    final host = homeserver.host;
    if (AppConfig.isLocalHost(host)) return null;
    final [homeA, homeB] = ConnProbe.edgeIps.toList();
    final watch = Stopwatch()..start();
    final tcpProbe = tcpOverride ?? _tcp;
    final tlsProbe = tlsOverride ?? tls;
    final tcp = Future.wait([
      tcpProbe(ruIp),
      tcpProbe(worldIp),
      tcpProbe(homeA),
      tcpProbe(homeB),
    ]);
    final dnsHome = dnsOverride?.call(host) ?? _dns(host, ConnProbe.edgeIps);
    final other = ReachProbe.external.host;
    final dnsOther = dnsOverride?.call(other) ?? _dns(other, null);
    final family = signature().then((s) => ipFamilyOf(s));
    final [ru, world, a, b] = await tcp;
    final homeIp = a == 'ok'
        ? homeA
        : b == 'ok'
        ? homeB
        : null;
    var tlsHome = 'skipped';
    var tlsAlias = 'skipped';
    if (homeIp != null) {
      tlsHome = await tlsProbe(homeIp, host);
      // Проверяем SNI-алиас на том же edge Selectel (prod.hc.liza.ru),
      // а не кросс-провайдерное зеркало VK Cloud (у того другой IP/серт).
      final alias = EndpointSource.sameEdgeAliasFor(host);
      if (tlsHome != 'ok' && alias != null) {
        tlsAlias = await tlsProbe(homeIp, alias);
      }
    }
    final snapshot = NetSnapshot(
      ipRu: ru,
      ipWorld: world,
      ipHomeA: a,
      ipHomeB: b,
      dnsHome: await dnsHome,
      dnsOther: await dnsOther,
      tlsHome: tlsHome,
      tlsAlias: tlsAlias,
      ipFamily: await family,
    );
    Logs().w(
      '[net-snapshot] ${snapshot.toFields()} net=${MediaQoe.net} '
      'за ${watch.elapsedMilliseconds} мс',
    );
    return snapshot;
  }

  /// Адреса телефона во внешних сетях. Только для сравнения в памяти.
  static Future<Set<String>?> signature() async {
    if (kIsWeb) return null;
    try {
      final list = await NetworkInterface.list().timeout(timeout);
      return {
        for (final i in list)
          for (final a in i.addresses)
            if (!a.isLoopback && !a.isLinkLocal) a.address,
      };
    } catch (_) {
      return null;
    }
  }

  @visibleForTesting
  static String ipFamilyOf(Set<String>? addresses) {
    if (addresses == null) return 'unknown';
    // fc00::/7 — локальные адреса, в интернет через них не выйти.
    final v6 = addresses.any(
      (a) =>
          a.contains(':') &&
          !RegExp('^f[cd]', caseSensitive: false).hasMatch(a),
    );
    final v4 = addresses.any((a) => !a.contains(':'));
    if (v4 && v6) return 'both';
    if (v4) return 'v4';
    return v6 ? 'v6' : 'none';
  }

  static Future<String> _tcp(String ip) async {
    try {
      final socket = await Socket.connect(ip, 443, timeout: timeout);
      socket.destroy();
      return 'ok';
    } catch (e) {
      return outcomeOf(e);
    }
  }

  static Future<String> _dns(String host, Set<String>? expected) async {
    try {
      final found = await InternetAddress.lookup(host).timeout(timeout);
      if (found.isEmpty) return 'fail';
      if (expected == null) return 'ok';
      return found.any((a) => expected.contains(a.address)) ? 'ok' : 'foreign';
    } on TimeoutException {
      return 'timeout';
    } catch (_) {
      return 'fail';
    }
  }

  @visibleForTesting
  static Future<String> tls(String ip, String name, {int port = 443}) async {
    Socket? socket;
    try {
      socket = await Socket.connect(ip, port, timeout: timeout);
      final secure = await SecureSocket.secure(
        socket,
        host: name,
      ).timeout(timeout);
      secure.destroy();
      return 'ok';
    } catch (e) {
      return outcomeOf(e);
    } finally {
      socket?.destroy();
    }
  }

  /// Коды errno: macOS/iOS, Linux/Android, Windows.
  @visibleForTesting
  static String outcomeOf(Object e) {
    if (e is TimeoutException) return 'timeout';
    if (e is! SocketException) return 'fail';
    final code = e.osError?.errorCode;
    if (code == null) {
      return e.message.contains('timed out') ? 'timeout' : 'fail';
    }
    if (const {61, 111, 10061}.contains(code)) return 'refused';
    if (const {60, 110, 10060}.contains(code)) return 'timeout';
    if (const {
      50,
      51,
      64,
      65,
      100,
      101,
      113,
      10050,
      10051,
      10065,
    }.contains(code)) {
      return 'unreachable';
    }
    return 'fail';
  }
}

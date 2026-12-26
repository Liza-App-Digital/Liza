import 'dart:async';
import 'dart:convert';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:device_info_plus/device_info_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:http/http.dart' as http;
import 'package:matrix/matrix.dart';
import 'package:package_info_plus/package_info_plus.dart';

import 'package:liza/config/app_config.dart';
import 'package:liza/utils/app_exit/app_exit_tracker.dart';
import 'package:liza/utils/journey.dart';
import 'package:liza/utils/media_qoe_outbox.dart';
import 'package:liza/utils/media_qoe_session.dart';
import 'package:liza/utils/push_contract_transport.dart';
import 'package:liza/utils/push_journal.dart';

/// Тип сети `connectivity_plus` → закрытый enum сервера.
@visibleForTesting
String mediaQoeNet(List<ConnectivityResult> results) {
  if (results.contains(ConnectivityResult.vpn)) return 'vpn';
  if (results.contains(ConnectivityResult.ethernet)) return 'ethernet';
  if (results.contains(ConnectivityResult.wifi)) return 'wifi';
  if (results.contains(ConnectivityResult.mobile)) return 'mobile';
  if (results.contains(ConnectivityResult.none)) return 'none';
  return results.isEmpty ? 'unknown' : 'other';
}

/// Модель устройства для журнала. Только модель железа: на iOS предпочитаем
/// `utsname.machine` (напр. `iPhone16,2` вместо общего `"iPhone"` для диагностики
/// аппаратного декодера — хранится только в 30-дн таблице с ограниченным доступом);
/// на Windows модели нет, а `computerName` — ПДн, туда не смотрим.
@visibleForTesting
String mediaQoeModel(Map<String, dynamic> data) {
  final uts = data['utsname'];
  if (uts is Map && uts['machine'] is String) {
    final machine = (uts['machine'] as String).trim();
    if (machine.isNotEmpty) return machine;
  }
  final model = data['model'] ?? data['modelName'];
  return model is String ? model : '';
}

String _clip(String value, int max) {
  final clean = value.replaceAll(RegExp(r'[\x00-\x1f]'), ' ').trim();
  return clean.length <= max ? clean : clean.substring(0, max);
}

/// Устанавливает [MediaQoeOutbox] приёмником маяка и отправляет накопленное
/// в liza-bot-api — только на переднем плане, от имени первого аккаунта с
/// доверенным хоумсервером. Два экземпляра: [instance] — маяк видео
/// (`/media`, schema 1), [journey] — журнал попыток «Эталона» (`/journey`,
/// schema 2, свой файл очереди: шторм одного не вытесняет другой).
class MediaQoeReporter {
  MediaQoeReporter._({
    required this.path,
    required this.schema,
    required this.fileName,
    required this.install,
  });

  static final MediaQoeReporter instance = MediaQoeReporter._(
    path: '/liza/telemetry/v1/media',
    schema: 1,
    fileName: 'media_qoe_outbox.json',
    install: (sink) => MediaQoe.sink = sink,
  );

  static final MediaQoeReporter journey = MediaQoeReporter._(
    path: '/liza/telemetry/v1/journey',
    schema: 2,
    fileName: 'etalon_journey_outbox.json',
    install: (sink) => Journey.sink = sink,
  );

  final String path;
  final int schema;
  final String fileName;
  final void Function(MediaQoeSink? sink) install;

  /// Перепись устройства (только у [journey]): раз в сутки, см. [Journey.census].
  Future<Map<String, Object>> Function()? census;
  int _censusDay = -1;

  MediaQoeOutbox? _outbox;
  List<Client> Function()? _clients;
  StreamSubscription<List<ConnectivityResult>>? _net;
  Map<String, Object>? _client;
  Timer? _debounce;

  void start({required List<Client> Function() clients}) {
    _clients = clients;
    if (_outbox != null) return;
    final outbox = MediaQoeOutbox(
      store: mediaQoeDefaultStore(fileName: fileName),
    );
    _outbox = outbox;
    install(_DrainingSink(outbox, _schedule));
    unawaited(_init(outbox));
  }

  Future<void> _init(MediaQoeOutbox outbox) async {
    try {
      final connectivity = Connectivity();
      MediaQoe.net = mediaQoeNet(await connectivity.checkConnectivity());
      _net = connectivity.onConnectivityChanged.listen(
        (r) => MediaQoe.net = mediaQoeNet(r),
        onError: (Object _) {},
      );
    } catch (_) {}
    try {
      await outbox.load();
      _client = await _clientInfo();
    } catch (_) {}
    if (identical(this, journey)) _reportAppExits();
    _schedule();
  }

  /// Итоги прошлых запусков (LABA-3005) ждали на диске, пока не было журнала.
  void _reportAppExits() {
    AppExitTracker.instance?.drain((exit) {
      if (Journey.sink == null) return false;
      Journey.record('app_exit', exit['outcome'] as String? ?? '', {
        'exit_build': exit['exit_build'] as int? ?? 0,
        'stage': exit['stage'] as String? ?? 'boot',
        'module': exit['module'] as String? ?? 'none',
        if (exit['boot_ms'] is int) 'boot_ms': exit['boot_ms'] as int,
      });
      return true;
    });
  }

  Future<Map<String, Object>> _clientInfo() async {
    final package = await PackageInfo.fromPlatform();
    var os = '';
    var model = '';
    try {
      final info = DeviceInfoPlugin();
      if (kIsWeb) {
        final web = await info.webBrowserInfo;
        os = web.platform ?? '';
        model = web.browserName.name;
      } else {
        final data = (await info.deviceInfo).data;
        os =
            '${data['systemName'] ?? data['osRelease'] ?? data['productName'] ?? ''} '
            '${data['systemVersion'] ?? (data['version'] is Map ? (data['version'] as Map)['release'] : null) ?? data['osVersion'] ?? data['displayVersion'] ?? ''}';
        model = mediaQoeModel(data);
      }
    } catch (_) {}
    final build = package.buildNumber;
    return {
      'platform': pushReportPlatform(),
      'os': _clip(os, 64),
      'model': _clip(model, 64),
      'build': RegExp(r'^\d{1,12}$').hasMatch(build) ? build : '0',
      'version': _clip(package.version, 32),
    };
  }

  /// Смена жизненного цикла: на переднем плане досылаем накопленное.
  void lifecycleChanged(AppLifecycleState? state) {
    if (state == AppLifecycleState.resumed) _schedule();
  }

  Future<void> _maybeCensus() async {
    final collect = census;
    if (collect == null) return;
    final day = DateTime.now().millisecondsSinceEpoch ~/ 86400000;
    if (day == _censusDay) return;
    _censusDay = day;
    try {
      Journey.record('census', 'ok', await collect());
    } catch (_) {}
  }

  void _schedule() {
    _debounce?.cancel();
    _debounce = Timer(const Duration(seconds: 10), () => unawaited(drain()));
  }

  static bool _foreground() {
    final state = WidgetsBinding.instance.lifecycleState;
    return state == null ||
        state == AppLifecycleState.resumed ||
        state == AppLifecycleState.inactive;
  }

  Future<void> drain() async {
    final outbox = _outbox;
    final client = _client;
    final account = _account();
    if (outbox == null || client == null || account == null) return;
    if (!_foreground()) return;
    // Перепись ставится в ту же последовательную очередь outbox до drain —
    // pending здесь ещё 0, поэтому без раннего выхода по нему.
    await _maybeCensus();
    final hs = account.homeserver!;
    final url = Uri.parse(
      '${AppConfig.lizaBotApiBaseForHomeserver(hs.host)}$path',
    );
    await outbox.drainDetailed(client, (info, events) async {
      final dropped = identical(this, instance)
          ? outbox.takeDroppedEventsCount()
          : 0;
      final opens = identical(this, instance)
          ? MediaQoe.takeSurfaceOpens()
          : const <String, int>{};
      final http.Response response;
      try {
        response = await http
            .post(
              url,
              headers: {
                'Authorization': 'Bearer ${account.accessToken}',
                'X-Liza-Homeserver': hs.origin,
                'Content-Type': 'application/json',
              },
              body: jsonEncode({
                'schema': schema,
                'client': info,
                'events': events,
                if (dropped > 0) 'dropped_events_count': dropped,
                if (opens.isNotEmpty) 'surface_opens': opens,
              }),
            )
            .timeout(const Duration(seconds: 15));
      } catch (_) {
        if (dropped > 0) outbox.restoreDroppedEventsCount(dropped);
        for (final entry in opens.entries) {
          for (var i = 0; i < entry.value; i++) {
            MediaQoe.recordSurfaceOpen(entry.key);
          }
        }
        return const MediaQoeSendResult(-1);
      }
      if (response.statusCode != 200) {
        if (dropped > 0) outbox.restoreDroppedEventsCount(dropped);
        for (final entry in opens.entries) {
          for (var i = 0; i < entry.value; i++) {
            MediaQoe.recordSurfaceOpen(entry.key);
          }
        }
      }
      return MediaQoeSendResult.fromHttp(response.statusCode, response.body);
    }, canSend: _foreground);
  }

  /// Этот ли клиент — тот, от чьего имени уходит журнал.
  bool reportsFor(Client client) => identical(_account(), client);

  Client? _account() {
    for (final c in _clients?.call() ?? const <Client>[]) {
      if (c.isLogged() &&
          c.accessToken != null &&
          PushContractEndpoint.forIssuer(c.homeserver) != null) {
        return c;
      }
    }
    return null;
  }

  @visibleForTesting
  Future<void> stopForTest() async {
    _debounce?.cancel();
    await _net?.cancel();
    _net = null;
    _outbox = null;
    _client = null;
    _censusDay = -1;
    install(null);
  }
}

/// Итог попытки → запись + отложенный drain.
class _DrainingSink implements MediaQoeSink {
  _DrainingSink(this.outbox, this.onFinished);
  final MediaQoeOutbox outbox;
  final void Function() onFinished;

  @override
  void opened(Map<String, Object> event) => outbox.opened(event);

  @override
  void finished(Map<String, Object> event) {
    outbox.finished(event);
    onFinished();
  }

  @override
  void dropped(String attemptId) => outbox.dropped(attemptId);
}

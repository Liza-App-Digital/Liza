import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:http/http.dart' as http;
import 'package:matrix/matrix.dart';
import 'package:package_info_plus/package_info_plus.dart';

import 'package:liza/config/app_config.dart';
import 'package:liza/config/setting_keys.dart';
import 'package:liza/utils/file_logger.dart';
import 'package:liza/utils/log_redact.dart';
import 'package:liza/utils/push_contract_transport.dart';
import 'package:liza/utils/push_journal.dart';

/// Аккаунт, от имени которого устройство спрашивает заявку на журнал.
typedef LogPullAccount = ({String userId, String token, Uri homeserver});

/// Сжатый вычищенный журнал: base64 от gzip и длина до сжатия.
typedef LogPullPayload = ({String gzB64, int gzBytes});

/// Удалённый журнал устройства (спека 2026-11-26-remote-device-logs-design).
///
/// На переднем плане, при открытии приложения и не чаще раза в 15 минут
/// устройство спрашивает liza-bot-api, нет ли заявки на его журнал. Есть —
/// берёт хвост `liza.log`, вычищает ([redactLog]), сжимает в отдельном
/// изоляте и отправляет. Пользователь ничего не делает; выключить можно
/// переключателем в настройках безопасности.
class LogPull {
  LogPull({
    http.Client Function()? httpClient,
    DateTime Function()? now,
    bool Function()? foreground,
    bool Function()? enabled,
    Future<String> Function(int maxBytes)? tail,
    Future<LogPullPayload> Function(String text)? pack,
    Future<Map<String, String>> Function()? clientInfo,
    bool? supported,
  }) : _httpClient = httpClient ?? http.Client.new,
       _now = now ?? DateTime.now,
       _foreground = foreground ?? _appInForeground,
       _enabled = enabled ?? _settingEnabled,
       _tail = tail ?? FileLogger.instance.tailText,
       _pack = pack ?? packLogInIsolate,
       _clientInfo = clientInfo ?? _defaultClientInfo,
       _supported = supported ?? !kIsWeb;

  static final LogPull instance = LogPull();

  static const requestPath = '/liza/telemetry/v1/logs/request';
  static const uploadPath = '/liza/telemetry/v1/logs';
  static const pollEvery = Duration(minutes: 15);
  static const defaultPause = Duration(hours: 6);

  /// Потолок хвоста на клиенте и потолок сжатого (сервер принимает ≤ 512 КБ).
  static const maxTailBytes = 1024 * 1024;
  static const maxGzBytes = 512 * 1024;

  final http.Client Function() _httpClient;
  final DateTime Function() _now;
  final bool Function() _foreground;
  final bool Function() _enabled;
  final Future<String> Function(int) _tail;
  final Future<LogPullPayload> Function(String) _pack;
  final Future<Map<String, String>> Function() _clientInfo;
  final bool _supported;

  List<LogPullAccount> Function()? _accounts;
  DateTime? _lastPoll;
  final Map<String, DateTime> _pausedUntil = {};
  bool _busy = false;

  void start({required List<Client> Function() clients}) {
    startWithAccounts(() => _eligible(clients()));
    unawaited(poll());
  }

  @visibleForTesting
  void startWithAccounts(List<LogPullAccount> Function() accounts) {
    _accounts = accounts;
  }

  void lifecycleChanged(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) unawaited(poll());
  }

  /// Один заход: спросить заявку у каждого аккаунта и ответить на неё.
  /// Никогда не бросает — сбой здесь не должен доходить до интерфейса.
  Future<void> poll() async {
    if (_busy || !_supported || !_enabled() || !_foreground()) return;
    final now = _now();
    final accounts = _accounts?.call() ?? const <LogPullAccount>[];
    // Пауза — на аккаунт: чужой 429/404 не должен глушить остальных, а выход
    // из аккаунта снимает его паузу, чтобы повторный вход не ждал зря.
    _pausedUntil.removeWhere(
      (userId, until) =>
          !now.isBefore(until) || !accounts.any((a) => a.userId == userId),
    );
    final active = [
      for (final a in accounts)
        if (!_pausedUntil.containsKey(a.userId)) a,
    ];
    if (active.isEmpty) return;
    final last = _lastPoll;
    if (last != null && now.difference(last) < pollEvery) return;
    _busy = true;
    _lastPoll = now;
    final client = _httpClient();
    try {
      for (final account in active) {
        try {
          await _serve(client, account);
        } catch (_) {
          // Сбой одного аккаунта — тихо, остальные обслуживаем.
        }
      }
    } finally {
      client.close();
      _busy = false;
    }
  }

  /// Сервер попросил паузу — она ставится только этому аккаунту.
  Future<void> _serve(http.Client client, LogPullAccount account) async {
    final base = AppConfig.lizaBotApiBaseForHomeserver(account.homeserver.host);
    final headers = {
      'Authorization': 'Bearer ${account.token}',
      'X-Liza-Homeserver': account.homeserver.origin,
    };
    final response = await client
        .get(Uri.parse('$base$requestPath'), headers: headers)
        .timeout(const Duration(seconds: 15));
    if (_pauseOn(account, response)) return;
    if (response.statusCode != 200) return;
    final request = (jsonDecode(response.body) as Map)['request'];
    if (request is! Map || request['id'] is! String) return;
    final id = request['id'] as String;
    final max = request['max_bytes'] is int
        ? (request['max_bytes'] as int).clamp(1, maxTailBytes)
        : maxTailBytes;

    final Map<String, Object> body;
    try {
      body = await _answer(id, max);
    } catch (_) {
      // Чтение, редакция или сжатие упали — не отправляем ничего: лучше
      // остаться без журнала, чем выгрузить невычищенный.
      return;
    }
    final upload = await client
        .post(
          Uri.parse('$base$uploadPath'),
          headers: {...headers, 'Content-Type': 'application/json'},
          body: jsonEncode(body),
        )
        .timeout(const Duration(seconds: 60));
    _pauseOn(account, upload);
  }

  Future<Map<String, Object>> _answer(String id, int maxBytes) async {
    var limit = maxBytes;
    while (true) {
      final text = await _tail(limit);
      if (text.trim().isEmpty) return {'request_id': id, 'empty': true};
      final packed = await _pack(text);
      if (packed.gzBytes <= maxGzBytes) {
        return {
          'request_id': id,
          'gz_b64': packed.gzB64,
          'client': await _clientInfo(),
        };
      }
      // Журнал плохо сжимается — берём хвост вдвое короче.
      limit ~/= 2;
      if (limit < 16 * 1024) throw StateError('log does not fit');
    }
  }

  bool _pauseOn(LogPullAccount account, http.Response response) {
    final code = response.statusCode;
    if (code != 401 && code != 403 && code != 404 && code != 429) {
      return false;
    }
    final retry = int.tryParse(response.headers['retry-after'] ?? '');
    final pause = code == 429 && retry != null
        ? Duration(seconds: retry)
        : defaultPause;
    _pausedUntil[account.userId] = _now().add(pause);
    return true;
  }

  static List<LogPullAccount> _eligible(List<Client> clients) => [
    for (final c in clients)
      if (c.isLogged() &&
          c.userID != null &&
          c.accessToken != null &&
          c.homeserver != null &&
          PushContractEndpoint.forIssuer(c.homeserver) != null)
        (userId: c.userID!, token: c.accessToken!, homeserver: c.homeserver!),
  ];

  static bool _appInForeground() {
    final state = WidgetsBinding.instance.lifecycleState;
    return state == null ||
        state == AppLifecycleState.resumed ||
        state == AppLifecycleState.inactive;
  }

  static bool _settingEnabled() => AppSettings.sendLogsOnRequest.value;

  static Future<Map<String, String>> _defaultClientInfo() async {
    final package = await PackageInfo.fromPlatform();
    return {
      'platform': pushReportPlatform(),
      'build': package.buildNumber,
      'version': package.version,
      'os': Platform.operatingSystemVersion,
    };
  }

  @visibleForTesting
  void resetForTest() {
    _lastPoll = null;
    _pausedUntil.clear();
    _busy = false;
  }
}

/// Вычистить и сжать журнал вне UI-изолята.
Future<LogPullPayload> packLogInIsolate(String text) =>
    Isolate.run(() => packLog(text));

/// Чистая часть упаковки: [redactLog] → UTF-8 → gzip → base64.
@visibleForTesting
LogPullPayload packLog(String text) {
  final gz = GZipCodec().encode(utf8.encode(redactLog(text)));
  return (gzB64: base64Encode(gz), gzBytes: gz.length);
}

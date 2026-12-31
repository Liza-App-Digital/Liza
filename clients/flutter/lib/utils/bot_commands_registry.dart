import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:matrix/matrix.dart';

import 'package:liza/config/app_config.dart';
import 'package:liza/utils/background_http_request.dart';
import 'package:liza/utils/http_stack.dart';

/// Команда меню «/» бота (Liza Bot API `setMyCommands`).
class BotCommand {
  final String command;
  final String description;
  const BotCommand(this.command, this.description);
}

/// Меню «/» ботов: `GET {base}/liza/v1/bot-commands?mxid=<бот>[&scope=...][&room_id=...]`.
///
/// При наличии Matrix `accessToken` отправляет `Authorization: Bearer ...` и
/// `X-Liza-Homeserver`, чтобы сервер мог отдать персональные команды (`scope.type=user`
/// или `chat`), а для анонимных/старых клиентов сохраняется публичный фолбэк.
/// Кэш в памяти на 5 минут по `(homeserver, caller, bot, scope, roomId)`.
class BotCommandsRegistry {
  BotCommandsRegistry._() {
    HttpStackState.notifier.addListener(_onHttpStackChanged);
  }

  static final BotCommandsRegistry instance = BotCommandsRegistry._();

  /// Бампается, когда команды приехали — композер перестраивает подсказки.
  final ValueNotifier<int> revision = ValueNotifier<int>(0);

  http.Client? _ownedHttpClient;
  http.Client? _testHttpClient;
  int _generation = 0;

  @visibleForTesting
  http.Client get httpClient =>
      _testHttpClient ?? (_ownedHttpClient ??= http.Client());

  @visibleForTesting
  set httpClient(http.Client value) {
    _testHttpClient = value;
  }

  void _onHttpStackChanged() {
    _generation++;
    final old = _ownedHttpClient;
    _ownedHttpClient = null;
    old?.close();
  }

  static const Duration _ttl = Duration(minutes: 5);

  @visibleForTesting
  DateTime Function() now = DateTime.now;

  final Map<String, List<BotCommand>> _commands = {};
  final Map<String, DateTime> _fetchedAt = {};
  final Map<String, Future<void>> _inFlight = {};

  String _key(Client client, String botMxid, [String? scope, String? roomId]) =>
      '${client.homeserver?.host ?? ''}|${client.userID ?? ''}|$botMxid|${scope ?? 'default'}|${roomId ?? ''}';

  /// Команды бота (пусто, если не загружены или их нет). При запросе с
  /// [roomId]/[scope] откатываемся на менее специфичный кэш (room → scope → default).
  List<BotCommand> commandsFor(
    Client client,
    String botMxid, {
    String? scope,
    String? roomId,
  }) {
    if (roomId != null && roomId.isNotEmpty) {
      final forRoom = _commands[_key(client, botMxid, scope, roomId)];
      if (forRoom != null) return forRoom;
    }
    final scoped = _commands[_key(client, botMxid, scope)];
    if (scoped != null) return scoped;
    if (scope != null) {
      return _commands[_key(client, botMxid)] ?? const [];
    }
    return const [];
  }

  bool hasCommand(
    Client client,
    String botMxid,
    String name, {
    String? scope,
    String? roomId,
  }) => commandsFor(
    client,
    botMxid,
    scope: scope,
    roomId: roomId,
  ).any((c) => c.command == name.toLowerCase());

  /// Загрузить команды, если кэш устарел. Повторные вызовы во время загрузки
  /// получают тот же Future — подсказки «/» могут его дождаться.
  Future<void> ensureLoaded(
    Client client,
    String botMxid, {
    String? scope,
    String? roomId,
  }) {
    final key = _key(client, botMxid, scope, roomId);
    final running = _inFlight[key];
    if (running != null) return running;
    final last = _fetchedAt[key];
    if (last != null && now().difference(last) < _ttl) {
      return Future.value();
    }
    // Блок, а не стрелка: remove() вернул бы сам этот Future, и whenComplete
    // ждал бы его же — вечное ожидание. Проверяем identical(), чтобы старый
    // запрос после reset() не удалил свежий _inFlight с тем же ключом.
    late final Future<void> future;
    future = load(client, botMxid, scope: scope, roomId: roomId)
        .whenComplete(() {
          if (identical(_inFlight[key], future)) {
            _inFlight.remove(key);
          }
        });
    _inFlight[key] = future;
    return future;
  }

  /// Идущая загрузка команд бота (null — не идёт). Подсказки «/» ждут её, чтобы
  /// команды появились, как только приехали, без ввода следующего символа:
  /// `Autocomplete` пересчитывает варианты только на изменение текста.
  Future<void>? loading(
    Client client,
    String botMxid, {
    String? scope,
    String? roomId,
  }) => _inFlight[_key(client, botMxid, scope, roomId)];

  @visibleForTesting
  Future<void> load(
    Client client,
    String botMxid, {
    String? scope,
    String? roomId,
  }) async {
    final key = _key(client, botMxid, scope, roomId);
    final base = AppConfig.lizaBotApiBaseForHomeserver(client.homeserver?.host);
    final query = <String, String>{
      'mxid': botMxid,
      if (scope != null && scope.isNotEmpty) 'scope': scope,
      if (roomId != null && roomId.isNotEmpty) 'room_id': roomId,
    };
    final url = Uri.parse(
      '$base/liza/v1/bot-commands',
    ).replace(queryParameters: query);
    final token = client.accessToken;
    final headers = <String, String>{
      if (token != null && token.isNotEmpty) 'Authorization': 'Bearer $token',
      if (token != null && token.isNotEmpty && client.homeserver != null)
        'X-Liza-Homeserver': client.homeserver!.toString(),
    };
    final gen = _generation;
    try {
      final resp = await sendBackgroundHttpRequest(
        client: httpClient,
        method: 'GET',
        url: url,
        headers: headers.isEmpty ? null : headers,
        timeout: const Duration(seconds: 8),
      );
      if (gen != _generation) return;
      _fetchedAt[key] = now();
      if (resp.statusCode != 200) {
        Logs().w('[BotCommands] $url → ${resp.statusCode}');
        return;
      }
      _commands[key] = parseBotCommands(
        jsonDecode(utf8.decode(resp.bodyBytes)),
      );
      revision.value++;
    } catch (e) {
      if (gen == _generation) {
        _fetchedAt[key] = now();
      }
      Logs().w('[BotCommands] load failed ($url): $e');
    }
  }

  @visibleForTesting
  void reset() {
    _generation++;
    now = DateTime.now;
    _commands.clear();
    _fetchedAt.clear();
    _inFlight.clear();
    _testHttpClient = null;
    final old = _ownedHttpClient;
    _ownedHttpClient = null;
    old?.close();
  }
}

/// Разбор ответа `/liza/v1/bot-commands`: `{"commands": [{command, description}]}`.
/// Мусорные записи пропускаем — меню не должно ронять композер.
List<BotCommand> parseBotCommands(Object? json) {
  final raw = json is Map ? json['commands'] : null;
  if (raw is! List) return const [];
  return [
    for (final c in raw)
      if (c is Map &&
          c['command'] is String &&
          (c['command'] as String).isNotEmpty)
        BotCommand(
          (c['command'] as String).toLowerCase(),
          c['description'] is String ? c['description'] as String : '',
        ),
  ];
}

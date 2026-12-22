import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:matrix/matrix.dart';

import 'package:liza/config/app_config.dart';
import 'package:liza/l10n/l10n.dart';
import 'package:liza/widgets/future_loading_dialog.dart';

String? avatarRestriction(Room room, L10n l10n) {
  if (room.isDirectChat) return l10n.chatAvatarGroupOnly;
  if (!room.canChangeStateEvent(EventTypes.RoomAvatar)) {
    return l10n.chatAvatarDenied;
  }
  return null;
}

/// Пара «фон + контрастный цвет иконки» для ручной генерации аватара чата.
/// Отделена от `Avatar.fallbackBackgrounds` (5 пастелей запросов Лизы, страж AC-8).
class ChatAvatarSwatch {
  const ChatAvatarSwatch(this.background, this.foreground);

  final Color background;
  final Color foreground;

  String get hex {
    final rgb = background.toARGB32() & 0x00FFFFFF;
    return '#${rgb.toRadixString(16).padLeft(6, '0').toUpperCase()}';
  }
}

/// 12 заметно разных, контрастных оттенков (совпадают с `CHAT_AVATAR_PALETTE` в
/// `servers/liza-memory/liza_memory/request_avatar.py`).
const List<ChatAvatarSwatch> kChatAvatarPalette = [
  ChatAvatarSwatch(Color(0xFFC4D6F2), Color(0xFF1A1A1A)),
  ChatAvatarSwatch(Color(0xFF1F7A63), Color(0xFFFFFFFF)),
  ChatAvatarSwatch(Color(0xFFF6D5BF), Color(0xFF1A1A1A)),
  ChatAvatarSwatch(Color(0xFF5B42C1), Color(0xFFFFFFFF)),
  ChatAvatarSwatch(Color(0xFFCDE8C0), Color(0xFF1A1A1A)),
  ChatAvatarSwatch(Color(0xFFB84A39), Color(0xFFFFFFFF)),
  ChatAvatarSwatch(Color(0xFFF9E4A0), Color(0xFF1A1A1A)),
  ChatAvatarSwatch(Color(0xFF2D6A9F), Color(0xFFFFFFFF)),
  ChatAvatarSwatch(Color(0xFFF4C4D4), Color(0xFF1A1A1A)),
  ChatAvatarSwatch(Color(0xFF37435A), Color(0xFFFFFFFF)),
  ChatAvatarSwatch(Color(0xFFB6E6DF), Color(0xFF1A1A1A)),
  ChatAvatarSwatch(Color(0xFFDCCBEA), Color(0xFF1A1A1A)),
];

class ChatAvatarContext {
  const ChatAvatarContext({
    required this.seed,
    required this.name,
    required this.topic,
    this.messages = const [],
  });

  final String seed;
  final String name;
  final String topic;
  final List<String> messages;

  ChatAvatarContext withMessages(List<String> nextMessages) =>
      ChatAvatarContext(
        seed: seed,
        name: name,
        topic: topic,
        messages: nextMessages,
      );
}

class ChatAvatarVariant {
  const ChatAvatarVariant.local({
    required this.iconKey,
    required this.iconData,
    required this.backgroundColor,
    required this.foregroundColor,
  }) : pngBytes = null;

  const ChatAvatarVariant.png({
    required this.iconKey,
    required this.backgroundColor,
    required this.pngBytes,
  }) : iconData = null,
       foregroundColor = const Color(0xFF1A1A1A);

  final String iconKey;
  final IconData? iconData;
  final Color backgroundColor;
  final Color foregroundColor;
  final Uint8List? pngBytes;

  bool get isRemotePng => pngBytes != null;

  String get colorHex {
    final rgb = backgroundColor.toARGB32() & 0x00FFFFFF;
    return '#${rgb.toRadixString(16).padLeft(6, '0').toUpperCase()}';
  }
}

typedef ChatAvatarSuggester =
    Future<List<ChatAvatarVariant>?> Function(
      Room room,
      ChatAvatarContext context, {
      required List<String> excludeIcons,
      required List<String> excludeColors,
      required int count,
    });

class _LocalIconSpec {
  const _LocalIconSpec(this.key, this.pattern, this.icon);

  final String key;
  final String pattern;
  final IconData icon;
}

/// 42 тематических иконки для локального контекстного фолбэка (когда сервер
/// недоступен или работает офлайн/тестовый режим).
const List<_LocalIconSpec> _kLocalIconSpecs = [
  _LocalIconSpec(
    'code',
    r'код|разработ|програм|фронт|бэк|бекенд|деплой|гит|api|sdk|dev|code|backend|frontend',
    Icons.code_rounded,
  ),
  _LocalIconSpec(
    'terminal',
    r'сервер|консол|скрипт|инфра|devops|linux|docker|k8s|terminal|cli',
    Icons.terminal_rounded,
  ),
  _LocalIconSpec(
    'bug',
    r'баг|ошибк|фикс|тест|qa|регресс|инцидент|bug|fix|issue|debug',
    Icons.bug_report_outlined,
  ),
  _LocalIconSpec(
    'database',
    r'база|бд|postgres|sql|данн|хранилищ|database|data|storage',
    Icons.storage_rounded,
  ),
  _LocalIconSpec(
    'palette',
    r'дизайн|макет|фигм|интерфейс|стиль|цвет|иконк|бренд|design|ui|ux|figma|art',
    Icons.palette_outlined,
  ),
  _LocalIconSpec(
    'brush',
    r'рисов|иллюстр|креатив|график|обложк|sketch|draw|creative',
    Icons.brush_outlined,
  ),
  _LocalIconSpec(
    'wallet',
    r'деньг|финанс|бюджет|оплат|касс|выручк|налог|бухгалт|тариф|money|budget|finance|pay',
    Icons.account_balance_wallet_outlined,
  ),
  _LocalIconSpec(
    'payments',
    r'плат[её]ж|сч[её]т|инвойс|эквайр|банк|карта|перевод|payment|billing|invoice|bank',
    Icons.payments_outlined,
  ),
  _LocalIconSpec(
    'analytics',
    r'аналит|метрик|график|отч[её]т|воронк|конверс|статист|kpi|okr|analytics|chart|report',
    Icons.insights_rounded,
  ),
  _LocalIconSpec(
    'trending',
    r'продаж|рост|выруч|лид|сделк|коммерц|sales|growth|revenue|deal',
    Icons.trending_up_rounded,
  ),
  _LocalIconSpec(
    'legal',
    r'юрист|договор|правов|закон|суд|оферт|соглашен|комплаенс|legal|law|contract',
    Icons.balance_outlined,
  ),
  _LocalIconSpec(
    'document',
    r'документ|регламент|инструкц|спека|тз|бриф|файл|pdf|doc|spec|docs',
    Icons.description_outlined,
  ),
  _LocalIconSpec(
    'support',
    r'поддержк|саппорт|обращен|тикет|помощ|клиентск|support|helpdesk|ticket',
    Icons.support_agent_rounded,
  ),
  _LocalIconSpec(
    'video',
    r'капсул|созвон|встреч|видео|запис|митап|конференц|вебинар|call|meeting|video',
    Icons.videocam_outlined,
  ),
  _LocalIconSpec(
    'mic',
    r'голос|аудио|подкаст|транскриб|диктов|voice|audio|podcast',
    Icons.mic_none_rounded,
  ),
  _LocalIconSpec(
    'bot',
    r'нейро|ии|бот|агент|промпт|gpt|llm|автоматиз|модел|лиза|liza|ai|bot|agent',
    Icons.smart_toy_outlined,
  ),
  _LocalIconSpec(
    'school',
    r'школ|обуч|курс|уч[её]б|студен|лекц|урок|тренинг|настав|school|learn|study|course',
    Icons.school_outlined,
  ),
  _LocalIconSpec(
    'book',
    r'книг|библиотек|чтен|знан|вики|база знан|book|wiki|reading|knowledge',
    Icons.menu_book_outlined,
  ),
  _LocalIconSpec(
    'megaphone',
    r'маркетинг|реклам|smm|контент|пост|блог|новост|рассыл|пиар|канал|marketing|ads|news',
    Icons.campaign_outlined,
  ),
  _LocalIconSpec(
    'task',
    r'проект|задач|спринт|план|дедлайн|трекер|канбан|бэклог|релиз|project|task|sprint',
    Icons.task_alt_rounded,
  ),
  _LocalIconSpec(
    'calendar',
    r'календар|расписан|событ|даты|график работ|calendar|schedule|event',
    Icons.calendar_month_outlined,
  ),
  _LocalIconSpec(
    'groups',
    r'команд|коллег|hr|найм|собесед|онбординг|рабоч|групп|team|work|hr|hiring',
    Icons.groups_outlined,
  ),
  _LocalIconSpec(
    'business',
    r'компан|офис|бизнес|корпорат|отдел|департамент|company|office|business',
    Icons.business_outlined,
  ),
  _LocalIconSpec(
    'handshake',
    r'партн[её]р|переговор|клиент|b2b|сотруднич|partner|client|cooperation',
    Icons.handshake_outlined,
  ),
  _LocalIconSpec(
    'shield',
    r'безопасн|доступ|парол|ключ|шифр|защит|аудит|security|auth|access|lock|privacy',
    Icons.shield_outlined,
  ),
  _LocalIconSpec(
    'flight',
    r'поезд|туризм|путеше|отпуск|билет|отел|перел[её]т|командиров|trip|travel|flight',
    Icons.flight_takeoff_rounded,
  ),
  _LocalIconSpec(
    'map',
    r'маршрут|карт|локац|адрес|город|навигац|map|route|location|city',
    Icons.explore_outlined,
  ),
  _LocalIconSpec(
    'food',
    r'еда|обед|ужин|завтрак|кафе|ресторан|пицц|кухн|рецепт|вкус|food|dinner|lunch|pizza',
    Icons.restaurant_outlined,
  ),
  _LocalIconSpec(
    'coffee',
    r'кофе|чай|перерыв|кофейн|бар|напит|coffee|tea|cafe',
    Icons.local_cafe_outlined,
  ),
  _LocalIconSpec(
    'fitness',
    r'спор[т]|бег|зал|трениров|футбол|йог|фитнес|sport|gym|fitness|run',
    Icons.fitness_center_rounded,
  ),
  _LocalIconSpec(
    'health',
    r'здоров|врач|медиц|клиник|аптек|самочувств|health|medical|doctor',
    Icons.favorite_border_rounded,
  ),
  _LocalIconSpec(
    'home',
    r'дом|квартир|жиль|аренд|дач|недвижим|семь|home|house|flat|rent|family',
    Icons.home_outlined,
  ),
  _LocalIconSpec(
    'build',
    r'ремонт|строй|мебел|инструмент|мастер|техник|repair|build|wrench|tools',
    Icons.handyman_outlined,
  ),
  _LocalIconSpec(
    'shopping',
    r'покупк|магазин|заказ|товар|маркет|wildberries|ozon|shop|store|order',
    Icons.shopping_bag_outlined,
  ),
  _LocalIconSpec(
    'delivery',
    r'доставк|склад|логист|посылк|курьер|груз|delivery|shipping|warehouse|logistics',
    Icons.local_shipping_outlined,
  ),
  _LocalIconSpec(
    'celebration',
    r'праздн|день рожд|корпоратив|вечерин|подар|поздрав|party|birthday|holiday|gift',
    Icons.celebration_outlined,
  ),
  _LocalIconSpec(
    'nature',
    r'природ|погод|сад|растен|цветы|эколог|лес|гор|nature|garden|eco|forest',
    Icons.eco_outlined,
  ),
  _LocalIconSpec(
    'pets',
    r'животн|котик|кот|собак|питом|вет|pet|cat|dog',
    Icons.pets_rounded,
  ),
  _LocalIconSpec(
    'music',
    r'музык|плейлист|концерт|песн|кино|игр|хобби|music|movie|game|hobby',
    Icons.headphones_outlined,
  ),
  _LocalIconSpec(
    'car',
    r'авто|машин|транспорт|дорог|гараж|парков|такси|car|auto|drive|taxi',
    Icons.directions_car_outlined,
  ),
  _LocalIconSpec(
    'lightbulb',
    r'иде[ия]|мозгов|брейншторм|гипотез|инновац|мысл|idea|brainstorm',
    Icons.lightbulb_outline_rounded,
  ),
  _LocalIconSpec(
    'rocket',
    r'запуск|старт|стартап|релиз|прорыв|ракет|launch|startup|rocket',
    Icons.rocket_launch_outlined,
  ),
];

int _stableHash(String input) {
  var hash = 0x811c9dc5;
  for (final unit in utf8.encode(input)) {
    hash ^= unit;
    hash = (hash * 0x01000193) & 0x7FFFFFFF;
  }
  return hash;
}

String _normalizeMessage(String raw) {
  final cleaned = raw.replaceAll(RegExp(r'\s+'), ' ').trim();
  if (cleaned.isEmpty || cleaned.startsWith('/')) return '';
  if (RegExp(r'^https?://\S+$').hasMatch(cleaned)) return '';
  return cleaned.length <= 160 ? cleaned : cleaned.substring(0, 160);
}

/// Быстрый синхронный контекст из метаданных комнаты и последнего события.
ChatAvatarContext initialChatAvatarContext(Room room) {
  final messages = <String>[];
  final last = room.lastEvent;
  if (last != null && last.type == EventTypes.Message && !last.redacted) {
    final text = _normalizeMessage(last.body);
    if (text.isNotEmpty) messages.add(text);
  }
  return ChatAvatarContext(
    seed: '${room.id}:${room.name}',
    name: room.name.trim(),
    topic: room.topic.trim(),
    messages: messages,
  );
}

/// Фильтрует и нормализует список текстовых событий комнаты для контекста генерации.
List<String> extractChatContextMessages(Iterable<Event> events) {
  final seen = <String>{};
  final collected = <String>[];
  for (final event in events) {
    if (event.type != EventTypes.Message || event.redacted) continue;
    final msgtype = event.messageType;
    if (msgtype != MessageTypes.Text && msgtype != MessageTypes.Notice) {
      continue;
    }
    final text = _normalizeMessage(event.body);
    if (text.isEmpty || !seen.add(text)) continue;
    collected.add(text);
    if (collected.length >= 12) break;
  }
  return collected;
}

/// Добирает до 12 последних расшифрованных текстовых сообщений из локальной БД
/// комнаты (без сетевых запросов, подписок и таймеров).
Future<ChatAvatarContext> enrichChatAvatarContext(
  Room room,
  ChatAvatarContext base,
) async {
  // В синтетических widget-тестах (FakeAsync) не будим фоновый sqflite-изолят,
  // чтобы не оставлять висящий внутренний таймер драйвера БД.
  if (_isSyntheticTestHost(room.client.homeserver)) {
    return base;
  }
  try {
    final events = await room.client.database.getEventList(room, limit: 25);
    final collected = extractChatContextMessages(events);
    if (collected.isNotEmpty) {
      return base.withMessages(collected);
    }
  } catch (_) {
    // Локальная БД недоступна или пуста — остаёмся на базовом контексте.
  }
  return base;
}

/// Подбирает упорядоченный список локальных контекстных вариантов без повторов
/// и с разнообразной палитрой из [kChatAvatarPalette].
List<ChatAvatarVariant> buildLocalChatAvatarVariants(
  ChatAvatarContext context, {
  Set<String> excludeIcons = const {},
  List<String> excludeColors = const [],
  int count = 6,
}) {
  final n = count.clamp(1, _kLocalIconSpecs.length);
  final nameLow = context.name.toLowerCase();
  final topicLow = context.topic.toLowerCase();
  final msgsLow = context.messages.join(' ').toLowerCase();
  final salt = _stableHash(context.seed.isEmpty ? context.name : context.seed);

  var effectiveExcluded = excludeIcons;
  if (_kLocalIconSpecs.length - effectiveExcluded.length < n) {
    effectiveExcluded = const {};
  }

  final scored = <({_LocalIconSpec spec, int score, int tie})>[];
  for (final spec in _kLocalIconSpecs) {
    if (effectiveExcluded.contains(spec.key)) continue;
    final re = RegExp(spec.pattern);
    final score =
        re.allMatches(nameLow).length * 4 +
        re.allMatches(topicLow).length * 3 +
        re.allMatches(msgsLow).length * 2;
    final tie = _stableHash('$salt:${spec.key}');
    scored.add((spec: spec, score: score, tie: tie));
  }
  scored.sort((a, b) {
    final byScore = b.score.compareTo(a.score);
    if (byScore != 0) return byScore;
    return a.tie.compareTo(b.tie);
  });

  final swatches = _pickSwatches(
    n,
    seed: context.seed,
    excludeColors: excludeColors,
  );
  final result = <ChatAvatarVariant>[];
  for (var i = 0; i < n && i < scored.length; i++) {
    final spec = scored[i].spec;
    final swatch = swatches[i % swatches.length];
    result.add(
      ChatAvatarVariant.local(
        iconKey: spec.key,
        iconData: spec.icon,
        backgroundColor: swatch.background,
        foregroundColor: swatch.foreground,
      ),
    );
  }
  return result;
}

List<ChatAvatarSwatch> _pickSwatches(
  int count, {
  required String seed,
  List<String> excludeColors = const [],
}) {
  final total = kChatAvatarPalette.length;
  final offset = _stableHash(seed.isEmpty ? 'liza' : seed) % total;
  final rotated = [
    for (var i = 0; i < total; i++) kChatAvatarPalette[(offset + i) % total],
  ];
  final excluded = excludeColors.map((c) => c.toUpperCase()).toSet();
  final fresh = [
    for (final s in rotated)
      if (!excluded.contains(s.hex)) s,
  ];
  if (fresh.length >= count) return fresh.take(count).toList();
  final lastExcluded = excludeColors.isEmpty
      ? ''
      : excludeColors.last.toUpperCase();
  final usedHex = fresh.map((s) => s.hex).toSet();
  final tail = [
    for (final s in rotated)
      if (!usedHex.contains(s.hex) && s.hex != lastExcluded) s,
  ];
  final lastItem = [
    for (final s in rotated)
      if (!usedHex.contains(s.hex) && s.hex == lastExcluded) s,
  ];
  return [...fresh, ...tail, ...lastItem].take(count).toList();
}

Color _parseHexColor(String? raw, Color fallback) {
  if (raw == null) return fallback;
  final match = RegExp(r'^#?([0-9a-fA-F]{6})$').firstMatch(raw.trim());
  if (match == null) return fallback;
  return Color(int.parse('FF${match.group(1)}', radix: 16));
}

bool _isSyntheticTestHost(Uri? homeserver) {
  final host = homeserver?.host.toLowerCase() ?? '';
  return host.isEmpty ||
      host.endsWith('.invalid') ||
      host.endsWith('.notexisting') ||
      host == 'example.com' ||
      host == 'example.org';
}

/// Клиент серверной контекстной генерации аватарок чата (`liza-bot-api` → `liza-memory`).
abstract final class ChatAvatarApi {
  static const Duration _timeout = Duration(seconds: 10);

  static Future<List<ChatAvatarVariant>?> suggest(
    Room room,
    ChatAvatarContext context, {
    List<String> excludeIcons = const [],
    List<String> excludeColors = const [],
    int count = 6,
  }) async {
    final client = room.client;
    final token = client.accessToken;
    if (token == null || token.isEmpty) return null;
    if (_isSyntheticTestHost(client.homeserver)) return null;

    final base = AppConfig.lizaBotApiBaseForHomeserver(client.homeserver?.host);
    final uri = Uri.parse('$base/liza/v1/chat-avatar/suggest');
    final headers = <String, String>{
      'Authorization': 'Bearer $token',
      'Content-Type': 'application/json',
      if (client.homeserver != null)
        'X-Liza-Homeserver': client.homeserver.toString(),
    };
    final payload = <String, Object?>{
      'name': context.name,
      'topic': context.topic,
      'messages': context.messages,
      'exclude_icons': excludeIcons,
      'exclude_colors': excludeColors,
      'count': count,
      'seed': context.seed,
    };
    try {
      final response = await client.httpClient
          .post(uri, headers: headers, body: jsonEncode(payload))
          .timeout(_timeout);
      if (response.statusCode != 200) {
        Logs().w('chat-avatar: suggest → ${response.statusCode}');
        return null;
      }
      final decoded = jsonDecode(utf8.decode(response.bodyBytes));
      if (decoded is! Map<String, dynamic>) return null;
      final rawVariants = decoded['variants'];
      if (rawVariants is! List) return null;
      final parsed = <ChatAvatarVariant>[];
      for (final item in rawVariants) {
        if (item is! Map) continue;
        final icon = item['icon'];
        final pngB64 = item['png_b64'];
        if (icon is! String || icon.isEmpty || pngB64 is! String) continue;
        try {
          final bytes = base64Decode(pngB64);
          if (bytes.length < 8) continue;
          parsed.add(
            ChatAvatarVariant.png(
              iconKey: icon,
              backgroundColor: _parseHexColor(
                item['color'] is String ? item['color'] as String : null,
                kChatAvatarPalette.first.background,
              ),
              pngBytes: bytes,
            ),
          );
        } catch (_) {
          continue;
        }
      }
      return parsed.isEmpty ? null : parsed;
    } catch (e) {
      Logs().w('chat-avatar: suggest failed: $e');
      return null;
    }
  }
}

class _AvatarPickResult {
  const _AvatarPickResult.bytes(this.pngBytes) : image = null;
  const _AvatarPickResult.image(this.image) : pngBytes = null;

  final Uint8List? pngBytes;
  final ui.Image? image;
}

Future<void> showChatAvatarDialog(
  BuildContext context,
  Room room, {
  ChatAvatarSuggester? suggestVariants,
}) async {
  final l10n = L10n.of(context);
  final restriction = avatarRestriction(room, l10n);
  if (restriction != null) {
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(restriction)));
    return;
  }

  final picked = await showDialog<_AvatarPickResult>(
    context: context,
    builder: (_) => _ChatAvatarDialog(
      room: room,
      suggestVariants: suggestVariants ?? ChatAvatarApi.suggest,
    ),
  );
  if (picked == null) return;
  try {
    if (!context.mounted) return;
    await showFutureLoadingDialog(
      context: context,
      future: () async {
        final Uint8List pngBytes;
        if (picked.pngBytes != null) {
          pngBytes = picked.pngBytes!;
        } else {
          final data = await picked.image!.toByteData(
            format: ui.ImageByteFormat.png,
          );
          pngBytes = data!.buffer.asUint8List();
        }
        final denied = avatarRestriction(room, l10n);
        if (denied != null) throw Exception(denied);
        await room.setAvatar(
          MatrixFile(
            bytes: pngBytes,
            name: 'avatar.png',
            mimeType: 'image/png',
          ),
        );
      },
    );
  } finally {
    picked.image?.dispose();
  }
}

class _ChatAvatarDialog extends StatefulWidget {
  const _ChatAvatarDialog({
    required this.room,
    required this.suggestVariants,
  });

  final Room room;
  final ChatAvatarSuggester suggestVariants;

  @override
  State<_ChatAvatarDialog> createState() => _ChatAvatarDialogState();
}

class _ChatAvatarDialogState extends State<_ChatAvatarDialog> {
  static const int _batchSize = 6;

  final GlobalKey _previewKey = GlobalKey();
  final List<String> _seenIcons = [];
  final List<String> _seenColors = [];
  final List<ChatAvatarVariant> _remoteQueue = [];
  final List<ChatAvatarVariant> _localQueue = [];

  late ChatAvatarContext _chatContext;
  late ChatAvatarVariant _current;
  bool _userStepped = false;
  bool _fetchingRemote = false;
  bool _remoteDisabled = false;

  @override
  void initState() {
    super.initState();
    _chatContext = initialChatAvatarContext(widget.room);
    _refillLocalQueue();
    _current = _popLocalVariant();
    _recordShown(_current);
    unawaited(_initContextAndRemote());
  }

  void _recordShown(ChatAvatarVariant variant) {
    if (!_seenIcons.contains(variant.iconKey)) {
      _seenIcons.add(variant.iconKey);
    }
    _seenColors.add(variant.colorHex);
    if (_seenColors.length > kChatAvatarPalette.length * 2) {
      _seenColors.removeRange(0, _seenColors.length - kChatAvatarPalette.length);
    }
  }

  void _refillLocalQueue() {
    final batch = buildLocalChatAvatarVariants(
      _chatContext,
      excludeIcons: _seenIcons.toSet(),
      excludeColors: _seenColors,
      count: _batchSize,
    );
    _localQueue.addAll(batch);
  }

  ChatAvatarVariant _popLocalVariant() {
    while (_localQueue.isNotEmpty) {
      final candidate = _localQueue.removeAt(0);
      if (candidate.iconKey != _currentKeyOrEmpty()) {
        return candidate;
      }
    }
    _refillLocalQueue();
    return _localQueue.removeAt(0);
  }

  String _currentKeyOrEmpty() =>
      _seenIcons.isEmpty ? '' : _seenIcons.last;

  Future<void> _initContextAndRemote() async {
    final enriched = await enrichChatAvatarContext(widget.room, _chatContext);
    if (!mounted) return;
    _chatContext = enriched;
    // Пересобираем локальный запас с учётом сообщений чата.
    _localQueue.clear();
    _refillLocalQueue();
    await _fetchRemoteBatch(replaceInitialIfUntouched: true);
  }

  Future<void> _fetchRemoteBatch({
    bool replaceInitialIfUntouched = false,
  }) async {
    if (_fetchingRemote || _remoteDisabled) return;
    _fetchingRemote = true;
    try {
      final excludeIcons = replaceInitialIfUntouched
          ? const <String>[]
          : List<String>.of(_seenIcons);
      final excludeColors = replaceInitialIfUntouched
          ? const <String>[]
          : List<String>.of(_seenColors);
      final variants = await widget.suggestVariants(
        widget.room,
        _chatContext,
        excludeIcons: excludeIcons,
        excludeColors: excludeColors,
        count: _batchSize,
      );
      if (!mounted) return;
      if (variants == null || variants.isEmpty) {
        _remoteDisabled = true;
        return;
      }
      final seenSet = _seenIcons.toSet();
      final queuedSet = _remoteQueue.map((v) => v.iconKey).toSet();
      final fresh = <ChatAvatarVariant>[];
      for (final v in variants) {
        if (!replaceInitialIfUntouched &&
            (seenSet.contains(v.iconKey) || queuedSet.contains(v.iconKey))) {
          continue;
        }
        fresh.add(v);
      }
      if (fresh.isEmpty) return;
      setState(() {
        if (replaceInitialIfUntouched && !_userStepped) {
          _seenIcons.clear();
          _seenColors.clear();
          _current = fresh.removeAt(0);
          _recordShown(_current);
          _remoteQueue.addAll(fresh);
        } else {
          _remoteQueue.addAll(fresh);
        }
      });
    } finally {
      _fetchingRemote = false;
    }
  }

  void _nextVariant() {
    _userStepped = true;
    ChatAvatarVariant? next;
    while (_remoteQueue.isNotEmpty) {
      final candidate = _remoteQueue.removeAt(0);
      if (candidate.iconKey != _current.iconKey) {
        next = candidate;
        break;
      }
    }
    next ??= _popLocalVariant();
    setState(() {
      _current = next!;
      _recordShown(_current);
    });
    if (!_remoteDisabled && _remoteQueue.length <= 2) {
      unawaited(_fetchRemoteBatch());
    }
  }

  void _apply() {
    if (_current.pngBytes != null) {
      Navigator.pop(context, _AvatarPickResult.bytes(_current.pngBytes!));
      return;
    }
    final boundary =
        _previewKey.currentContext!.findRenderObject()!
            as RenderRepaintBoundary;
    Navigator.pop(
      context,
      _AvatarPickResult.image(boundary.toImageSync(pixelRatio: 4)),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = L10n.of(context);
    final compact = MediaQuery.sizeOf(context).height < 380;
    final largeText = MediaQuery.textScalerOf(context).scale(14) > 17;
    final theme = Theme.of(context);
    final actionStyle = FilledButton.styleFrom(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 12),
    );
    final actions = [
      FilledButton.tonal(
        style: actionStyle,
        onPressed: () => Navigator.pop(context),
        child: Text(l10n.cancel),
      ),
      FilledButton(
        style: actionStyle,
        onPressed: _apply,
        child: Text(l10n.chatAvatarApply),
      ),
    ];

    final previewChild = _current.pngBytes != null
        ? Image.memory(
            _current.pngBytes!,
            width: 128,
            height: 128,
            fit: BoxFit.cover,
            gaplessPlayback: true,
          )
        : ColoredBox(
            color: _current.backgroundColor,
            child: Icon(
              _current.iconData ?? Icons.auto_awesome_outlined,
              size: 76,
              color: _current.foregroundColor,
            ),
          );

    return AlertDialog(
      constraints: const BoxConstraints(minWidth: 320, maxWidth: 360),
      insetPadding: EdgeInsets.symmetric(
        horizontal: 16,
        vertical: compact ? 8 : 16,
      ),
      backgroundColor: theme.colorScheme.surfaceContainerHigh,
      scrollable: true,
      titlePadding: EdgeInsets.fromLTRB(20, compact ? 12 : 20, 20, 0),
      title: Text(
        l10n.chatAvatarTitle,
        textAlign: TextAlign.center,
        style: theme.textTheme.titleLarge?.copyWith(
          fontSize: 20,
          fontWeight: FontWeight.w600,
        ),
      ),
      contentPadding: EdgeInsets.fromLTRB(20, compact ? 12 : 24, 20, 0),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          ClipOval(
            child: RepaintBoundary(
              key: _previewKey,
              child: SizedBox.square(
                dimension: 128,
                child: previewChild,
              ),
            ),
          ),
          const SizedBox(height: 16),
          TextButton.icon(
            style: TextButton.styleFrom(
              minimumSize: const Size(0, 44),
              padding: const EdgeInsets.symmetric(horizontal: 16),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              visualDensity: VisualDensity.standard,
            ),
            onPressed: _nextVariant,
            icon: const Icon(Icons.refresh_rounded, size: 20),
            label: Text(l10n.chatAvatarNext),
          ),
        ],
      ),
      actionsPadding: EdgeInsets.symmetric(
        horizontal: 20,
        vertical: compact ? 10 : 18,
      ),
      actions: [
        if (largeText)
          Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 8,
            children: actions,
          )
        else
          Row(
            spacing: 12,
            children: [
              for (final action in actions) Expanded(child: action),
            ],
          ),
      ],
    );
  }
}

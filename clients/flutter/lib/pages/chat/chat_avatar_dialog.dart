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
import 'package:liza/widgets/app_toast.dart';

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

/// 12 заметно разных, контрастных оттенков по всему цветовому кругу
/// (совпадают с `CHAT_AVATAR_PALETTE` в `servers/liza-memory/liza_memory/request_avatar.py`).
const List<ChatAvatarSwatch> kChatAvatarPalette = [
  ChatAvatarSwatch(Color(0xFF2563EB), Color(0xFFFFFFFF)),
  ChatAvatarSwatch(Color(0xFF1B7F66), Color(0xFFFFFFFF)),
  ChatAvatarSwatch(Color(0xFFC94A32), Color(0xFFFFFFFF)),
  ChatAvatarSwatch(Color(0xFF5B42C1), Color(0xFFFFFFFF)),
  ChatAvatarSwatch(Color(0xFFF6C95E), Color(0xFF1A1A1A)),
  ChatAvatarSwatch(Color(0xFFB8336A), Color(0xFFFFFFFF)),
  ChatAvatarSwatch(Color(0xFF0E7490), Color(0xFFFFFFFF)),
  ChatAvatarSwatch(Color(0xFFB7E4C7), Color(0xFF1A1A1A)),
  ChatAvatarSwatch(Color(0xFF37435A), Color(0xFFFFFFFF)),
  ChatAvatarSwatch(Color(0xFFF4BE9D), Color(0xFF1A1A1A)),
  ChatAvatarSwatch(Color(0xFF3F7D20), Color(0xFFFFFFFF)),
  ChatAvatarSwatch(Color(0xFFD5C4F2), Color(0xFF1A1A1A)),
];

ChatAvatarSwatch _swatchForColor(Color color) {
  final rgb = color.toARGB32() & 0x00FFFFFF;
  for (final swatch in kChatAvatarPalette) {
    if ((swatch.background.toARGB32() & 0x00FFFFFF) == rgb) {
      return swatch;
    }
  }
  final fg = color.computeLuminance() > 0.36
      ? const Color(0xFF1A1A1A)
      : const Color(0xFFFFFFFF);
  return ChatAvatarSwatch(color, fg);
}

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
  }) : pngBytes = null,
       maskBytes = null;

  const ChatAvatarVariant.png({
    required this.iconKey,
    required this.backgroundColor,
    required this.pngBytes,
    this.maskBytes,
  }) : iconData = null,
       foregroundColor = const Color(0xFF1A1A1A);

  final String iconKey;
  final IconData? iconData;
  final Color backgroundColor;
  final Color foregroundColor;
  final Uint8List? pngBytes;
  final Uint8List? maskBytes;

  bool get isRemotePng => pngBytes != null;

  bool get supportsRecolor => maskBytes != null || iconData != null;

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
  const _LocalIconSpec(
    this.key,
    this.pattern,
    this.icon, {
    this.isWrapper = false,
  });

  final String key;
  final String pattern;
  final IconData icon;
  final bool isWrapper;
}

const String _wb = r'(?<![a-zа-яё0-9])';
const String _we = r'(?![a-zа-яё0-9])';

/// 42 тематических иконки для локального контекстного фолбэка (офлайн/ошибка
/// сервера). Все шаблоны привязаны к границам слов, чтобы исключить ложные
/// совпадения вроде «кот» в «который», «бот» в «работа», «ии» в «компании».
const List<_LocalIconSpec> _kLocalIconSpecs = [
  _LocalIconSpec(
    'code',
    '$_wb(?:разработ|програм|фронт|бэкенд|бекенд|депло|кодинг|backend|frontend|deploy|python|flutter)|$_wb(?:код|кода|коде|коду|бэк|гит|git|api|sdk|dev|code)$_we',
    Icons.code_rounded,
  ),
  _LocalIconSpec(
    'terminal',
    '$_wb(?:сервер|консол|скрипт|инфра|девопс|devops|linux|docker|kubernetes|terminal)|$_wb(?:cli|k8s)$_we',
    Icons.terminal_rounded,
  ),
  _LocalIconSpec(
    'bug',
    '$_wb(?:ошибк|фикс|тестир|автотест|регресс|инцидент|дефект|багфикс|debug|issue)|$_wb(?:баг|баги|багов|бага|тест|тесты|тестов|qa|bug|fix)$_we',
    Icons.bug_report_outlined,
  ),
  _LocalIconSpec(
    'database',
    '$_wb(?:база данн|базы данн|хранилищ|postgres|миграц|датасет|database|storage)|$_wb(?:бд|sql|db|база|базы|базу|данные|данных)$_we',
    Icons.storage_rounded,
  ),
  _LocalIconSpec(
    'palette',
    '$_wb(?:дизайн|макет|фигм|интерфейс|брендинг|иконк|верстк|вёрстк|прототип|design|figma|palette)|$_wb(?:ui|ux|арт|art|стиль|цвета|логотип)$_we',
    Icons.palette_outlined,
  ),
  _LocalIconSpec(
    'brush',
    '$_wb(?:рисов|иллюстр|креатив|обложк|sketch|draw|creative)',
    Icons.brush_outlined,
  ),
  _LocalIconSpec(
    'wallet',
    '$_wb(?:деньг|денег|финанс|бюджет|оплат|выручк|налог|бухгалт|тариф|зарплат|расход|доход|finance|budget|money|accounting)|$_wb(?:касса|кассы|кассу|pay|tax)$_we',
    Icons.account_balance_wallet_outlined,
  ),
  _LocalIconSpec(
    'payments',
    '$_wb(?:плат[её]ж|инвойс|эквайр|перевод|payment|billing|invoice)|$_wb(?:сч[её]т|счета|счёта|счетов|банк|банка|карта|карты|bank)$_we',
    Icons.payments_outlined,
  ),
  _LocalIconSpec(
    'analytics',
    '$_wb(?:аналит|метрик|график|отч[её]т|воронк|конверс|статист|дашборд|analytics|metrics|dashboard|chart|report)|$_wb(?:kpi|okr|bi)$_we',
    Icons.insights_rounded,
  ),
  _LocalIconSpec(
    'trending',
    '$_wb(?:продаж|выруч|сделк|коммерц|лидоген|sales|growth|revenue|deals)|$_wb(?:лид|лиды|лидов|crm|рост|роста)$_we',
    Icons.trending_up_rounded,
  ),
  _LocalIconSpec(
    'legal',
    '$_wb(?:юрист|юридич|договорн|правов|законод|оферт|соглашен|комплаенс|судебн|нотари|претенз|legal|contract|compliance)|$_wb(?:договор|договора|договору|договором|договоре|договоры|договоров|суд|суда|суде|суды|право|права|закон|law)$_we',
    Icons.balance_outlined,
  ),
  _LocalIconSpec(
    'document',
    '$_wb(?:документ|регламент|инструкц|специфик|бриф|документац|справк)|$_wb(?:тз|спека|спеки|файл|файлы|pdf|doc|docs|spec)$_we',
    Icons.description_outlined,
  ),
  _LocalIconSpec(
    'support',
    '$_wb(?:поддержк|саппорт|обращен|тикет|техподдерж|клиентск|support|helpdesk|ticket)|$_wb(?:помощь|помощи)$_we',
    Icons.support_agent_rounded,
  ),
  _LocalIconSpec(
    'video',
    '$_wb(?:капсул|созвон|встреч|видео|запис|митап|конференц|вебинар|meeting|video|webinar)|$_wb(?:звонок|звонки|call)$_we',
    Icons.videocam_outlined,
  ),
  _LocalIconSpec(
    'mic',
    '$_wb(?:голос|аудио|подкаст|транскриб|диктов|voice|audio|podcast)',
    Icons.mic_none_rounded,
  ),
  _LocalIconSpec(
    'bot',
    '$_wb(?:нейро|искусственн.*интеллект|промпт|автоматиз|чат-бот|чатбот|агент|botfather|automation|agent)|$_wb(?:ии|ai|бот|бота|боты|ботов|ботам|gpt|llm|bot|лиза|лизы|лизе|liza)$_we',
    Icons.smart_toy_outlined,
  ),
  _LocalIconSpec(
    'school',
    '$_wb(?:школ|обуч|курс|уч[её]б|студен|лекц|урок|тренинг|настав|экзам|универс|институт|академ|school|learn|study|course|education)|$_wb(?:вуз|edu)$_we',
    Icons.school_outlined,
  ),
  _LocalIconSpec(
    'book',
    '$_wb(?:книг|книжн|библиотек|чтен|читат|знан|вики|литератур|book|wiki|reading|knowledge|library)',
    Icons.menu_book_outlined,
  ),
  _LocalIconSpec(
    'megaphone',
    '$_wb(?:маркетинг|реклам|контент|блог|новост|рассыл|пиар|трафик|таргет|копирайт|редакц|публикац|marketing|news|media|content)|$_wb(?:smm|смм|pr|seo|ads|пост|посты|постов|канал)$_we',
    Icons.campaign_outlined,
  ),
  _LocalIconSpec(
    'task',
    '$_wb(?:проект|задач|спринт|планир|дедлайн|трекер|канбан|бэклог|релиз|project|task|sprint|roadmap|backlog)|$_wb(?:план|планы|планов)$_we',
    Icons.task_alt_rounded,
  ),
  _LocalIconSpec(
    'calendar',
    '$_wb(?:календар|расписан|событ|дежурств|график работ|calendar|schedule)',
    Icons.calendar_month_outlined,
  ),
  _LocalIconSpec(
    'groups',
    '$_wb(?:команд|коллег|найм|собесед|онбординг|рекрут|ваканс|кадр|персонал|групп|team|hiring|recruit|onboarding)|$_wb(?:hr|эйчар)$_we',
    Icons.groups_outlined,
    isWrapper: true,
  ),
  _LocalIconSpec(
    'business',
    '$_wb(?:компан|офис|бизнес|корпорат|отдел|департамент|company|office|business)',
    Icons.business_outlined,
    isWrapper: true,
  ),
  _LocalIconSpec(
    'handshake',
    '$_wb(?:партн[её]р|переговор|клиент|сотруднич|partner|client|cooperation)|$_wb(?:b2b|b2c)$_we',
    Icons.handshake_outlined,
  ),
  _LocalIconSpec(
    'shield',
    '$_wb(?:безопасн|доступ|парол|шифр|защит|аудит|кибербезопас|security|auth|access|privacy|encrypt)|$_wb(?:ключ|ключи|ключей|lock)$_we',
    Icons.shield_outlined,
  ),
  _LocalIconSpec(
    'flight',
    '$_wb(?:поезд|туризм|путеше|отпуск|билет|отел|перел[её]т|командиров|авиа|поход|экскурс|trip|travel|flight|vacation|hotel)|$_wb(?:горы|горах|море|пляж)$_we',
    Icons.flight_takeoff_rounded,
  ),
  _LocalIconSpec(
    'map',
    '$_wb(?:маршрут|локац|адрес|город|навигац|route|location|city)|$_wb(?:карта|карты|map)$_we',
    Icons.explore_outlined,
  ),
  _LocalIconSpec(
    'food',
    '$_wb(?:обед|ужин|завтрак|ланч|кафе|ресторан|пицц|кухн|кулинар|рецепт|вкусн|выпечк|торт|суши|бургер|столов|food|dinner|lunch|pizza|restaurant|kitchen|cook)|$_wb(?:еда|еду|еды)$_we',
    Icons.restaurant_outlined,
  ),
  _LocalIconSpec(
    'coffee',
    '$_wb(?:кофе|перерыв|кофейн|напит|coffee|cafe)|$_wb(?:чай|чая|чаю|бар|баре|tea)$_we',
    Icons.local_cafe_outlined,
  ),
  _LocalIconSpec(
    'fitness',
    '$_wb(?:спорт|трениров|футбол|баскетбол|волейбол|теннис|йог|фитнес|марафон|плаван|пробежк|тренаж|sport|fitness|workout|marathon)|$_wb(?:бег|бега|бегом|зал|зале|gym|run)$_we',
    Icons.fitness_center_rounded,
  ),
  _LocalIconSpec(
    'health',
    '$_wb(?:здоров|врач|медиц|клиник|аптек|больниц|лечен|витамин|стоматолог|психолог|самочувств|health|medical|doctor|clinic)',
    Icons.favorite_border_rounded,
  ),
  _LocalIconSpec(
    'home',
    '$_wb(?:квартир|жиль|аренд|недвижим|ипотек|семь|семейн|родите|house|apartment|flat|rent|family)|$_wb(?:дом|дома|доме|дача|даче|дачу|home)$_we',
    Icons.home_outlined,
  ),
  _LocalIconSpec(
    'build',
    '$_wb(?:ремонт|стройк|строитель|мебел|инструмент|интерьер|сантехн|электрик|repair|wrench|tools|furniture)',
    Icons.handyman_outlined,
  ),
  _LocalIconSpec(
    'shopping',
    '$_wb(?:покупк|шопинг|магазин|заказ|товар|маркетплейс|shop|store|order)',
    Icons.shopping_bag_outlined,
  ),
  _LocalIconSpec(
    'delivery',
    '$_wb(?:доставк|склад|логист|посылк|курьер|груз|отгрузк|delivery|shipping|warehouse|logistics)',
    Icons.local_shipping_outlined,
  ),
  _LocalIconSpec(
    'celebration',
    '$_wb(?:праздн|день рожд|корпоратив|вечерин|подар|поздрав|юбиле|свадьб|новый год|party|birthday|holiday|gift|celebrat)|$_wb(?:др)$_we',
    Icons.celebration_outlined,
  ),
  _LocalIconSpec(
    'nature',
    '$_wb(?:природ|погод|садов|растен|цветы|цветоч|эколог|лесн|парк|nature|garden|forest|weather)|$_wb(?:сад|сада|саду|лес|лесу|eco)$_we',
    Icons.eco_outlined,
  ),
  _LocalIconSpec(
    'pets',
    '$_wb(?:животн|котик|кошк|собак|щенок|питом|ветеринар|приют|puppy|kitten)|$_wb(?:кот|кота|коты|котов|пёс|пес|пса|pet|pets|cat|cats|dog|dogs)$_we',
    Icons.pets_rounded,
  ),
  _LocalIconSpec(
    'music',
    '$_wb(?:музык|плейлист|концерт|песн|гитар|кино|фильм|сериал|гейминг|настолк|хобби|фотограф|фотосес|music|movie|cinema|guitar|gaming|hobby|photo)|$_wb(?:игры|игр|играм|game|games|tv)$_we',
    Icons.headphones_outlined,
  ),
  _LocalIconSpec(
    'car',
    '$_wb(?:автомоб|машин|транспорт|гараж|парков|такси|водитель|шиномонтаж|велосип|автосервис|drive|taxi|traffic|garage)|$_wb(?:авто|car|cars|bus|bike|train)$_we',
    Icons.directions_car_outlined,
  ),
  _LocalIconSpec(
    'lightbulb',
    '$_wb(?:иде[ия]|мозгов|брейншторм|гипотез|инновац|мысл|idea|brainstorm)',
    Icons.lightbulb_outline_rounded,
  ),
  _LocalIconSpec(
    'rocket',
    '$_wb(?:запуск|старт|стартап|релиз|прорыв|ракет|launch|startup|rocket)',
    Icons.rocket_launch_outlined,
  ),
];

final RegExp _kNoiseMessageRe = RegExp(
  r'^(?:ок(?:ей)?|окей|да|нет|ага|угу|привет|приветик|здравствуй(?:те)?|'
  r'добр(?:ое утро|ый день|ый вечер)|спасибо|спс|благодарю|понял(?:а)?|'
  r'принято|готово|супер|отлично|хорошо|ладно|круто|класс|норм|ясно|плюс|'
  r'ok|okay|yes|no|hi|hello|thanks|thx|done|\+|\?+|!+|\.+)$',
  caseSensitive: false,
);

final RegExp _kLetterRe = RegExp(r'[a-zа-яё]', caseSensitive: false);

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
  if (RegExp(r'^https?://\S+$', caseSensitive: false).hasMatch(cleaned)) {
    return '';
  }
  final bare = cleaned.replaceAll(RegExp(r'[!?.…,\s]+$'), '');
  if (bare.length < 5 || _kNoiseMessageRe.hasMatch(bare)) return '';
  if (_kLetterRe.allMatches(cleaned).length < 3) return '';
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

/// Добирает до 12 последних текстовых сообщений из локальной БД комнаты
/// (с локальной расшифровкой E2EE без сетевых запросов, подписок и таймеров).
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
    final events = await room.client.database.getEventList(room, limit: 60);
    final encryption = room.encrypted && room.client.encryptionEnabled
        ? room.client.encryption
        : null;
    final resolved = <Event>[];
    var decryptedBudget = 25;
    for (final event in events) {
      if (event.type == EventTypes.Encrypted &&
          encryption != null &&
          decryptedBudget > 0) {
        decryptedBudget--;
        try {
          resolved.add(
            await encryption.decryptRoomEvent(
              event,
              waitForKeyBackupAndRetry: false,
            ),
          );
        } catch (_) {
          // Нерасшифрованное событие пропускаем без сетевого запроса.
        }
      } else {
        resolved.add(event);
      }
    }
    final collected = extractChatContextMessages(resolved);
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
/// Приоритет: название чата (×6) > описание (×4) > переписка (×1, с ограничением).
List<ChatAvatarVariant> buildLocalChatAvatarVariants(
  ChatAvatarContext context, {
  Set<String> excludeIcons = const {},
  List<String> excludeColors = const [],
  int count = 6,
}) {
  final n = count.clamp(1, _kLocalIconSpecs.length);
  final nameLow = context.name.toLowerCase();
  final topicLow = context.topic.toLowerCase();
  final msgsLow = context.messages
      .map(_normalizeMessage)
      .where((m) => m.isNotEmpty)
      .join(' ')
      .toLowerCase();
  final salt = _stableHash(context.seed.isEmpty ? context.name : context.seed);

  var effectiveExcluded = excludeIcons;
  if (_kLocalIconSpecs.length - effectiveExcluded.length < n) {
    effectiveExcluded = const {};
  }

  final scored = <({_LocalIconSpec spec, int score, int tie})>[];
  for (final spec in _kLocalIconSpecs) {
    if (effectiveExcluded.contains(spec.key)) continue;
    final re = RegExp(spec.pattern);
    final nameHits = re.allMatches(nameLow).length.clamp(0, 2);
    final topicHits = re.allMatches(topicLow).length.clamp(0, 2);
    final msgHits = re.allMatches(msgsLow).length.clamp(0, 3);
    final nameWeight = spec.isWrapper ? 2 : 6;
    final topicWeight = spec.isWrapper ? 1 : 4;
    final score = nameHits * nameWeight + topicHits * topicWeight + msgHits;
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
          Uint8List? maskBytes;
          final rawMask = item['mask_b64'];
          if (rawMask is String && rawMask.isNotEmpty) {
            try {
              final decodedMask = base64Decode(rawMask);
              if (decodedMask.length >= 8) maskBytes = decodedMask;
            } catch (_) {
              maskBytes = null;
            }
          }
          parsed.add(
            ChatAvatarVariant.png(
              iconKey: icon,
              backgroundColor: _parseHexColor(
                item['color'] is String ? item['color'] as String : null,
                kChatAvatarPalette.first.background,
              ),
              pngBytes: bytes,
              maskBytes: maskBytes,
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
    showAppToast(context, restriction, tone: AppToastTone.error);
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
  const _ChatAvatarDialog({required this.room, required this.suggestVariants});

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
  ChatAvatarVariant? _current;
  late ChatAvatarSwatch _selectedSwatch;
  bool _loadingInitial = true;
  bool _colorLocked = false;
  bool _fetchingRemote = false;
  bool _remoteDisabled = false;

  @override
  void initState() {
    super.initState();
    _chatContext = initialChatAvatarContext(widget.room);
    _selectedSwatch = _pickSwatches(1, seed: _chatContext.seed).first;
    unawaited(_initContextAndRemote());
  }

  void _recordShown(ChatAvatarVariant variant, {required String colorHex}) {
    if (!_seenIcons.contains(variant.iconKey)) {
      _seenIcons.add(variant.iconKey);
    }
    _seenColors.add(colorHex);
    if (_seenColors.length > kChatAvatarPalette.length * 2) {
      _seenColors.removeRange(
        0,
        _seenColors.length - kChatAvatarPalette.length,
      );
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

  String _currentKeyOrEmpty() => _seenIcons.isEmpty ? '' : _seenIcons.last;

  Future<void> _initContextAndRemote() async {
    final enriched = await enrichChatAvatarContext(widget.room, _chatContext);
    if (!mounted) return;
    _chatContext = enriched;

    // Сначала дожидаемся серверного Lucide-варианта (как у Лизы), не показывая
    // временную локальную иконку, чтобы не было скачка и подмены через секунду.
    final remoteBatch = await _requestRemoteBatch(initial: true);
    if (!mounted) return;

    if (remoteBatch != null && remoteBatch.isNotEmpty) {
      final first = remoteBatch.first;
      final rest = remoteBatch.skip(1).toList();
      final swatch = _swatchForColor(first.backgroundColor);
      setState(() {
        _current = first;
        _selectedSwatch = swatch;
        _loadingInitial = false;
        _recordShown(first, colorHex: swatch.hex);
        _remoteQueue.addAll(rest);
      });
      return;
    }

    // Сервер недоступен или офлайн/тестовый режим — один раз показываем локальный
    // контекстный вариант и больше не подменяем его на лету.
    _remoteDisabled = true;
    _localQueue.clear();
    _refillLocalQueue();
    final fallback = _popLocalVariant();
    final swatch = _swatchForColor(fallback.backgroundColor);
    setState(() {
      _current = fallback;
      _selectedSwatch = swatch;
      _loadingInitial = false;
      _recordShown(fallback, colorHex: swatch.hex);
    });
  }

  Future<List<ChatAvatarVariant>?> _requestRemoteBatch({
    required bool initial,
  }) async {
    if (_fetchingRemote || _remoteDisabled) return null;
    _fetchingRemote = true;
    try {
      final excludeIcons = initial
          ? const <String>[]
          : List<String>.of(_seenIcons);
      final excludeColors = initial
          ? const <String>[]
          : List<String>.of(_seenColors);
      final variants = await widget.suggestVariants(
        widget.room,
        _chatContext,
        excludeIcons: excludeIcons,
        excludeColors: excludeColors,
        count: _batchSize,
      );
      if (!mounted) return null;
      if (variants == null || variants.isEmpty) {
        _remoteDisabled = true;
        return null;
      }
      final seenSet = _seenIcons.toSet();
      final queuedSet = _remoteQueue.map((v) => v.iconKey).toSet();
      final fresh = <ChatAvatarVariant>[];
      for (final v in variants) {
        if (!initial &&
            (seenSet.contains(v.iconKey) || queuedSet.contains(v.iconKey))) {
          continue;
        }
        fresh.add(v);
      }
      return fresh;
    } finally {
      _fetchingRemote = false;
    }
  }

  Future<void> _prefetchRemoteBatch() async {
    final fresh = await _requestRemoteBatch(initial: false);
    if (!mounted || fresh == null || fresh.isEmpty) return;
    // Догружаем строго в очередь — текущий показанный вариант никогда не подменяем.
    _remoteQueue.addAll(fresh);
  }

  void _nextVariant() {
    final current = _current;
    if (_loadingInitial || current == null) return;
    ChatAvatarVariant? next;
    while (_remoteQueue.isNotEmpty) {
      final candidate = _remoteQueue.removeAt(0);
      if (candidate.iconKey != current.iconKey) {
        next = candidate;
        break;
      }
    }
    next ??= _popLocalVariant();
    final nextVariant = next;
    final nextSwatch = _colorLocked && nextVariant.supportsRecolor
        ? _selectedSwatch
        : _swatchForColor(nextVariant.backgroundColor);
    setState(() {
      _current = nextVariant;
      _selectedSwatch = nextSwatch;
      _recordShown(nextVariant, colorHex: nextSwatch.hex);
    });
    if (!_remoteDisabled && _remoteQueue.length <= 2) {
      unawaited(_prefetchRemoteBatch());
    }
  }

  void _selectSwatch(ChatAvatarSwatch swatch) {
    final current = _current;
    if (_loadingInitial || current == null || !current.supportsRecolor) return;
    setState(() {
      _colorLocked = true;
      _selectedSwatch = swatch;
    });
  }

  void _apply() {
    final current = _current;
    if (_loadingInitial || current == null) return;
    if (current.pngBytes != null && _selectedSwatch.hex == current.colorHex) {
      Navigator.pop(context, _AvatarPickResult.bytes(current.pngBytes!));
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

  Widget _buildPreview(ThemeData theme) {
    final current = _current;
    if (_loadingInitial || current == null) {
      return ColoredBox(
        color: theme.colorScheme.surfaceContainerHighest,
        child: Center(
          child: SizedBox.square(
            dimension: 28,
            child: CircularProgressIndicator(
              strokeWidth: 2.5,
              color: theme.colorScheme.primary,
            ),
          ),
        ),
      );
    }
    if (current.maskBytes != null) {
      return ColoredBox(
        color: _selectedSwatch.background,
        child: ColorFiltered(
          colorFilter: ColorFilter.mode(
            _selectedSwatch.foreground,
            BlendMode.srcIn,
          ),
          child: Image.memory(
            current.maskBytes!,
            width: 128,
            height: 128,
            fit: BoxFit.cover,
            gaplessPlayback: true,
          ),
        ),
      );
    }
    if (current.pngBytes != null) {
      return Image.memory(
        current.pngBytes!,
        width: 128,
        height: 128,
        fit: BoxFit.cover,
        gaplessPlayback: true,
      );
    }
    return ColoredBox(
      color: _selectedSwatch.background,
      child: Icon(
        current.iconData ?? Icons.auto_awesome_outlined,
        size: 76,
        color: _selectedSwatch.foreground,
      ),
    );
  }

  Widget _buildColorPalette(ThemeData theme) {
    final current = _current;
    final canPick =
        !_loadingInitial && current != null && current.supportsRecolor;
    final ringColor = theme.colorScheme.onSurface;
    return Wrap(
      alignment: WrapAlignment.center,
      spacing: 8,
      runSpacing: 8,
      children: [
        for (final swatch in kChatAvatarPalette)
          Semantics(
            button: true,
            selected: _selectedSwatch.hex == swatch.hex,
            label: swatch.hex,
            child: InkResponse(
              key: ValueKey('chat-avatar-color-${swatch.hex}'),
              onTap: canPick ? () => _selectSwatch(swatch) : null,
              radius: 18,
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 120),
                width: 28,
                height: 28,
                padding: const EdgeInsets.all(2),
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  border: Border.all(
                    color: _selectedSwatch.hex == swatch.hex && !_loadingInitial
                        ? ringColor
                        : Colors.transparent,
                    width: 2,
                  ),
                ),
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: canPick
                        ? swatch.background
                        : swatch.background.withValues(alpha: 0.45),
                  ),
                ),
              ),
            ),
          ),
      ],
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
        onPressed: _loadingInitial ? null : _apply,
        child: Text(l10n.chatAvatarApply),
      ),
    ];

    final showPalette = _current == null || _current!.supportsRecolor;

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
                child: _buildPreview(theme),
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
            onPressed: _loadingInitial ? null : _nextVariant,
            icon: const Icon(Icons.refresh_rounded, size: 20),
            label: Text(l10n.chatAvatarNext),
          ),
          if (showPalette) ...[
            const SizedBox(height: 12),
            SizedBox(width: 224, child: _buildColorPalette(theme)),
          ],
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
            children: [for (final action in actions) Expanded(child: action)],
          ),
      ],
    );
  }
}

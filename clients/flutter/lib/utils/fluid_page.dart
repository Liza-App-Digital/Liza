import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:matrix/matrix.dart';

import 'package:liza/pages/chat/tg_widget/tg_widget_trust.dart';
import 'package:liza/utils/matrix_sdk_extensions/event_extension.dart';

/// Ключ маркера «жидкой» страницы в содержимом события: v1 `{title, sha256}`
/// либо v2 (`OpenSpec liza-preview-pages`).
const String kFluidPageKey = 'com.liza.page';

/// Потолок размера v1-страницы: разметка модели ≤150 КБ плюс до 4 встроенных
/// фото (data:-URI) — бот режет на 1,5 МБ, клиент не верит и проверяет сам.
const int kFluidPageMaxBytes = 1500000;

/// Потолок размера v2-страницы (`sendPage`): 5 MiB несжатого UTF-8 HTML.
const int kFluidPageV2MaxBytes = 5 * 1024 * 1024;

/// Политика исполнения полного HTML-документа страницы.
enum FluidPagePolicy {
  /// Статичная v1-страница: JS и сеть запрещены (`kFluidPageCsp`).
  static,

  /// Полная браузерная свобода в изолированном окне/iframe без моста Лизы.
  browser,
}

/// Подписанный блок `com.liza.page` v2 (OpenSpec liza-preview-pages).
class FluidPageV2Block {
  final int v;
  final String pageId;
  final String botId;
  final String sender;
  final String roomId;
  final String title;
  final String? summary;
  final bool protectContent;
  final String fullSha256;
  final int fullSize;
  final String fullMimetype;
  final FluidPagePolicy fullPolicy;
  final String? previewHtml;
  final int previewWidth;
  final int previewHeight;
  final String kid;
  final String sig;

  const FluidPageV2Block({
    required this.v,
    required this.pageId,
    required this.botId,
    required this.sender,
    required this.roomId,
    required this.title,
    required this.summary,
    required this.protectContent,
    required this.fullSha256,
    required this.fullSize,
    required this.fullMimetype,
    required this.fullPolicy,
    required this.previewHtml,
    required this.previewWidth,
    required this.previewHeight,
    required this.kid,
    required this.sig,
  });

  bool get hasPreview => previewHtml != null && previewHtml!.isNotEmpty;

  String get previewSha256 =>
      hasPreview ? sha256.convert(utf8.encode(previewHtml!)).toString() : '';

  /// Канонический JSON подписываемых полей (совпадает с `page_signed_bytes` в Bot API).
  String signedPayload() => jsonEncode(<String, Object>{
    'bot_id': botId,
    'full_policy': fullPolicy.name,
    'full_sha256': fullSha256,
    'full_size': fullSize,
    'page_id': pageId,
    'preview_height': hasPreview ? previewHeight : 0,
    'preview_sha256': previewSha256,
    'preview_width': hasPreview ? previewWidth : 0,
    'protect_content': protectContent,
    'room_id': roomId,
    'sender': sender,
    'v': v,
  });

  static FluidPageV2Block? tryParse(Object? raw) {
    if (raw is! Map) return null;
    if (raw['v'] != 2) return null;
    String? str(Map m, String k) {
      final value = m[k];
      return value is String ? value : null;
    }

    int? integer(Map m, String k) {
      final value = m[k];
      return value is int && value >= 0 ? value : null;
    }

    final pageId = str(raw, 'page_id');
    final botId = str(raw, 'bot_id');
    final sender = str(raw, 'sender');
    final roomId = str(raw, 'room_id');
    final title = str(raw, 'title')?.trim();
    final summaryRaw = str(raw, 'summary')?.trim();
    final protectContent = raw['protect_content'];
    final kid = str(raw, 'kid');
    final sig = str(raw, 'sig');
    final full = raw['full'];
    if (pageId == null ||
        pageId.isEmpty ||
        botId == null ||
        sender == null ||
        roomId == null ||
        title == null ||
        title.isEmpty ||
        protectContent is! bool ||
        kid == null ||
        kid.isEmpty ||
        sig == null ||
        sig.isEmpty ||
        full is! Map) {
      return null;
    }
    final fullSha = str(full, 'sha256');
    final fullSize = integer(full, 'size');
    final fullMime = str(full, 'mimetype') ?? 'text/html';
    final policyRaw = str(full, 'policy');
    if (fullSha == null ||
        !RegExp(r'^[0-9a-f]{64}$').hasMatch(fullSha) ||
        fullSize == null ||
        fullSize <= 0 ||
        (policyRaw != 'browser' && policyRaw != 'static')) {
      return null;
    }
    String? previewHtml;
    var previewWidth = 0;
    var previewHeight = 0;
    final preview = raw['preview'];
    if (preview != null) {
      if (preview is! Map) return null;
      final html = str(preview, 'html');
      final w = integer(preview, 'width') ?? 0;
      final h = integer(preview, 'height') ?? 0;
      if (html != null && html.isNotEmpty) {
        previewHtml = html;
        previewWidth = w;
        previewHeight = h;
      }
    }
    return FluidPageV2Block(
      v: 2,
      pageId: pageId,
      botId: botId,
      sender: sender,
      roomId: roomId,
      title: title,
      summary: summaryRaw != null && summaryRaw.isNotEmpty ? summaryRaw : null,
      protectContent: protectContent,
      fullSha256: fullSha,
      fullSize: fullSize,
      fullMimetype: fullMime,
      fullPolicy: policyRaw == 'browser'
          ? FluidPagePolicy.browser
          : FluidPagePolicy.static,
      previewHtml: previewHtml,
      previewWidth: previewWidth,
      previewHeight: previewHeight,
      kid: kid,
      sig: sig,
    );
  }

  static FluidPageV2Block? fromEvent(Event event) {
    if (event.type != EventTypes.Message || event.redacted) return null;
    return tryParse(event.content[kFluidPageKey]);
  }
}

/// Проверка Ed25519-подписи и привязки к отправителю и комнате для `com.liza.page` v2.
bool verifyFluidPageV2Trust({
  required FluidPageV2Block block,
  required String eventSender,
  required String eventRoomId,
  required Map<String, String> keys,
  required TgWidgetSignatureVerifier verifier,
}) {
  final key = keys[block.kid];
  if (key == null) return false;
  if (eventSender != block.sender || eventRoomId != block.roomId) return false;
  return verifier.verify(
    publicKey: key,
    message: block.signedPayload(),
    signature: block.sig,
  );
}

/// Маркер хода сборки страницы в обещании бота:
/// `{stage, started (ms), of (eventId обещания — в правках)}`.
const String kFluidPagePendingKey = 'com.liza.page_pending';

/// Обещание, не дошедшее до done/failed за это время, считаем сорвавшимся
/// (бот упал или перезапущен посреди сборки): бюджет бота ~3,5 мин.
const Duration kFluidPagePendingStale = Duration(minutes: 6);

enum FluidPageStage { answer, photos, layout, done, failed }

/// Состояние сборки страницы из обещания (исходного события, его правки или
/// display-события с подставленной правкой).
class FluidPagePending {
  /// eventId исходного обещания — им же помечена страница (`pending`).
  final String id;
  final FluidPageStage stage;
  final DateTime started;

  const FluidPagePending({
    required this.id,
    required this.stage,
    required this.started,
  });

  bool get finished =>
      stage == FluidPageStage.done || stage == FluidPageStage.failed;

  /// Этап с учётом протухания: незавершённое дольше [kFluidPagePendingStale]
  /// — сорвалось.
  FluidPageStage stageAt(DateTime now) =>
      !finished && now.difference(started) > kFluidPagePendingStale
      ? FluidPageStage.failed
      : stage;
}

/// Ход сборки из события; null — не обещание страницы. Для правки берётся
/// `m.new_content` (там актуальный маркер), id — из `of`.
FluidPagePending? fluidPagePending(Event event) {
  if (event.type != EventTypes.Message || event.redacted) return null;
  final marker =
      event.content
          .tryGetMap<String, Object?>('m.new_content')
          ?.tryGetMap<String, Object?>(kFluidPagePendingKey) ??
      event.content.tryGetMap<String, Object?>(kFluidPagePendingKey);
  if (marker == null) return null;
  final stage = FluidPageStage.values
      .where((s) => s.name == marker.tryGet<String>('stage'))
      .firstOrNull;
  if (stage == null) return null;
  final startedMs = marker.tryGet<int>('started');
  return FluidPagePending(
    id: marker.tryGet<String>('of') ?? event.eventId,
    stage: stage,
    started: startedMs != null
        ? DateTime.fromMillisecondsSinceEpoch(startedMs)
        : event.originServerTs,
  );
}

/// eventId обещания, которое закрывает эта страница, иначе null.
String? fluidPagePendingOf(Event event) => event.content
    .tryGetMap<String, Object?>(kFluidPageKey)
    ?.tryGet<String>('pending');

/// Content-Security-Policy страницы. `script-src` не задан → `default-src 'none'`
/// запрещает JS целиком; сеть закрыта (`connect-src`, `img-src` только `data:`).
const String kFluidPageCsp =
    "default-src 'none'; style-src 'unsafe-inline'; img-src data:; "
    "font-src data:; connect-src 'none'; form-action 'none'; base-uri 'none'";

/// Событие — HTML-страница ответа бота: `m.file` text/html с маркером
/// [kFluidPageKey]. Отправителя проверяет вызывающий (см. [isFluidPageSender]).
bool isFluidPageEvent(Event event) {
  if (event.type != EventTypes.Message || event.redacted) return false;
  if (event.messageType != MessageTypes.File) return false;
  final mimetype = event.content.tryGetMap<String, Object?>(
    'info',
  )?['mimetype'];
  if (mimetype != 'text/html') return false;
  return fluidPageSha256(event) != null;
}

/// Название страницы из маркера (до 60 символов), иначе пусто.
String fluidPageTitle(Event event) {
  final title = event.content
      .tryGetMap<String, Object?>(kFluidPageKey)
      ?.tryGet<String>('title')
      ?.trim();
  if (title == null || title.isEmpty) return '';
  return title.length > 60 ? title.substring(0, 60) : title;
}

String? fluidPageSha256(Event event) {
  final v2 = FluidPageV2Block.fromEvent(event);
  if (v2 != null) return v2.fullSha256;
  final sha = event.content
      .tryGetMap<String, Object?>(kFluidPageKey)
      ?.tryGet<String>('sha256');
  return sha != null && RegExp(r'^[0-9a-f]{64}$').hasMatch(sha) ? sha : null;
}

/// Политика исполнения полного HTML: v2 — из подписанного блока, v1 — static.
FluidPagePolicy fluidPagePolicy(Event event) =>
    FluidPageV2Block.fromEvent(event)?.fullPolicy ?? FluidPagePolicy.static;

/// Запрещён ли экспорт и внешнее открытие страницы.
bool fluidPageProtectContent(Event event) =>
    FluidPageV2Block.fromEvent(event)?.protectContent ?? false;

/// Краткое описание из `com.liza.page` v2 (для ленивой нативной карточки).
String fluidPageSummary(Event event) =>
    FluidPageV2Block.fromEvent(event)?.summary ?? '';

/// Имя отправителя страницы из локального state комнаты (без сетевых запросов).
String fluidPageAuthor(Event event) {
  final member = event.room.getState(EventTypes.RoomMember, event.senderId);
  final displayName = member?.content.tryGet<String>('displayname')?.trim();
  if (displayName != null && displayName.isNotEmpty) return displayName;
  return event.senderId.localpart ?? event.senderId;
}

/// Документ для WebView с учётом политики события: v1 получает строгий CSP,
/// v2 (`browser`) отдаётся без урезания скриптов и форм.
String fluidPageDocumentForEvent(Event event, String html) =>
    fluidPagePolicy(event) == FluidPagePolicy.browser
    ? html
    : fluidPageDocument(html);

/// Страницу строит бот чата: отправитель — бот/ИИ-аккаунт, не сам пользователь
/// и не чужой участник группы.
bool isFluidPageSender(
  Event event, {
  required bool Function(String userId) isBotOrAiUser,
}) =>
    event.senderId != event.room.client.userID && isBotOrAiUser(event.senderId);

/// Строка превью в списке чатов для страницы от бота: название страницы
/// (пусто — страница без названия); не страница или не от бота — null,
/// и превью строится как для обычного сообщения.
String? fluidPagePreviewTitle(
  Event? event, {
  required bool Function(String userId) isBotOrAiUser,
}) {
  if (event == null || !isFluidPageEvent(event)) return null;
  if (!isFluidPageSender(event, isBotOrAiUser: isBotOrAiUser)) return null;
  return fluidPageTitle(event);
}

/// Документ для WebView: CSP — первым элементом, до любого содержимого модели.
/// Её doctype снимаем и ставим свой, чтобы meta не оказалась перед doctype
/// (иначе quirks-режим).
String fluidPageDocument(String html) {
  final body = html.replaceFirst(
    RegExp(r'^\s*<!doctype[^>]*>', caseSensitive: false),
    '',
  );
  return '<!doctype html><meta http-equiv="Content-Security-Policy" '
      'content="$kFluidPageCsp">$body';
}

class FluidPageException implements Exception {
  final String reason;
  const FluidPageException(this.reason);
  @override
  String toString() => 'FluidPageException($reason)';
}

/// Скачивает и проверяет сырые байты HTML (расшифровка в E2EE, потолок размера
/// и sha256). [download] подменяется в тестах.
Future<Uint8List> loadFluidPageBytes(
  Event event, {
  Future<Uint8List> Function(Event event)? download,
}) async {
  final expected = fluidPageSha256(event);
  if (expected == null) throw const FluidPageException('no-marker');
  final isV2 = FluidPageV2Block.fromEvent(event) != null;
  final maxBytes = isV2 ? kFluidPageV2MaxBytes : kFluidPageMaxBytes;
  final Uint8List bytes;
  try {
    bytes = download != null
        ? await download(event)
        : (await event.downloadAndDecryptAttachmentHealed()).bytes;
  } catch (e) {
    throw FluidPageException('download: ${e.runtimeType}');
  }
  if (bytes.length > maxBytes) {
    throw const FluidPageException('too-large');
  }
  if (sha256.convert(bytes).toString() != expected) {
    throw const FluidPageException('sha256-mismatch');
  }
  return bytes;
}

/// Скачивает файл страницы (с расшифровкой в E2EE-комнате), сверяет sha256 с
/// маркером и размер; отдаёт HTML. [download] подменяется в тестах.
Future<String> loadFluidPageHtml(
  Event event, {
  Future<Uint8List> Function(Event event)? download,
}) async => utf8.decode(
  await loadFluidPageBytes(event, download: download),
  allowMalformed: true,
);

/// Фото, вшитое в страницу (`<img src="data:…">`).
class FluidPageImage {
  final Uint8List bytes;
  final String alt;

  const FluidPageImage({required this.bytes, required this.alt});
}

/// Превью страницы для ленты: её фото и первый абзац текста.
class FluidPagePreview {
  final List<FluidPageImage> images;
  final String summary;

  const FluidPagePreview({required this.images, required this.summary});

  static const empty = FluidPagePreview(images: [], summary: '');
}

/// Сколько фото страницы показываем в превью (бот вшивает не больше 4).
const int kFluidPagePreviewMaxImages = 4;

final _imgTag = RegExp(r'<img\b[^>]*>', caseSensitive: false);
final _dataSrc = RegExp(
  r'''\bsrc\s*=\s*["']data:image/(?:jpeg|png|webp);base64,([A-Za-z0-9+/=\s]+)["']''',
  caseSensitive: false,
);
final _altAttr = RegExp(r'''\balt\s*=\s*(["'])(.*?)\1''', caseSensitive: false);
final _paragraphOpen = RegExp(r'<p\b[^>]*>', caseSensitive: false);
final _paragraphClose = RegExp(r'</p\s*>', caseSensitive: false);

/// Тела абзацев `<p …>…</p>` одним проходом. Ленивый dotAll-regex на странице
/// с незакрытыми `<p>` для каждого из них досматривал до конца документа
/// (квадратично на сотнях КБ); здесь каждый символ просматривается O(1) раз.
Iterable<String> _paragraphs(String html) sync* {
  var from = 0;
  while (true) {
    final open = _firstFrom(_paragraphOpen, html, from);
    if (open == null) return;
    final close = _firstFrom(_paragraphClose, html, open.end);
    if (close == null) return;
    yield html.substring(open.end, close.start);
    from = close.end;
  }
}

Match? _firstFrom(RegExp re, String s, int start) {
  final it = re.allMatches(s, start).iterator;
  return it.moveNext() ? it.current : null;
}

final _anyTag = RegExp(r'<[^>]+>');

String _htmlText(String html) => html
    .replaceAll(_anyTag, ' ')
    .replaceAll('&nbsp;', ' ')
    .replaceAll('&quot;', '"')
    .replaceAll('&#39;', "'")
    .replaceAll('&lt;', '<')
    .replaceAll('&gt;', '>')
    .replaceAll('&amp;', '&')
    .replaceAll(RegExp(r'\s+'), ' ')
    .trim();

/// Фото и первый содержательный абзац из HTML страницы. Битые/чужие картинки
/// (не data:-URI jpeg/png/webp) пропускаются — сеть в странице закрыта CSP,
/// внешних src там быть не может.
FluidPagePreview parseFluidPagePreview(String html) {
  final images = <FluidPageImage>[];
  for (final tag in _imgTag.allMatches(html)) {
    if (images.length == kFluidPagePreviewMaxImages) break;
    final src = _dataSrc.firstMatch(tag[0]!);
    if (src == null) continue;
    final Uint8List bytes;
    try {
      bytes = base64.decode(src[1]!.replaceAll(RegExp(r'\s'), ''));
    } on FormatException {
      continue;
    }
    if (bytes.isEmpty) continue;
    final alt = _altAttr.firstMatch(tag[0]!)?[2] ?? '';
    images.add(FluidPageImage(bytes: bytes, alt: _htmlText(alt)));
  }
  var summary = '';
  for (final body in _paragraphs(html)) {
    final text = _htmlText(body);
    // Подпись под фото («Фото: автор, лицензия») — не содержание страницы.
    if (text.length >= 40 && !text.startsWith('Фото:')) {
      summary = text;
      break;
    }
  }
  return FluidPagePreview(images: images, summary: summary);
}

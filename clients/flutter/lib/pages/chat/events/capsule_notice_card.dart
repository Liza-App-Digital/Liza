import 'package:flutter/material.dart';
import 'package:matrix/matrix.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat/capsule_preview.dart';
import 'package:liza/pages/chat/capsule_sections.dart';
import 'package:liza/pages/chat/mini_app_permissions.dart';
import 'package:liza/utils/miniapp_start_path.dart';

export 'package:liza/pages/chat/capsule_preview.dart' show CapsulePreviewData;

/// Определяет, является ли launch-событие карточкой отдельной капсулы созвона
/// (а не общим списком капсул чата `?room=1`).
bool isCapsuleNoticeEvent(Event event) {
  if (event.messageType != 'com.liza.miniapp.launch') return false;
  if (event.content.tryGet<String>('app_id') != capsulesMiniAppId) return false;
  if (event.content[CapsulePreviewData.contentKey] is Map) return true;
  final startPath = event.content.tryGet<String>('app_start_path') ?? '';
  return startPath.contains('capsule=');
}

bool _hasValidMxcPreviews(Event event) {
  final raw = event.content.tryGetList<String>('app_previews');
  if (raw != null) {
    for (final s in raw) {
      if (Uri.tryParse(s)?.scheme == 'mxc') return true;
    }
  }
  final single = event.content.tryGet<String>('app_preview');
  return single != null && Uri.tryParse(single)?.scheme == 'mxc';
}

/// Определяет карточку общего списка капсул чата (`/capsules`, `?room=1`).
bool isCapsuleChatListEvent(Event event) {
  if (event.messageType != 'com.liza.miniapp.launch') return false;
  if (event.content.tryGet<String>('app_id') != capsulesMiniAppId) return false;
  if (isCapsuleNoticeEvent(event)) return false;
  return !_hasValidMxcPreviews(event);
}

/// Любая карточка мини-аппа Капсул, оформленная в стиле Studio 2 (отдельная
/// капсула созвона или список капсул чата `/capsules`, без превью-карусели).
bool isCapsuleStudioCardEvent(Event event) =>
    isCapsuleNoticeEvent(event) || isCapsuleChatListEvent(event);

final _legacyPrefixRe = RegExp(
  r'^(?:Капсула готова|Капсула привязана к чату):\s*',
);
final _legacyDateSuffixRe = RegExp(
  r',\s*(\d{2}\.\d{2}\.\d{4}\s+\d{2}:\d{2}\s*МСК)\s*$',
);

/// Разбирает старый заголовок вида «Капсула готова: Laba RILA, 17.12.2026 21:28 МСК»
/// в чистое название, признак `bound` и извлечённую дату (если была).
({String title, bool isBound, String? legacyDate}) parseLegacyCapsuleTitle(
  String rawTitle,
) {
  var title = rawTitle.trim();
  final isBound = title.startsWith('Капсула привязана к чату:');
  title = title.replaceFirst(_legacyPrefixRe, '').trim();
  String? legacyDate;
  final match = _legacyDateSuffixRe.firstMatch(title);
  if (match != null) {
    legacyDate = match.group(1)?.trim();
    title = title.substring(0, match.start).trim();
  }
  return (
    title: title.isEmpty ? rawTitle.trim() : title,
    isBound: isBound,
    legacyDate: legacyDate,
  );
}

/// Убирает из `event.body` дубль заголовка и хвост с голым `app_url`, которые
/// дописывали прежние версии `liza-bot-api`.
String cleanLaunchSubtitle({
  required String body,
  required String title,
  String? appUrl,
  String? description,
}) {
  final desc = description?.trim() ?? '';
  if (desc.isNotEmpty && desc != title.trim()) {
    return desc;
  }
  final normalizedTitle = title.trim();
  final normalizedUrl = appUrl?.trim();
  final lines = <String>[];
  for (final rawLine in body.split('\n')) {
    final line = rawLine.trim();
    if (line.isEmpty) continue;
    if (normalizedUrl != null &&
        normalizedUrl.isNotEmpty &&
        line == normalizedUrl) {
      continue;
    }
    if (lines.isEmpty && _looksLikeDuplicateTitle(line, normalizedTitle)) {
      continue;
    }
    lines.add(line);
  }
  return lines.join('\n');
}

bool _looksLikeDuplicateTitle(String line, String title) {
  if (title.isEmpty) return false;
  if (line == title) return true;
  if (title.endsWith('…') && title.length > 4) {
    final prefix = title.substring(0, title.length - 1).trimRight();
    if (prefix.isNotEmpty && line.startsWith(prefix)) return true;
  }
  return false;
}

class _CapsuleStudioTokens {
  final Color bg;
  final Color fg;
  final Color mut;
  final Color bd;
  final Color primary;
  final Color primaryFg;
  final Color primarySoft;

  const _CapsuleStudioTokens({
    required this.bg,
    required this.fg,
    required this.mut,
    required this.bd,
    required this.primary,
    required this.primaryFg,
    required this.primarySoft,
  });

  static const light = _CapsuleStudioTokens(
    bg: Color(0xFFFFFFFF),
    fg: Color(0xFF0C111D),
    mut: Color(0xFF667085),
    bd: Color(0xFFEAECF0),
    primary: Color(0xFF5720B7),
    primaryFg: Color(0xFFFFFFFF),
    primarySoft: Color(0xFFECE9FE),
  );

  static const dark = _CapsuleStudioTokens(
    bg: Color(0xFF2B2B2B),
    fg: Color(0xFFF0EDF7),
    mut: Color(0xFFA6A3B0),
    bd: Color(0xFF3D3D42),
    primary: Color(0xFFC4AAFF),
    primaryFg: Color(0xFF191B1F),
    primarySoft: Color(0xFF36363D),
  );

  static _CapsuleStudioTokens of(BuildContext context) =>
      Theme.of(context).brightness == Brightness.dark ? dark : light;
}

/// Нативная карточка готовой/привязанной капсулы по эталону №10 «Капсула созвона»
/// (`ANT Prodamus Studio 2`, формат `card` до 400 px, светлая и `Brand Graphite`).
class CapsuleNoticeCard extends StatefulWidget {
  final Event event;
  final String appName;
  final String buttonText;
  final bool loading;
  final VoidCallback? onOpen;
  final Widget? trailingTime;
  final ValueChanged<int>? onSeek;

  const CapsuleNoticeCard({
    required this.event,
    required this.appName,
    required this.buttonText,
    required this.loading,
    required this.onOpen,
    this.trailingTime,
    this.onSeek,
    super.key,
  });

  @override
  State<CapsuleNoticeCard> createState() => _CapsuleNoticeCardState();
}

enum _DescriptionState { collapsed, loading, expanded, failed }

class _CapsuleNoticeCardState extends State<CapsuleNoticeCard> {
  CapsuleSection? _selected;
  _DescriptionState _descriptionState = _DescriptionState.collapsed;
  late Future<void> _initialLoad;
  Map? _live;

  @override
  void initState() {
    super.initState();
    _initialLoad = _refresh();
  }

  @override
  void didUpdateWidget(CapsuleNoticeCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.event.eventId != oldWidget.event.eventId ||
        widget.event.room != oldWidget.event.room ||
        widget.event.content['app_start_path'] !=
            oldWidget.event.content['app_start_path']) {
      _selected = null;
      _descriptionState = _DescriptionState.collapsed;
      _live = null;
      _initialLoad = _refresh();
    }
  }

  String? get _capsuleId {
    final path = widget.event.content.tryGet<String>('app_start_path');
    if (path == null || !isSafeStartPath(path)) return null;
    final id = Uri.tryParse(path)?.queryParameters['capsule'];
    return id == null || id.isEmpty ? null : id;
  }

  int _request = 0;
  Future<void> _refresh() async {
    final request = ++_request;
    final id = _capsuleId;
    if (id == null) return;
    final rows = await loadCapsulePreviews(widget.event.room, [id]);
    if (mounted && request == _request && rows[id] != null) {
      setState(() => _live = rows[id]);
    }
  }

  bool get _hasAnnotation {
    final value = _live?['annotation'];
    return value is String && value.trim().isNotEmpty;
  }

  Future<void> _toggleDescription(String text) async {
    if (_descriptionState == _DescriptionState.expanded) {
      setState(() => _descriptionState = _DescriptionState.collapsed);
      return;
    }

    // В историю чата попадает только начало длинной аннотации с многоточием.
    // Дожидаемся запроса карточки, при сбое повторяем его по нажатию.
    if (!_hasAnnotation &&
        _capsuleId != null &&
        (text.endsWith('…') || text.endsWith('...'))) {
      setState(() => _descriptionState = _DescriptionState.loading);
      final initial = _initialLoad;
      await initial;
      if (!mounted || initial != _initialLoad) return;
      if (!_hasAnnotation) await _refresh();
      if (!mounted || initial != _initialLoad) return;
      if (!_hasAnnotation) {
        setState(() => _descriptionState = _DescriptionState.failed);
        return;
      }
    }
    setState(() => _descriptionState = _DescriptionState.expanded);
  }

  Widget _description(String text, _CapsuleStudioTokens tokens) {
    final expanded = _descriptionState == _DescriptionState.expanded;
    final failed = _descriptionState == _DescriptionState.failed;
    final style = DefaultTextStyle.of(context).style.copyWith(
      color: tokens.mut,
      fontSize: 13,
      height: 1.45,
      fontWeight: FontWeight.normal,
    );
    return LayoutBuilder(
      builder: (context, constraints) {
        final painter = TextPainter(
          text: TextSpan(text: text, style: style),
          maxLines: 2,
          textDirection: Directionality.of(context),
          textScaler: MediaQuery.textScalerOf(context),
        )..layout(maxWidth: constraints.maxWidth);
        final overflow = painter.didExceedMaxLines;
        painter.dispose();
        final l10n = L10n.of(context);
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              text,
              style: style,
              maxLines: expanded ? null : 2,
              overflow: expanded ? TextOverflow.visible : TextOverflow.ellipsis,
            ),
            if (failed) Text(l10n.capsuleAnnotationLoadFailed, style: style),
            if (_descriptionState == _DescriptionState.loading)
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 7),
                child: SizedBox.square(
                  dimension: 16,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
              )
            else if (overflow || failed)
              TextButton(
                onPressed: () => _toggleDescription(text),
                style: TextButton.styleFrom(
                  foregroundColor: tokens.primary,
                  minimumSize: const Size(0, 30),
                  padding: EdgeInsets.zero,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                child: Text(
                  switch (_descriptionState) {
                    _DescriptionState.expanded =>
                      l10n.capsuleNoticeCollapseTooltip,
                    _DescriptionState.failed => l10n.retry,
                    _ => l10n.capsuleReadMore,
                  },
                  style: const TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
          ],
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = L10n.of(context);
    final tokens = _CapsuleStudioTokens.of(context);
    final single = isCapsuleNoticeEvent(widget.event);
    final raw = widget.event.content[CapsulePreviewData.contentKey];
    final preview = CapsulePreviewData.fromJson(
      _live ?? const {},
      fallback: raw is Map ? raw : null,
    );
    final legacy = parseLegacyCapsuleTitle(widget.appName);
    final title = single
        ? preview.title ?? legacy.title
        : widget.appName.trim();
    final description =
        preview.annotation ??
        (preview.sections.isEmpty
            ? cleanLaunchSubtitle(
                body: widget.event.body,
                title: widget.appName,
                appUrl: widget.event.content.tryGet<String>('app_url'),
                description: widget.event.content.tryGet<String>('description'),
              )
            : '');
    final date = preview.startedAt;
    String two(int value) => value.toString().padLeft(2, '0');
    final dateText = date == null
        ? legacy.legacyDate
        : '${two(date.day)}.${two(date.month)}, ${two(date.hour)}:${two(date.minute)}';
    final selected = _selected;
    // У глифов разные поля. Размеры подобраны под видимую высоту около 12 px.
    Widget meta(IconData icon, double size, String value) => Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, size: size, color: tokens.mut),
        const SizedBox(width: 4),
        Flexible(
          child: Text(value, style: TextStyle(fontSize: 12, color: tokens.mut)),
        ),
      ],
    );
    return Semantics(
      label: l10n.miniAppLaunchSemantics(title, widget.buttonText),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 400),
        child: Material(
          key: const ValueKey('capsule-notice-card'),
          color: tokens.bg,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(16),
            side: BorderSide(color: tokens.bd),
          ),
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                if (!single)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: Text(
                      l10n.capsuleListBadge,
                      style: TextStyle(color: tokens.primary, fontSize: 12),
                    ),
                  ),
                Text(
                  title,
                  style: TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w700,
                    height: 1.3,
                    letterSpacing: -.2,
                    color: tokens.fg,
                  ),
                ),
                if (description.isNotEmpty) ...[
                  const SizedBox(height: 8),
                  _description(description, tokens),
                ],
                if (preview.sections.isNotEmpty) ...[
                  const SizedBox(height: 10),
                  CapsuleCounters(
                    preview: preview,
                    selected: selected,
                    onSelect: (s) => setState(() => _selected = s),
                  ),
                  if (selected != null &&
                      preview.sections.containsKey(selected)) ...[
                    Divider(color: tokens.bd, height: 16),
                    CapsuleSectionList(
                      key: ValueKey(selected),
                      section: selected,
                      entries: preview.sections[selected]!,
                      onClose: () => setState(() => _selected = null),
                      onSeek: widget.onSeek,
                    ),
                  ],
                ],
                Divider(color: tokens.bd, height: 22),
                if (single)
                  OverflowBar(
                    alignment: MainAxisAlignment.spaceBetween,
                    overflowAlignment: OverflowBarAlignment.end,
                    spacing: 8,
                    overflowSpacing: 6,
                    children: [
                      Wrap(
                        spacing: 8,
                        runSpacing: 4,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          if (dateText != null)
                            meta(Icons.calendar_today_outlined, 13, dateText),
                          if (preview.durationSec case final sec? when sec > 0)
                            meta(
                              Icons.access_time,
                              14,
                              l10n.chatCapsuleMinutes(
                                (sec / 60).round().clamp(1, 9999),
                              ),
                            ),
                          if (preview.participantsCount case final count?
                              when count > 0)
                            Tooltip(
                              message: l10n.capsuleNoticeParticipants(count),
                              child: meta(
                                Icons.people_alt_outlined,
                                18,
                                '$count',
                              ),
                            ),
                        ],
                      ),
                      _buildOpenButton(tokens),
                    ],
                  )
                else
                  Wrap(
                    spacing: 6,
                    runSpacing: 4,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      _buildOpenButton(tokens),
                      if (widget.trailingTime case final time?) time,
                    ],
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildOpenButton(_CapsuleStudioTokens tokens) => FilledButton(
    key: const ValueKey('capsule-notice-open-button'),
    onPressed: widget.onOpen,
    style: FilledButton.styleFrom(
      backgroundColor: tokens.primary,
      foregroundColor: tokens.primaryFg,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
      padding: const EdgeInsets.symmetric(horizontal: 14),
      minimumSize: const Size(0, 34),
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
    ),
    child: widget.loading
        ? SizedBox(
            width: 18,
            height: 18,
            child: CircularProgressIndicator(
              strokeWidth: 2,
              color: tokens.primaryFg,
            ),
          )
        : Text(
            isCapsuleNoticeEvent(widget.event)
                ? L10n.of(context).open
                : widget.buttonText,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600),
          ),
  );
}

import 'package:flutter/material.dart';
import 'package:matrix/matrix.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat/mini_app_permissions.dart';

/// Пункт задачи в раскрываемой секции карточки капсулы (`.liza-more`).
class CapsulePreviewAction {
  final String text;
  final String? who;
  final String? due;
  final String? timecode;

  const CapsulePreviewAction({
    required this.text,
    this.who,
    this.due,
    this.timecode,
  });

  static CapsulePreviewAction? tryParse(Object? raw) {
    if (raw is! Map) return null;
    final text = raw['text'];
    if (text is! String || text.trim().isEmpty) return null;
    String? opt(String key) {
      final value = raw[key];
      if (value is! String) return null;
      final trimmed = value.trim();
      return trimmed.isEmpty ? null : trimmed;
    }

    return CapsulePreviewAction(
      text: text.trim(),
      who: opt('who'),
      due: opt('due'),
      timecode: opt('timecode'),
    );
  }
}

/// Структурированная сводка капсулы в `content["com.liza.capsule_preview"]`.
class CapsulePreviewData {
  static const String contentKey = 'com.liza.capsule_preview';

  final String? eventKind;
  final DateTime? startedAt;
  final int? durationSec;
  final int? participantsCount;
  final String? annotation;
  final List<String> decisions;
  final List<String> theses;
  final List<CapsulePreviewAction> actions;

  const CapsulePreviewData({
    this.eventKind,
    this.startedAt,
    this.durationSec,
    this.participantsCount,
    this.annotation,
    this.decisions = const [],
    this.theses = const [],
    this.actions = const [],
  });

  bool get isBound => eventKind == 'capsule.bound';

  static CapsulePreviewData? fromEvent(Event event) {
    final raw = event.content[contentKey];
    if (raw is! Map) return null;

    String? optStr(String key) {
      final value = raw[key];
      if (value is! String) return null;
      final trimmed = value.trim();
      return trimmed.isEmpty ? null : trimmed;
    }

    int? optInt(String key) {
      final value = raw[key];
      return value is int && value >= 0 ? value : null;
    }

    final startedRaw = optStr('started_at');
    final startedAt = startedRaw != null
        ? DateTime.tryParse(startedRaw)?.toLocal()
        : null;

    final rawDecisions = raw['decisions'];
    final decisions = <String>[
      if (rawDecisions is List)
        for (final item in rawDecisions)
          if (item is String && item.trim().isNotEmpty) item.trim(),
    ];

    final rawTheses = raw['theses'];
    final theses = <String>[
      if (rawTheses is List)
        for (final item in rawTheses)
          if (item is String && item.trim().isNotEmpty) item.trim(),
    ];

    final rawActions = raw['actions'];
    final actions = <CapsulePreviewAction>[
      if (rawActions is List)
        for (final item in rawActions)
          if (CapsulePreviewAction.tryParse(item) case final parsed?) parsed,
    ];

    return CapsulePreviewData(
      eventKind: optStr('event'),
      startedAt: startedAt,
      durationSec: optInt('duration_sec'),
      participantsCount: optInt('participants_count'),
      annotation: optStr('annotation'),
      decisions: decisions,
      theses: theses,
      actions: actions,
    );
  }
}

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
  final Color sub;
  final Color fg;
  final Color mut;
  final Color bd;
  final Color primary;
  final Color primaryFg;
  final Color primarySoft;

  const _CapsuleStudioTokens({
    required this.bg,
    required this.sub,
    required this.fg,
    required this.mut,
    required this.bd,
    required this.primary,
    required this.primaryFg,
    required this.primarySoft,
  });

  static const light = _CapsuleStudioTokens(
    bg: Color(0xFFFFFFFF),
    sub: Color(0xFFF9FAFB),
    fg: Color(0xFF0C111D),
    mut: Color(0xFF667085),
    bd: Color(0xFFEAECF0),
    primary: Color(0xFF5720B7),
    primaryFg: Color(0xFFFFFFFF),
    primarySoft: Color(0xFFECE9FE),
  );

  static const dark = _CapsuleStudioTokens(
    bg: Color(0xFF2B2B2B),
    sub: Color(0xFF242424),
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

  const CapsuleNoticeCard({
    required this.event,
    required this.appName,
    required this.buttonText,
    required this.loading,
    required this.onOpen,
    this.trailingTime,
    super.key,
  });

  @override
  State<CapsuleNoticeCard> createState() => _CapsuleNoticeCardState();
}

class _CapsuleNoticeCardState extends State<CapsuleNoticeCard> {
  static const int _maxVisibleDecisions = 3;
  bool _expanded = false;

  String _formatShortDate(DateTime dt) {
    final day = dt.day.toString().padLeft(2, '0');
    final month = dt.month.toString().padLeft(2, '0');
    return '$day.$month';
  }

  String _buildMeta(
    L10n l10n,
    CapsulePreviewData? preview,
    String? legacyDate,
  ) {
    final parts = <String>[];
    if (preview?.startedAt case final dt?) {
      parts.add(_formatShortDate(dt));
    } else if (legacyDate != null && legacyDate.isNotEmpty) {
      parts.add(legacyDate);
    }
    if (preview?.durationSec case final sec? when sec > 0) {
      final mins = (sec / 60).round().clamp(1, 9999);
      parts.add(l10n.chatCapsuleMinutes(mins));
    }
    if (preview?.participantsCount case final count? when count > 0) {
      parts.add(l10n.capsuleNoticeParticipants(count));
    }
    return parts.join(' · ');
  }

  @override
  Widget build(BuildContext context) {
    final l10n = L10n.of(context);
    final tokens = _CapsuleStudioTokens.of(context);
    final isSingleCapsule = isCapsuleNoticeEvent(widget.event);
    final preview = isSingleCapsule
        ? CapsulePreviewData.fromEvent(widget.event)
        : null;
    final legacy = isSingleCapsule
        ? parseLegacyCapsuleTitle(widget.appName)
        : (title: widget.appName.trim(), isBound: false, legacyDate: null);
    final displayTitle = legacy.title;
    final isBound = preview?.isBound ?? legacy.isBound;
    final badgeText = !isSingleCapsule
        ? l10n.capsuleListBadge
        : (isBound ? l10n.capsuleNoticeBoundBadge : l10n.capsuleNoticeBadge);
    final meta = isSingleCapsule
        ? _buildMeta(l10n, preview, legacy.legacyDate)
        : '';
    final decisions = preview?.decisions ?? const <String>[];
    final theses = preview?.theses ?? const <String>[];
    final annotation = preview?.annotation;
    final actions = preview?.actions ?? const <CapsulePreviewAction>[];
    final showTheses = decisions.isEmpty && theses.isNotEmpty;
    final hasExpandableActions = actions.isNotEmpty;
    final hasExpandableTheses =
        !hasExpandableActions &&
        showTheses &&
        theses.length > _maxVisibleDecisions;
    final canExpand = hasExpandableActions || hasExpandableTheses;
    final visibleTheses = _expanded && hasExpandableTheses
        ? theses
        : theses.take(_maxVisibleDecisions).toList();
    final fallbackSubtitle =
        decisions.isEmpty && !showTheses && (annotation?.isEmpty ?? true)
        ? cleanLaunchSubtitle(
            body: widget.event.body,
            title: widget.appName,
            appUrl: widget.event.content.tryGet<String>('app_url'),
            description: widget.event.content.tryGet<String>('description'),
          )
        : '';

    return Semantics(
      label: l10n.miniAppLaunchSemantics(displayTitle, widget.buttonText),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 400),
        child: DecoratedBox(
          key: const ValueKey('capsule-notice-card'),
          decoration: BoxDecoration(
            color: tokens.bg,
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: tokens.bd),
          ),
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                // Шапка: бейдж + метаданные + уголок разворота задач
                Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    Expanded(
                      child: Wrap(
                        alignment: WrapAlignment.spaceBetween,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        spacing: 8,
                        runSpacing: 6,
                        children: [
                          DecoratedBox(
                            decoration: BoxDecoration(
                              color: tokens.primarySoft,
                              borderRadius: BorderRadius.circular(999),
                            ),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 9,
                                vertical: 3,
                              ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Container(
                                    width: 6,
                                    height: 6,
                                    decoration: BoxDecoration(
                                      color: tokens.primary,
                                      shape: BoxShape.circle,
                                    ),
                                  ),
                                  const SizedBox(width: 5),
                                  Flexible(
                                    child: Text(
                                      badgeText,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 12,
                                        fontWeight: FontWeight.w600,
                                        color: tokens.primary,
                                        height: 1.2,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                          if (meta.isNotEmpty)
                            Text(
                              meta,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 12,
                                color: tokens.mut,
                                fontFeatures: const [
                                  FontFeature.tabularFigures(),
                                ],
                              ),
                            ),
                        ],
                      ),
                    ),
                    if (canExpand) ...[
                      const SizedBox(width: 6),
                      Tooltip(
                        message: _expanded
                            ? l10n.capsuleNoticeCollapseTooltip
                            : (hasExpandableActions
                                  ? l10n.capsuleNoticeExpandTooltip
                                  : l10n.capsuleNoticeThesesExpandTooltip),
                        child: InkWell(
                          key: const ValueKey('capsule-notice-expand-corner'),
                          borderRadius: BorderRadius.circular(999),
                          onTap: () => setState(() => _expanded = !_expanded),
                          child: Container(
                            width: 28,
                            height: 28,
                            decoration: BoxDecoration(
                              color: tokens.sub,
                              shape: BoxShape.circle,
                              border: Border.all(color: tokens.bd),
                            ),
                            child: Icon(
                              _expanded
                                  ? Icons.close_rounded
                                  : Icons.open_in_full_rounded,
                              size: 14,
                              color: tokens.fg,
                            ),
                          ),
                        ),
                      ),
                    ],
                  ],
                ),

                // Заголовок созвона
                Padding(
                  padding: const EdgeInsets.only(top: 10),
                  child: Text(
                    displayTitle,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w700,
                      letterSpacing: -0.2,
                      height: 1.3,
                      color: tokens.fg,
                    ),
                  ),
                ),

                // Суть: до 3 решений, либо тезисы, либо аннотация, либо очищенная подпись
                if (decisions.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        for (final item in decisions.take(_maxVisibleDecisions))
                          Padding(
                            padding: const EdgeInsets.only(bottom: 6),
                            child: Row(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Padding(
                                  padding: const EdgeInsets.only(top: 7),
                                  child: Container(
                                    width: 5,
                                    height: 5,
                                    decoration: BoxDecoration(
                                      color: tokens.primary,
                                      shape: BoxShape.circle,
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 9),
                                Expanded(
                                  child: Text(
                                    item,
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 13.5,
                                      height: 1.4,
                                      color: tokens.fg,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                      ],
                    ),
                  )
                else if (showTheses)
                  Padding(
                    key: const ValueKey('capsule-notice-theses-section'),
                    padding: const EdgeInsets.only(top: 8),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          l10n.capsuleNoticeThesesHeader.toUpperCase(),
                          key: const ValueKey('capsule-notice-theses-header'),
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w600,
                            letterSpacing: 0.4,
                            color: tokens.mut,
                          ),
                        ),
                        const SizedBox(height: 6),
                        for (final item in visibleTheses)
                          Padding(
                            padding: const EdgeInsets.only(bottom: 6),
                            child: Row(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Padding(
                                  padding: const EdgeInsets.only(top: 7),
                                  child: Container(
                                    width: 5,
                                    height: 5,
                                    decoration: BoxDecoration(
                                      color: tokens.primary,
                                      shape: BoxShape.circle,
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 9),
                                Expanded(
                                  child: Text(
                                    item,
                                    maxLines: _expanded && hasExpandableTheses
                                        ? 4
                                        : 2,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 13.5,
                                      height: 1.4,
                                      color: tokens.fg,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                      ],
                    ),
                  )
                else if (annotation != null && annotation.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: Text(
                      annotation,
                      maxLines: 3,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 13.5,
                        height: 1.4,
                        color: tokens.mut,
                      ),
                    ),
                  )
                else if (fallbackSubtitle.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 6),
                    child: Text(
                      fallbackSubtitle,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 13,
                        height: 1.35,
                        color: tokens.mut,
                      ),
                    ),
                  ),

                // Раскрываемая секция задач и таймкодов (.liza-more)
                if (_expanded && actions.isNotEmpty)
                  Container(
                    key: const ValueKey('capsule-notice-actions-section'),
                    margin: const EdgeInsets.only(top: 10),
                    padding: const EdgeInsets.only(top: 12),
                    decoration: BoxDecoration(
                      border: Border(top: BorderSide(color: tokens.bd)),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          l10n.capsuleNoticeActionsHeader.toUpperCase(),
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w600,
                            letterSpacing: 0.4,
                            color: tokens.mut,
                          ),
                        ),
                        const SizedBox(height: 6),
                        for (var i = 0; i < actions.length; i++)
                          _ActionRow(
                            action: actions[i],
                            tokens: tokens,
                            isLast: i == actions.length - 1,
                          ),
                      ],
                    ),
                  ),

                // Нижняя панель действий + время сообщения
                Container(
                  margin: const EdgeInsets.only(top: 12),
                  padding: const EdgeInsets.only(top: 12),
                  decoration: BoxDecoration(
                    border: Border(top: BorderSide(color: tokens.bd)),
                  ),
                  child: canExpand
                      ? Wrap(
                          alignment: WrapAlignment.spaceBetween,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          spacing: 8,
                          runSpacing: 8,
                          children: [
                            OutlinedButton(
                              key: ValueKey(
                                hasExpandableActions
                                    ? 'capsule-notice-actions-toggle'
                                    : 'capsule-notice-theses-toggle',
                              ),
                              onPressed: () =>
                                  setState(() => _expanded = !_expanded),
                              style: OutlinedButton.styleFrom(
                                backgroundColor: tokens.sub,
                                foregroundColor: tokens.fg,
                                side: BorderSide(color: tokens.bd),
                                shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(10),
                                ),
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 12,
                                ),
                                minimumSize: const Size(0, 38),
                                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                              ),
                              child: Text(
                                hasExpandableActions
                                    ? (_expanded
                                          ? l10n.capsuleNoticeActionsHide
                                          : l10n.capsuleNoticeActionsButton(
                                              actions.length,
                                            ))
                                    : (_expanded
                                          ? l10n.capsuleNoticeCollapseTooltip
                                          : l10n.capsuleNoticeThesesButton(
                                              theses.length,
                                            )),
                                style: const TextStyle(
                                  fontSize: 13,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                            Wrap(
                              crossAxisAlignment: WrapCrossAlignment.center,
                              spacing: 8,
                              runSpacing: 6,
                              children: [
                                _buildOpenButton(tokens),
                                if (widget.trailingTime case final time?) time,
                              ],
                            ),
                          ],
                        )
                      : Wrap(
                          alignment: WrapAlignment.spaceBetween,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          spacing: 8,
                          runSpacing: 8,
                          children: [
                            _buildOpenButton(tokens),
                            if (widget.trailingTime case final time?) time,
                          ],
                        ),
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
      minimumSize: const Size(0, 40),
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
            widget.buttonText,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600),
          ),
  );
}

class _ActionRow extends StatelessWidget {
  final CapsulePreviewAction action;
  final _CapsuleStudioTokens tokens;
  final bool isLast;

  const _ActionRow({
    required this.action,
    required this.tokens,
    required this.isLast,
  });

  @override
  Widget build(BuildContext context) {
    final assigneeParts = <String>[
      if (action.who case final who?) who,
      if (action.due case final due?) due,
    ];
    return Container(
      padding: EdgeInsets.only(top: 7, bottom: isLast ? 0 : 7),
      decoration: isLast
          ? null
          : BoxDecoration(
              border: Border(bottom: BorderSide(color: tokens.bd)),
            ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  action.text,
                  style: TextStyle(
                    fontSize: 13,
                    height: 1.35,
                    color: tokens.fg,
                  ),
                ),
                if (assigneeParts.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Text(
                      assigneeParts.join(' · '),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 12, color: tokens.mut),
                    ),
                  ),
              ],
            ),
          ),
          if (action.timecode case final tc?) ...[
            const SizedBox(width: 8),
            DecoratedBox(
              decoration: BoxDecoration(
                color: tokens.primarySoft,
                borderRadius: BorderRadius.circular(6),
              ),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                child: Text(
                  tc,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: tokens.primary,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

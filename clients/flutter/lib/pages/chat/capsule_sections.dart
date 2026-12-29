import 'package:flutter/material.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat/capsule_preview.dart';

class CapsuleCounters extends StatelessWidget {
  final CapsulePreviewData preview;
  final CapsuleSection? selected;
  final ValueChanged<CapsuleSection?> onSelect;
  final bool compact;

  const CapsuleCounters({
    required this.preview,
    required this.selected,
    required this.onSelect,
    this.compact = false,
    super.key,
  });

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final border = BorderSide(
      color: colors.outlineVariant.withValues(alpha: .5),
    );
    final buttons = <Widget>[];
    for (final section in preview.sections.keys) {
      final count = preview.sections[section]!.length;
      final active = selected == section;
      final color = compact
          ? colors.onSurfaceVariant
          : active
          ? colors.primary
          : colors.onSurface;
      final label = '${section.label(L10n.of(context))} ($count)';
      final content = Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(section.icon, size: compact ? 15 : 16, color: color),
          SizedBox(width: compact ? 3 : 6),
          Text(
            '$count',
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w600,
              color: color,
            ),
          ),
        ],
      );
      final button = Semantics(
        expanded: active,
        button: true,
        child: Tooltip(
          message: label,
          child: InkWell(
            key: ValueKey('capsule-notice-${section.name}-toggle'),
            onTap: () => onSelect(active ? null : section),
            child: Container(
              constraints: const BoxConstraints(minHeight: 34),
              padding: EdgeInsets.symmetric(horizontal: compact ? 4 : 6),
              decoration: BoxDecoration(
                color: active && !compact ? colors.primaryContainer : null,
                border: Border(
                  left: !compact && buttons.isNotEmpty
                      ? border
                      : BorderSide.none,
                  bottom: compact && active
                      ? BorderSide(color: color, width: 2)
                      : BorderSide.none,
                ),
              ),
              child: Center(
                widthFactor: 1,
                child: compact
                    ? content
                    : FittedBox(fit: BoxFit.scaleDown, child: content),
              ),
            ),
          ),
        ),
      );
      buttons.add(compact ? button : Expanded(child: button));
    }
    if (compact) {
      return Wrap(
        alignment: WrapAlignment.end,
        runSpacing: 4,
        children: buttons,
      );
    }
    return Material(
      color: colors.surfaceContainerLow,
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(8),
        side: border,
      ),
      child: Row(children: buttons),
    );
  }
}

class CapsuleSectionList extends StatefulWidget {
  final CapsuleSection section;
  final List<CapsuleEntry> entries;
  final VoidCallback onClose;
  final ValueChanged<int>? onSeek;
  final bool compact;

  const CapsuleSectionList({
    required this.section,
    required this.entries,
    required this.onClose,
    required this.onSeek,
    this.compact = false,
    super.key,
  });

  @override
  State<CapsuleSectionList> createState() => _CapsuleSectionListState();
}

class _CapsuleSectionListState extends State<CapsuleSectionList> {
  static const _firstPage = 4;
  bool _all = false;

  String _clock(int seconds) {
    final time = Duration(seconds: seconds);
    return [
      time.inHours,
      time.inMinutes % 60,
      time.inSeconds % 60,
    ].map((part) => part.toString().padLeft(2, '0')).join(':');
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final l10n = L10n.of(context);
    final accent = widget.compact ? colors.onSurfaceVariant : colors.primary;
    final total = widget.entries.length;
    final visible = _all ? widget.entries : widget.entries.take(_firstPage);
    final seek = widget.onSeek;
    return Material(
      color: widget.compact ? colors.surfaceContainerLow : Colors.transparent,
      borderRadius: BorderRadius.circular(8),
      child: Padding(
        padding: EdgeInsets.symmetric(
          horizontal: widget.compact ? 10 : 0,
          vertical: 4,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                Icon(
                  widget.section.icon,
                  size: 16,
                  color: colors.onSurfaceVariant,
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    '${widget.section.label(l10n).toUpperCase()} ($total)',
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: colors.onSurfaceVariant,
                    ),
                  ),
                ),
                IconButton(
                  icon: const Icon(Icons.close, size: 16),
                  visualDensity: VisualDensity.compact,
                  tooltip: l10n.capsuleNoticeCollapseTooltip,
                  onPressed: widget.onClose,
                ),
              ],
            ),
            ConstrainedBox(
              constraints: BoxConstraints(
                maxHeight: MediaQuery.sizeOf(context).height * .48,
              ),
              child: SingleChildScrollView(
                primary: false,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (final entry in visible)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 4),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Padding(
                              padding: const EdgeInsets.only(top: 6, right: 8),
                              child: Icon(Icons.circle, size: 6, color: accent),
                            ),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    entry.text,
                                    style: TextStyle(
                                      fontSize: 13,
                                      height: 1.4,
                                      color: colors.onSurface,
                                    ),
                                  ),
                                  if (entry.detail case final detail?)
                                    Text(
                                      detail,
                                      style: TextStyle(
                                        fontSize: 12,
                                        color: colors.onSurfaceVariant,
                                      ),
                                    ),
                                ],
                              ),
                            ),
                            if (entry.seconds case final seconds?) ...[
                              const SizedBox(width: 5),
                              TextButton(
                                onPressed: seek == null
                                    ? null
                                    : () => seek(seconds),
                                style: TextButton.styleFrom(
                                  foregroundColor: accent,
                                  backgroundColor: widget.compact
                                      ? colors.surface
                                      : colors.primaryContainer,
                                  minimumSize: const Size(0, 28),
                                  tapTargetSize:
                                      MaterialTapTargetSize.shrinkWrap,
                                  shape: RoundedRectangleBorder(
                                    borderRadius: BorderRadius.circular(5),
                                  ),
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 5,
                                  ),
                                ),
                                child: Text(
                                  _clock(seconds),
                                  style: const TextStyle(
                                    fontSize: 12,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                  ],
                ),
              ),
            ),
            if (!_all && total > _firstPage)
              TextButton(
                onPressed: () => setState(() => _all = true),
                style: TextButton.styleFrom(
                  foregroundColor: accent,
                  padding: EdgeInsets.zero,
                ),
                child: Text(l10n.capsuleShowMore(total - _firstPage)),
              ),
          ],
        ),
      ),
    );
  }
}

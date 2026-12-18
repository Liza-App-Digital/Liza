import 'package:flutter/material.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/utils/history_import.dart';

class HistoryImportOptions extends StatelessWidget {
  const HistoryImportOptions({
    super.key,
    required this.range,
    this.availableRange,
    required this.enabled,
    required this.onRangeChanged,
  });

  final HistoryImportRange range;
  final HistoryImportRange? availableRange;
  final bool enabled;
  final ValueChanged<HistoryImportRange> onRangeChanged;

  // Границы всей истории отображаются в форме, а проверка остаётся без фильтра.
  HistoryImportRange get _displayedRange =>
      range.hasDates ? range : availableRange ?? range;

  Future<void> _pickDate(BuildContext context, {required bool start}) async {
    final now = DateUtils.dateOnly(DateTime.now());
    final l10n = L10n.of(context);
    final first = _displayedRange.startDate;
    final last = _displayedRange.endDate;
    final earliest = first ?? last ?? now;
    final latest = last ?? first ?? now;
    final epoch = DateTime(1970);
    final firstAllowed = earliest.isBefore(epoch) ? earliest : epoch;
    final lastAllowed = latest.isAfter(now) ? latest : now;
    final result = await showDatePicker(
      context: context,
      initialDate: start ? earliest : latest,
      firstDate: start ? firstAllowed : first ?? firstAllowed,
      lastDate: start ? last ?? lastAllowed : lastAllowed,
      helpText: start ? l10n.historyImportFromLabel : l10n.historyImportToLabel,
    );
    if (!context.mounted ||
        result == null ||
        DateUtils.isSameDay(result, start ? first : last)) {
      return;
    }
    onRangeChanged(
      HistoryImportRange(
        startDate: start ? result : first,
        endDate: start ? last : result,
        startMinute: range.startMinute,
        endMinute: range.endMinute,
      ),
    );
  }

  Future<void> _pickTime(BuildContext context, {required bool start}) async {
    final visible = _displayedRange;
    final result = await showTimePicker(
      context: context,
      initialTime: _clock(start ? visible.startMinute : visible.endMinute),
      initialEntryMode: TimePickerEntryMode.input,
      builder: (context, child) {
        // На узком экране стандартные отступы прячут кнопку подтверждения
        // за краем горизонтальной прокрутки системного диалога.
        final media = MediaQuery.of(context);
        final format = MaterialLocalizations.of(
          context,
        ).timeOfDayFormat(alwaysUse24HourFormat: media.alwaysUse24HourFormat);
        // Валидатор Flutter опирается на MediaQuery, хотя сам циферблат
        // учитывает ещё и локаль. Согласуем их для ввода 00 и 13–23.
        final use24Hours =
            format != TimeOfDayFormat.h_colon_mm_space_a &&
            format != TimeOfDayFormat.a_space_h_colon_mm;
        return MediaQuery(
          data: media.copyWith(alwaysUse24HourFormat: use24Hours),
          child: media.size.width >= 360
              ? child!
              : TimePickerTheme(
                  data: TimePickerTheme.of(context).copyWith(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 4,
                      vertical: 16,
                    ),
                  ),
                  child: child!,
                ),
        );
      },
      helpText: start
          ? L10n.of(context).historyImportTimeFrom
          : L10n.of(context).historyImportTimeTo,
    );
    if (!context.mounted || result == null) return;
    final minute = result.hour * 60 + result.minute;
    onRangeChanged(
      HistoryImportRange(
        startDate: visible.startDate,
        endDate: visible.endDate,
        startMinute: start ? minute : visible.startMinute,
        endMinute: start ? visible.endMinute : minute,
      ),
    );
  }

  Widget _timeField(BuildContext context, {required bool start}) {
    final visible = _displayedRange;
    final date = start ? visible.startDate : visible.endDate;
    final minute = start ? visible.startMinute : visible.endMinute;
    final label = start
        ? L10n.of(context).historyImportTimeFrom
        : L10n.of(context).historyImportTimeTo;
    return Semantics(
      identifier: start ? 'history-import-time-from' : 'history-import-time-to',
      label: label,
      child: OutlinedButton.icon(
        onPressed: enabled && date != null
            ? () => _pickTime(context, start: start)
            : null,
        icon: const Icon(Icons.schedule_outlined, size: 16),
        label: Text(_clock(minute).format(context)),
        style: OutlinedButton.styleFrom(
          minimumSize: const Size(0, 44),
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(10),
          ),
          side: BorderSide(color: Theme.of(context).colorScheme.outlineVariant),
          foregroundColor: Theme.of(context).colorScheme.onSurface,
        ),
      ),
    );
  }

  Widget _dateField(BuildContext context, {required bool start}) {
    final colors = Theme.of(context).colorScheme;
    return Semantics(
      identifier: start ? 'history-import-from' : 'history-import-to',
      child: OutlinedButton(
        onPressed: enabled ? () => _pickDate(context, start: start) : null,
        style: OutlinedButton.styleFrom(
          minimumSize: const Size(0, 44),
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          alignment: AlignmentDirectional.centerStart,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(10),
          ),
          side: BorderSide(color: colors.outlineVariant),
          foregroundColor: colors.onSurface,
        ),
        child: Row(
          spacing: 6,
          children: [
            Icon(
              Icons.event_outlined,
              size: 16,
              color: colors.onSurfaceVariant,
            ),
            Flexible(
              child: Text(
                _dateLabel(
                  context,
                  start ? _displayedRange.startDate : _displayedRange.endDate,
                  start: start,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final l10n = L10n.of(context);
    final period = range.hasDates
        ? l10n.historyImportDatesInclusive
        : availableRange?.hasDates == false
        ? l10n.historyImportNoVisibleMessages
        : l10n.historyImportAllAvailable;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 8,
      children: [
        Row(
          spacing: 8,
          children: [
            Expanded(child: Text(period, style: theme.textTheme.bodySmall)),
            if (range.hasDates)
              TextButton(
                onPressed: enabled
                    ? () => onRangeChanged(const HistoryImportRange())
                    : null,
                style: TextButton.styleFrom(
                  minimumSize: const Size(0, 32),
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                child: Text(l10n.historyImportResetDates),
              ),
          ],
        ),
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: 8,
          children: [
            Expanded(child: _dateField(context, start: true)),
            Expanded(child: _dateField(context, start: false)),
          ],
        ),
        Row(
          spacing: 8,
          children: [
            Expanded(child: _timeField(context, start: true)),
            Expanded(child: _timeField(context, start: false)),
          ],
        ),
        if (!range.isValid)
          Text(
            l10n.historyImportErrorDates,
            style: TextStyle(color: theme.colorScheme.error),
          ),
      ],
    );
  }
}

TimeOfDay _clock(int minute) =>
    TimeOfDay(hour: minute ~/ 60, minute: minute % 60);

String historyImportRangeLabel(BuildContext context, HistoryImportRange range) {
  final start = range.startDate;
  final end = range.endDate;
  if (start == null && end == null) {
    return L10n.of(context).historyImportAllAvailable;
  }
  if (start != null && end != null) {
    if (range.hasTimes) {
      final dates = MaterialLocalizations.of(context);
      final from =
          '${dates.formatCompactDate(start)} ${_clock(range.startMinute).format(context)}';
      final to = _clock(range.endMinute).format(context);
      return DateUtils.isSameDay(start, end)
          ? '$from – $to'
          : '$from – ${dates.formatCompactDate(end)} $to';
    }
    return historyImportDateSpan(context, start, end);
  }
  final date = _dateLabel(context, start ?? end, start: start != null);
  final minute = start != null ? range.startMinute : range.endMinute;
  return range.hasTimes ? '$date ${_clock(minute).format(context)}' : date;
}

String historyImportDateSpan(
  BuildContext context,
  DateTime first,
  DateTime last,
) {
  final dates = MaterialLocalizations.of(context);
  final beginning = dates.formatCompactDate(first);
  return DateUtils.isSameDay(first, last)
      ? beginning
      : '$beginning – ${dates.formatCompactDate(last)}';
}

String _dateLabel(
  BuildContext context,
  DateTime? value, {
  required bool start,
}) {
  final l10n = L10n.of(context);
  final label = start ? l10n.historyImportFromLabel : l10n.historyImportToLabel;
  return value == null
      ? label
      : l10n.historyImportDateValue(
          label,
          MaterialLocalizations.of(context).formatCompactDate(value),
        );
}

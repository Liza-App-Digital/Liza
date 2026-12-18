import 'package:flutter/material.dart';
import 'package:flutter/cupertino.dart';
import 'package:matrix/matrix.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/utils/chat_topology.dart';

class ScheduleTrigger {
  final int? sendAt;
  final String? onlineUserId;

  const ScheduleTrigger({this.sendAt, this.onlineUserId});
}

String scheduledLocalTime(BuildContext context, int timestamp) {
  final date = DateTime.fromMillisecondsSinceEpoch(timestamp).toLocal();
  final material = MaterialLocalizations.of(context);
  return '${material.formatShortDate(date)}, '
      '${material.formatTimeOfDay(TimeOfDay.fromDateTime(date), alwaysUse24HourFormat: MediaQuery.alwaysUse24HourFormatOf(context))}';
}

Future<ScheduleTrigger?> showScheduleMessagePicker(
  BuildContext context,
  Room room, {
  int? initialSendAt,
}) async {
  String? onlineUserId;
  final partner = room.directChatMatrixID;
  if (partner != null &&
      partner != room.client.userID &&
      !isServiceAccountId(partner) &&
      room
              .getParticipants()
              .where((user) => user.membership == Membership.join)
              .length ==
          2) {
    try {
      final presence = await room.client.fetchCurrentPresence(partner);
      // Отсутствующий/скрытый статус не является обещанием онлайн-триггера.
      if (presence.presence != PresenceType.offline ||
          presence.lastActiveTimestamp != null) {
        onlineUserId = partner;
      }
    } catch (_) {
      // Выбор даты доступен и при ошибке загрузки присутствия.
    }
  }
  if (!context.mounted) return null;
  final platform = Theme.of(context).platform;
  if (platform == TargetPlatform.iOS || platform == TargetPlatform.android) {
    return showModalBottomSheet<ScheduleTrigger>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (_) => ScheduleMessageDialog(
        initialSendAt: initialSendAt,
        onlineUserId: onlineUserId,
        bottomSheet: true,
      ),
    );
  }
  return showDialog<ScheduleTrigger>(
    context: context,
    builder: (_) => ScheduleMessageDialog(
      initialSendAt: initialSendAt,
      onlineUserId: onlineUserId,
    ),
  );
}

/// Общий диалог для текста, файлов и голоса. Все значения API — UTC epoch ms.
class ScheduleMessageDialog extends StatefulWidget {
  final int? initialSendAt;
  final String? onlineUserId;
  final DateTime Function()? now;
  final bool bottomSheet;

  const ScheduleMessageDialog({
    super.key,
    this.initialSendAt,
    this.onlineUserId,
    this.now,
    this.bottomSheet = false,
  });

  @override
  State<ScheduleMessageDialog> createState() => _ScheduleMessageDialogState();
}

class _ScheduleMessageDialogState extends State<ScheduleMessageDialog> {
  late DateTime _date;
  bool _online = false;
  bool _expired = false;
  DateTime get _now => widget.now?.call() ?? DateTime.now();

  @override
  void initState() {
    super.initState();
    _date = widget.initialSendAt == null
        ? _now.add(const Duration(hours: 1))
        : DateTime.fromMillisecondsSinceEpoch(widget.initialSendAt!).toLocal();
  }

  Future<void> _pickDay() async {
    final now = _now;
    final date = await showDatePicker(
      context: context,
      initialDate: _date.isBefore(now) ? now : _date,
      firstDate: now,
      lastDate: DateTime(now.year + 10, 12, 31),
    );
    if (date == null || !mounted) return;
    setState(() {
      _date = DateTime(
        date.year,
        date.month,
        date.day,
        _date.hour,
        _date.minute,
      );
      _expired = !_date.isAfter(_now);
    });
  }

  Future<void> _pickTime() async {
    final time = await showTimePicker(
      context: context,
      initialTime: TimeOfDay.fromDateTime(_date),
    );
    if (time == null || !mounted) return;
    setState(() {
      _date = DateTime(
        _date.year,
        _date.month,
        _date.day,
        time.hour,
        time.minute,
      );
      _expired = !_date.isAfter(_now);
    });
  }

  Widget _field(IconData icon, String label, String value, VoidCallback onTap) {
    final theme = Theme.of(context);
    return Material(
      color: theme.colorScheme.surfaceContainerHighest.withAlpha(120),
      borderRadius: BorderRadius.circular(14),
      child: InkWell(
        borderRadius: BorderRadius.circular(14),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          child: Row(
            children: [
              Icon(icon, size: 20, color: theme.colorScheme.primary),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(label, style: theme.textTheme.labelSmall),
                    Text(value, style: theme.textTheme.titleMedium),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = L10n.of(context);
    final valid = _online || _date.isAfter(_now);
    final confirm = FilledButton(
      key: const ValueKey('confirm-schedule'),
      onPressed: !valid
          ? null
          : () {
              if (!_online && !_date.isAfter(_now)) {
                setState(() => _expired = true);
                return;
              }
              Navigator.pop(
                context,
                ScheduleTrigger(
                  sendAt: _online ? null : _date.millisecondsSinceEpoch,
                  onlineUserId: _online ? widget.onlineUserId : null,
                ),
              );
            },
      child: Text(
        _online
            ? l10n.scheduledMessageWhenOnline
            : widget.bottomSheet
            ? l10n.scheduledMessageAction
            : l10n.scheduledMessageSchedule,
        textAlign: TextAlign.center,
      ),
    );
    if (widget.bottomSheet) {
      final minimum = _now.add(const Duration(minutes: 1));
      return SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                l10n.scheduledMessageAction,
                style: Theme.of(context).textTheme.titleLarge,
              ),
              if (widget.onlineUserId != null)
                SwitchListTile.adaptive(
                  contentPadding: EdgeInsets.zero,
                  title: Text(l10n.scheduledMessageWhenOnline),
                  value: _online,
                  onChanged: (value) => setState(() => _online = value),
                ),
              AnimatedSwitcher(
                duration: const Duration(milliseconds: 200),
                child: _online
                    ? Padding(
                        key: const ValueKey('online'),
                        padding: const EdgeInsets.all(24),
                        child: Text(l10n.scheduledMessageOnlineHint),
                      )
                    : SizedBox(
                        key: const ValueKey('wheels'),
                        height: 190,
                        child: CupertinoTheme(
                          data: CupertinoTheme.of(context).copyWith(
                            textTheme: CupertinoTheme.of(context).textTheme
                                .copyWith(
                                  dateTimePickerTextStyle: TextStyle(
                                    fontFamily: Theme.of(
                                      context,
                                    ).textTheme.bodyMedium?.fontFamily,
                                    fontSize: 18,
                                    color: Theme.of(
                                      context,
                                    ).colorScheme.onSurface,
                                  ),
                                ),
                          ),
                          child: CupertinoDatePicker(
                            initialDateTime: _date.isBefore(minimum)
                                ? minimum
                                : _date,
                            minimumDate: minimum,
                            use24hFormat:
                                MediaQuery.alwaysUse24HourFormatOf(context) ||
                                Localizations.localeOf(context).languageCode ==
                                    'ru',
                            onDateTimeChanged: (date) => setState(() {
                              _date = date;
                              _expired = false;
                            }),
                          ),
                        ),
                      ),
              ),
              Text(
                l10n.scheduledMessageLocalTime,
                style: Theme.of(context).textTheme.bodySmall,
              ),
              if (_expired)
                Text(
                  l10n.scheduledMessagePast,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
              const SizedBox(height: 12),
              SizedBox(width: double.infinity, child: confirm),
            ],
          ),
        ),
      );
    }
    final material = MaterialLocalizations.of(context);
    return AlertDialog(
      title: Text(l10n.scheduledMessageTitle),
      content: SizedBox(
        width: 360,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (widget.onlineUserId != null)
              SwitchListTile.adaptive(
                contentPadding: EdgeInsets.zero,
                title: Text(l10n.scheduledMessageWhenOnline),
                value: _online,
                onChanged: (value) => setState(() => _online = value),
              ),
            AnimatedSwitcher(
              duration: const Duration(milliseconds: 200),
              child: _online
                  ? Text(
                      l10n.scheduledMessageOnlineHint,
                      key: const ValueKey('online'),
                    )
                  : Column(
                      key: const ValueKey('scheduled-date'),
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Expanded(
                              flex: 3,
                              child: _field(
                                Icons.calendar_month_outlined,
                                l10n.scheduledMessageDate,
                                material.formatMediumDate(_date),
                                _pickDay,
                              ),
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              flex: 2,
                              child: _field(
                                Icons.schedule_outlined,
                                l10n.scheduledMessageTime,
                                material.formatTimeOfDay(
                                  TimeOfDay.fromDateTime(_date),
                                  alwaysUse24HourFormat:
                                      MediaQuery.alwaysUse24HourFormatOf(
                                        context,
                                      ),
                                ),
                                _pickTime,
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 10),
                        Text(
                          l10n.scheduledMessageLocalTime,
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                      ],
                    ),
            ),
            if (!_online && (!valid || _expired))
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(
                  l10n.scheduledMessagePast,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
              ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(l10n.cancel),
        ),
        confirm,
      ],
    );
  }
}

/// Штатная кнопка композера: tap отправляет, hold/правая кнопка открывает меню
/// с пунктом «Отложить сообщение» (как «Schedule Message» в Telegram).
class ScheduledSendButton extends StatelessWidget {
  final VoidCallback? onSend;
  final VoidCallback? onSchedule;
  final ButtonStyle? style;

  const ScheduledSendButton({
    super.key,
    this.onSend,
    this.onSchedule,
    this.style,
  });

  Future<void> _openMenu(BuildContext context) async {
    final box = context.findRenderObject() as RenderBox;
    final overlay = Overlay.of(context).context.findRenderObject() as RenderBox;
    final rect = Rect.fromPoints(
      box.localToGlobal(Offset.zero, ancestor: overlay),
      box.localToGlobal(box.size.bottomRight(Offset.zero), ancestor: overlay),
    );
    final picked = await showMenu<bool>(
      context: context,
      position: RelativeRect.fromRect(rect, Offset.zero & overlay.size),
      items: [
        PopupMenuItem<bool>(
          key: const ValueKey('schedule-menu-item'),
          value: true,
          child: ListTile(
            leading: const Icon(Icons.schedule_outlined),
            title: Text(L10n.of(context).scheduledMessageAction),
            contentPadding: EdgeInsets.zero,
          ),
        ),
      ],
    );
    if (picked == true) onSchedule?.call();
  }

  @override
  Widget build(BuildContext context) => GestureDetector(
    onLongPress: onSchedule == null ? null : () => _openMenu(context),
    onSecondaryTap: onSchedule == null ? null : () => _openMenu(context),
    child: Tooltip(
      message: L10n.of(context).send,
      triggerMode: TooltipTriggerMode.manual,
      child: IconButton(
        onPressed: onSend,
        style: style,
        icon: const Icon(Icons.send_outlined),
      ),
    ),
  );
}

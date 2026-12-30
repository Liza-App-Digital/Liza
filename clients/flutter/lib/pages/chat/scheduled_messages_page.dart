import 'dart:async';

import 'package:flutter/material.dart';
import 'package:matrix/matrix.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/utils/formatting_text_controller.dart';
import 'package:liza/utils/scheduled_message_content.dart';
import 'package:liza/utils/scheduled_messages.dart';
import 'scheduled_messages.dart';
import 'package:liza/widgets/app_toast.dart';

Future<void> openScheduledMessagesForRoom(
  BuildContext context,
  Room room, {
  ScheduledMessages? service,
}) async {
  if (!context.mounted || ModalRoute.of(context)?.isCurrent != true) return;
  await Navigator.of(context).push<void>(
    MaterialPageRoute(
      builder: (_) => ScheduledMessagesPage(room: room, service: service),
    ),
  );
}

class ScheduledMessagesPage extends StatefulWidget {
  final Room room;
  final ScheduledMessages? service;

  const ScheduledMessagesPage({super.key, required this.room, this.service});

  @override
  State<ScheduledMessagesPage> createState() => _ScheduledMessagesPageState();
}

class _ScheduledMessagesPageState extends State<ScheduledMessagesPage>
    with WidgetsBindingObserver {
  late final _service = widget.service ?? ScheduledMessages(widget.room);
  List<ScheduledMessage>? _items;
  final _busy = <String>{};
  Timer? _timer;
  bool _loading = false;
  bool _refreshQueued = false;
  bool _error = false;

  static bool _isHidden(AppLifecycleState? state) =>
      state == AppLifecycleState.paused ||
      state == AppLifecycleState.hidden ||
      state == AppLifecycleState.detached;

  void _startPolling() {
    if (_timer != null) return;
    _timer = Timer.periodic(const Duration(seconds: 5), (_) => _refresh());
  }

  void _stopPolling() {
    _timer?.cancel();
    _timer = null;
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(_refresh());
    if (!_isHidden(WidgetsBinding.instance.lifecycleState)) {
      _startPolling();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (_isHidden(state)) {
      _stopPolling();
    } else if (state == AppLifecycleState.resumed) {
      _startPolling();
      unawaited(_refresh());
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _stopPolling();
    super.dispose();
  }

  Future<void> _refresh() async {
    if (_loading) {
      _refreshQueued = true;
      return;
    }
    _loading = true;
    final capturedService = _service;
    final capturedRoomId = widget.room.id;
    try {
      final items = await capturedService.list();
      items.sort(
        (a, b) => (a.sendAt ?? 9007199254740991).compareTo(
          b.sendAt ?? 9007199254740991,
        ),
      );
      if (mounted &&
          identical(capturedService, _service) &&
          widget.room.id == capturedRoomId) {
        setState(() {
          _items = items;
          _error = false;
        });
      }
    } catch (_) {
      if (mounted &&
          identical(capturedService, _service) &&
          widget.room.id == capturedRoomId) {
        setState(() => _error = true);
      }
    } finally {
      _loading = false;
      if (_refreshQueued && mounted) {
        _refreshQueued = false;
        if (!_isHidden(WidgetsBinding.instance.lifecycleState)) {
          unawaited(_refresh());
        }
      }
    }
  }

  Future<void> _act(ScheduledMessage item, String action) async {
    if (_busy.contains(item.id)) return;
    setState(() => _busy.add(item.id));
    try {
      await _service.act(item, action);
      await _refresh();
    } catch (_) {
      if (mounted) {
        showAppToast(
          context,
          L10n.of(context).scheduledMessageError,
          tone: AppToastTone.error,
        );
      }
      await _refresh();
    } finally {
      if (mounted) setState(() => _busy.remove(item.id));
    }
  }

  Future<void> _edit(ScheduledMessage item) async {
    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => ScheduledMessageEditDialog(
        room: widget.room,
        item: item,
        save: (content, trigger) async {
          await _service.update(
            item,
            content: content,
            sendAt: trigger.sendAt,
            onlineUserId: trigger.onlineUserId,
          );
          await _refresh();
        },
      ),
    );
  }

  bool _needsKeys(ScheduledMessage item) =>
      item.status == 'blocked_needs_reencrypt' ||
      item.error == 'blocked_needs_reencrypt';

  String _status(BuildContext context, ScheduledMessage item) {
    final l10n = L10n.of(context);
    if (_needsKeys(item)) return l10n.scheduledMessageNeedsKeys;
    return switch (item.status) {
      'sending' => l10n.scheduledMessageSending,
      'failed' => l10n.scheduledMessageFailed,
      'blocked_needs_reencrypt' => l10n.scheduledMessageNeedsKeys,
      _ =>
        item.onlineUserId != null
            ? l10n.scheduledMessageWhenOnline
            : item.sendAt == null
            ? ''
            : scheduledLocalTime(context, item.sendAt!),
    };
  }

  List<Widget> _messageBubbles(
    BuildContext context,
    List<ScheduledMessage> items,
  ) {
    final l10n = L10n.of(context);
    final children = <Widget>[];
    String? previousDate;
    for (final item in items) {
      final date = item.sendAt == null
          ? l10n.scheduledMessageWhenOnline
          : MaterialLocalizations.of(context).formatFullDate(
              DateTime.fromMillisecondsSinceEpoch(item.sendAt!).toLocal(),
            );
      if (date != previousDate) {
        children.add(
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 12),
            child: Text(date, style: Theme.of(context).textTheme.labelMedium),
          ),
        );
        previousDate = date;
      }
      children.add(
        Align(
          alignment: Alignment.centerRight,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 540),
            child: Card(
              color: Theme.of(context).colorScheme.primaryContainer,
              shape: const RoundedRectangleBorder(
                borderRadius: BorderRadius.only(
                  topLeft: Radius.circular(18),
                  topRight: Radius.circular(18),
                  bottomLeft: Radius.circular(18),
                  bottomRight: Radius.circular(4),
                ),
              ),
              child: ListTile(
                key: ValueKey('scheduled-${item.id}'),
                title: Text(
                  item.content.isEmpty
                      ? l10n.scheduledMessageEncrypted
                      : scheduledMessageBody(item.content),
                  maxLines: 8,
                  overflow: TextOverflow.ellipsis,
                ),
                subtitle: Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: Text(_status(context, item)),
                ),
                trailing: _busy.contains(item.id)
                    ? const SizedBox.square(
                        dimension: 24,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : PopupMenuButton<String>(
                        enabled: item.status != 'sending',
                        onSelected: (action) =>
                            action == 'edit' ? _edit(item) : _act(item, action),
                        itemBuilder: (_) => [
                          PopupMenuItem(value: 'edit', child: Text(l10n.edit)),
                          if (!_needsKeys(item))
                            PopupMenuItem(
                              value: 'send',
                              child: Text(l10n.scheduledMessageSendNow),
                            ),
                          PopupMenuItem(
                            value: 'cancel',
                            child: Text(l10n.delete),
                          ),
                        ],
                      ),
              ),
            ),
          ),
        ),
      );
    }
    return children;
  }

  @override
  Widget build(BuildContext context) {
    final l10n = L10n.of(context);
    final items = _items;
    return Scaffold(
      appBar: AppBar(
        title: Text(
          l10n.scheduledMessages,
          maxLines: 2,
          style: Theme.of(context).textTheme.titleMedium,
        ),
        actions: [
          IconButton(
            tooltip: l10n.scheduledMessageRefresh,
            onPressed: _refresh,
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      body: Column(
        children: [
          if (_error)
            MaterialBanner(
              content: Text(l10n.scheduledMessageError),
              actions: [
                TextButton(onPressed: _refresh, child: Text(l10n.retry)),
              ],
            ),
          Expanded(
            child: items == null
                ? _error
                      ? const SizedBox.shrink()
                      : const Center(child: CircularProgressIndicator())
                : RefreshIndicator(
                    onRefresh: _refresh,
                    child: SingleChildScrollView(
                      physics: const AlwaysScrollableScrollPhysics(),
                      padding: const EdgeInsets.all(12),
                      child: AnimatedSwitcher(
                        duration: const Duration(milliseconds: 250),
                        child: Column(
                          key: ValueKey(
                            items
                                .map(
                                  (item) =>
                                      '${item.id}:${item.version}:${item.status}',
                                )
                                .join(','),
                          ),
                          children: items.isEmpty
                              ? [
                                  Padding(
                                    padding: const EdgeInsets.all(32),
                                    child: Text(l10n.scheduledMessagesEmpty),
                                  ),
                                ]
                              : _messageBubbles(context, items),
                        ),
                      ),
                    ),
                  ),
          ),
        ],
      ),
    );
  }
}

class ScheduledMessageEditDialog extends StatefulWidget {
  final Room room;
  final ScheduledMessage item;
  final Future<void> Function(
    Map<String, dynamic>? content,
    ScheduleTrigger trigger,
  )
  save;

  const ScheduledMessageEditDialog({
    super.key,
    required this.room,
    required this.item,
    required this.save,
  });

  @override
  State<ScheduledMessageEditDialog> createState() =>
      _ScheduledMessageEditDialogState();
}

class _ScheduledMessageEditDialogState
    extends State<ScheduledMessageEditDialog> {
  late final FormattingTextEditingController _controller;
  late ScheduleTrigger _trigger;
  bool _saving = false;
  bool _error = false;

  @override
  void initState() {
    super.initState();
    final prefill = scheduledMessagePrefill(widget.item.content);
    _controller = FormattingTextEditingController(text: prefill.text)
      ..setSpans(prefill.spans, prefill.text.length);
    _trigger = ScheduleTrigger(
      sendAt: widget.item.sendAt,
      onlineUserId: widget.item.onlineUserId,
    );
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    if (_saving) return;
    if (widget.item.content.isNotEmpty && _controller.text.trim().isEmpty) {
      return;
    }
    if (_trigger.sendAt != null &&
        _trigger.sendAt! <= DateTime.now().millisecondsSinceEpoch) {
      setState(() => _error = true);
      return;
    }
    setState(() {
      _saving = true;
      _error = false;
    });
    try {
      await widget.save(
        widget.item.content.isEmpty
            ? null
            : editScheduledMessageContent(
                widget.item.content,
                _controller,
                widget.room,
              ),
        _trigger,
      );
      if (mounted) Navigator.pop(context);
    } catch (_) {
      if (mounted) setState(() => _error = true);
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = L10n.of(context);
    return PopScope(
      canPop: !_saving,
      child: AlertDialog(
        title: Text(l10n.edit),
        content: SizedBox(
          width: 400,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (widget.item.content.isEmpty)
                  Text(l10n.scheduledMessageEncrypted)
                else
                  TextField(
                    controller: _controller,
                    enabled: !_saving,
                    minLines: 2,
                    maxLines: 8,
                    decoration: InputDecoration(
                      labelText: l10n.scheduledMessageText,
                    ),
                  ),
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: const Icon(Icons.schedule),
                  title: Text(
                    _trigger.onlineUserId != null
                        ? l10n.scheduledMessageWhenOnline
                        : _trigger.sendAt == null
                        ? l10n.scheduledMessageAction
                        : scheduledLocalTime(context, _trigger.sendAt!),
                  ),
                  onTap: _saving
                      ? null
                      : () async {
                          final trigger = await showScheduleMessagePicker(
                            context,
                            widget.room,
                            initialSendAt: _trigger.sendAt,
                          );
                          if (trigger != null && mounted) {
                            setState(() => _trigger = trigger);
                          }
                        },
                ),
                if (_error)
                  Text(
                    l10n.scheduledMessageError,
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.error,
                    ),
                  ),
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: _saving ? null : () => Navigator.pop(context),
            child: Text(l10n.cancel),
          ),
          FilledButton(
            onPressed: _saving ? null : _save,
            child: _saving
                ? const SizedBox.square(
                    dimension: 20,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : Text(l10n.saveChanges),
          ),
        ],
      ),
    );
  }
}

/// Как в Telegram: значок очереди появляется в композере только пока в чате
/// есть отложенные сообщения.
class ScheduledQueueButton extends StatefulWidget {
  final Room room;
  final ScheduledMessages? service;

  const ScheduledQueueButton({super.key, required this.room, this.service});

  @override
  State<ScheduledQueueButton> createState() => _ScheduledQueueButtonState();
}

class _ScheduledQueueButtonState extends State<ScheduledQueueButton>
    with WidgetsBindingObserver {
  late ScheduledMessages _service =
      widget.service ?? ScheduledMessages(widget.room);
  int _count = 0;
  bool _loading = false;
  bool _refreshQueued = false;
  bool _pageOpen = false;
  Timer? _timer;

  static bool _isHidden(AppLifecycleState? state) =>
      state == AppLifecycleState.paused ||
      state == AppLifecycleState.hidden ||
      state == AppLifecycleState.detached;

  void _startPolling() {
    if (_timer != null || _pageOpen) return;
    _timer = Timer.periodic(const Duration(seconds: 15), (_) => _refresh());
  }

  void _stopPolling() {
    _timer?.cancel();
    _timer = null;
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    ScheduledMessages.changes.addListener(_refresh);
    unawaited(_refresh());
    if (!_isHidden(WidgetsBinding.instance.lifecycleState)) {
      _startPolling();
    }
  }

  @override
  void didUpdateWidget(covariant ScheduledQueueButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.room.id != widget.room.id ||
        oldWidget.service != widget.service) {
      _service = widget.service ?? ScheduledMessages(widget.room);
      unawaited(_refresh());
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (_isHidden(state)) {
      _stopPolling();
    } else if (state == AppLifecycleState.resumed && !_pageOpen) {
      _startPolling();
      unawaited(_refresh());
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    ScheduledMessages.changes.removeListener(_refresh);
    _stopPolling();
    super.dispose();
  }

  Future<void> _refresh() async {
    if (_loading) {
      _refreshQueued = true;
      return;
    }
    _loading = true;
    final capturedService = _service;
    final capturedRoomId = widget.room.id;
    try {
      final count = await capturedService.count();
      if (mounted &&
          identical(capturedService, _service) &&
          widget.room.id == capturedRoomId &&
          count != _count) {
        setState(() => _count = count);
      }
    } catch (_) {
      // Значок необязателен: при сбое сети остаётся прежнее значение.
    } finally {
      _loading = false;
      if (_refreshQueued && mounted) {
        _refreshQueued = false;
        if (!_pageOpen && !_isHidden(WidgetsBinding.instance.lifecycleState)) {
          unawaited(_refresh());
        }
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_count == 0) return const SizedBox.shrink();
    return IconButton(
      key: const ValueKey('scheduled-queue-button'),
      tooltip: L10n.of(context).scheduledMessages,
      icon: Badge.count(
        count: _count,
        child: const Icon(Icons.schedule_outlined),
      ),
      onPressed: () async {
        _pageOpen = true;
        _stopPolling();
        try {
          await openScheduledMessagesForRoom(
            context,
            widget.room,
            service: widget.service,
          );
        } finally {
          _pageOpen = false;
          if (mounted) {
            if (!_isHidden(WidgetsBinding.instance.lifecycleState)) {
              _startPolling();
            }
            unawaited(_refresh());
          }
        }
      },
    );
  }
}

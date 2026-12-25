import 'dart:async';

import 'package:flutter/material.dart';

import 'package:go_router/go_router.dart';
import 'package:matrix/matrix.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/history_import/history_import_capsules.dart';
import 'package:liza/pages/history_import/history_import_options.dart';
import 'package:liza/pages/history_import/history_import_review.dart';
import 'package:liza/pages/history_import/history_import_source_picker.dart';
import 'package:liza/pages/history_import/history_memory_consent.dart';
import 'package:liza/utils/history_import.dart';
import 'package:liza/utils/message_link.dart';
import 'package:liza/utils/matrix_sdk_extensions/history_import_event.dart';
import 'package:liza/utils/matrix_sdk_extensions/matrix_locals.dart';
import 'package:liza/utils/update_policy.dart';

class HistoryImportDialog extends StatefulWidget {
  const HistoryImportDialog({super.key, required this.target});

  final Room target;

  static Future<void> open(BuildContext context, Room target) =>
      showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (context) => HistoryImportDialog(target: target),
      );

  @override
  State<HistoryImportDialog> createState() => _HistoryImportDialogState();
}

enum _Activity { status, dates, check, write, memory }

class _HistoryImportDialogState extends State<HistoryImportDialog> {
  late final _service = HistoryImportService(widget.target.client);
  List<Room> _sources = const [];
  Room? _source;
  HistoryImportRange? _availableRange;
  HistoryImportRange _range = const HistoryImportRange();
  HistoryImportPlan? _plan;
  HistoryImportOperation? _operation;
  _Activity? _activity;
  bool _needsStatus = true;
  bool _confirming = false;
  String? _errorCode;
  int _done = 0;
  int _total = 0;
  HistoryMemoryIndex? _memoryIndex;
  HistoryMemoryResult? _memoryResult;
  bool _memoryFailed = false;

  bool get _canShare =>
      _memoryIndex != null &&
      !widget.target.encrypted &&
      !UpdatePolicyController.readOnly;

  @override
  void initState() {
    super.initState();
    _refreshStatus();
  }

  Future<HistoryMemoryIndex?> _readMemoryIndex() async {
    if (widget.target.encrypted || UpdatePolicyController.readOnly) return null;
    try {
      return await _service
          .memoryIndex(widget.target)
          .timeout(const Duration(seconds: 8));
    } on TimeoutException {
      return null;
    } on HistoryImportException {
      // Группы без Лизы и серверы без интеграции сохраняют обычный импорт.
      return null;
    }
  }

  Future<void> _loadPrevious(String room, List<String> operations) async {
    if (_confirming || _activity != null || !_canShare) return;
    _confirming = true;
    try {
      final confirmed = await confirmHistoryMemory(
        context,
        room: room,
        previousImports: operations.length,
      );
      if (!mounted || !confirmed || !_canShare) return;
      await _sendToMemory(operations);
    } finally {
      _confirming = false;
    }
  }

  Future<void> _sendToMemory(List<String> operations) async {
    setState(() {
      _activity = _Activity.memory;
      _done = _total = 0;
      _memoryResult = null;
      _memoryFailed = false;
    });
    try {
      if (UpdatePolicyController.readOnly) {
        throw const HistoryImportException('LIZA_IMPORT_NOT_ALLOWED');
      }
      final result = await _service.shareWithMemory(
        widget.target,
        operations: operations,
        confirmed: true,
        onProgress: (done, total) {
          if (!mounted) return;
          setState(() {
            _done = done;
            _total = total;
          });
        },
      );
      if (mounted) setState(() => _memoryResult = result);
    } on HistoryImportException {
      if (mounted) setState(() => _memoryFailed = true);
    } finally {
      if (mounted) setState(() => _activity = null);
    }
  }

  Future<void> _refreshStatus({bool includeCompleted = true}) async {
    if (_activity != null) return;
    setState(() {
      _activity = _Activity.status;
      _errorCode = null;
      _memoryIndex = null;
      _memoryFailed = false;
      _memoryResult = null;
    });
    try {
      // Решение о передаче должно быть известно до показа кнопки продолжения.
      final memoryIndex = _readMemoryIndex();
      final operation = await _service.getOperation(
        widget.target,
        includeCompleted: includeCompleted,
      );
      final index = await memoryIndex;
      if (!mounted) return;
      if (operation == null) {
        final candidates = widget.target.client.rooms
            .where(
              (room) =>
                  room.id != widget.target.id &&
                  room.isHistoryImportGroupCandidate,
            )
            .toList();
        await Future.wait(candidates.map((room) => room.postLoad()));
        if (!mounted) return;
        _sources = candidates
            .where((room) => room.isHistoryImportGroupCandidate)
            .toList();
      }
      setState(() {
        final source = _source;
        if (operation == null &&
            (!includeCompleted ||
                source == null ||
                !_sources.contains(source) ||
                !source.isHistoryImportGroupCandidate)) {
          _source = null;
          _availableRange = null;
          _range = const HistoryImportRange();
        }
        _memoryIndex = index;
        _operation = operation;
        _needsStatus = false;
        _activity = null;
      });
    } catch (error) {
      _showError(error, needsStatus: true);
    }
  }

  Future<void> _selectSource(Room source) async {
    if (_activity != null || !source.isHistoryImportGroupCandidate) return;
    setState(() {
      if (_source != null && !identical(_source, source)) {
        _range = const HistoryImportRange();
      }
      _source = source;
      _availableRange = null;
      _activity = _Activity.dates;
      _errorCode = null;
    });
    try {
      final range = await _service.getAvailableRange(source);
      if (!mounted) return;
      setState(() {
        _availableRange = range;
        _activity = null;
      });
    } catch (error) {
      _showError(error);
    }
  }

  Future<void> _checkHistory() async {
    final source = _source;
    if (source == null || _activity != null || _needsStatus) return;
    setState(() {
      _activity = _Activity.check;
      _errorCode = null;
    });
    try {
      final check = await _service.check(source: source, target: widget.target);
      final plan = await _service.preflight(
        source: source,
        target: widget.target,
        check: check,
        range: _range,
        includeAbsent: true,
      );
      if (!mounted) return;
      setState(() {
        _plan = plan;
        _activity = null;
      });
    } catch (error) {
      _showError(error);
    }
  }

  String _unavailableSummary(L10n l10n, HistoryImportPlan plan) {
    final lines = <String>[
      l10n.historyImportSkipUnavailableReady(plan.total),
      if (plan.missingKeys > 0)
        l10n.historyImportSkipUnavailableKeys(plan.missingKeys),
      if (plan.missingFileEvents > 0)
        l10n.historyImportSkipUnavailableFiles(plan.missingFileEvents),
    ];
    return '${lines.join('\n')}\n\n${l10n.historyImportSkipUnavailableFooter}';
  }

  Future<void> _confirmAvailable(HistoryImportPlan plan) async {
    if (_confirming || !plan.canSkipUnavailable || !identical(plan, _plan)) {
      return;
    }
    _confirming = true;
    try {
      final l10n = L10n.of(context);
      final onlyMissingKeys = plan.canSkipMissingKeys;
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          scrollable: true,
          title: Text(
            onlyMissingKeys
                ? l10n.historyImportSkipKeysTitle
                : l10n.historyImportSkipUnavailableTitle,
          ),
          content: Text(
            onlyMissingKeys
                ? l10n.historyImportSkipKeysSummary(
                    plan.total,
                    plan.missingKeys,
                  )
                : _unavailableSummary(l10n, plan),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: Text(l10n.cancel),
            ),
            FilledButton(
              onPressed: () => Navigator.of(context).pop(true),
              child: Text(l10n.historyImportStart),
            ),
          ],
        ),
      );
      if (confirmed != true ||
          !mounted ||
          !identical(plan, _plan) ||
          _operation != null) {
        return;
      }
      await _writeHistory(
        skipMissingKeys: onlyMissingKeys,
        skipUnavailable: !onlyMissingKeys,
      );
    } finally {
      _confirming = false;
    }
  }

  Future<void> _writeHistory({
    bool skipMissingKeys = false,
    bool skipUnavailable = false,
  }) async {
    final plan = _plan;
    final operation = _operation;
    final ready = skipUnavailable
        ? plan?.canSkipUnavailable
        : skipMissingKeys
        ? plan?.canSkipMissingKeys
        : plan?.canStart;
    if (_activity != null ||
        _needsStatus ||
        operation?.completed == true ||
        UpdatePolicyController.readOnly ||
        (operation == null && ready != true)) {
      return;
    }
    final index = _canShare ? _memoryIndex : null;
    setState(() {
      _activity = _Activity.write;
      _errorCode = null;
      _done = operation?.nextIndex ?? 0;
      _total = operation?.total ?? plan!.total;
    });

    void updateProgress(int done, int total) {
      if (!mounted) return;
      setState(() {
        _done = done;
        _total = total;
      });
    }

    try {
      final result = operation == null
          ? await _service.execute(
              plan!,
              skipMissingKeys: skipMissingKeys,
              skipUnavailable: skipUnavailable,
              onProgress: updateProgress,
            )
          : await _service.resume(operation, onProgress: updateProgress);
      if (!mounted) return;
      setState(() {
        _operation = result;
        _plan = null;
        _activity = null;
      });
      if (result.completed && index != null) {
        if (!index.operations.contains(result.id)) {
          _memoryIndex = (
            operations: [...index.operations, result.id],
            excluded: index.excluded,
          );
        }
        await _sendToMemory([result.id]);
      }
    } catch (error) {
      // Начало операции могло успеть зафиксироваться до потери ответа.
      _showError(error, needsStatus: true);
    }
  }

  void _showError(Object error, {bool needsStatus = false}) {
    if (!mounted) return;
    final code = switch (error) {
      HistoryImportException(:final code) => code,
      MatrixException(:final errcode) => errcode,
      _ => '',
    };
    setState(() {
      _errorCode = code;
      if (needsStatus) _plan = null;
      _needsStatus = needsStatus;
      _activity = null;
    });
  }

  @override
  Widget build(BuildContext context) {
    final l10n = L10n.of(context);
    final theme = Theme.of(context);
    final operation = _operation;
    final plan = _plan;
    final check = plan?.check;
    final activity = _activity;
    final writing = activity == _Activity.write || activity == _Activity.memory;
    final index = _memoryIndex;
    final memory = _memoryResult;
    final busy = activity != null;
    final error = _errorCode;
    final showOptions = !_needsStatus && operation == null && plan == null;
    final showReview = plan != null && !writing;
    final notifyMemory =
        !busy &&
        !_needsStatus &&
        _canShare &&
        (operation?.completed == false ||
            (plan != null && (plan.canStart || plan.canSkipUnavailable)));
    final capsuleSource = operation == null
        ? _source
        : widget.target.client.getRoomById(operation.sourceRoomId);
    final sourceName =
        operation?.sourceName ??
        check?.sourceName ??
        _source?.getLocalizedDisplayname(MatrixLocals(l10n));
    final targetName =
        operation?.targetName ??
        check?.targetName ??
        widget.target.getLocalizedDisplayname(MatrixLocals(l10n));

    final actions = <Widget>[
      if (_needsStatus && !busy)
        Semantics(
          identifier: 'history-import-status',
          child: FilledButton(
            onPressed: _refreshStatus,
            child: Text(l10n.historyImportStatus),
          ),
        )
      else if (showOptions && _sources.isNotEmpty && !writing)
        Semantics(
          identifier: 'history-import-check',
          child: FilledButton(
            onPressed: busy || _source == null || !_range.isValid
                ? null
                : _checkHistory,
            child: Text(l10n.next),
          ),
        )
      else if (showReview) ...[
        TextButton(
          onPressed: () => setState(() {
            _plan = null;
            _errorCode = null;
          }),
          child: Text(l10n.back),
        ),
        Semantics(
          identifier: 'history-import-confirm',
          child: FilledButton(
            onPressed: UpdatePolicyController.readOnly
                ? null
                : plan.canSkipUnavailable
                ? () => _confirmAvailable(plan)
                : plan.canStart
                ? _writeHistory
                : null,
            child: Text(
              plan.canSkipUnavailable
                  ? l10n.historyImportStartAvailable
                  : plan.mayBePartial
                  ? l10n.historyImportStartPartial
                  : l10n.historyImportStart,
              textAlign: TextAlign.center,
            ),
          ),
        ),
      ] else if (operation != null && !busy) ...[
        if (!operation.completed)
          Semantics(
            identifier: 'history-import-resume',
            child: FilledButton(
              onPressed: UpdatePolicyController.readOnly ? null : _writeHistory,
              child: Text(l10n.historyImportResume),
            ),
          )
        else ...[
          TextButton(
            onPressed: UpdatePolicyController.readOnly
                ? null
                : () => _refreshStatus(includeCompleted: false),
            child: Text(l10n.historyImportNew),
          ),
          FilledButton(
            onPressed: () {
              final router = GoRouter.maybeOf(context);
              final eventId = operation.firstEventId;
              Navigator.of(context).pop();
              if (eventId != null) {
                router?.go(roomEventPath(operation.targetRoomId, eventId));
              }
            },
            child: Text(l10n.historyImportOpenInChat),
          ),
        ],
      ],
    ];

    return PopScope(
      canPop: !writing,
      child: Dialog(
        constraints: const BoxConstraints(maxWidth: 440),
        insetPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 16),
        backgroundColor: theme.colorScheme.surface,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        clipBehavior: Clip.antiAlias,
        child: SizedBox(
          width: double.infinity,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsetsDirectional.fromSTEB(20, 6, 8, 6),
                child: Row(
                  spacing: 8,
                  children: [
                    Expanded(
                      child: Semantics(
                        identifier: 'history-import-dialog',
                        header: true,
                        child: Text(
                          l10n.historyImportTitle,
                          style: theme.textTheme.titleLarge,
                        ),
                      ),
                    ),
                    IconButton(
                      tooltip: l10n.close,
                      icon: const Icon(Icons.close, size: 20),
                      onPressed: writing ? null : () => Navigator.pop(context),
                    ),
                  ],
                ),
              ),
              Flexible(
                child: SingleChildScrollView(
                  key: ValueKey(showReview),
                  padding: const EdgeInsets.symmetric(horizontal: 20),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    spacing: 12,
                    children: [
                      _chatRoute(
                        context,
                        targetName: targetName,
                        sourceName: showOptions ? null : sourceName,
                        sourcePicker: showOptions && _sources.isNotEmpty
                            ? HistoryImportSourcePicker(
                                sources: _sources,
                                source: _source,
                                enabled: !busy,
                                onSelected: _selectSource,
                              )
                            : null,
                      ),
                      if (operation?.completed != true) _disclosure(context),
                      if (showOptions && _sources.isEmpty)
                        Text(l10n.historyImportNoSources)
                      else if (showOptions)
                        HistoryImportOptions(
                          range: _range,
                          availableRange: _availableRange,
                          enabled: !busy,
                          onRangeChanged: (range) => setState(() {
                            _range = range;
                            _errorCode = null;
                          }),
                        ),
                      if (busy) _progress(context, activity),
                      if (error != null)
                        Semantics(
                          identifier: 'history-import-error',
                          liveRegion: true,
                          child: Text(
                            _errorText(l10n, error),
                            style: TextStyle(color: theme.colorScheme.error),
                          ),
                        ),
                      if (showReview) HistoryImportReview(plan: plan),
                      if (index != null &&
                          !busy &&
                          !_needsStatus &&
                          !showReview &&
                          operation?.completed != false) ...[
                        if (index.operations.isNotEmpty &&
                            (memory == null || memory.skipped > 0))
                          OutlinedButton.icon(
                            key: const ValueKey('history-memory-load'),
                            icon: const Icon(Icons.psychology_outlined),
                            label: Text(
                              l10n.historyMemoryLoad,
                              textAlign: TextAlign.center,
                            ),
                            onPressed: UpdatePolicyController.readOnly
                                ? null
                                : () => _loadPrevious(
                                    targetName,
                                    index.operations,
                                  ),
                          ),
                        if (index.excluded > 0)
                          Text(l10n.historyMemoryExcluded(index.excluded)),
                        if (_memoryFailed)
                          Text(
                            l10n.historyMemoryFailed,
                            style: TextStyle(color: theme.colorScheme.error),
                          ),
                        if (memory != null) ...[
                          Text(
                            l10n.historyMemorySummary(
                              memory.added,
                              memory.existing,
                            ),
                          ),
                          if (memory.added > 0) Text(l10n.historyMemoryPending),
                          if (memory.skipped > 0)
                            Text(
                              l10n.historyMemorySkipped(memory.skipped),
                              style: TextStyle(color: theme.colorScheme.error),
                            ),
                        ],
                      ],
                      if (capsuleSource != null && !busy && !_needsStatus)
                        OutlinedButton.icon(
                          onPressed:
                              UpdatePolicyController.readOnly || !_range.isValid
                              ? null
                              : () => showDialog<void>(
                                  context: context,
                                  barrierDismissible: false,
                                  builder: (context) => HistoryImportCapsules(
                                    source: capsuleSource,
                                    target: widget.target,
                                    range: _range,
                                  ),
                                ),
                          icon: const Icon(Icons.link_rounded, size: 20),
                          label: Text(l10n.historyImportCapsules),
                        ),
                      if (operation != null && !busy)
                        Semantics(
                          identifier: 'history-import-result',
                          liveRegion: true,
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            spacing: 8,
                            children: [
                              if (operation.completed)
                                Icon(
                                  Icons.check_circle_outline,
                                  color: theme.colorScheme.primary,
                                  size: 20,
                                ),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  spacing: 4,
                                  children: [
                                    Text(
                                      operation.completed
                                          ? l10n.historyImportCompleted
                                          : l10n.historyImportInterrupted,
                                      style: theme.textTheme.titleSmall,
                                    ),
                                    Text(
                                      l10n.historyImportProgress(
                                        operation.nextIndex,
                                        operation.total,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ],
                          ),
                        ),
                    ],
                  ),
                ),
              ),
              if (notifyMemory)
                Padding(
                  padding: const EdgeInsetsDirectional.fromSTEB(20, 12, 20, 0),
                  child: Text(
                    l10n.historyMemoryNotice,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                ),
              if (actions.isNotEmpty)
                Padding(
                  padding: const EdgeInsetsDirectional.fromSTEB(20, 12, 20, 16),
                  child: OverflowBar(
                    alignment: MainAxisAlignment.end,
                    overflowAlignment: OverflowBarAlignment.end,
                    spacing: 8,
                    overflowSpacing: 4,
                    children: actions,
                  ),
                )
              else
                const SizedBox(height: 16),
            ],
          ),
        ),
      ),
    );
  }

  Widget _chatRoute(
    BuildContext context, {
    required String targetName,
    String? sourceName,
    Widget? sourcePicker,
  }) {
    final theme = Theme.of(context);
    final l10n = L10n.of(context);
    final target = _chatName(context, l10n.historyImportTarget, targetName);
    final source =
        sourcePicker ??
        (sourceName == null
            ? null
            : _chatName(context, l10n.historyImportSource, sourceName));
    return DecoratedBox(
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        child: source == null
            ? target
            : Row(
                spacing: 10,
                children: [
                  Expanded(child: source),
                  Icon(
                    Icons.arrow_forward_rounded,
                    color: theme.colorScheme.onSurfaceVariant,
                    size: 18,
                  ),
                  Expanded(child: target),
                ],
              ),
      ),
    );
  }

  Widget _chatName(BuildContext context, String label, String name) {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: 2,
      children: [
        Text(
          label,
          style: theme.textTheme.labelSmall?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
        Tooltip(
          message: name,
          excludeFromSemantics: true,
          child: Text(
            name,
            style: theme.textTheme.titleSmall,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
          ),
        ),
      ],
    );
  }

  Widget _disclosure(BuildContext context) {
    final theme = Theme.of(context);
    final color = theme.colorScheme.onSurfaceVariant;
    final l10n = L10n.of(context);
    final encrypted =
        _operation?.targetEncrypted ??
        _plan?.check.targetEncrypted ??
        (widget.target.encrypted ? true : null);
    final (icon, description) = switch (encrypted) {
      true => (Icons.lock_outline, l10n.historyImportEncryptedDisclosure),
      false => (Icons.lock_open_outlined, l10n.historyImportDisclosure),
      null => (Icons.info_outline, l10n.historyImportEncryptionAfterCheck),
    };
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: 8,
      children: [
        Icon(icon, size: 16, color: color),
        Expanded(
          child: Text(
            description,
            style: theme.textTheme.bodySmall?.copyWith(color: color),
          ),
        ),
      ],
    );
  }

  Widget _progress(BuildContext context, _Activity activity) {
    final l10n = L10n.of(context);
    final label = switch (activity) {
      _Activity.status => l10n.historyImportCheckingStatus,
      _Activity.dates => l10n.historyImportLoadingDates,
      _Activity.check => l10n.historyImportChecking,
      _Activity.write => l10n.historyImportProgress(_done, _total),
      _Activity.memory => l10n.historyMemorySending,
    };
    return Semantics(
      identifier: 'history-import-progress',
      liveRegion: true,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 8,
        children: [
          LinearProgressIndicator(
            value:
                (activity == _Activity.write || activity == _Activity.memory) &&
                    _total > 0
                ? (_done / _total).clamp(0, 1)
                : null,
          ),
          Text(label),
        ],
      ),
    );
  }
}

String _errorText(L10n l10n, String code) => switch (code) {
  'LIZA_IMPORT_NOT_ALLOWED' ||
  'LIZA_IMPORT_REQUIRES_DEVELOPER' => l10n.historyImportErrorNotAllowed,
  'LIZA_IMPORT_REQUIRES_MEMBERSHIP' => l10n.historyImportErrorMembership,
  'LIZA_IMPORT_REQUIRES_ADMIN' ||
  'M_FORBIDDEN' => l10n.historyImportErrorUnavailable,
  'LIZA_IMPORT_UNSUPPORTED_ROOM' => l10n.historyImportErrorRoom,
  'LIZA_IMPORT_OUTSIDE_AUDIENCE' => l10n.historyImportErrorAudience,
  'LIZA_IMPORT_REMOTE_AUDIENCE' => l10n.historyImportErrorRemote,
  'LIZA_IMPORT_LIMIT' => l10n.historyImportErrorLimit,
  'LIZA_IMPORT_CHANGED' ||
  'content_changed' ||
  'source_media_changed' ||
  'source_event_unavailable' => l10n.historyImportErrorChanged,
  'LIZA_IMPORT_UNAVAILABLE' ||
  'M_UNRECOGNIZED' => l10n.historyImportErrorUnavailable,
  'invalid_range' => l10n.historyImportErrorDates,
  'missing_room_key' => l10n.historyImportErrorKey,
  'media_unavailable' => l10n.historyImportErrorFile,
  'target_encryption_unavailable' => l10n.historyImportErrorTargetEncryption,
  'import_device_required' => l10n.historyImportErrorImportDevice,
  _ => l10n.historyImportErrorGeneric,
};

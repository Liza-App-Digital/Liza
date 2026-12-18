import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import 'package:matrix/matrix.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat_details/chat_capsules_section.dart';
import 'package:liza/pages/history_import/history_import_options.dart';
import 'package:liza/utils/history_import.dart';
import 'package:liza/utils/matrix_sdk_extensions/matrix_locals.dart';
import 'package:liza/utils/update_policy.dart';

/// Привязка капсул не создаёт операцию переноса сообщений в Synapse.
class HistoryImportCapsules extends StatefulWidget {
  const HistoryImportCapsules({
    super.key,
    required this.source,
    required this.target,
    required this.range,
  });

  final Room source;
  final Room target;
  final HistoryImportRange range;

  @override
  State<HistoryImportCapsules> createState() => _HistoryImportCapsulesState();
}

enum _Stage {
  loading,
  review,
  confirm,
  linking,
  checking,
  failed,
  incomplete,
  conflict,
  unverified,
  done,
}

/// Для сверки важны и видимость встречи, и способ её привязки.
/// Снимок источника сохраняется до записи, когда основная папка ещё на месте.
class _Inventory {
  _Inventory(ChatCapsules room)
    : items = {for (final item in room.items) item.id},
      direct = {
        for (final item in room.items)
          if (!item.mirror) item.id,
      },
      folders = room.folders?.map((folder) => folder.id).toSet(),
      primary = room.folders?.where((folder) => folder.isPrimary).firstOrNull;

  final Set<String> items;
  final Set<String> direct;
  final Set<String>? folders;
  final ChatCapsuleFolder? primary;

  bool sameLinks(_Inventory other) =>
      setEquals(items, other.items) &&
      setEquals(direct, other.direct) &&
      setEquals(folders, other.folders);
}

class _HistoryImportCapsulesState extends State<HistoryImportCapsules> {
  var _stage = _Stage.loading;
  List<ChatCapsule> _items = const [];
  List<ChatCapsuleFolder> _folders = const [];
  final _selected = <String>{};
  final _selectedFolders = <String>{};
  final _newByFolder = <String, Set<String>>{};
  Set<String> _visible = const {};
  var _canManage = false;
  var _foldersUnavailable = false;
  var _confirmed = 0;
  var _reviewed = false;

  late _Inventory _source;
  late _Inventory _target;
  ChatCapsuleFolder? _transferred;
  var _movePrimary = false;
  var _changed = false;

  bool get _canMove =>
      !_foldersUnavailable &&
      _canManage &&
      _source.primary?.canLink == true &&
      _source.primary?.canMovePrimary == true;
  bool get _ask => _selectedFolders.isNotEmpty || _movePrimary;
  int get _total =>
      _selected.length + _selectedFolders.length + (_movePrimary ? 1 : 0);

  // Одна встреча может быть привязана напрямую и опубликована в нескольких папках.
  int get _newCount => {
    ..._selected.where((id) => !_visible.contains(id)),
    for (final id in _selectedFolders) ...?_newByFolder[id],
  }.length;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<(ChatCapsules, ChatCapsules)> _readChats() async {
    final [from, to] = await Future.wait([
      loadChatCapsules(
        widget.source,
        httpClient: widget.source.client.httpClient,
        importSide: CapsuleImportSide.source,
      ),
      loadChatCapsules(
        widget.target,
        httpClient: widget.target.client.httpClient,
        importSide: CapsuleImportSide.target,
      ),
    ]);
    if (from == null || to == null || !widget.range.isValid) {
      throw StateError('Cannot read chat capsules');
    }
    return (from, to);
  }

  Future<void> _load() async {
    setState(() => _stage = _Stage.loading);
    try {
      final (from, to) = await _readChats();
      if (!mounted) return;
      final seen = {
        for (final item in to.items)
          if (!item.mirror) item.id,
      };
      final items = [
        for (final item in from.items)
          if (!item.mirror &&
              widget.range.includes(item.startedAt) &&
              seen.add(item.id))
            item,
      ];
      final linked = {
        for (final folder in to.folders ?? const <ChatCapsuleFolder>[])
          folder.id,
      };
      final unavailable =
          from.folders == null ||
          to.folders == null ||
          to.canManageFolders == null;
      final folders = [
        if (!unavailable)
          for (final folder in from.folders!)
            if (linked.add(folder.id)) folder,
      ];
      setState(() {
        _source = _Inventory(from);
        _target = _Inventory(to);
        _movePrimary = false;
        _changed = false;
        if (_source.primary != null) _transferred = null;
        _items = items;
        _foldersUnavailable = unavailable;
        _canManage = to.canManageFolders == true;
        _folders = folders;
        _selectedFolders.retainAll([
          for (final folder in folders)
            if (_canManage && folder.canLink) folder.id,
        ]);
        _visible = {for (final item in to.items) item.id};
        _newByFolder.clear();
        for (final item in from.items) {
          if (_visible.contains(item.id)) continue;
          for (final id in item.publishedFolderIds) {
            (_newByFolder[id] ??= <String>{}).add(item.id);
          }
        }
        final ids = items.map((item) => item.id);
        // После частичного переноса не выбираем заново то, что человек исключил.
        if (_reviewed) {
          _selected.retainAll(ids);
        } else {
          _selected.addAll(ids);
        }
        _reviewed = true;
        _stage = _Stage.review;
      });
    } catch (_) {
      if (mounted) setState(() => _stage = _Stage.failed);
    }
  }

  Future<void> _link() async {
    if (_stage != (_ask ? _Stage.confirm : _Stage.review) ||
        _total == 0 ||
        UpdatePolicyController.readOnly) {
      return;
    }
    setState(() {
      _stage = _Stage.linking;
      _confirmed = 0;
    });
    try {
      for (final (ids, folders) in [
        (_selected, false),
        (_selectedFolders, true),
      ]) {
        for (
          var start = 0;
          start < ids.length;
          start += capsuleImportBatchSize
        ) {
          if (UpdatePolicyController.readOnly) throw StateError('read-only');
          final batch = ids.skip(start).take(capsuleImportBatchSize).toList();
          await linkChatCapsules(
            widget.source,
            widget.target,
            batch,
            folders: folders,
          );
          if (!mounted) return;
          setState(() => _confirmed += batch.length);
        }
      }
      if (_movePrimary) {
        if (!_canMove || UpdatePolicyController.readOnly) {
          throw StateError('read-only');
        }
        _transferred = _source.primary;
        await linkChatCapsules(
          widget.source,
          widget.target,
          [_source.primary!.id],
          movePrimary: true,
          expectedPrimaryId: _target.primary?.id,
        );
        if (!mounted) return;
      }
    } on PrimaryFolderConflict {
      if (mounted) setState(() => _stage = _Stage.conflict);
      return;
    } catch (_) {
      if (mounted) setState(() => _stage = _Stage.incomplete);
      return;
    }
    setState(() => _stage = _Stage.checking);
    try {
      final (from, to) = await _readChats();
      if (!mounted) return;
      final current = _Inventory(from);
      setState(() {
        _changed =
            !_source.sameLinks(current) ||
            current.primary?.id != (_movePrimary ? null : _source.primary?.id);
        _target = _Inventory(to);
        _stage = _Stage.done;
      });
    } catch (_) {
      if (mounted) setState(() => _stage = _Stage.unverified);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = L10n.of(context);
    final theme = Theme.of(context);
    final linking = _stage == _Stage.linking || _stage == _Stage.checking;
    final review = _stage == _Stage.review;
    final confirm = _stage == _Stage.confirm;
    final retry =
        _stage == _Stage.failed ||
        _stage == _Stage.incomplete ||
        _stage == _Stage.conflict ||
        _stage == _Stage.unverified;
    final hasOptions =
        review &&
        (_canMove ||
            _items.isNotEmpty ||
            _folders.any((f) => _canManage && f.canLink));
    final ask = review && _ask;
    final action = confirm
        ? (_movePrimary
              ? l10n.historyImportCapsulesMoveAction
              : l10n.historyImportCapsulesLink)
        : ask || (_total == 0 && (_folders.isNotEmpty || _canMove))
        ? l10n.next
        : l10n.historyImportCapsulesConfirm(_selected.length);
    return PopScope(
      canPop: !linking,
      child: Dialog(
        constraints: const BoxConstraints(maxWidth: 440),
        insetPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 16),
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 12,
            children: [
              Text(
                confirm
                    ? (_movePrimary
                          ? l10n.historyImportCapsulesMoveTitle
                          : l10n.historyImportCapsulesFoldersConfirm)
                    : l10n.historyImportCapsules,
                style: theme.textTheme.titleLarge,
              ),
              Flexible(
                child: ListView.builder(
                  key: ValueKey(_stage),
                  shrinkWrap: true,
                  itemCount: review
                      ? 1 +
                            _folders.length +
                            (_items.isEmpty ? 0 : 1 + _items.length)
                      : 1,
                  itemBuilder: (context, index) {
                    if (index == 0) return _header(context);
                    if (index <= _folders.length) {
                      return _folderTile(context, _folders[index - 1]);
                    }
                    final itemIndex = index - _folders.length - 2;
                    if (itemIndex < 0) return _directHeader(context);
                    return _tile(context, _items[itemIndex]);
                  },
                ),
              ),
              if (ask)
                Text(
                  l10n.historyImportCapsulesNewTotal(_newCount),
                  style: theme.textTheme.titleSmall,
                ),
              if (!linking)
                OverflowBar(
                  alignment: MainAxisAlignment.end,
                  overflowAlignment: OverflowBarAlignment.end,
                  spacing: 8,
                  children: [
                    TextButton(
                      onPressed: confirm
                          ? () => setState(() => _stage = _Stage.review)
                          : () => Navigator.pop(context),
                      child: Text(
                        confirm
                            ? l10n.back
                            : _stage == _Stage.done
                            ? l10n.close
                            : l10n.cancel,
                      ),
                    ),
                    if (_stage == _Stage.done)
                      OutlinedButton(
                        onPressed: _load,
                        child: Text(l10n.historyImportCapsulesRefresh),
                      )
                    else if (retry)
                      FilledButton(
                        onPressed: _load,
                        child: Text(l10n.historyImportCapsulesReload),
                      )
                    else if (confirm || (review && hasOptions))
                      FilledButton(
                        onPressed:
                            _total == 0 || UpdatePolicyController.readOnly
                            ? null
                            : ask
                            ? () => setState(() => _stage = _Stage.confirm)
                            : _link,
                        child: Text(action),
                      ),
                  ],
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _header(BuildContext context) {
    final l10n = L10n.of(context);
    final theme = Theme.of(context);
    final local = MatrixLocals(l10n);
    final source = widget.source.getLocalizedDisplayname(local);
    final target = widget.target.getLocalizedDisplayname(local);
    final linking = _stage == _Stage.linking;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 8,
      children: [
        if (source == target) ...[
          Text(
            '${l10n.historyImportSource} · $source',
            style: theme.textTheme.titleSmall,
          ),
          Text(widget.source.id, style: theme.textTheme.bodySmall),
          Text(
            '${l10n.historyImportTarget} · $target',
            style: theme.textTheme.titleSmall,
          ),
          Text(widget.target.id, style: theme.textTheme.bodySmall),
        ] else
          Text('$source → $target', style: theme.textTheme.titleSmall),
        if (_stage == _Stage.checking) ...[
          const LinearProgressIndicator(),
          Text(l10n.historyImportCapsulesChecking),
        ] else if (_stage == _Stage.loading || linking) ...[
          LinearProgressIndicator(value: linking ? _confirmed / _total : null),
          if (linking) Text(l10n.historyImportProgress(_confirmed, _total)),
        ] else if (_stage == _Stage.done) ...[
          if (_selectedFolders.isNotEmpty)
            Text(
              l10n.historyImportCapsulesFoldersDone(
                _selectedFolders.length,
                _selected.length,
              ),
            )
          else if (_selected.isNotEmpty)
            Text(l10n.historyImportCapsulesDone(_selected.length)),
          _report(context),
        ] else if (_stage == _Stage.confirm) ...[
          if (_selectedFolders.isNotEmpty) ...[
            Text(
              l10n.historyImportCapsulesFoldersSelection(
                _selectedFolders.length,
                _selected.length,
              ),
            ),
            Text(
              l10n.historyImportCapsulesNewTotal(_newCount),
              style: theme.textTheme.titleSmall,
            ),
            Text(l10n.historyImportCapsulesFoldersAccess),
          ] else if (_selected.isNotEmpty)
            Text(l10n.historyImportCapsulesConfirm(_selected.length)),
          if (_movePrimary) ...[
            Text(
              l10n.historyImportCapsulesMoveWarning(_source.primary!.name),
              style: theme.textTheme.titleSmall,
            ),
            if (_target.primary case final previous?)
              Text(l10n.historyImportCapsulesPrevious(previous.name)),
          ] else
            Text(l10n.historyImportCapsulesFoldersKeep),
          for (final folder in _folders)
            if (_selectedFolders.contains(folder.id)) Text('• ${folder.name}'),
        ] else if (_stage == _Stage.review) ...[
          if (_foldersUnavailable) ...[
            Text(l10n.historyImportCapsulesFoldersUnavailable),
            Align(
              alignment: AlignmentDirectional.centerStart,
              child: TextButton(
                onPressed: _load,
                child: Text(l10n.historyImportCapsulesReload),
              ),
            ),
          ],
          if (_folders.isNotEmpty) ...[
            Text(
              l10n.historyImportCapsulesFolders,
              style: theme.textTheme.titleMedium,
            ),
            Text(
              _canManage
                  ? l10n.historyImportCapsulesFoldersHint
                  : l10n.historyImportCapsulesFoldersNoRights,
            ),
          ] else if (_items.isEmpty && _source.primary == null) ...[
            Text(historyImportRangeLabel(context, widget.range)),
            Text(l10n.historyImportCapsulesEmpty),
          ],
          if (!_foldersUnavailable && _source.primary != null)
            _primaryOption(context, _source.primary!),
          if (!_foldersUnavailable &&
              (_items.isEmpty && _folders.isEmpty || _transferred != null))
            _report(context),
        ] else
          Text(switch (_stage) {
            _Stage.failed => l10n.historyImportCapsulesError,
            _Stage.conflict => l10n.historyImportCapsulesConflict,
            _Stage.unverified => l10n.historyImportCapsulesCheckFailed,
            _ => l10n.historyImportCapsulesIncomplete,
          }, style: TextStyle(color: theme.colorScheme.error)),
      ],
    );
  }

  Widget _primaryOption(BuildContext context, ChatCapsuleFolder primary) {
    final l10n = L10n.of(context);
    return CheckboxListTile(
      contentPadding: EdgeInsets.zero,
      title: Text(l10n.historyImportCapsulesMove(primary.name)),
      subtitle: Text(
        _canMove
            ? l10n.historyImportCapsulesMoveHint
            : l10n.historyImportCapsulesMoveDenied,
      ),
      value: _movePrimary,
      onChanged: !_canMove
          ? null
          : (checked) => setState(() {
              _movePrimary = checked == true;
              if (_movePrimary && !_target.folders!.contains(primary.id)) {
                _selectedFolders.add(primary.id);
              }
            }),
    );
  }

  Widget _report(BuildContext context) {
    final l10n = L10n.of(context);
    final theme = Theme.of(context);
    final folders = _source.folders;
    final linked = _target.folders;
    final known = folders != null && linked != null;
    final expected = _source.primary ?? _transferred;
    final actual = _target.primary;
    // После повторного открытия исходный чат уже может быть без основной папки.
    // В таком случае сверяем сами связи и показываем текущую основную папку цели.
    final samePrimary = expected?.id == actual?.id;
    final sameLinks = known && !_changed && _source.sameLinks(_target);
    final found = _source.items.intersection(_target.items).length;
    final direct = _source.direct.intersection(_target.direct).length;
    final extra = _target.items.difference(_source.items).length;
    final extraFolders = known ? linked.difference(folders).length : 0;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 6,
      children: [
        Text(
          !known
              ? l10n.historyImportCapsulesCheckFailed
              : _changed
              ? l10n.historyImportCapsulesChanged
              : sameLinks && samePrimary
              ? l10n.historyImportCapsulesEqual
              : sameLinks && expected == null
              ? l10n.historyImportCapsulesAvailable
              : l10n.historyImportCapsulesDifferent,
          style: theme.textTheme.titleSmall,
        ),
        Text(l10n.historyImportCapsulesCheckItems(found, _source.items.length)),
        if (!setEquals(_source.direct, _target.direct))
          Text(
            l10n.historyImportCapsulesCheckDirect(
              direct,
              _source.direct.length,
            ),
          ),
        if (known) ...[
          Text(
            l10n.historyImportCapsulesCheckFolders(
              folders.intersection(linked).length,
              folders.length,
            ),
          ),
          if (actual != null)
            Text(l10n.historyImportCapsulesPrimary(actual.name))
          else if (expected != null)
            Text(l10n.historyImportCapsulesNoPrimary),
          if (!samePrimary && expected != null)
            Text(l10n.historyImportCapsulesExpected(expected.name)),
          if (extra != 0 || extraFolders != 0)
            Text(l10n.historyImportCapsulesExtra(extra, extraFolders)),
        ],
        if (found < _source.items.length || direct < _source.direct.length)
          Text(l10n.historyImportCapsulesMissingHint),
      ],
    );
  }

  Widget _folderTile(BuildContext context, ChatCapsuleFolder folder) {
    final l10n = L10n.of(context);
    return CheckboxListTile(
      contentPadding: EdgeInsets.zero,
      title: Text(folder.name),
      subtitle: Text(
        [
          if (folder.isPrimary) l10n.historyImportCapsulesFolderPrimary,
          if (!folder.canLink)
            l10n.historyImportCapsulesFolderNoRights
          else
            l10n.historyImportCapsulesFolderCount(
              _newByFolder[folder.id]?.length ?? 0,
            ),
        ].join('\n'),
      ),
      value: _selectedFolders.contains(folder.id),
      onChanged: !_canManage || !folder.canLink
          ? null
          : (checked) => setState(() {
              if (checked == true) {
                _selectedFolders.add(folder.id);
              } else {
                _selectedFolders.remove(folder.id);
                if (folder.isPrimary) _movePrimary = false;
              }
            }),
    );
  }

  Widget _directHeader(BuildContext context) {
    final l10n = L10n.of(context);
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 8,
      children: [
        if (_folders.isNotEmpty)
          Text(
            l10n.historyImportCapsulesDirectTitle,
            style: theme.textTheme.titleMedium,
          ),
        Text(historyImportRangeLabel(context, widget.range)),
        Text(l10n.historyImportCapsulesDescription),
        Text(
          l10n.historyImportCapsulesFilter,
          style: theme.textTheme.bodySmall,
        ),
        if (_items.length > 1)
          CheckboxListTile(
            contentPadding: EdgeInsets.zero,
            title: Text(
              _folders.isEmpty
                  ? l10n.historyImportCapsulesSelect
                  : l10n.historyImportCapsulesSelectDirect,
            ),
            value: _selected.length == _items.length,
            onChanged: (all) => setState(() {
              _selected.clear();
              if (all == true) _selected.addAll(_items.map((item) => item.id));
            }),
          ),
      ],
    );
  }

  Widget _tile(BuildContext context, ChatCapsule item) {
    final local = item.startedAt?.toLocal();
    final dates = MaterialLocalizations.of(context);
    return CheckboxListTile(
      contentPadding: EdgeInsets.zero,
      title: Text(item.title),
      subtitle: local == null
          ? null
          : Text(
              '${dates.formatCompactDate(local)} · ${TimeOfDay.fromDateTime(local).format(context)}',
            ),
      value: _selected.contains(item.id),
      onChanged: (checked) => setState(() {
        if (checked == true) {
          _selected.add(item.id);
        } else {
          _selected.remove(item.id);
        }
      }),
    );
  }
}

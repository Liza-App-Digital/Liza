import 'package:flutter/material.dart';

import 'package:matrix/matrix.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/utils/matrix_sdk_extensions/matrix_locals.dart';

class HistoryImportSourcePicker extends StatelessWidget {
  const HistoryImportSourcePicker({
    super.key,
    required this.sources,
    required this.source,
    required this.enabled,
    required this.onSelected,
  });

  final List<Room> sources;
  final Room? source;
  final bool enabled;
  final ValueChanged<Room> onSelected;

  Future<void> _pickSource(BuildContext context) async {
    final locals = MatrixLocals(L10n.of(context));
    final entries = [
      for (final room in sources)
        (room: room, name: room.getLocalizedDisplayname(locals)),
    ]..sort((a, b) => a.name.compareTo(b.name));
    final picked = await showDialog<Room>(
      context: context,
      builder: (context) => _SourceDialog(entries: entries, selected: source),
    );
    if (context.mounted && picked != null) onSelected(picked);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final l10n = L10n.of(context);
    final selected = source?.getLocalizedDisplayname(MatrixLocals(l10n));

    return Semantics(
      identifier: 'history-import-source',
      button: true,
      enabled: enabled,
      child: InkWell(
        borderRadius: BorderRadius.circular(8),
        onTap: enabled ? () => _pickSource(context) : null,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 44),
          child: Align(
            alignment: AlignmentDirectional.centerStart,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: 2,
              children: [
                Row(
                  spacing: 4,
                  children: [
                    Expanded(
                      child: Text(
                        l10n.historyImportSource,
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ),
                    Icon(
                      Icons.keyboard_arrow_down_rounded,
                      size: 16,
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ],
                ),
                Text(
                  selected ?? l10n.historyImportChooseSource,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.titleSmall?.copyWith(
                    color: selected == null ? theme.colorScheme.primary : null,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

typedef _SourceEntry = ({Room room, String name});

class _SourceDialog extends StatefulWidget {
  const _SourceDialog({required this.entries, required this.selected});

  final List<_SourceEntry> entries;
  final Room? selected;

  @override
  State<_SourceDialog> createState() => _SourceDialogState();
}

class _SourceDialogState extends State<_SourceDialog> {
  final _scrollController = ScrollController();
  String _query = '';

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = L10n.of(context);
    final theme = Theme.of(context);
    final results = _query.isEmpty
        ? widget.entries
        : widget.entries
              .where((entry) => entry.name.toLowerCase().contains(_query))
              .toList();

    return Dialog(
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
              padding: const EdgeInsetsDirectional.fromSTEB(20, 6, 8, 2),
              child: Row(
                children: [
                  Expanded(
                    child: Semantics(
                      header: true,
                      child: Text(
                        l10n.historyImportSource,
                        style: theme.textTheme.titleLarge,
                      ),
                    ),
                  ),
                  IconButton(
                    tooltip: l10n.close,
                    onPressed: () => Navigator.of(context).pop(),
                    icon: const Icon(Icons.close),
                  ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
              child: TextField(
                decoration: InputDecoration(
                  isDense: true,
                  border: const OutlineInputBorder(),
                  prefixIcon: const Icon(Icons.search),
                  labelText: l10n.search,
                ),
                onChanged: (value) {
                  if (_scrollController.hasClients) _scrollController.jumpTo(0);
                  setState(() => _query = value.trim().toLowerCase());
                },
              ),
            ),
            Flexible(
              child: results.isEmpty
                  ? Padding(
                      padding: const EdgeInsets.fromLTRB(20, 12, 20, 20),
                      child: Text(l10n.nothingFound),
                    )
                  : ScrollConfiguration(
                      behavior: ScrollConfiguration.of(
                        context,
                      ).copyWith(scrollbars: false),
                      child: Scrollbar(
                        controller: _scrollController,
                        thumbVisibility: true,
                        child: ListView.builder(
                          controller: _scrollController,
                          primary: false,
                          shrinkWrap: true,
                          padding: const EdgeInsets.only(bottom: 8),
                          itemCount: results.length,
                          itemBuilder: (context, index) {
                            final entry = results[index];
                            return ListTile(
                              selected: entry.room.id == widget.selected?.id,
                              contentPadding: const EdgeInsets.symmetric(
                                horizontal: 20,
                              ),
                              title: Text(
                                entry.name,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                              ),
                              onTap: () =>
                                  Navigator.of(context).pop(entry.room),
                            );
                          },
                        ),
                      ),
                    ),
            ),
          ],
        ),
      ),
    );
  }
}

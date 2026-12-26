part of 'history_import.dart';

/// Снимок выбора. Новые операции, появившиеся после подтверждения, не включаем.
typedef HistoryMemoryIndex = ({List<String> operations, int excluded});

typedef HistoryMemoryResult = ({int added, int existing, int skipped});

extension HistoryImportMemory on HistoryImportService {
  Future<HistoryMemoryIndex> memoryIndex(Room target) => _safe(() async {
    final json = await _client.request(
      RequestType.GET,
      '${_roomPath(target.id)}/memory',
    );
    return (
      operations: _stringList(json, 'operations').toSet().toList(),
      excluded: _field<int>(json, 'excluded'),
    );
  });

  /// Читаем уже записанную копию. Исходный чат и его сеансы больше не нужны.
  Future<HistoryMemoryResult> shareWithMemory(
    Room target, {
    required List<String> operations,
    required bool confirmed,
    void Function(int done, int total)? onProgress,
  }) => _safe(() async {
    if (!confirmed ||
        operations.isEmpty ||
        target.encrypted ||
        !identical(target.client, _client)) {
      throw const HistoryImportException('LIZA_IMPORT_NOT_ALLOWED');
    }
    final backup = _SourceKeyBackup(_client, target.id, _keyResponseMaxTimeout);
    final indexes = <(String, String), String>{};
    var added = 0;
    var existing = 0;
    var skipped = 0;
    final unique = operations.toSet();
    var done = 0;
    for (final id in unique) {
      final path = '${_roomPath(target.id)}/memory/${Uri.encodeComponent(id)}';
      final rows = <String, _Json>{};
      final seen = <String>{};
      final edits = <String, _Json?>{};
      var start = 0;
      int? total;
      do {
        final page = await _client.request(
          RequestType.GET,
          path,
          query: {'from': start.toString()},
        );
        total ??= _field<int>(page, 'total');
        final next = page['next'];
        final events = _field<List<Object?>>(page, 'events');
        final end = min(start + _pageSize, total);
        if (total < 1 ||
            total > historyImportEventLimit ||
            total != page['total'] ||
            events.length > end - start ||
            next != (end < total ? end : null)) {
          throw const HistoryImportException('invalid_response');
        }
        skipped += end - start - events.length;
        for (final value in events) {
          final raw = MatrixEvent.fromJson(_object(value));
          if (!_isEventId(raw.eventId) ||
              !seen.add(raw.eventId) ||
              (raw.roomId != null && raw.roomId != target.id)) {
            throw const HistoryImportException('invalid_response');
          }
          final rel = raw.content['m.relates_to'];
          final editedId = rel is _Json && rel['rel_type'] == 'm.replace'
              ? _field<String>(rel, 'event_id')
              : null;
          // При нечитаемой последней правке не выдаём старую редакцию за актуальную.
          if (editedId != null) edits[editedId] = null;
          if (raw.content.isEmpty ||
              raw.unsigned?['redacted_because'] != null) {
            skipped++;
            continue;
          }
          final _ClearEvent clear;
          try {
            clear = await _decrypt(target.id, raw, indexes, backup);
          } on HistoryImportException catch (error) {
            if (error.code != 'missing_room_key') rethrow;
            skipped++;
            continue;
          }
          if (clear.type == EventTypes.Reaction) continue;
          final body = editedId == null
              ? clear.content
              : clear.content['m.new_content'];
          final text = body is _Json ? body['body'] : null;
          if (body is! _Json ||
              text is! String ||
              text.trim().isEmpty ||
              text.contains('\u0000') ||
              (clear.type != EventTypes.Message &&
                  clear.type != EventTypes.Sticker)) {
            skipped++;
            continue;
          }
          final kind = clear.type == EventTypes.Sticker
              ? 'sticker'
              : switch (body['msgtype']) {
                  'm.image' => 'photo',
                  'm.video' => 'video',
                  'm.audio' =>
                    body.containsKey('org.matrix.msc3245.voice') ||
                            isLegacyImportedVoiceRoom(target.id)
                        ? 'voice'
                        : 'audio',
                  'm.file' => 'document',
                  'm.location' => 'location',
                  _ => 'text',
                };
          // Белый список. Не передаём сырой content, file, url, ключи и форматированный HTML.
          final row = <String, Object?>{
            'event_id': editedId ?? raw.eventId,
            if (editedId != null) 'edit_id': raw.eventId,
            'text': text,
            'kind': kind,
          };
          if (editedId != null) {
            edits[editedId] = row;
          } else {
            rows[raw.eventId] = row;
          }
        }
        start = end;
        onProgress?.call(
          done * 100 + (start * 50 ~/ total),
          unique.length * 100,
        );
      } while (start < total);

      for (final edit in edits.entries) {
        if (!rows.containsKey(edit.key)) continue;
        final row = edit.value;
        if (row == null) {
          rows.remove(edit.key);
        } else {
          rows[edit.key] = row;
        }
      }
      var sent = 0;
      var batch = <_Json>[];
      var bytes = 0;
      Future<void> send() async {
        if (batch.isEmpty) return;
        final response = await _client.request(
          RequestType.POST,
          path,
          data: {'confirmed': true, 'messages': batch},
        );
        final count = _field<int>(response, 'added');
        final known = _field<int>(response, 'existing');
        if (count < 0 || known < 0 || count + known != batch.length) {
          throw const HistoryImportException('invalid_response');
        }
        added += count;
        existing += known;
        sent += batch.length;
        onProgress?.call(
          done * 100 + 50 + (sent * 50 ~/ rows.length),
          unique.length * 100,
        );
        batch = [];
        bytes = 0;
      }

      for (final row in rows.values) {
        final size = utf8.encode(jsonEncode(row)).length;
        if (batch.length == 30 || bytes + size > 240000) await send();
        batch.add(row);
        bytes += size;
      }
      await send();
      done++;
      onProgress?.call(done * 100, unique.length * 100);
    }
    return (added: added, existing: existing, skipped: skipped);
  });
}

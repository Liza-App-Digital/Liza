import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:matrix/encryption.dart';
import 'package:matrix/encryption/utils/session_key.dart';
import 'package:matrix/matrix.dart';

import 'package:liza/utils/history_import_encryption.dart';
import 'package:liza/utils/matrix_sdk_extensions/event_extension.dart'
    show downloadWithRangeResume;
import 'package:liza/utils/matrix_sdk_extensions/history_import_event.dart';
import 'package:liza/utils/secure_storage.dart';

part 'history_import_memory.dart';

typedef _Json = Map<String, Object?>;

const historyImportEventLimit = 5000;
const _pageSize = 100;
const _candidateLimit = historyImportEventLimit * 4;
const _prefix = '/client/unstable/ru.liza.history_import/v1';
const _parallelKeyRequests = 8;
const _keyResponseTimeout = Duration(seconds: 8);
const _maxPreflightDecryptPasses = 5;

const _attachmentTypes = {'m.image', 'm.video', 'm.file', 'm.audio'};
const _messageTypes = {
  'm.text',
  'm.notice',
  'm.emote',
  'm.location',
  ..._attachmentTypes,
};
const _relatedTypes = {'m.replace', 'm.annotation', 'm.thread'};
const _restrictedVisibility = {'invited', 'joined'};
const _chatMessageEventTypes = {
  EventTypes.Message,
  EventTypes.Encrypted,
  EventTypes.Sticker,
};
final _chatMessageFilter = jsonEncode({
  'types': _chatMessageEventTypes.toList(),
});

const _importErrorCodes = {
  'LIZA_IMPORT_CHANGED',
  'LIZA_IMPORT_LIMIT',
  'LIZA_IMPORT_NOT_ALLOWED',
  'LIZA_IMPORT_OUTSIDE_AUDIENCE',
  'LIZA_IMPORT_REMOTE_AUDIENCE',
  'LIZA_IMPORT_REQUIRES_ADMIN',
  'LIZA_IMPORT_REQUIRES_DEVELOPER',
  'LIZA_IMPORT_REQUIRES_MEMBERSHIP',
  'LIZA_IMPORT_UNAVAILABLE',
  'LIZA_IMPORT_UNSUPPORTED_ROOM',
};
final _sha256Hex = RegExp(r'^[0-9a-f]{64}$');
final _mimePattern = RegExp(
  r'^[a-z0-9!#$&^_.+-]{1,63}/[a-z0-9!#$&^_.+-]{1,63}$',
);

enum HistoryImportMode { timeline, archive }

typedef HistoryImportMenu = ({bool canImport, bool hasImportedHistory});

class HistoryImportException implements Exception {
  final String code;

  const HistoryImportException(this.code);

  @override
  String toString() => 'HistoryImportException($code)';
}

class HistoryImportRange {
  final DateTime? startDate;
  final DateTime? endDate;
  // Номер минуты в локальных сутках. По умолчанию включаем весь день.
  final int startMinute;
  final int endMinute;

  const HistoryImportRange({
    this.startDate,
    this.endDate,
    this.startMinute = 0,
    this.endMinute = 1439,
  });

  bool get hasDates => startDate != null || endDate != null;
  bool get hasTimes => startMinute != 0 || endMinute != 1439;

  int? get startTimestamp {
    final date = startDate?.toLocal();
    return date == null
        ? null
        : DateTime(
            date.year,
            date.month,
            date.day,
            0,
            startMinute,
          ).millisecondsSinceEpoch;
  }

  int? get endTimestamp {
    final date = endDate?.toLocal();
    // Локальную границу строим по календарю, в сутках бывает не 24 часа.
    return date == null
        ? null
        : DateTime(
                date.year,
                date.month,
                date.day,
                0,
                endMinute + 1,
              ).millisecondsSinceEpoch -
              1;
  }

  bool get isValid {
    if (startMinute < 0 ||
        startMinute >= 1440 ||
        endMinute < 0 ||
        endMinute >= 1440) {
      return false;
    }
    final start = startTimestamp;
    final end = endTimestamp;
    return start == null || end == null || start <= end;
  }

  bool includes(DateTime? time) {
    if (!hasDates) return true;
    if (time == null) return false;
    final ts = time.millisecondsSinceEpoch;
    final start = startTimestamp;
    final end = endTimestamp;
    return (start == null || ts >= start) && (end == null || ts <= end);
  }
}

class HistoryImportAudienceMember {
  final String userId;
  final String displayName;

  const HistoryImportAudienceMember({
    required this.userId,
    required this.displayName,
  });

  factory HistoryImportAudienceMember._fromJson(_Json json) {
    final id = _field<String>(json, 'user_id');
    final name = json['display_name'];
    return HistoryImportAudienceMember(
      userId: id,
      displayName: name is String && name.isNotEmpty ? name : id,
    );
  }
}

class HistoryImportCheck {
  final String _sourceRoomId;
  final String _targetRoomId;
  final String sourceName;
  final String targetName;
  final HistoryImportMode mode;
  final bool targetEncrypted;
  final bool _federatedCopy;
  final List<HistoryImportAudienceMember> audience;
  final Set<String> preserveAuthors;
  final Set<String> sourceMembers;
  final int maxUploadSize;

  HistoryImportCheck._fromJson(
    this._sourceRoomId,
    this._targetRoomId,
    _Json json,
  ) : sourceName = _field<String>(json, 'source_name'),
      targetName = _field<String>(json, 'target_name'),
      mode = _mode(json),
      targetEncrypted = json['target_encrypted'] == true,
      _federatedCopy = json['federated_copy'] == true,
      audience = List.unmodifiable(
        _field<List<Object?>>(json, 'audience').map(
          (member) => HistoryImportAudienceMember._fromJson(_object(member)),
        ),
      ),
      preserveAuthors = Set.unmodifiable(_stringList(json, 'preserve_authors')),
      sourceMembers = Set.unmodifiable(_stringList(json, 'source_members')),
      maxUploadSize = _field<int>(json, 'max_upload_size') {
    if (maxUploadSize <= 0 || (_federatedCopy && !targetEncrypted)) {
      throw const HistoryImportException('invalid_response');
    }
  }
}

class HistoryImportPlan {
  final Client _client;
  final HistoryImportCheck check;
  final HistoryImportRange range;
  final bool includeAbsent;
  final int? _start;
  final int? _end;
  final String _operationId;
  final List<int>? _mediaSecret;
  final List<_ImportItem> _items;
  final int pages;
  final DateTime? oldestVisible;
  final DateTime? newestVisible;
  final bool mayBePartial;
  final bool truncated;
  final int preserved;
  final int absent;
  final int former;
  final int federated;
  final int unsupported;
  final int redacted;
  final int relationSkipped;
  final int fallbackReplies;
  final int missingFiles;
  final bool _hasDecryptionFailure;
  final List<String> missingKeyEventIds;
  final List<String> missingFileEventIds;

  HistoryImportPlan._({
    required Client client,
    required this.check,
    required this.range,
    required this.includeAbsent,
    required int? start,
    required int? end,
    required List<_ImportItem> items,
    required List<int>? mediaSecret,
    required this.pages,
    required this.oldestVisible,
    required this.newestVisible,
    required this.mayBePartial,
    required this.truncated,
    required this.preserved,
    required this.absent,
    required this.former,
    required this.federated,
    required this.unsupported,
    required this.redacted,
    required this.relationSkipped,
    required this.fallbackReplies,
    required this.missingFiles,
    required bool hasDecryptionFailure,
    required List<String> missingKeyEventIds,
    required List<String> missingFileEventIds,
  }) : _client = client,
       _start = start,
       _end = end,
       _operationId = _newOperationId(),
       _mediaSecret = mediaSecret,
       _items = List.unmodifiable(items),
       _hasDecryptionFailure = hasDecryptionFailure,
       missingKeyEventIds = List.unmodifiable(missingKeyEventIds),
       missingFileEventIds = List.unmodifiable(missingFileEventIds);

  int get total => _items.length;
  int get service => total - preserved;
  int get missingKeys => missingKeyEventIds.length;
  int get missingFileEvents => missingFileEventIds.length;

  bool get _canImportItems => total > 0 && !truncated;
  bool get canStart =>
      _canImportItems && missingKeys == 0 && missingFiles == 0;
  bool get canSkipMissingKeys =>
      _canImportItems &&
      missingFiles == 0 &&
      missingKeys > 0 &&
      !_hasDecryptionFailure;
  bool get canSkipUnavailable =>
      _canImportItems && (missingKeys > 0 || missingFiles > 0);
}

class HistoryImportOperation {
  final Client _client;
  final String id;
  final String sourceRoomId;
  final String targetRoomId;
  final String sourceName;
  final String targetName;
  final HistoryImportMode mode;
  final bool targetEncrypted;
  final bool _federatedCopy;
  final int nextIndex;
  final bool completed;
  final String? markerEventId;
  final String? firstEventId;
  final List<_ImportItem> _items;
  final Set<String> _audience;
  final List<String> _copiedEventIds;
  final Map<String, String> _authorNames;

  HistoryImportOperation._fromJson(this._client, _Json json)
    : id = _field<String>(json, 'operation_id'),
      sourceRoomId = _field<String>(json, 'source_room_id'),
      targetRoomId = _field<String>(json, 'target_room_id'),
      sourceName = _field<String>(json, 'source_name'),
      targetName = _field<String>(json, 'target_name'),
      mode = _mode(json),
      targetEncrypted = json['target_encrypted'] == true,
      _federatedCopy = json['federated_copy'] == true,
      nextIndex = _field<int>(json, 'next_index'),
      completed = _field<bool>(json, 'completed'),
      markerEventId = json['marker_event_id'] as String?,
      firstEventId = json['first_event_id'] as String?,
      _audience = json.containsKey('audience')
          ? Set.unmodifiable(_stringList(json, 'audience'))
          : const {},
      _copiedEventIds = json.containsKey('copied_event_ids')
          ? List.unmodifiable(_stringList(json, 'copied_event_ids'))
          : const [],
      _authorNames = json.containsKey('author_names')
          ? _field<_Json>(json, 'author_names').cast<String, String>()
          : const {},
      _items = List.unmodifiable(
        _field<List<Object?>>(
          json,
          'items',
        ).map((item) => _ImportItem.fromJson(_object(item))),
      ) {
    if (total == 0 ||
        total > historyImportEventLimit ||
        nextIndex < 0 ||
        nextIndex > total ||
        (completed && nextIndex != total) ||
        (_federatedCopy && !targetEncrypted) ||
        (targetEncrypted &&
            !completed &&
            (_copiedEventIds.length != nextIndex || _audience.isEmpty))) {
      throw const HistoryImportException('invalid_response');
    }
  }

  int get total => _items.length;
}

class HistoryImportService {
  final Client _client;
  final Duration _keyDispatchIdleTimeout;
  final Duration _keyResponseIdleTimeout;
  final Duration _keyResponseMaxTimeout;
  final Duration _sourceMediaIdleTimeout;

  HistoryImportService(
    this._client, {
    Duration keyDispatchIdleTimeout = const Duration(seconds: 12),
    Duration keyResponseIdleTimeout = _keyResponseTimeout,
    Duration keyResponseMaxTimeout = const Duration(seconds: 120),
    Duration sourceMediaIdleTimeout = const Duration(seconds: 30),
  }) : _keyDispatchIdleTimeout = keyDispatchIdleTimeout,
       _keyResponseIdleTimeout = keyResponseIdleTimeout,
       _keyResponseMaxTimeout = keyResponseMaxTimeout,
       _sourceMediaIdleTimeout = sourceMediaIdleTimeout;

  Future<HistoryImportMenu> getMenu(Room target) => _safe(() async {
    final json = await _client.request(
      RequestType.GET,
      '${_roomPath(target.id)}/menu',
    );
    return (
      canImport: json['can_import'] == true,
      hasImportedHistory: json['has_imported_history'] == true,
    );
  });

  Future<HistoryImportCheck> check({
    required Room source,
    required Room target,
  }) => _safe(() async {
    final json = await _client.request(
      RequestType.POST,
      '${_roomPath(target.id)}/check',
      data: {'source_room_id': source.id},
    );
    return HistoryImportCheck._fromJson(source.id, target.id, json);
  });

  Future<HistoryImportOperation?> getOperation(
    Room target, {
    bool includeCompleted = true,
  }) => _safe(() async {
    final json = await _client.request(
      RequestType.GET,
      _operationPath(target.id),
      query: includeCompleted ? {'include_completed': 'true'} : null,
    );
    if (!json.containsKey('operation')) {
      throw const HistoryImportException('invalid_response');
    }
    if (json['operation'] == null) return null;
    final operation = _operation(json, target.id);
    if (operation.completed &&
        operation.targetEncrypted &&
        operation._items.any((item) => item.media.isNotEmpty)) {
      await _forgetMediaSecret(operation.id);
    }
    return operation;
  });

  Future<HistoryImportRange> getAvailableRange(Room source) => _safe(() async {
    if (!identical(source.client, _client)) {
      throw const HistoryImportException('not_ready');
    }
    final [first, last] = await Future.wait([
      _findBoundaryDate(source, Direction.f),
      _findBoundaryDate(source, Direction.b),
    ]);
    if (first == null || last == null) {
      return const HistoryImportRange();
    }
    return first.isAfter(last)
        ? HistoryImportRange(startDate: last, endDate: first)
        : HistoryImportRange(startDate: first, endDate: last);
  });

  Future<DateTime?> _findBoundaryDate(Room source, Direction direction) async {
    await for (final page in _historyPages(
      source,
      direction: direction,
      filter: _chatMessageFilter,
    )) {
      for (final event in page) {
        if (_isChatMessage(event)) {
          final local = event.originServerTs.toLocal();
          return DateTime(local.year, local.month, local.day);
        }
      }
    }
    return null;
  }

  Future<HistoryImportPlan> preflight({
    required Room source,
    required Room target,
    required HistoryImportCheck check,
    required HistoryImportRange range,
    required bool includeAbsent,
  }) => _safe(() async {
    if (!identical(source.client, _client) ||
        !identical(target.client, _client) ||
        source.id != check._sourceRoomId ||
        target.id != check._targetRoomId) {
      throw const HistoryImportException('not_ready');
    }
    final start = range.startTimestamp;
    final end = range.endTimestamp;
    if (!range.isValid) {
      throw const HistoryImportException('invalid_range');
    }
    if (check.targetEncrypted) {
      _encryptedTarget(target.id, allowPlainRoom: check._federatedCopy);
    }

    final history = await _history(source, start, end);
    Logs().i('[HistoryImport] История прочитана. Проверяем ключи');
    final replayIndexes = <(String, String), String>{};
    final backupRequests = _SourceKeyBackup(
      _client,
      source.id,
      _keyResponseMaxTimeout,
    );
    await _requestHistoryKeys(
      source,
      history.events.reversed,
      replayIndexes,
      backupRequests,
    );
    Logs().i('[HistoryImport] Проверяем сообщения и вложения');
    final mediaSecret = check.targetEncrypted ? _randomBytes(32) : null;
    final audienceIds = check.audience.map((member) => member.userId).toSet();
    final localDomain = _client.userID?.domain;
    final manager = _client.encryption?.keyManager;
    final checkedMedia = <(String, String), _ImportMedia?>{};
    final arrivedSessions = <String>{};
    final lateKeySub = source.onSessionKeyReceived.stream.listen(
      arrivedSessions.add,
    );

    late List<_ImportItem> items;
    late List<String> missingKeyIds;
    late bool hasDecryptionFailure;
    late List<String> missingFileIds;
    var truncated = history.truncated;
    var missingFiles = 0;
    var preserved = 0;
    var absent = 0;
    var former = 0;
    var federated = 0;
    var unsupported = 0;
    var redacted = 0;
    var relationSkipped = 0;
    var fallbackReplies = 0;

    try {
      for (var pass = 0; pass < _maxPreflightDecryptPasses; pass++) {
        arrivedSessions.clear();
        final passReplayIndexes = Map<(String, String), String>.of(
          replayIndexes,
        );
        final authorsByEvent = <String, String>{};
        final serviceAnnotations = <(String, String)>{};
        final missingKeySessions = <String, SessionKey?>{};
        items = <_ImportItem>[];
        missingKeyIds = <String>[];
        hasDecryptionFailure = false;
        missingFileIds = <String>[];
        truncated = history.truncated;
        missingFiles = 0;
        preserved = 0;
        absent = 0;
        former = 0;
        federated = 0;
        unsupported = 0;
        redacted = 0;
        relationSkipped = 0;
        fallbackReplies = 0;

        for (final raw in history.events.reversed) {
          if (_isRedacted(raw)) {
            redacted++;
            continue;
          }
          final authorAbsent = !audienceIds.contains(raw.senderId);
          if (authorAbsent) absent++;
          if (!check.sourceMembers.contains(raw.senderId)) former++;
          if (localDomain != null && raw.senderId.domain != localDomain) {
            federated++;
          }

          final _ClearEvent event;
          try {
            event = await _decrypt(
              source.id,
              raw,
              passReplayIndexes,
              backupRequests,
            );
          } on HistoryImportException catch (error) {
            // Ошибки проверки комнаты, целостности и повторов отличаем от отсутствия ключа.
            if (error is! _MissingSourceKey) hasDecryptionFailure = true;
            missingKeyIds.add(raw.eventId);
            final sessionId = raw.content['session_id'];
            if (raw.type == EventTypes.Encrypted &&
                sessionId is String &&
                sessionId.isNotEmpty) {
              missingKeySessions.putIfAbsent(
                sessionId,
                () => manager?.getInboundGroupSession(source.id, sessionId),
              );
            }
            continue;
          }
          final relations = _relations(event);
          if (relations == null) {
            unsupported++;
            continue;
          }

          final assets = <String, _ImportMedia>{};
          var fileMissing = false;
          for (final slot in _mediaSlots(event)) {
            final cacheKey = (raw.eventId, slot.field);
            if (checkedMedia.containsKey(cacheKey)) {
              final cached = checkedMedia[cacheKey];
              if (cached == null) {
                missingFiles++;
                fileMissing = true;
              } else {
                assets[slot.field] = cached;
              }
              continue;
            }
            try {
              final file = await _readMedia(slot, check.maxUploadSize);
              final encrypted = mediaSecret == null
                  ? null
                  : HistoryImportEncryptedFile.encrypt(file.bytes, mediaSecret);
              final media = _ImportMedia(
                (encrypted?.digest ?? sha256.convert(file.bytes)).toString(),
                file.bytes.length,
                encrypted == null ? file.mimeType : 'application/octet-stream',
              );
              checkedMedia[cacheKey] = media;
              assets[slot.field] = media;
            } on HistoryImportException {
              checkedMedia[cacheKey] = null;
              missingFiles++;
              fileMissing = true;
            }
          }
          if (fileMissing) missingFileIds.add(raw.eventId);
          if (fileMissing || (authorAbsent && !includeAbsent)) continue;

          final missingParent = relations.targets.any(
            (id) => !authorsByEvent.containsKey(id),
          );
          final editTarget = relations.editTarget;
          if ((missingParent && !relations.textFallback) ||
              (editTarget != null &&
                  authorsByEvent[editTarget] != raw.senderId)) {
            relationSkipped++;
            continue;
          }
          final preserveAuthor =
              !authorAbsent && check.preserveAuthors.contains(raw.senderId);
          final annotation = relations.annotation;
          // Реакции от разных авторов могут попасть в один служебный аккаунт.
          if (!preserveAuthor &&
              annotation != null &&
              !serviceAnnotations.add(annotation)) {
            relationSkipped++;
            continue;
          }
          if (items.length == historyImportEventLimit) {
            truncated = true;
            break;
          }
          if (missingParent) fallbackReplies++;
          if (preserveAuthor) preserved++;
          authorsByEvent[raw.eventId] = raw.senderId;
          items.add(
            _ImportItem(
              raw.eventId,
              event.type,
              missingParent ? {} : assets,
              missingParent,
            ),
          );
        }

        // Пока проверялись вложения, по /sync могли прийти ключи для уже пройденных событий.
        final hasLateKey = missingKeySessions.entries.any(
          (entry) =>
              arrivedSessions.contains(entry.key) ||
              !identical(
                entry.value,
                manager?.getInboundGroupSession(source.id, entry.key),
              ),
        );
        if (!hasLateKey) break;
        Logs().i(
          '[HistoryImport] Получены поздние ключи, перепроверяем события',
        );
      }
    } finally {
      await lateKeySub.cancel();
    }

    Logs().i('[HistoryImport] Предварительная проверка завершена');
    return HistoryImportPlan._(
      client: _client,
      check: check,
      range: range,
      includeAbsent: includeAbsent,
      start: start,
      end: end,
      items: items,
      mediaSecret: mediaSecret,
      pages: history.pages,
      oldestVisible: history.oldest,
      newestVisible: history.newest,
      mayBePartial: history.mayBePartial,
      truncated: truncated,
      preserved: preserved,
      absent: absent,
      former: former,
      federated: federated,
      unsupported: unsupported,
      redacted: redacted,
      relationSkipped: relationSkipped,
      fallbackReplies: fallbackReplies,
      missingFiles: missingFiles,
      hasDecryptionFailure: hasDecryptionFailure,
      missingKeyEventIds: missingKeyIds,
      missingFileEventIds: missingFileIds,
    );
  });

  Future<HistoryImportOperation> execute(
    HistoryImportPlan plan, {
    bool skipMissingKeys = false,
    bool skipUnavailable = false,
    void Function(int done, int total)? onProgress,
  }) => _safe(() async {
    final ready = skipUnavailable
        ? plan.canSkipUnavailable
        : skipMissingKeys
        ? plan.canSkipMissingKeys
        : plan.canStart;
    if (!identical(plan._client, _client) || !ready) {
      throw const HistoryImportException('not_ready');
    }
    final check = plan.check;
    final secret = plan._mediaSecret;
    if (secret != null && plan._items.any((item) => item.media.isNotEmpty)) {
      await flutterSecureStorage.write(
        key: _mediaSecretKey(plan._operationId),
        value: base64Url.encode(secret),
      );
    }
    final json = await _client.request(
      RequestType.POST,
      _operationPath(check._targetRoomId),
      data: {
        'operation_id': plan._operationId,
        'source_room_id': check._sourceRoomId,
        'start_ts': plan._start,
        'end_ts': plan._end,
        'include_absent': plan.includeAbsent,
        'audience': check.audience.map((member) => member.userId).toList(),
        'mode': check.mode.name,
        if (check.targetEncrypted) 'target_encrypted': true,
        'items': plan._items.map((item) => item.toJson()).toList(),
      },
    );
    final operation = _operation(json, check._targetRoomId);
    if (operation.sourceRoomId != check._sourceRoomId ||
        operation.id != plan._operationId ||
        operation.targetEncrypted != check.targetEncrypted ||
        operation._federatedCopy != check._federatedCopy) {
      throw const HistoryImportException('invalid_response');
    }
    return resume(operation, onProgress: onProgress);
  });

  Future<HistoryImportOperation> resume(
    HistoryImportOperation operation, {
    void Function(int done, int total)? onProgress,
  }) => _safe(() async {
    if (!identical(operation._client, _client)) {
      throw const HistoryImportException('not_ready');
    }
    onProgress?.call(operation.nextIndex, operation.total);
    if (operation.completed) return operation;

    final path =
        '${_operationPath(operation.targetRoomId)}/${Uri.encodeComponent(operation.id)}';
    final remaining = operation._items.skip(operation.nextIndex);
    final mediaSecret =
        operation.targetEncrypted &&
            remaining.any((item) => item.media.isNotEmpty)
        ? await _readMediaSecret(operation.id)
        : null;
    final targetCrypto =
        operation.targetEncrypted && operation.nextIndex < operation.total
        ? await HistoryImportEncryption.create(
            _encryptedTarget(
              operation.targetRoomId,
              allowPlainRoom: operation._federatedCopy,
            ),
            operation._audience,
          )
        : null;
    final copies = <String, String>{
      for (var index = 0; index < operation._copiedEventIds.length; index++)
        operation._items[index].eventId: operation._copiedEventIds[index],
    };
    final uploaded = <String, String>{};
    final replayIndexes = <(String, String), String>{};
    final backupRequests = _SourceKeyBackup(
      _client,
      operation.sourceRoomId,
      _keyResponseMaxTimeout,
    );
    final deviceRequests = <String>{};
    for (var index = operation.nextIndex; index < operation.total; index++) {
      final item = operation._items[index];
      final raw = await _sourceEvent(operation.sourceRoomId, item.eventId);
      _ClearEvent event;
      try {
        event = await _decrypt(
          operation.sourceRoomId,
          raw,
          replayIndexes,
          backupRequests,
        );
      } on _MissingSourceKey catch (missing) {
        final source = _client.getRoomById(operation.sourceRoomId);
        final manager = _client.encryption?.keyManager;
        if (source == null ||
            manager == null ||
            !_client.encryptionEnabled ||
            !deviceRequests.add(missing.sessionId)) {
          rethrow;
        }
        await _requestSourceKeys(source, manager, {
          missing.sessionId: missing.senderKey,
        });
        event = await _decrypt(source.id, raw, replayIndexes, backupRequests);
      }
      final relations = _relations(event);
      if (event.type != item.type || relations == null) {
        throw const HistoryImportException('content_changed');
      }
      if (targetCrypto != null &&
          !item.fallbackReply &&
          relations.targets.any((id) => !copies.containsKey(id))) {
        throw const HistoryImportException('content_changed');
      }

      final files = <String, _Json>{};
      if (!item.fallbackReply) {
        final slots = _mediaSlots(event).toList();
        if (slots.length != item.media.length ||
            slots.any((slot) => !item.media.containsKey(slot.field))) {
          throw const HistoryImportException('source_media_changed');
        }
        for (final slot in slots) {
          final planned = item.media[slot.field]!;
          final file = await _readMedia(slot, planned.size);
          final encrypted = mediaSecret == null
              ? null
              : HistoryImportEncryptedFile.encrypt(file.bytes, mediaSecret);
          final digest = encrypted?.digest ?? sha256.convert(file.bytes);
          if (file.bytes.length != planned.size ||
              digest.toString() != planned.digest) {
            throw const HistoryImportException('source_media_changed');
          }
          final uri = uploaded[planned.digest] ??= await _upload(
            path,
            planned.digest,
            encrypted?.bytes ?? file.bytes,
          );
          if (encrypted != null) {
            files[slot.field] = encrypted.reference(uri, file.mimeType);
          }
        }
      }

      final _Json payload;
      if (targetCrypto == null) {
        _removeMedia(event.content);
        payload = event.content;
      } else {
        final author = operation._authorNames[raw.senderId];
        if (author == null) {
          throw const HistoryImportException('content_changed');
        }
        payload = await targetCrypto.encrypt(
          event.type,
          buildEncryptedHistoryContent(
            original: event.content,
            sourceRoomId: operation.sourceRoomId,
            targetRoomId: operation.targetRoomId,
            copies: copies,
            references: relations.targets,
            files: files,
            authorName: author,
            fallbackReply: item.fallbackReply,
          ),
        );
      }
      final response = await _client.request(
        RequestType.PUT,
        '$path/events/$index',
        data: {'content': payload},
      );
      final copyId = _field<String>(response, 'event_id');
      if (targetCrypto != null) copies[item.eventId] = copyId;
      onProgress?.call(index + 1, operation.total);
    }
    final finished = _operation(
      await _client.request(
        RequestType.POST,
        '$path/finish',
        data: <String, Object?>{},
      ),
      operation.targetRoomId,
    );
    if (!finished.completed || finished.id != operation.id) {
      throw const HistoryImportException('invalid_response');
    }
    if (operation.targetEncrypted &&
        operation._items.any((item) => item.media.isNotEmpty)) {
      await _forgetMediaSecret(operation.id);
    }
    return finished;
  });

  Room _encryptedTarget(String roomId, {required bool allowPlainRoom}) {
    final room = _client.getRoomById(roomId);
    final algorithm = room?.encryptionAlgorithm;
    if (room == null ||
        (algorithm != AlgorithmTypes.megolmV1AesSha2 &&
            !(algorithm == null && allowPlainRoom)) ||
        _client.deviceID == null ||
        _client.encryption?.identityKey == null ||
        !_client.encryptionEnabled) {
      throw const HistoryImportException('target_encryption_unavailable');
    }
    return room;
  }

  String _mediaSecretKey(String operationId) =>
      'history_import_media_${_client.userID}_$operationId';

  Future<List<int>> _readMediaSecret(String operationId) async {
    try {
      final stored = await flutterSecureStorage.read(
        key: _mediaSecretKey(operationId),
      );
      if (stored != null) {
        final bytes = base64Url.decode(stored);
        if (bytes.length == 32) return bytes;
      }
    } catch (_) {
      // Ошибка хранилища и отсутствие ключа требуют одного действия.
    }
    throw const HistoryImportException('import_device_required');
  }

  Future<void> _forgetMediaSecret(String operationId) async {
    try {
      await flutterSecureStorage.delete(key: _mediaSecretKey(operationId));
    } catch (_) {
      // Завершение уже подтверждено сервером.
    }
  }

  Stream<List<MatrixEvent>> _historyPages(
    Room source, {
    Direction direction = Direction.b,
    String? filter,
  }) async* {
    final tokens = <String>{};
    String? from;
    do {
      final page = await _client.getRoomEvents(
        source.id,
        direction,
        from: from,
        limit: _pageSize,
        filter: filter,
      );
      if (page.start.isEmpty || page.end == '') {
        throw const HistoryImportException('invalid_response');
      }
      tokens.add(page.start);
      from = page.end;
      if (from != null && !tokens.add(from)) {
        throw const HistoryImportException('pagination_stalled');
      }

      for (final event in page.chunk) {
        if (!_isEventId(event.eventId) ||
            (event.roomId != null && event.roomId != source.id)) {
          throw const HistoryImportException('invalid_response');
        }
      }
      yield page.chunk;
    } while (from != null);
  }

  Future<_HistorySnapshot> _history(Room source, int? start, int? end) async {
    final result = _HistorySnapshot();
    final ids = <String>{};
    var creationVisible = false;
    var visibilityMayFilter = _restrictedVisibility.contains(
      source
          .getState('m.room.history_visibility')
          ?.content['history_visibility'],
    );
    var retentionMayFilter =
        source.getState('m.room.retention')?.content['max_lifetime'] is int;
    await for (final page in _historyPages(source)) {
      result.pages++;
      for (final event in page) {
        if (event.stateKey != null) {
          creationVisible |=
              event.type == 'm.room.create' && event.stateKey == '';
          visibilityMayFilter |=
              event.type == 'm.room.history_visibility' &&
              _restrictedVisibility.contains(
                event.content['history_visibility'],
              );
          retentionMayFilter |=
              event.type == 'm.room.retention' &&
              event.content['max_lifetime'] is int;
          continue;
        }
        final timestamp = event.originServerTs;
        if (_isChatMessage(event)) {
          if (result.oldest == null || timestamp.isBefore(result.oldest!)) {
            result.oldest = timestamp;
          }
          if (result.newest == null || timestamp.isAfter(result.newest!)) {
            result.newest = timestamp;
          }
        }
        final ts = timestamp.millisecondsSinceEpoch;
        if (!result.truncated &&
            (start == null || ts >= start) &&
            (end == null || ts <= end) &&
            ids.add(event.eventId)) {
          if (result.events.length >= _candidateLimit) {
            result.truncated = true;
          } else {
            result.events.add(event);
          }
        }
      }
    }
    result.mayBePartial =
        !creationVisible || visibilityMayFilter || retentionMayFilter;
    return result;
  }

  Future<MatrixEvent> _sourceEvent(String roomId, String eventId) async {
    final MatrixEvent event;
    try {
      event = await _client.getOneRoomEvent(roomId, eventId);
    } on MatrixException catch (error) {
      if (error.errcode != 'M_FORBIDDEN' && error.errcode != 'M_NOT_FOUND') {
        rethrow;
      }
      throw const HistoryImportException('source_event_unavailable');
    }
    if (event.eventId != eventId ||
        (event.roomId != null && event.roomId != roomId) ||
        event.stateKey != null ||
        _isRedacted(event)) {
      throw const HistoryImportException('source_event_unavailable');
    }
    return event;
  }

  Future<void> _requestHistoryKeys(
    Room source,
    Iterable<MatrixEvent> events,
    Map<(String, String), String> replayIndexes,
    _SourceKeyBackup backupRequests,
  ) async {
    final manager = _client.encryption?.keyManager;
    if (manager == null || !_client.encryptionEnabled) return;
    final requests = <String, String?>{};
    for (final event in events) {
      if (event.type != EventTypes.Encrypted || _isRedacted(event)) continue;
      final sessionId = event.content['session_id'];
      if (sessionId is! String ||
          sessionId.isEmpty ||
          requests.containsKey(sessionId) ||
          manager
                  .getInboundGroupSession(source.id, sessionId)
                  ?.inboundGroupSession
                  ?.firstKnownIndex ==
              0) {
        continue;
      }
      try {
        await _decryptCiphertext(
          manager,
          source.id,
          event,
          replayIndexes,
          backupRequests,
        );
      } on _MissingSourceKey catch (missing) {
        requests[missing.sessionId] = missing.senderKey;
      } catch (_) {
        // Ошибку обработает основная проверка в порядке исходных сообщений.
      }
    }
    await _requestSourceKeys(source, manager, requests);
  }

  Future<void> _requestSourceKeys(
    Room source,
    KeyManager manager,
    Map<String, String?> requests,
  ) async {
    if (requests.isEmpty) return;
    final pending = requests.keys.toSet();
    final bestFirstIndex = <String, int?>{
      for (final sid in pending)
        sid: manager
            .getInboundGroupSession(source.id, sid)
            ?.inboundGroupSession
            ?.firstKnownIndex,
    };
    final finished = Completer<void>();
    var dispatchDone = false;
    Timer? deadline;
    Timer? maxDeadline;

    void finish() {
      if (!finished.isCompleted) finished.complete();
    }

    void watchDispatch() {
      deadline?.cancel();
      deadline = Timer(_keyDispatchIdleTimeout, () {
        Logs().w('[HistoryImport] Истекло ожидание отправки запросов ключей');
        finish();
      });
    }

    void watchResponses() {
      deadline?.cancel();
      deadline = Timer(_keyResponseIdleTimeout, () {
        Logs().w(
          '[HistoryImport] Истекло ожидание ключей: '
          'не получено ${pending.length} сессий',
        );
        finish();
      });
    }

    void onKeyReceived(String sessionId) {
      if (!pending.contains(sessionId)) return;
      final firstIndex = manager
          .getInboundGroupSession(source.id, sessionId)
          ?.inboundGroupSession
          ?.firstKnownIndex;
      if (firstIndex == null) return;
      final previous = bestFirstIndex[sessionId];
      final improved = previous == null || firstIndex < previous;
      if (improved) bestFirstIndex[sessionId] = firstIndex;

      // Частичный ключ может не покрывать самые старые сообщения сессии.
      if (firstIndex == 0) {
        pending.remove(sessionId);
        if (pending.isEmpty) {
          finish();
          return;
        }
      }
      // Пока поток ключей идёт, продлеваем окно ожидания (в пределах maxDeadline).
      if (dispatchDone && improved && !finished.isCompleted) {
        watchResponses();
      }
    }

    final subscription = source.onSessionKeyReceived.stream.listen(
      onKeyReceived,
    );
    try {
      // Ключ мог прийти, пока клиент читал остальные сообщения.
      requests.keys.forEach(onKeyReceived);
      if (finished.isCompleted) return;

      final queue = requests.entries
          .where((e) => pending.contains(e.key))
          .toList()
          .iterator;
      Future<void> sendRequests() async {
        while (!finished.isCompleted && queue.moveNext()) {
          final entry = queue.current;
          if (!pending.contains(entry.key)) continue;
          try {
            // Резервную копию уже проверили. SDK применяет правила Matrix
            // к запросу и приёму ключа от другого устройства.
            await manager.request(
              source,
              entry.key,
              entry.value,
              tryOnlineBackup: false,
            );
          } catch (_) {
            // Ошибка одного запроса не мешает синхронизации остальных ключей.
          }
          if (!finished.isCompleted) watchDispatch();
        }
      }

      watchDispatch();
      unawaited(
        Future.wait(
          List.generate(
            min(_parallelKeyRequests, pending.length),
            (_) => sendRequests(),
          ),
        ).then((_) {
          if (finished.isCompleted) return;
          dispatchDone = true;
          maxDeadline = Timer(_keyResponseMaxTimeout, () {
            Logs().w(
              '[HistoryImport] Достигнут предел ожидания ключей: '
              'не получено ${pending.length} сессий',
            );
            finish();
          });
          watchResponses();
        }),
      );
      await finished.future;
    } finally {
      deadline?.cancel();
      maxDeadline?.cancel();
      await subscription.cancel();
    }
  }

  Future<
    ({SessionKey session, String sessionId, String plaintext, int messageIndex})
  >
  _decryptCiphertext(
    KeyManager manager,
    String roomId,
    MatrixEvent event,
    Map<(String, String), String> replayIndexes,
    _SourceKeyBackup backupRequests,
  ) async {
    final sessionId = event.content['session_id'];
    final ciphertext = event.content['ciphertext'];
    if (sessionId is! String ||
        sessionId.isEmpty ||
        ciphertext is! String ||
        ciphertext.isEmpty ||
        event.content['algorithm'] != AlgorithmTypes.megolmV1AesSha2) {
      throw const HistoryImportException('missing_room_key');
    }
    var session =
        manager.getInboundGroupSession(roomId, sessionId) ??
        await manager.loadInboundGroupSession(roomId, sessionId);
    var message = _tryDecryptMessage(session, ciphertext);
    if (message == null && backupRequests.requested.add(sessionId)) {
      // SDK может заменить частичный ключ и начать новый журнал индексов.
      // Сохраняем уже известные привязки событий для проверки повторов.
      if (session != null) {
        for (final entry in session.indexes.entries) {
          replayIndexes.putIfAbsent((sessionId, entry.key), () => entry.value);
        }
      }
      try {
        if (await manager.isCached()) {
          await backupRequests.load(manager, sessionId);
        }
      } catch (_) {
        // Недоступная резервная копия не мешает запросить ключ у устройств.
      }
      final updated = manager.getInboundGroupSession(roomId, sessionId);
      if (updated != null && !identical(session, updated)) {
        session = updated;
        message = _tryDecryptMessage(session, ciphertext);
      }
    }
    if (session == null || message == null) {
      final rawSenderKey = event.content['sender_key'];
      final senderKey = rawSenderKey is String && rawSenderKey.isNotEmpty
          ? rawSenderKey
          : null;
      throw _MissingSourceKey(sessionId, senderKey);
    }
    return (
      session: session,
      sessionId: sessionId,
      plaintext: message.plaintext,
      messageIndex: message.messageIndex,
    );
  }

  ({String plaintext, int messageIndex})? _tryDecryptMessage(
    SessionKey? session,
    String ciphertext,
  ) {
    final inbound = session?.inboundGroupSession;
    try {
      return inbound?.decrypt(ciphertext);
    } catch (_) {
      // Полный ключ уже покрывает все индексы. Другой ключ не исправит шифротекст.
      if (inbound?.firstKnownIndex == 0) rethrow;
      return null;
    }
  }

  Future<_ClearEvent> _decrypt(
    String roomId,
    MatrixEvent event,
    Map<(String, String), String> replayIndexes,
    _SourceKeyBackup backupRequests,
  ) async {
    if (event.type != 'm.room.encrypted') {
      return _ClearEvent(event.type, event.content);
    }
    try {
      final manager = _client.encryption?.keyManager;
      if (manager == null) {
        throw const HistoryImportException('missing_room_key');
      }
      // Разбираем расшифрованное событие здесь, чтобы исключение JSON-декодера
      // не попало в лог SDK вместе с исходным текстом.
      final (
        :session,
        :sessionId,
        :plaintext,
        :messageIndex,
      ) = await _decryptCiphertext(
        manager,
        roomId,
        event,
        replayIndexes,
        backupRequests,
      );
      final indexKey = 'key-$messageIndex';
      final index = (sessionId, indexKey);
      final eventRef =
          '${event.eventId}|${event.originServerTs.millisecondsSinceEpoch}';
      final stored = session.indexes[indexKey];
      final seen = replayIndexes[index];
      if ((stored != null && stored != eventRef) ||
          (seen != null && seen != eventRef)) {
        throw const HistoryImportException('missing_room_key');
      }
      replayIndexes[index] = eventRef;

      final payload = _object(jsonDecode(plaintext));
      if (payload['room_id'] != roomId) {
        throw const HistoryImportException('missing_room_key');
      }
      final content = _field<_Json>(payload, 'content');
      if (event.content.containsKey('m.relates_to')) {
        content['m.relates_to'] = event.content['m.relates_to'];
      }
      return _ClearEvent(_field<String>(payload, 'type'), content);
    } on _MissingSourceKey {
      rethrow;
    } catch (_) {
      throw const HistoryImportException('missing_room_key');
    }
  }

  Future<_MediaBytes> _readMedia(_MediaSlot slot, int limit) async {
    try {
      final file = slot.encrypted;
      final mxc = _mediaUri(
        file == null ? slot.container[slot.urlField] : file['url'],
      );
      final home = _client.homeserver;
      final token = _client.accessToken;
      if (home == null || token == null) {
        throw const HistoryImportException('media_unavailable');
      }
      final uri = home.resolveUri(
        Uri(
          pathSegments: [
            '_matrix',
            'client',
            'v1',
            'media',
            'download',
            mxc.authority,
            mxc.pathSegments.single,
          ],
        ),
      );
      String? contentType;
      final bytes = await downloadWithRangeResume(
        client: _SourceMediaClient(
          _client.httpClient,
          limit,
          _sourceMediaIdleTimeout,
        ),
        url: uri,
        accessToken: token,
        // У импорта собственный внешний цикл повтора (до 2 попыток на файл);
        // внутренние повторы до заголовков умножали бы число GET-запросов.
        maxInitialRetries: 0,
        headerTimeout: _sourceMediaIdleTimeout,
        onFirstResponse: (response) =>
            contentType = response.headers['content-type'],
      );
      if (bytes.isEmpty) {
        throw const HistoryImportException('media_unavailable');
      }
      if (file == null) {
        return _MediaBytes(bytes, _mimeType(slot.mimeType ?? contentType));
      }
      final key = _field<_Json>(file, 'key');
      if (file['v'] != 'v2' ||
          key['kty'] != 'oct' ||
          key['alg'] != 'A256CTR' ||
          !_field<List<Object?>>(key, 'key_ops').contains('decrypt')) {
        throw const HistoryImportException('media_unavailable');
      }
      final hashes = _field<_Json>(file, 'hashes');
      final expectedHash = base64.normalize(_field<String>(hashes, 'sha256'));
      final k = _field<String>(key, 'k');
      final iv = _field<String>(file, 'iv');
      if (base64.encode(sha256.convert(bytes).bytes) != expectedHash ||
          base64.decode(base64.normalize(k)).length != 32 ||
          base64.decode(base64.normalize(iv)).length != 16) {
        throw const HistoryImportException('media_unavailable');
      }
      final encrypted = EncryptedFile(
        data: bytes,
        k: k,
        iv: iv,
        sha256: expectedHash,
      );
      final clear = await _client.nativeImplementations.decryptFile(encrypted);
      if (clear == null) {
        throw const HistoryImportException('media_unavailable');
      }
      return _MediaBytes(clear, _mimeType(slot.mimeType ?? file['mimetype']));
    } catch (error) {
      if (error is TimeoutException) {
        Logs().w('[HistoryImport] Истекло ожидание скачивания вложения');
      }
      throw const HistoryImportException('media_unavailable');
    }
  }

  Future<String> _upload(String path, String digest, Uint8List bytes) async {
    final home = _client.homeserver;
    final token = _client.accessToken;
    if (home == null || token == null) {
      throw const HistoryImportException('unavailable');
    }
    // MatrixApi.request сначала превращает List<int> в JSON, даже для
    // двоичного запроса. Для файла сразу отправляем байты.
    final uri = home.resolveUri(Uri(path: '_matrix$path/media/$digest'));
    final request = http.Request('PUT', uri)
      ..headers['authorization'] = 'Bearer $token'
      ..headers['content-type'] = 'application/octet-stream'
      ..followRedirects = false
      ..bodyBytes = bytes;
    final response = await _client.httpClient.send(request);
    final body = await response.stream.toBytes();
    if (response.statusCode != 200) _client.unexpectedResponse(response, body);
    return _mediaUri(
      _field<String>(_object(jsonDecode(utf8.decode(body))), 'uri'),
    ).toString();
  }

  HistoryImportOperation _operation(_Json json, String targetRoomId) {
    final operation = HistoryImportOperation._fromJson(
      _client,
      _object(json['operation']),
    );
    if (operation.targetRoomId != targetRoomId) {
      throw const HistoryImportException('invalid_response');
    }
    return operation;
  }
}

// Одна загрузка исходного вложения. Каждый запрос докачки можно отменить
// отдельно, клиент Matrix остаётся общим для всего сеанса.
class _SourceMediaClient extends http.BaseClient {
  _SourceMediaClient(this._client, this._limit, this._idleTimeout);

  final http.Client _client;
  final int _limit;
  final Duration _idleTimeout;
  int? _total;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final abort = Completer<void>();
    void cancelDownload() {
      if (!abort.isCompleted) abort.complete();
    }

    Future<http.StreamedResponse> sendOnce() async {
      final guarded =
          http.AbortableRequest('GET', request.url, abortTrigger: abort.future)
            ..headers.addAll(request.headers)
            ..followRedirects = false;
      return _client.send(guarded);
    }

    // Устаревшее соединение может закрыться до первых заголовков. Обе
    // попытки делят один таймаут. Повторами Range управляет общая докачка.
    final response = await sendOnce()
        .onError<http.ClientException>(
          (_, _) => sendOnce(),
          test: (error) =>
              !abort.isCompleted &&
              error is! http.RequestAbortedException &&
              !request.headers.containsKey('range'),
        )
        .timeout(
          _idleTimeout,
          onTimeout: () {
            cancelDownload();
            throw TimeoutException('source_media');
          },
        );
    final int? expected;
    try {
      expected = _expectedLength(request.headers['range'], response);
    } catch (_) {
      cancelDownload();
      await response.stream.listen((_) {}).cancel();
      rethrow;
    }

    Stream<List<int>> read() async* {
      var received = 0;
      final body = response.stream.timeout(
        _idleTimeout,
        onTimeout: (sink) {
          cancelDownload();
          sink.addError(TimeoutException('source_media'));
        },
      );
      await for (final chunk in body) {
        received += chunk.length;
        if (received > (expected ?? _limit)) {
          cancelDownload();
          throw const HistoryImportException('media_unavailable');
        }
        yield chunk;
      }
      if (expected != null && received < expected) {
        // Некоторые транспорты завершают короткий поток без исключения.
        throw http.ClientException('Incomplete source media');
      }
    }

    return http.StreamedResponse(
      read(),
      response.statusCode,
      contentLength: response.contentLength,
      headers: response.headers,
    );
  }

  int? _expectedLength(String? requested, http.StreamedResponse response) {
    const invalid = HistoryImportException('media_unavailable');
    final length = response.contentLength;
    if (length != null && length > _limit) throw invalid;
    final encoding = response.headers['content-encoding'];
    final encoded =
        encoding != null && encoding.isNotEmpty && encoding != 'identity';
    if (response.statusCode == 200) {
      if (encoded && requested == null) return null;
      if (encoded || (_total != null && length != null && length != _total)) {
        throw invalid;
      }
      return _total ??= length;
    }
    if (response.statusCode != 206 || requested == null || encoded) {
      throw invalid;
    }
    final range = RegExp(
      r'^bytes (\d+)-(\d+)/(\d+)$',
    ).firstMatch(response.headers['content-range'] ?? '');
    if (range == null) throw invalid;
    final start = int.parse(range[1]!);
    final end = int.parse(range[2]!);
    final total = int.parse(range[3]!);
    if (requested != 'bytes=$start-' ||
        total != _total ||
        start > end ||
        end >= total ||
        (length != null && length != end - start + 1)) {
      throw invalid;
    }
    return end - start + 1;
  }
}

// Живёт только до конца одной проверки или одного продолжения импорта.
class _SourceKeyBackup {
  final Client client;
  final String roomId;
  final Duration timeout;
  final requested = <String>{};
  bool _roomRequested = false;
  RoomKeyBackup? _room;

  _SourceKeyBackup(this.client, this.roomId, this.timeout);

  Future<void> load(KeyManager manager, String sessionId) async {
    // Шлюз преобразует %2F в разделитель пути и перенаправляет OPTIONS.
    // В ответе на запрос всей комнаты идентификаторы находятся в JSON.
    final needsRoom = sessionId.contains('/');
    if (needsRoom && !_roomRequested) {
      _roomRequested = true;
      _room = await _fetchRoom(manager).timeout(timeout);
    }
    final room = _room;
    if (room == null) {
      if (!needsRoom) await manager.loadSingleKey(roomId, sessionId);
      return;
    }
    // Не заменяем остальные частичные ключи до сохранения их индексов
    // в _decryptCiphertext. Проверку и расшифровку записи выполняет SDK.
    final entry = room.sessions[sessionId];
    if (entry == null) return;
    await manager.loadFromResponse(
      RoomKeys(
        rooms: {
          roomId: RoomKeyBackup(sessions: {sessionId: entry}),
        },
      ),
    );
  }

  Future<RoomKeyBackup> _fetchRoom(KeyManager manager) async {
    final info = await manager.getRoomKeysBackupInfo();
    return client.getRoomKeysByRoomId(roomId, info.version);
  }
}

class _HistorySnapshot {
  final events = <MatrixEvent>[];
  int pages = 0;
  DateTime? oldest;
  DateTime? newest;
  bool mayBePartial = false;
  bool truncated = false;
}

class _ClearEvent {
  final String type;
  final _Json content;

  const _ClearEvent(this.type, this.content);
}

class _MissingSourceKey extends HistoryImportException {
  final String sessionId;
  final String? senderKey;

  const _MissingSourceKey(this.sessionId, this.senderKey)
    : super('missing_room_key');
}

class _ImportItem {
  final String eventId;
  final String type;
  final Map<String, _ImportMedia> media;
  final bool fallbackReply;

  _ImportItem(
    this.eventId,
    this.type,
    Map<String, _ImportMedia> media,
    this.fallbackReply,
  ) : media = Map.unmodifiable(media);

  factory _ImportItem.fromJson(_Json json) => _ImportItem(
    _field<String>(json, 'event_id'),
    _field<String>(json, 'type'),
    _field<_Json>(json, 'media').map(
      (field, asset) => MapEntry(field, _ImportMedia.fromJson(_object(asset))),
    ),
    json['fallback_reply'] == true,
  );

  _Json toJson() => {
    'event_id': eventId,
    'type': type,
    'media': media.map((field, asset) => MapEntry(field, asset.toJson())),
    if (fallbackReply) 'fallback_reply': true,
  };
}

class _ImportMedia {
  final String digest;
  final int size;
  final String contentType;

  const _ImportMedia(this.digest, this.size, this.contentType);

  factory _ImportMedia.fromJson(_Json json) {
    final digest = _field<String>(json, 'sha256');
    final size = _field<int>(json, 'size');
    if (!_sha256Hex.hasMatch(digest) || size < 0) {
      throw const HistoryImportException('invalid_response');
    }
    return _ImportMedia(digest, size, _field<String>(json, 'content_type'));
  }

  _Json toJson() => {
    'sha256': digest,
    'size': size,
    'content_type': contentType,
  };
}

class _MediaSlot {
  final String field;
  final _Json container;
  final String urlField;
  final String fileField;
  final Object? mimeType;

  const _MediaSlot(
    this.field,
    this.container,
    this.urlField,
    this.fileField,
    this.mimeType,
  );

  _Json? get encrypted =>
      container.containsKey(fileField) ? _object(container[fileField]) : null;
}

class _MediaBytes {
  final Uint8List bytes;
  final String mimeType;

  const _MediaBytes(this.bytes, this.mimeType);
}

class _Relations {
  final Set<String> targets;
  final bool textFallback;
  final String? editTarget;
  final (String, String)? annotation;

  const _Relations(
    this.targets,
    this.textFallback,
    this.editTarget,
    this.annotation,
  );
}

_Relations? _relations(_ClearEvent event) {
  final content = event.content;
  final isMessage = event.type == 'm.room.message';
  final isReaction = event.type == 'm.reaction';
  final replacement = content['m.new_content'];
  if ((!isMessage && !isReaction && event.type != 'm.sticker') ||
      (!isReaction && content['body'] is! String) ||
      (isMessage && !_messageTypes.contains(content['msgtype'])) ||
      (content.containsKey('m.new_content') &&
          (!isMessage ||
              replacement is! _Json ||
              replacement['body'] is! String ||
              !_messageTypes.contains(replacement['msgtype'])))) {
    return null;
  }

  final targets = <String>{};
  var hasReply = false;
  String? editTarget;
  (String, String)? annotation;
  Object? mainRelationType;
  for (final (prefix, message) in _messageParts(content)) {
    final info = message['info'];
    if ((message.containsKey('info') && info is! _Json) ||
        (info is _Json &&
            info.containsKey('thumbnail_info') &&
            info['thumbnail_info'] is! _Json)) {
      return null;
    }
    if (!message.containsKey('m.relates_to')) continue;
    final relation = message['m.relates_to'];
    if (relation is! _Json) return null;
    final type = relation['rel_type'];
    if (prefix.isEmpty) mainRelationType = type;
    final hasParent =
        relation.containsKey('rel_type') || relation.containsKey('event_id');
    final hasInReplyTo = relation.containsKey('m.in_reply_to');
    if (!hasParent && !hasInReplyTo) return null;
    if (hasParent) {
      final id = relation['event_id'];
      if (!_relatedTypes.contains(type) || id is! String || !_isEventId(id)) {
        return null;
      }
      if (type == 'm.replace') {
        if (!isMessage || prefix.isNotEmpty) return null;
        editTarget = id;
      }
      if (type == 'm.annotation') {
        final key = relation['key'];
        if (!isReaction || key is! String) return null;
        annotation = (id, key);
      }
      hasReply |= type == 'm.thread';
      targets.add(id);
    }
    if (hasInReplyTo) {
      final reply = relation['m.in_reply_to'];
      final id = reply is _Json ? reply['event_id'] : null;
      if (id is! String || !_isEventId(id)) return null;
      targets.add(id);
      hasReply = true;
    }
  }
  if ((isReaction && mainRelationType != 'm.annotation') ||
      ((mainRelationType == 'm.replace') != (replacement is _Json))) {
    return null;
  }
  return _Relations(
    targets,
    isMessage && hasReply && editTarget == null,
    editTarget,
    annotation,
  );
}

Iterable<(String, _Json)> _messageParts(_Json content) sync* {
  yield ('', content);
  final replacement = content['m.new_content'];
  if (replacement is _Json) yield ('m.new_content.', replacement);
}

Iterable<_MediaSlot> _mediaSlots(_ClearEvent event) sync* {
  for (final (prefix, message) in _messageParts(event.content)) {
    final info = message['info'];
    final isReplaced =
        prefix.isEmpty && event.content['m.new_content'] is _Json;
    final needsFile =
        _attachmentTypes.contains(message['msgtype']) ||
        event.type == 'm.sticker';
    final hasMain = message.containsKey('file') || message.containsKey('url');
    if (!needsFile || (!hasMain && isReplaced)) continue;
    yield _MediaSlot(
      '${prefix}url',
      message,
      'url',
      'file',
      info is _Json ? info['mimetype'] : null,
    );
    if (info is _Json &&
        (info.containsKey('thumbnail_file') ||
            info.containsKey('thumbnail_url'))) {
      final thumbnail = info['thumbnail_info'];
      yield _MediaSlot(
        '${prefix}info.thumbnail_url',
        info,
        'thumbnail_url',
        'thumbnail_file',
        thumbnail is _Json ? thumbnail['mimetype'] : null,
      );
    }
  }
}

void _removeMedia(_Json content) {
  for (final (_, message) in _messageParts(content)) {
    message
      ..remove('url')
      ..remove('file');
    final info = message['info'];
    if (info is _Json) {
      info
        ..remove('thumbnail_url')
        ..remove('thumbnail_file');
    }
  }
}

Uri _mediaUri(Object? raw) {
  final uri = raw is String ? Uri.tryParse(raw) : null;
  if (uri == null ||
      uri.scheme != 'mxc' ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty ||
      uri.hasQuery ||
      uri.hasFragment ||
      uri.pathSegments.length != 1) {
    throw const HistoryImportException('media_unavailable');
  }
  final id = uri.pathSegments.single;
  if (id.isEmpty ||
      id == '.' ||
      id == '..' ||
      id.contains('/') ||
      id.contains(r'\')) {
    throw const HistoryImportException('media_unavailable');
  }
  return uri;
}

String _mimeType(Object? raw) {
  final mime = raw is String ? raw.split(';').first.trim().toLowerCase() : '';
  return _mimePattern.hasMatch(mime) ? mime : 'application/octet-stream';
}

bool _isEventId(String id) => id.startsWith(r'$') && id.length > 1;

bool _isRedacted(MatrixEvent event) =>
    event.type == 'm.room.redaction' ||
    event.unsigned?['redacted_because'] != null;

bool _isChatMessage(MatrixEvent event) {
  if (event.stateKey != null ||
      !_chatMessageEventTypes.contains(event.type) ||
      _isRedacted(event)) {
    return false;
  }
  final relation = event.content
      .tryGetMap<String, Object?>('m.relates_to')
      ?.tryGet<String>('rel_type');
  return relation != 'm.replace' && relation != 'm.annotation';
}

String _roomPath(String id) => '$_prefix/rooms/${Uri.encodeComponent(id)}';
String _operationPath(String id) => '${_roomPath(id)}/operation';

HistoryImportMode _mode(_Json json) => switch (json['mode']) {
  'timeline' => HistoryImportMode.timeline,
  'archive' => HistoryImportMode.archive,
  _ => throw const HistoryImportException('invalid_response'),
};

_Json _object(Object? value) {
  if (value is _Json) return value;
  throw const HistoryImportException('invalid_response');
}

T _field<T>(_Json json, String key) {
  final value = json[key];
  if (value is T) return value;
  throw const HistoryImportException('invalid_response');
}

List<String> _stringList(_Json json, String key) =>
    _field<List<Object?>>(json, key).cast<String>();

Future<T> _safe<T>(Future<T> Function() action) async {
  try {
    return await action();
  } on HistoryImportException {
    rethrow;
  } on MatrixException catch (error) {
    final code = error.errcode;
    if (_importErrorCodes.contains(code) ||
        MatrixError.values.any((value) => value.name == code)) {
      throw HistoryImportException(code);
    }
    throw const HistoryImportException('unavailable');
  } catch (_) {
    // Тело ответа и строка исключения могут содержать исходное событие.
    throw const HistoryImportException('unavailable');
  }
}

List<int> _randomBytes(int length) {
  final random = Random.secure();
  return List.generate(length, (_) => random.nextInt(256));
}

String _newOperationId() {
  final bytes = _randomBytes(16);
  bytes[6] = (bytes[6] & 0x0F) | 0x40;
  bytes[8] = (bytes[8] & 0x3F) | 0x80;
  final hex = bytes
      .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
      .join();
  return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-'
      '${hex.substring(12, 16)}-${hex.substring(16, 20)}-${hex.substring(20)}';
}

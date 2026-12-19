import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:cross_file/cross_file.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:matrix/matrix.dart';

import 'package:liza/config/app_config.dart';
import 'package:liza/config/themes.dart';
import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat_details/chat_capsules_section.dart';

/// Максимальный размер одного чанка при проксировании через liza-bot-api:
/// ниже лимита nginx (20 MiB) и aiohttp client_max_size (100 MiB).
const int _kMaxProxyChunkBytes = 8 * 1024 * 1024;

/// Лимиты и расширения основы капсулы — строго 1 в 1 с `capsules-prototype`.
const int kCapsuleMaxMediaBytes = 5 * 1024 * 1024 * 1024; // 5 ГБ
const int kCapsuleMaxTxtBytes = 2 * 1024 * 1024; // 2 МБ
const int kCapsuleMaxDocxBytes = 50 * 1024 * 1024; // 50 МБ
const int kCapsuleMaxPdfBytes = 100 * 1024 * 1024; // 100 МБ
const int kCapsuleMaxDocumentBytes = kCapsuleMaxDocxBytes;

const Set<String> kCapsuleVideoExtensions = {'mp4', 'webm', 'mov', 'mkv'};
const Set<String> kCapsuleAudioExtensions = {
  'm4a',
  'mp3',
  'wav',
  'ogg',
  'aac',
  'flac',
  'opus',
};
const Set<String> kCapsuleDocumentExtensions = {'docx', 'pdf'};
const String kCapsuleTxtExtension = 'txt';
const String kCapsuleLegacyDocExtension = 'doc';

/// True, если файл является видеозаписью (1 в 1 с `isVideo` в `capsules-prototype`).
bool isCapsuleVideoFile(String name, [String? mime]) {
  final lowerMime = mime?.toLowerCase() ?? '';
  if (lowerMime.startsWith('video/')) return true;
  final dot = name.lastIndexOf('.');
  if (dot < 0 || dot >= name.length - 1) return false;
  return kCapsuleVideoExtensions.contains(name.substring(dot + 1).toLowerCase());
}

/// Клиентская проверка файла-основы до обращения к сети (паритет с `uploader.ts`).
String? validateCapsuleBaseFile(String filename, int size, L10n l10n) {
  final dot = filename.lastIndexOf('.');
  final ext = dot >= 0 && dot < filename.length - 1
      ? filename.substring(dot + 1).toLowerCase()
      : '';
  if (ext == kCapsuleLegacyDocExtension) {
    return l10n.capsuleWidgetLegacyDocError;
  }
  if (ext == kCapsuleTxtExtension) {
    if (size <= 0) return l10n.capsuleWidgetEmptyFile;
    return size > kCapsuleMaxTxtBytes ? l10n.capsuleWidgetTxtTooLarge : null;
  }
  if (kCapsuleDocumentExtensions.contains(ext)) {
    if (size <= 0) return l10n.capsuleWidgetEmptyFile;
    if (ext == 'pdf') {
      return size > kCapsuleMaxPdfBytes ? l10n.capsuleWidgetPdfTooLarge : null;
    }
    return size > kCapsuleMaxDocxBytes
        ? l10n.capsuleWidgetDocumentTooLarge
        : null;
  }
  if (kCapsuleVideoExtensions.contains(ext) ||
      kCapsuleAudioExtensions.contains(ext)) {
    if (size <= 0) return l10n.capsuleWidgetEmptyFile;
    return size > kCapsuleMaxMediaBytes ? l10n.capsuleWidgetMediaTooLarge : null;
  }
  return l10n.capsuleWidgetUnsupportedFormat;
}

typedef CapsuleFilePicker = Future<List<XFile>?> Function();
typedef CapsuleOpener =
    Future<void> Function(
      BuildContext context,
      Room room,
      String capsuleId,
    );
typedef CapsuleFallbackOpener =
    Future<void> Function(BuildContext context, Room room);

/// Итог загрузки файла капсулы или вложения через мост `/liza/chat-capsules/uploads`.
sealed class CapsuleUploadOutcome {
  const CapsuleUploadOutcome();
}

class CapsuleUploadDone extends CapsuleUploadOutcome {
  final String capsuleId;
  const CapsuleUploadDone(this.capsuleId);
}

class CapsuleAttachmentDone extends CapsuleUploadOutcome {
  final String? fileId;
  const CapsuleAttachmentDone(this.fileId);
}

class CapsuleUploadConflict extends CapsuleUploadOutcome {
  final String message;
  final String? capsuleId;
  const CapsuleUploadConflict({required this.message, this.capsuleId});
}

class CapsuleUploadError extends CapsuleUploadOutcome {
  final String message;
  final bool unsupportedEndpoint;
  const CapsuleUploadError(this.message, {this.unsupportedEndpoint = false});
}

class CapsuleUploadCancelled extends CapsuleUploadOutcome {
  const CapsuleUploadCancelled();
}

/// Элемент внутри опубликованной папки Яндекс.Диска.
class CapsuleLinkItem {
  final String path;
  final String name;
  final int size;
  final String? mime;
  final bool recording;
  final bool audioOnly;

  const CapsuleLinkItem({
    required this.path,
    required this.name,
    required this.size,
    required this.recording,
    required this.audioOnly,
    this.mime,
  });

  bool get isVideo => isCapsuleVideoFile(name, mime);
}

/// Результат проверки публичной ссылки Яндекс.Диска (`/uploads/link/check`).
class CapsuleLinkCheckResult {
  final String kind; // 'file' | 'folder'
  final String? path;
  final String? name;
  final int size;
  final String? mime;
  final bool recording;
  final List<CapsuleLinkItem> items;

  const CapsuleLinkCheckResult({
    required this.kind,
    required this.recording,
    this.path,
    this.name,
    this.size = 0,
    this.mime,
    this.items = const [],
  });

  bool get isVideoFile =>
      kind == 'file' && isCapsuleVideoFile(name ?? '', mime);
}

sealed class CapsuleLinkCheckOutcome {
  const CapsuleLinkCheckOutcome();
}

class CapsuleLinkCheckOk extends CapsuleLinkCheckOutcome {
  final CapsuleLinkCheckResult result;
  const CapsuleLinkCheckOk(this.result);
}

class CapsuleLinkCheckError extends CapsuleLinkCheckOutcome {
  final String message;
  final bool unsupportedEndpoint;
  const CapsuleLinkCheckError(this.message, {this.unsupportedEndpoint = false});
}

/// Чанковый клиент загрузки основы капсулы и её вложений через
/// `/liza/chat-capsules/uploads` в `liza-bot-api`.
/// Использует общий `room.client.httpClient` (не закрывает).
class CapsuleChatUploader {
  final int maxChunkAttempts;
  final Duration retryBaseDelay;

  const CapsuleChatUploader({
    this.maxChunkAttempts = 3,
    this.retryBaseDelay = const Duration(milliseconds: 500),
  });

  ({Uri base, Map<String, String> headers})? _requestBase(Room room) {
    final client = room.client;
    final host = client.homeserver?.host;
    final token = client.accessToken;
    if (host == null || host.isEmpty || token == null) return null;
    final base = AppConfig.lizaBotApiBaseForHomeserver(host);
    return (
      base: Uri.parse('$base/liza/chat-capsules/uploads'),
      headers: {
        'Authorization': 'Bearer $token',
        if (client.homeserver != null)
          'X-Liza-Homeserver': client.homeserver!.toString(),
      },
    );
  }

  Uri _uri(Uri base, String suffix, Map<String, String> query) => base.replace(
    path: '${base.path}$suffix',
    queryParameters: query,
  );

  static String? _errorDetail(http.Response resp) {
    try {
      final decoded = jsonDecode(utf8.decode(resp.bodyBytes));
      if (decoded is Map) {
        final message = decoded['message'];
        if (message is String && message.trim().isNotEmpty) {
          return message.trim();
        }
        final detail = decoded['detail'];
        if (detail is String && detail.trim().isNotEmpty) {
          return detail.trim();
        }
        if (detail is Map) {
          final nested = detail['message'] ?? detail['detail'];
          if (nested is String && nested.trim().isNotEmpty) {
            return nested.trim();
          }
        }
      }
    } catch (_) {}
    return null;
  }

  static String? _conflictCapsuleId(http.Response resp) {
    try {
      final decoded = jsonDecode(utf8.decode(resp.bodyBytes));
      if (decoded is Map) {
        final direct = decoded['capsule_id'];
        if (direct is String && direct.isNotEmpty) return direct;
        final detail = decoded['detail'];
        if (detail is Map && detail['capsule_id'] is String) {
          final nested = detail['capsule_id'] as String;
          if (nested.isNotEmpty) return nested;
        }
      }
    } catch (_) {}
    return null;
  }

  static Future<Uint8List> _readSlice(XFile file, int start, int end) async {
    final builder = BytesBuilder(copy: false);
    await for (final chunk in file.openRead(start, end)) {
      builder.add(chunk);
    }
    return builder.takeBytes();
  }

  static String safeFileName(XFile file) {
    if (file.name.isNotEmpty) return file.name;
    final fromPath = file.path.split(RegExp(r'[/\\]')).last;
    return fromPath.isNotEmpty ? fromPath : 'recording';
  }

  static bool _isRetryableStatus(int statusCode) =>
      statusCode == 408 || statusCode == 429 || statusCode >= 500;

  Future<void> _cancelServerUpload(
    http.Client client,
    ({Uri base, Map<String, String> headers}) req,
    String roomId,
    String? uploadId,
  ) async {
    if (uploadId == null) return;
    try {
      await client
          .post(
            _uri(req.base, '/$uploadId/cancel', {'room_id': roomId}),
            headers: req.headers,
          )
          .timeout(const Duration(seconds: 10));
    } catch (_) {}
  }

  /// Шаг 1: загрузка одного файла-основы капсулы (`purpose: recording`).
  Future<CapsuleUploadOutcome> uploadBaseFile({
    required Room room,
    required XFile file,
    required L10n l10n,
    required void Function(int sent, int total, {bool completing}) onProgress,
    required bool Function() isCancelled,
    bool force = false,
    http.Client? httpClient,
  }) async {
    final filename = safeFileName(file);
    final fileSize = await file.length();
    final validationError = validateCapsuleBaseFile(filename, fileSize, l10n);
    if (validationError != null) {
      return CapsuleUploadError(validationError);
    }
    final req = _requestBase(room);
    if (req == null) {
      return CapsuleUploadError(l10n.chatCapsuleUploadDenied);
    }
    final client = httpClient ?? room.client.httpClient;
    String? uploadId;

    try {
      final createResp = await client
          .post(
            _uri(req.base, '', {'room_id': room.id}),
            headers: {
              ...req.headers,
              'Content-Type': 'application/json',
            },
            body: jsonEncode({
              'filename': filename,
              'size': fileSize,
              'force': force,
              'purpose': 'recording',
            }),
          )
          .timeout(const Duration(seconds: 20));

      if (isCancelled()) return const CapsuleUploadCancelled();

      if (createResp.statusCode == 404) {
        return CapsuleUploadError(
          l10n.capsuleWidgetUnsupportedServer,
          unsupportedEndpoint: true,
        );
      }
      if (createResp.statusCode == 401 || createResp.statusCode == 403) {
        return CapsuleUploadError(
          _errorDetail(createResp) ?? l10n.chatCapsuleUploadDenied,
        );
      }
      if (createResp.statusCode == 409) {
        return CapsuleUploadConflict(
          message: _errorDetail(createResp) ?? l10n.capsuleWidgetDuplicate,
          capsuleId: _conflictCapsuleId(createResp),
        );
      }
      if (createResp.statusCode < 200 || createResp.statusCode >= 300) {
        return CapsuleUploadError(
          _errorDetail(createResp) ?? l10n.capsuleWidgetUploadFailed,
        );
      }

      final created = jsonDecode(utf8.decode(createResp.bodyBytes));
      if (created is! Map || created['upload_id'] is! String) {
        return CapsuleUploadError(l10n.capsuleWidgetUploadFailed);
      }
      uploadId = created['upload_id'] as String;
      final serverChunk = created['chunk_size'] is int
          ? created['chunk_size'] as int
          : _kMaxProxyChunkBytes;
      final chunkSize = math.max(
        64 * 1024,
        math.min(serverChunk, _kMaxProxyChunkBytes),
      );

      var uploadedBytes = 0;
      onProgress(0, fileSize, completing: false);

      final sendErr = await _sendFileChunks(
        client: client,
        req: req,
        roomId: room.id,
        uploadId: uploadId,
        file: file,
        fileSize: fileSize,
        chunkSize: chunkSize,
        onChunkDone: (delta) {
          uploadedBytes += delta;
          onProgress(uploadedBytes, fileSize, completing: false);
        },
        isCancelled: isCancelled,
        l10n: l10n,
      );
      if (sendErr != null) {
        if (sendErr is CapsuleUploadCancelled) {
          await _cancelServerUpload(client, req, room.id, uploadId);
        }
        return sendErr;
      }

      if (isCancelled()) {
        await _cancelServerUpload(client, req, room.id, uploadId);
        return const CapsuleUploadCancelled();
      }

      onProgress(fileSize, fileSize, completing: true);
      final completeResp = await client
          .post(
            _uri(req.base, '/$uploadId/complete', {'room_id': room.id}),
            headers: req.headers,
          )
          .timeout(const Duration(seconds: 60));

      if (completeResp.statusCode == 409) {
        return CapsuleUploadConflict(
          message: _errorDetail(completeResp) ?? l10n.capsuleWidgetDuplicate,
          capsuleId: _conflictCapsuleId(completeResp),
        );
      }
      if (completeResp.statusCode < 200 || completeResp.statusCode >= 300) {
        return CapsuleUploadError(
          _errorDetail(completeResp) ?? l10n.capsuleWidgetUploadFailed,
        );
      }

      final doneBody = jsonDecode(utf8.decode(completeResp.bodyBytes));
      final capsuleId = doneBody is Map && doneBody['capsule_id'] is String
          ? doneBody['capsule_id'] as String
          : '';
      if (capsuleId.isEmpty) {
        return CapsuleUploadError(l10n.capsuleWidgetUploadFailed);
      }
      return CapsuleUploadDone(capsuleId);
    } catch (e) {
      if (isCancelled()) {
        await _cancelServerUpload(client, req, room.id, uploadId);
        return const CapsuleUploadCancelled();
      }
      Logs().w('[CapsuleWidget] base upload failed: $e');
      return CapsuleUploadError(l10n.capsuleWidgetUploadFailed);
    }
  }

  /// Шаг 2: загрузка одного вложения к уже созданной капсуле (`purpose: attachment`, `capsule_id`).
  Future<CapsuleUploadOutcome> uploadAttachment({
    required Room room,
    required String capsuleId,
    required XFile file,
    required L10n l10n,
    required void Function(int sent, int total, {bool completing}) onProgress,
    required bool Function() isCancelled,
    http.Client? httpClient,
  }) async {
    final filename = safeFileName(file);
    final fileSize = await file.length();
    if (fileSize <= 0) {
      return CapsuleUploadError(l10n.capsuleWidgetEmptyFile);
    }
    final req = _requestBase(room);
    if (req == null) {
      return CapsuleUploadError(l10n.chatCapsuleUploadDenied);
    }
    final client = httpClient ?? room.client.httpClient;
    String? uploadId;

    try {
      final createResp = await client
          .post(
            _uri(req.base, '', {'room_id': room.id}),
            headers: {
              ...req.headers,
              'Content-Type': 'application/json',
            },
            body: jsonEncode({
              'filename': filename,
              'size': fileSize,
              'purpose': 'attachment',
              'capsule_id': capsuleId,
            }),
          )
          .timeout(const Duration(seconds: 20));

      if (isCancelled()) return const CapsuleUploadCancelled();

      if (createResp.statusCode == 401 || createResp.statusCode == 403) {
        return CapsuleUploadError(
          _errorDetail(createResp) ?? l10n.chatCapsuleUploadDenied,
        );
      }
      if (createResp.statusCode < 200 || createResp.statusCode >= 300) {
        return CapsuleUploadError(
          _errorDetail(createResp) ?? l10n.capsuleWidgetUploadFailed,
        );
      }

      final created = jsonDecode(utf8.decode(createResp.bodyBytes));
      if (created is! Map || created['upload_id'] is! String) {
        return CapsuleUploadError(l10n.capsuleWidgetUploadFailed);
      }
      uploadId = created['upload_id'] as String;
      final serverChunk = created['chunk_size'] is int
          ? created['chunk_size'] as int
          : _kMaxProxyChunkBytes;
      final chunkSize = math.max(
        64 * 1024,
        math.min(serverChunk, _kMaxProxyChunkBytes),
      );

      var uploadedBytes = 0;
      onProgress(0, fileSize, completing: false);

      final sendErr = await _sendFileChunks(
        client: client,
        req: req,
        roomId: room.id,
        uploadId: uploadId,
        file: file,
        fileSize: fileSize,
        chunkSize: chunkSize,
        onChunkDone: (delta) {
          uploadedBytes += delta;
          onProgress(uploadedBytes, fileSize, completing: false);
        },
        isCancelled: isCancelled,
        l10n: l10n,
      );
      if (sendErr != null) {
        if (sendErr is CapsuleUploadCancelled) {
          await _cancelServerUpload(client, req, room.id, uploadId);
        }
        return sendErr;
      }

      if (isCancelled()) {
        await _cancelServerUpload(client, req, room.id, uploadId);
        return const CapsuleUploadCancelled();
      }

      onProgress(fileSize, fileSize, completing: true);
      final completeResp = await client
          .post(
            _uri(req.base, '/$uploadId/complete', {'room_id': room.id}),
            headers: req.headers,
          )
          .timeout(const Duration(seconds: 30));

      if (completeResp.statusCode < 200 || completeResp.statusCode >= 300) {
        return CapsuleUploadError(
          _errorDetail(completeResp) ?? l10n.capsuleWidgetUploadFailed,
        );
      }

      final doneBody = jsonDecode(utf8.decode(completeResp.bodyBytes));
      final fileId = doneBody is Map && doneBody['file_id'] is String
          ? doneBody['file_id'] as String
          : null;
      return CapsuleAttachmentDone(fileId);
    } catch (e) {
      if (isCancelled()) {
        await _cancelServerUpload(client, req, room.id, uploadId);
        return const CapsuleUploadCancelled();
      }
      Logs().w('[CapsuleWidget] attachment upload failed: $e');
      return CapsuleUploadError(l10n.capsuleWidgetUploadFailed);
    }
  }

  /// Проверить публичную ссылку Яндекс.Диска через мост `/liza/chat-capsules/uploads/link/check`.
  Future<CapsuleLinkCheckOutcome> checkLink({
    required Room room,
    required String url,
    required L10n l10n,
    http.Client? httpClient,
  }) async {
    final trimmed = url.trim();
    if (trimmed.isEmpty) {
      return CapsuleLinkCheckError(l10n.capsuleWidgetLinkEmptyError);
    }
    final req = _requestBase(room);
    if (req == null) {
      return CapsuleLinkCheckError(l10n.chatCapsuleUploadDenied);
    }
    final client = httpClient ?? room.client.httpClient;
    try {
      final resp = await client
          .post(
            _uri(req.base, '/link/check', {'room_id': room.id}),
            headers: {
              ...req.headers,
              'Content-Type': 'application/json',
            },
            body: jsonEncode({'url': trimmed}),
          )
          .timeout(const Duration(seconds: 25));

      if (resp.statusCode == 404) {
        return CapsuleLinkCheckError(
          l10n.capsuleWidgetUnsupportedServer,
          unsupportedEndpoint: true,
        );
      }
      if (resp.statusCode == 401 || resp.statusCode == 403) {
        return CapsuleLinkCheckError(
          _errorDetail(resp) ?? l10n.chatCapsuleUploadDenied,
        );
      }
      if (resp.statusCode < 200 || resp.statusCode >= 300) {
        return CapsuleLinkCheckError(
          _errorDetail(resp) ?? l10n.capsuleWidgetLinkCheckFailed,
        );
      }

      final decoded = jsonDecode(utf8.decode(resp.bodyBytes));
      if (decoded is! Map) {
        return CapsuleLinkCheckError(l10n.capsuleWidgetLinkCheckFailed);
      }
      final kind = decoded['kind'];
      if (kind == 'folder') {
        final rawItems = decoded['items'];
        final items = <CapsuleLinkItem>[];
        if (rawItems is List) {
          for (final raw in rawItems) {
            if (raw is! Map) continue;
            final itemPath = raw['path'];
            final itemName = raw['name'];
            if (itemPath is! String || itemName is! String) continue;
            items.add(
              CapsuleLinkItem(
                path: itemPath,
                name: itemName,
                size: raw['size'] is num ? (raw['size'] as num).toInt() : 0,
                mime: raw['mime'] is String ? raw['mime'] as String : null,
                recording: raw['recording'] == true,
                audioOnly: raw['audio_only'] == true,
              ),
            );
          }
        }
        return CapsuleLinkCheckOk(
          CapsuleLinkCheckResult(
            kind: 'folder',
            path: decoded['path'] is String ? decoded['path'] as String : null,
            recording: items.any((i) => i.recording),
            items: items,
          ),
        );
      }
      if (kind == 'file') {
        return CapsuleLinkCheckOk(
          CapsuleLinkCheckResult(
            kind: 'file',
            path: decoded['path'] is String ? decoded['path'] as String : null,
            name: decoded['name'] is String ? decoded['name'] as String : '',
            size: decoded['size'] is num ? (decoded['size'] as num).toInt() : 0,
            mime: decoded['mime'] is String ? decoded['mime'] as String : null,
            recording: decoded['recording'] == true,
          ),
        );
      }
      return CapsuleLinkCheckError(l10n.capsuleWidgetLinkCheckFailed);
    } catch (e) {
      Logs().w('[CapsuleWidget] link check failed: $e');
      return CapsuleLinkCheckError(l10n.capsuleWidgetLinkCheckFailed);
    }
  }

  /// Создать капсулу по публичной ссылке Яндекс.Диска (`/liza/chat-capsules/uploads/link`).
  Future<CapsuleUploadOutcome> createFromLink({
    required Room room,
    required String url,
    required L10n l10n,
    String? path,
    bool force = false,
    http.Client? httpClient,
  }) async {
    final trimmed = url.trim();
    if (trimmed.isEmpty) {
      return CapsuleUploadError(l10n.capsuleWidgetLinkEmptyError);
    }
    final req = _requestBase(room);
    if (req == null) {
      return CapsuleUploadError(l10n.chatCapsuleUploadDenied);
    }
    final client = httpClient ?? room.client.httpClient;
    try {
      final resp = await client
          .post(
            _uri(req.base, '/link', {'room_id': room.id}),
            headers: {
              ...req.headers,
              'Content-Type': 'application/json',
            },
            body: jsonEncode({
              'url': trimmed,
              if (path != null && path.isNotEmpty) 'path': path,
              'force': force,
            }),
          )
          .timeout(const Duration(seconds: 30));

      if (resp.statusCode == 404) {
        return CapsuleUploadError(
          l10n.capsuleWidgetUnsupportedServer,
          unsupportedEndpoint: true,
        );
      }
      if (resp.statusCode == 401 || resp.statusCode == 403) {
        return CapsuleUploadError(
          _errorDetail(resp) ?? l10n.chatCapsuleUploadDenied,
        );
      }
      if (resp.statusCode == 409) {
        return CapsuleUploadConflict(
          message: _errorDetail(resp) ?? l10n.capsuleWidgetDuplicate,
          capsuleId: _conflictCapsuleId(resp),
        );
      }
      if (resp.statusCode < 200 || resp.statusCode >= 300) {
        return CapsuleUploadError(
          _errorDetail(resp) ?? l10n.capsuleWidgetLinkCreateFailed,
        );
      }

      final doneBody = jsonDecode(utf8.decode(resp.bodyBytes));
      if (doneBody is! Map || doneBody['capsule_id'] is! String) {
        return CapsuleUploadError(l10n.capsuleWidgetLinkCreateFailed);
      }
      return CapsuleUploadDone(doneBody['capsule_id'] as String);
    } catch (e) {
      Logs().w('[CapsuleWidget] create from link failed: $e');
      return CapsuleUploadError(l10n.capsuleWidgetLinkCreateFailed);
    }
  }

  Future<CapsuleUploadOutcome?> _sendFileChunks({
    required http.Client client,
    required ({Uri base, Map<String, String> headers}) req,
    required String roomId,
    required String uploadId,
    required XFile file,
    required int fileSize,
    required int chunkSize,
    required void Function(int delta) onChunkDone,
    required bool Function() isCancelled,
    required L10n l10n,
  }) async {
    var offset = 0;
    while (offset < fileSize) {
      if (isCancelled()) return const CapsuleUploadCancelled();
      final end = math.min(offset + chunkSize, fileSize);
      final bytes = await _readSlice(file, offset, end);
      if (bytes.isEmpty) {
        return CapsuleUploadError(l10n.capsuleWidgetEmptyFile);
      }

      final attempts = math.max(1, maxChunkAttempts);
      CapsuleUploadOutcome? lastErr;
      var delivered = false;

      for (var attempt = 1; attempt <= attempts; attempt++) {
        if (isCancelled()) return const CapsuleUploadCancelled();
        try {
          final resp = await client
              .post(
                _uri(req.base, '/$uploadId/chunk', {
                  'room_id': roomId,
                  'offset': '$offset',
                }),
                headers: {
                  ...req.headers,
                  'Content-Type': 'application/octet-stream',
                },
                body: bytes,
              )
              .timeout(const Duration(seconds: 120));
          if (isCancelled()) return const CapsuleUploadCancelled();
          if (resp.statusCode >= 200 && resp.statusCode < 300) {
            delivered = true;
            break;
          }
          lastErr = CapsuleUploadError(
            _errorDetail(resp) ?? l10n.capsuleWidgetUploadFailed,
          );
          if (!_isRetryableStatus(resp.statusCode)) {
            return lastErr;
          }
        } on TimeoutException {
          if (isCancelled()) return const CapsuleUploadCancelled();
          lastErr = CapsuleUploadError(l10n.capsuleWidgetUploadFailed);
        } on http.ClientException {
          if (isCancelled()) return const CapsuleUploadCancelled();
          lastErr = CapsuleUploadError(l10n.capsuleWidgetUploadFailed);
        }

        if (attempt < attempts && retryBaseDelay > Duration.zero) {
          await Future<void>.delayed(retryBaseDelay * (1 << (attempt - 1)));
        }
      }

      if (!delivered) {
        return lastErr ?? CapsuleUploadError(l10n.capsuleWidgetUploadFailed);
      }

      onChunkDone(bytes.length);
      offset = end;
    }
    return null;
  }
}

/// Токены корпоративной дизайн-системы ANT Prodamus Studio 2
/// (`docs.liza.ru/api/skills/widgets` / `WidgetShowcase.css`).
class _StudioTokens {
  final Color bg;
  final Color sub;
  final Color fg;
  final Color mut;
  final Color bd;
  final Color primary;
  final Color primaryFg;
  final Color primarySoft;
  final Color ok;
  final Color okBg;
  final Color warn;
  final Color warnBg;
  final Color err;
  final Color errBg;

  const _StudioTokens({
    required this.bg,
    required this.sub,
    required this.fg,
    required this.mut,
    required this.bd,
    required this.primary,
    required this.primaryFg,
    required this.primarySoft,
    required this.ok,
    required this.okBg,
    required this.warn,
    required this.warnBg,
    required this.err,
    required this.errBg,
  });

  static const light = _StudioTokens(
    bg: Color(0xFFFFFFFF),
    sub: Color(0xFFF9FAFB),
    fg: Color(0xFF0C111D),
    mut: Color(0xFF667085),
    bd: Color(0xFFEAECF0),
    primary: Color(0xFF5720B7),
    primaryFg: Color(0xFFFFFFFF),
    primarySoft: Color(0xFFECE9FE),
    ok: Color(0xFF14784F),
    okBg: Color(0xFFEAF5EE),
    warn: Color(0xFF9D5D0A),
    warnBg: Color(0xFFFEF6DB),
    err: Color(0xFFB42318),
    errBg: Color(0xFFFDECEE),
  );

  static const dark = _StudioTokens(
    bg: Color(0xFF2B2B2B),
    sub: Color(0xFF242424),
    fg: Color(0xFFF0EDF7),
    mut: Color(0xFFA6A3B0),
    bd: Color(0xFF3D3D42),
    primary: Color(0xFFC4AAFF),
    primaryFg: Color(0xFF191B1F),
    primarySoft: Color(0xFF36363D),
    ok: Color(0xFF80D8A1),
    okBg: Color(0xFF1E3529),
    warn: Color(0xFFF5CA5A),
    warnBg: Color(0xFF3A3019),
    err: Color(0xFFF97066),
    errBg: Color(0xFF3D2228),
  );

  static _StudioTokens of(BuildContext context) =>
      Theme.of(context).brightness == Brightness.dark ? dark : light;
}

class _DashedRRectPainter extends CustomPainter {
  static const double _dashLength = 6;
  static const double _gapLength = 4;

  final Color color;
  final double radius;
  final double strokeWidth;

  const _DashedRRectPainter({
    required this.color,
    this.radius = 12,
    this.strokeWidth = 1.5,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..strokeWidth = strokeWidth
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round;
    final rect = Offset.zero & size;
    final rrect = RRect.fromRectAndRadius(
      rect.deflate(strokeWidth / 2),
      Radius.circular(radius),
    );
    final path = Path()..addRRect(rrect);
    for (final metric in path.computeMetrics()) {
      var distance = 0.0;
      while (distance < metric.length) {
        final next = math.min(distance + _dashLength, metric.length);
        canvas.drawPath(metric.extractPath(distance, next), paint);
        distance = next + _gapLength;
      }
    }
  }

  @override
  bool shouldRepaint(_DashedRRectPainter oldDelegate) =>
      oldDelegate.color != color ||
      oldDelegate.radius != radius ||
      oldDelegate.strokeWidth != strokeWidth;
}

enum _CapsuleStage { pick, uploadingBase, conflict, attachments, done, error }

enum _UploadMode { file, link }

enum _AttachmentStatus { pending, uploading, done, error }

class _AttachmentEntry {
  final String id;
  final XFile file;
  final String name;
  final int size;
  _AttachmentStatus status = _AttachmentStatus.pending;
  int sentBytes = 0;
  int totalBytes;
  bool completing = false;
  String? error;

  _AttachmentEntry({
    required this.id,
    required this.file,
    required this.name,
    required this.size,
  }) : totalBytes = size;
}

/// Встроенный в ленту чата виджет создания капсулы по стандарту виджетов Лизы
/// (`ANT Prodamus Studio 2`, формат `card`, макс. ширина 400 px).
/// Работает 1 в 1 с основным окном Капсул: шаг 1 (ровно 1 файл-основа) →
/// шаг 2 (необязательные вложения с точечным повтором).
class CapsuleUploadWidget extends StatefulWidget {
  final Room room;
  final bool isDragging;
  final VoidCallback onClose;
  final CapsuleChatUploader uploader;
  final CapsuleFilePicker? filePicker;
  final CapsuleFilePicker? attachmentPicker;
  final CapsuleOpener? onOpenCapsule;
  final CapsuleFallbackOpener? onFallbackMiniApp;

  const CapsuleUploadWidget({
    required this.room,
    required this.onClose,
    this.isDragging = false,
    this.uploader = const CapsuleChatUploader(),
    this.filePicker,
    this.attachmentPicker,
    this.onOpenCapsule,
    this.onFallbackMiniApp,
    super.key,
  });

  @override
  State<CapsuleUploadWidget> createState() => CapsuleUploadWidgetState();
}

class CapsuleUploadWidgetState extends State<CapsuleUploadWidget> {
  _CapsuleStage _stage = _CapsuleStage.pick;
  _UploadMode _mode = _UploadMode.file;
  XFile? _pendingBaseFile;
  String _baseFileName = '';
  int _sentBytes = 0;
  int _totalBytes = 0;
  bool _completing = false;
  bool _cancelled = false;
  bool _picking = false;
  String? _inlineHint;
  String? _message;
  String? _capsuleId;
  bool _unsupportedServer = false;

  final _linkController = TextEditingController();
  bool _linkChecking = false;
  bool _linkCreating = false;
  CapsuleLinkCheckResult? _linkChecked;
  String? _linkSelectedPath;
  String? _linkError;
  String? _pendingLinkUrl;
  String? _pendingLinkPath;

  final List<_AttachmentEntry> _attachments = [];
  int _attachmentSeq = 0;
  bool _drainingAttachments = false;
  bool _attachmentsCancelled = false;

  @override
  void dispose() {
    _linkController.dispose();
    super.dispose();
  }

  CapsuleLinkItem? get _selectedLinkItem {
    final checked = _linkChecked;
    if (checked == null || checked.kind != 'folder') return null;
    for (final item in checked.items) {
      if (item.path == _linkSelectedPath) return item;
    }
    return null;
  }

  bool get _isLinkReady {
    final checked = _linkChecked;
    if (checked == null) return false;
    if (checked.kind == 'file') {
      return checked.recording && checked.isVideoFile;
    }
    final item = _selectedLinkItem;
    return item != null && item.recording && item.isVideo;
  }

  /// True, пока виджет готов принять перетаскивание файлов вместо `SendFileDialog`.
  bool get acceptingDrop => _stage != _CapsuleStage.uploadingBase;

  bool get _hasActiveAttachment => _attachments.any(
    (entry) =>
        entry.status == _AttachmentStatus.uploading ||
        entry.status == _AttachmentStatus.pending,
  );

  Future<void> handleDroppedFiles(List<XFile> files) async {
    if (files.isEmpty || _stage == _CapsuleStage.uploadingBase) return;
    if (_stage == _CapsuleStage.attachments && _capsuleId != null) {
      await _enqueueAttachments(files);
      return;
    }
    if (files.length > 1) {
      final l10n = L10n.of(context);
      setState(() {
        _stage = _CapsuleStage.pick;
        _mode = _UploadMode.file;
        _inlineHint = l10n.capsuleWidgetMultiBaseHint;
        _pendingBaseFile = null;
        _message = null;
      });
      return;
    }
    setState(() => _mode = _UploadMode.file);
    await _startBaseUpload(files.first);
  }

  Future<List<XFile>?> _pickFromDevice({required bool allowMultiple}) async {
    final result = await FilePicker.platform.pickFiles(
      allowMultiple: allowMultiple,
      withData: kIsWeb,
      withReadStream: false,
    );
    if (result == null || result.files.isEmpty) return null;
    return [
      for (final file in result.files)
        if (file.bytes != null)
          XFile.fromData(file.bytes!, name: file.name, length: file.size)
        else if (file.path != null && file.path!.isNotEmpty)
          XFile(file.path!, name: file.name, length: file.size),
    ];
  }

  Future<void> _pickBaseFile() async {
    if (_stage == _CapsuleStage.uploadingBase || _picking) return;
    _picking = true;
    List<XFile>? picked;
    try {
      final picker = widget.filePicker;
      if (picker != null) {
        picked = await picker();
      } else {
        picked = await _pickFromDevice(allowMultiple: false);
      }
    } finally {
      _picking = false;
    }
    if (!mounted || picked == null || picked.isEmpty) return;
    if (picked.length > 1) {
      final l10n = L10n.of(context);
      setState(() {
        _stage = _CapsuleStage.pick;
        _inlineHint = l10n.capsuleWidgetMultiBaseHint;
        _pendingBaseFile = null;
        _message = null;
      });
      return;
    }
    await _startBaseUpload(picked.first);
  }

  Future<void> _pickAttachments() async {
    if (_stage != _CapsuleStage.attachments || _capsuleId == null || _picking) {
      return;
    }
    _picking = true;
    List<XFile>? picked;
    try {
      final picker = widget.attachmentPicker ?? widget.filePicker;
      if (picker != null) {
        picked = await picker();
      } else {
        picked = await _pickFromDevice(allowMultiple: true);
      }
    } finally {
      _picking = false;
    }
    if (!mounted || picked == null || picked.isEmpty) return;
    await _enqueueAttachments(picked);
  }

  Future<void> _startBaseUpload(XFile file, {bool force = false}) async {
    final l10n = L10n.of(context);
    final name = CapsuleChatUploader.safeFileName(file);
    final length = await file.length();
    if (!mounted) return;
    final validationError = validateCapsuleBaseFile(name, length, l10n);
    if (validationError != null) {
      setState(() {
        _stage = _CapsuleStage.pick;
        _inlineHint = validationError;
        _pendingBaseFile = null;
        _message = null;
      });
      return;
    }

    setState(() {
      _pendingBaseFile = file;
      _pendingLinkUrl = null;
      _pendingLinkPath = null;
      _baseFileName = name;
      _stage = _CapsuleStage.uploadingBase;
      _sentBytes = 0;
      _totalBytes = length;
      _completing = false;
      _cancelled = false;
      _inlineHint = null;
      _message = null;
      _capsuleId = null;
      _unsupportedServer = false;
      _attachments.clear();
      _attachmentsCancelled = false;
    });

    final outcome = await widget.uploader.uploadBaseFile(
      room: widget.room,
      file: file,
      l10n: l10n,
      force: force,
      isCancelled: () => _cancelled || !mounted,
      onProgress: (sent, total, {bool completing = false}) {
        if (!mounted || _cancelled) return;
        setState(() {
          _sentBytes = sent;
          _totalBytes = total;
          _completing = completing;
        });
      },
    );

    if (!mounted) return;
    switch (outcome) {
      case CapsuleUploadDone(:final capsuleId):
        setState(() {
          _stage = _CapsuleStage.attachments;
          _capsuleId = capsuleId;
          _attachments.clear();
          _attachmentsCancelled = false;
        });
      case CapsuleUploadConflict(:final message, :final capsuleId):
        setState(() {
          _stage = _CapsuleStage.conflict;
          _message = message;
          _capsuleId = capsuleId;
        });
      case CapsuleUploadError(:final message, :final unsupportedEndpoint):
        setState(() {
          _stage = _CapsuleStage.error;
          _message = message;
          _unsupportedServer = unsupportedEndpoint;
        });
      case CapsuleUploadCancelled():
        setState(() {
          _stage = _CapsuleStage.pick;
          _sentBytes = 0;
          _totalBytes = 0;
          _completing = false;
        });
      case CapsuleAttachmentDone():
        break;
    }
  }

  Future<void> _enqueueAttachments(List<XFile> files) async {
    if (_capsuleId == null) return;
    final added = <_AttachmentEntry>[];
    for (final file in files) {
      final size = await file.length();
      added.add(
        _AttachmentEntry(
          id: 'att-${++_attachmentSeq}',
          file: file,
          name: CapsuleChatUploader.safeFileName(file),
          size: size,
        ),
      );
    }
    if (!mounted) return;
    setState(() {
      _attachmentsCancelled = false;
      _attachments.addAll(added);
    });
    await _drainAttachments();
  }

  Future<void> _drainAttachments() async {
    if (_drainingAttachments || _capsuleId == null) return;
    _drainingAttachments = true;
    final capsuleId = _capsuleId!;
    try {
      while (mounted && !_attachmentsCancelled) {
        final nextIndex = _attachments.indexWhere(
          (entry) => entry.status == _AttachmentStatus.pending,
        );
        if (nextIndex < 0) break;
        final entry = _attachments[nextIndex];
        final l10n = L10n.of(context);
        setState(() {
          entry.status = _AttachmentStatus.uploading;
          entry.error = null;
          entry.sentBytes = 0;
          entry.completing = false;
        });

        final outcome = await widget.uploader.uploadAttachment(
          room: widget.room,
          capsuleId: capsuleId,
          file: entry.file,
          l10n: l10n,
          isCancelled: () => _attachmentsCancelled || !mounted,
          onProgress: (sent, total, {bool completing = false}) {
            if (!mounted || _attachmentsCancelled) return;
            setState(() {
              entry.sentBytes = sent;
              entry.totalBytes = total;
              entry.completing = completing;
            });
          },
        );

        if (!mounted) return;
        switch (outcome) {
          case CapsuleAttachmentDone():
            setState(() {
              entry.status = _AttachmentStatus.done;
              entry.sentBytes = entry.totalBytes;
              entry.completing = false;
              entry.error = null;
            });
          case CapsuleUploadError(:final message):
            setState(() {
              entry.status = _AttachmentStatus.error;
              entry.completing = false;
              entry.error = message;
            });
          case CapsuleUploadCancelled():
            setState(() {
              entry.status = _AttachmentStatus.error;
              entry.completing = false;
              entry.error = l10n.capsuleWidgetUploadFailed;
            });
          case CapsuleUploadDone() || CapsuleUploadConflict():
            setState(() {
              entry.status = _AttachmentStatus.error;
              entry.completing = false;
              entry.error = l10n.capsuleWidgetUploadFailed;
            });
        }
      }
    } finally {
      _drainingAttachments = false;
    }
  }

  void _retryAttachment(String entryId) {
    final index = _attachments.indexWhere((e) => e.id == entryId);
    if (index < 0) return;
    setState(() {
      final entry = _attachments[index];
      entry.status = _AttachmentStatus.pending;
      entry.error = null;
      entry.sentBytes = 0;
      entry.completing = false;
      _attachmentsCancelled = false;
    });
    unawaited(_drainAttachments());
  }

  void _removeAttachment(String entryId) {
    setState(() {
      _attachments.removeWhere(
        (e) => e.id == entryId && e.status != _AttachmentStatus.uploading,
      );
    });
  }

  void _skipAttachments() {
    if (_hasActiveAttachment) return;
    setState(() {
      _stage = _CapsuleStage.done;
    });
  }

  void _cancelBaseUpload() {
    if (_stage != _CapsuleStage.uploadingBase) return;
    setState(() => _cancelled = true);
  }

  void _closeWidget() {
    if (_stage == _CapsuleStage.uploadingBase) {
      _cancelled = true;
    } else if (_stage == _CapsuleStage.attachments) {
      // На шаге 2 капсула уже создана: останавливаем только активную отправку вложений,
      // саму капсулу на сервере не отменяем.
      _attachmentsCancelled = true;
    }
    widget.onClose();
  }

  void _resetToPick() {
    setState(() {
      _stage = _CapsuleStage.pick;
      _pendingBaseFile = null;
      _baseFileName = '';
      _sentBytes = 0;
      _totalBytes = 0;
      _completing = false;
      _inlineHint = null;
      _message = null;
      _capsuleId = null;
      _unsupportedServer = false;
      _linkChecking = false;
      _linkCreating = false;
      _linkChecked = null;
      _linkSelectedPath = null;
      _linkError = null;
      _pendingLinkUrl = null;
      _pendingLinkPath = null;
      _linkController.clear();
      _attachments.clear();
      _attachmentsCancelled = false;
    });
  }

  Future<void> _checkLink() async {
    if (_linkChecking || _linkCreating) return;
    final l10n = L10n.of(context);
    final url = _linkController.text.trim();
    if (url.isEmpty) {
      setState(() {
        _linkError = l10n.capsuleWidgetLinkEmptyError;
        _linkChecked = null;
        _linkSelectedPath = null;
      });
      return;
    }
    setState(() {
      _linkChecking = true;
      _linkError = null;
      _linkChecked = null;
      _linkSelectedPath = null;
    });

    final outcome = await widget.uploader.checkLink(
      room: widget.room,
      url: url,
      l10n: l10n,
    );
    if (!mounted) return;
    switch (outcome) {
      case CapsuleLinkCheckOk(:final result):
        String? selectedPath;
        String? err;
        if (result.kind == 'file') {
          selectedPath = result.path;
          if (!result.recording) {
            err = l10n.capsuleWidgetLinkNotRecording;
          } else if (!result.isVideoFile) {
            err = l10n.capsuleWidgetLinkNeedVideo;
          }
        } else {
          CapsuleLinkItem? first;
          for (final item in result.items) {
            if (item.recording && !item.audioOnly && item.isVideo) {
              first = item;
              break;
            }
          }
          first ??= result.items.cast<CapsuleLinkItem?>().firstWhere(
            (i) => i != null && i.recording,
            orElse: () => null,
          );
          first ??= result.items.isNotEmpty ? result.items.first : null;
          selectedPath = first?.path;
        }
        setState(() {
          _linkChecking = false;
          _linkChecked = result;
          _linkSelectedPath = selectedPath;
          _linkError = err;
        });
      case CapsuleLinkCheckError(:final message, :final unsupportedEndpoint):
        if (unsupportedEndpoint) {
          setState(() {
            _linkChecking = false;
            _stage = _CapsuleStage.error;
            _message = message;
            _unsupportedServer = true;
          });
        } else {
          setState(() {
            _linkChecking = false;
            _linkError = message;
          });
        }
    }
  }

  Future<void> _createFromLink({bool force = false}) async {
    if (_linkChecking || _linkCreating) return;
    final l10n = L10n.of(context);
    final url = force ? (_pendingLinkUrl ?? '') : _linkController.text.trim();
    final path = force
        ? _pendingLinkPath
        : (_linkChecked?.kind == 'folder' ? _linkSelectedPath : null);
    if (url.isEmpty) return;
    if (!force && !_isLinkReady) return;

    final displayName = _linkChecked?.kind == 'folder'
        ? (_selectedLinkItem?.name ?? url)
        : (_linkChecked?.name?.isNotEmpty == true ? _linkChecked!.name! : url);

    setState(() {
      _linkCreating = true;
      _linkError = null;
      _pendingBaseFile = null;
      _pendingLinkUrl = url;
      _pendingLinkPath = path;
      _baseFileName = displayName;
      _unsupportedServer = false;
      _message = null;
    });

    final outcome = await widget.uploader.createFromLink(
      room: widget.room,
      url: url,
      path: path,
      l10n: l10n,
      force: force,
    );
    if (!mounted) return;
    switch (outcome) {
      case CapsuleUploadDone(:final capsuleId):
        setState(() {
          _linkCreating = false;
          _stage = _CapsuleStage.attachments;
          _capsuleId = capsuleId;
          _attachments.clear();
          _attachmentsCancelled = false;
        });
      case CapsuleUploadConflict(:final message, :final capsuleId):
        setState(() {
          _linkCreating = false;
          _stage = _CapsuleStage.conflict;
          _message = message;
          _capsuleId = capsuleId;
        });
      case CapsuleUploadError(:final message, :final unsupportedEndpoint):
        if (unsupportedEndpoint || force) {
          setState(() {
            _linkCreating = false;
            _stage = _CapsuleStage.error;
            _message = message;
            _unsupportedServer = unsupportedEndpoint;
          });
        } else {
          setState(() {
            _linkCreating = false;
            _linkError = message;
          });
        }
      case CapsuleUploadCancelled() || CapsuleAttachmentDone():
        setState(() => _linkCreating = false);
    }
  }

  Future<void> _openCapsule(String capsuleId) async {
    final opener = widget.onOpenCapsule;
    if (opener != null) {
      await opener(context, widget.room, capsuleId);
      return;
    }
    await openChatCapsules(
      context,
      widget.room,
      const ChatCapsules('capsules', []),
      '?capsule=${Uri.encodeQueryComponent(capsuleId)}'
      '&room=${Uri.encodeQueryComponent(widget.room.id)}',
    );
  }

  Future<void> _openFallbackMiniApp() async {
    final opener = widget.onFallbackMiniApp;
    if (opener != null) {
      await opener(context, widget.room);
      return;
    }
    await openChatCapsuleUpload(context, widget.room);
  }

  static String _formatBytes(int bytes) {
    if (bytes < 1024) return '$bytes Б';
    final kb = bytes / 1024;
    if (kb < 1024) return '${kb.toStringAsFixed(1)} КБ';
    final mb = kb / 1024;
    if (mb < 1024) return '${mb.toStringAsFixed(1)} МБ';
    return '${(mb / 1024).toStringAsFixed(2)} ГБ';
  }

  Widget _pill({
    required String label,
    required Color background,
    required Color foreground,
  }) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
    decoration: BoxDecoration(
      color: background,
      borderRadius: BorderRadius.circular(999),
    ),
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 6,
          height: 6,
          decoration: BoxDecoration(color: foreground, shape: BoxShape.circle),
        ),
        const SizedBox(width: 6),
        Text(
          label,
          style: TextStyle(
            color: foreground,
            fontSize: 12,
            fontWeight: FontWeight.w600,
          ),
        ),
      ],
    ),
  );

  @override
  Widget build(BuildContext context) {
    final tokens = _StudioTokens.of(context);
    final l10n = L10n.of(context);
    final isDragHighlight = widget.isDragging && acceptingDrop;
    final isCreated =
        _stage == _CapsuleStage.attachments || _stage == _CapsuleStage.done;
    final stepText = switch (_stage) {
      _CapsuleStage.pick ||
      _CapsuleStage.uploadingBase ||
      _CapsuleStage.conflict ||
      _CapsuleStage.error => l10n.capsuleWidgetStep1Badge,
      _CapsuleStage.attachments => l10n.capsuleWidgetStep2Badge,
      _CapsuleStage.done => null,
    };
    final title = _stage == _CapsuleStage.attachments
        ? l10n.capsuleWidgetAttachmentsTitle
        : l10n.createCapsule;
    final subtitle = _stage == _CapsuleStage.attachments
        ? l10n.capsuleWidgetAttachmentsSubtitle
        : _stage == _CapsuleStage.pick && _mode == _UploadMode.link
        ? l10n.capsuleWidgetLinkSubtitle
        : l10n.capsuleWidgetSubtitle;

    return Container(
      width: double.infinity,
      alignment: Alignment.center,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: LizaThemes.maxTimelineWidth),
        child: Align(
          alignment: Alignment.centerLeft,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 400),
            child: Material(
              key: const ValueKey('capsule-upload-widget'),
              color: tokens.bg,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(16),
                side: BorderSide(color: tokens.bd),
              ),
              clipBehavior: Clip.antiAlias,
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Expanded(
                          child: Wrap(
                            spacing: 6,
                            runSpacing: 6,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: [
                              _pill(
                                label: isCreated
                                    ? l10n.capsuleWidgetDoneBadge
                                    : l10n.capsuleWidgetBadge,
                                background: isCreated
                                    ? tokens.okBg
                                    : tokens.primarySoft,
                                foreground: isCreated
                                    ? tokens.ok
                                    : tokens.primary,
                              ),
                              if (stepText != null)
                                Container(
                                  key: const ValueKey('capsule-upload-step'),
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 8,
                                    vertical: 4,
                                  ),
                                  decoration: BoxDecoration(
                                    color: tokens.sub,
                                    borderRadius: BorderRadius.circular(999),
                                    border: Border.all(color: tokens.bd),
                                  ),
                                  child: Text(
                                    stepText,
                                    style: TextStyle(
                                      color: tokens.mut,
                                      fontSize: 11.5,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ),
                            ],
                          ),
                        ),
                        IconButton(
                          key: const ValueKey('capsule-upload-close'),
                          tooltip: l10n.close,
                          onPressed: _closeWidget,
                          visualDensity: VisualDensity.compact,
                          padding: EdgeInsets.zero,
                          constraints: const BoxConstraints(
                            minWidth: 32,
                            minHeight: 32,
                          ),
                          icon: Icon(Icons.close, size: 18, color: tokens.mut),
                        ),
                      ],
                    ),
                    const SizedBox(height: 10),
                    Text(
                      title,
                      style: TextStyle(
                        color: tokens.fg,
                        fontSize: 16,
                        fontWeight: FontWeight.w700,
                        letterSpacing: -0.2,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      subtitle,
                      style: TextStyle(
                        color: tokens.mut,
                        fontSize: 12.5,
                        height: 1.35,
                      ),
                    ),
                    const SizedBox(height: 14),
                    _buildBody(tokens, l10n, isDragHighlight),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildBody(
    _StudioTokens tokens,
    L10n l10n,
    bool isDragHighlight,
  ) => switch (_stage) {
    _CapsuleStage.pick => _buildPickStep(tokens, l10n, isDragHighlight),
    _CapsuleStage.uploadingBase => _buildUploading(tokens, l10n),
    _CapsuleStage.conflict => _buildConflict(tokens, l10n),
    _CapsuleStage.attachments => _buildAttachments(
      tokens,
      l10n,
      isDragHighlight,
    ),
    _CapsuleStage.done => _buildDone(tokens, l10n),
    _CapsuleStage.error => _buildError(tokens, l10n),
  };

  Widget _buildPickStep(
    _StudioTokens tokens,
    L10n l10n,
    bool isDragHighlight,
  ) => Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      _buildModeSwitcher(tokens, l10n),
      const SizedBox(height: 12),
      if (_mode == _UploadMode.file)
        _buildDropzone(tokens, l10n, isDragHighlight)
      else
        _buildLinkForm(tokens, l10n),
    ],
  );

  Widget _buildModeSwitcher(_StudioTokens tokens, L10n l10n) {
    Widget tab({
      required Key key,
      required bool active,
      required IconData icon,
      required String label,
      required VoidCallback onTap,
    }) => OutlinedButton.icon(
      key: key,
      onPressed: onTap,
      icon: Icon(icon, size: 15),
      label: Text(label),
      style: OutlinedButton.styleFrom(
        backgroundColor: active ? tokens.primarySoft : Colors.transparent,
        foregroundColor: active ? tokens.primary : tokens.mut,
        side: BorderSide(color: active ? tokens.primary : tokens.bd),
        minimumSize: const Size(0, 34),
        padding: const EdgeInsets.symmetric(horizontal: 12),
        textStyle: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
      ),
    );

    return Wrap(
      spacing: 6,
      runSpacing: 6,
      children: [
        tab(
          key: const ValueKey('capsule-upload-tab-file'),
          active: _mode == _UploadMode.file,
          icon: Icons.upload_outlined,
          label: l10n.capsuleWidgetTabFile,
          onTap: () => setState(() {
            _mode = _UploadMode.file;
            _linkError = null;
          }),
        ),
        tab(
          key: const ValueKey('capsule-upload-tab-link'),
          active: _mode == _UploadMode.link,
          icon: Icons.link,
          label: l10n.capsuleWidgetTabLink,
          onTap: () => setState(() {
            _mode = _UploadMode.link;
            _inlineHint = null;
          }),
        ),
      ],
    );
  }

  Widget _buildLinkForm(_StudioTokens tokens, L10n l10n) {
    final busy = _linkChecking || _linkCreating;
    final checked = _linkChecked;

    return Column(
      key: const ValueKey('capsule-upload-link-form'),
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              child: TextField(
                key: const ValueKey('capsule-upload-link-input'),
                controller: _linkController,
                enabled: !busy,
                keyboardType: TextInputType.url,
                textInputAction: TextInputAction.done,
                onChanged: (_) {
                  setState(() {
                    _linkChecked = null;
                    _linkSelectedPath = null;
                    _linkError = null;
                  });
                },
                onSubmitted: (_) => _checkLink(),
                style: TextStyle(color: tokens.fg, fontSize: 12.5),
                decoration: InputDecoration(
                  isDense: true,
                  filled: true,
                  fillColor: tokens.sub,
                  hintText: l10n.capsuleWidgetLinkPlaceholder,
                  hintStyle: TextStyle(color: tokens.mut, fontSize: 12.5),
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 10,
                  ),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(10),
                    borderSide: BorderSide(color: tokens.bd),
                  ),
                  enabledBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(10),
                    borderSide: BorderSide(color: tokens.bd),
                  ),
                  focusedBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(10),
                    borderSide: BorderSide(color: tokens.primary),
                  ),
                ),
              ),
            ),
            const SizedBox(width: 6),
            OutlinedButton(
              key: const ValueKey('capsule-upload-link-check'),
              onPressed: busy || _linkController.text.trim().isEmpty
                  ? null
                  : _checkLink,
              style: OutlinedButton.styleFrom(
                foregroundColor: tokens.fg,
                side: BorderSide(color: tokens.bd),
                minimumSize: const Size(0, 38),
                padding: const EdgeInsets.symmetric(horizontal: 12),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(10),
                ),
              ),
              child: Text(
                _linkChecking
                    ? l10n.capsuleWidgetLinkChecking
                    : l10n.capsuleWidgetLinkCheck,
              ),
            ),
          ],
        ),
        const SizedBox(height: 6),
        Text(
          l10n.capsuleWidgetLinkHint,
          style: TextStyle(color: tokens.mut, fontSize: 11.5, height: 1.35),
        ),
        if (_linkError != null) ...[
          const SizedBox(height: 8),
          Container(
            key: const ValueKey('capsule-upload-link-error'),
            width: double.infinity,
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: tokens.errBg,
              borderRadius: BorderRadius.circular(10),
            ),
            child: Text(
              _linkError!,
              style: TextStyle(
                color: tokens.err,
                fontSize: 12,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ],
        if (checked != null && checked.kind == 'file') ...[
          const SizedBox(height: 8),
          Container(
            key: const ValueKey('capsule-upload-link-file'),
            width: double.infinity,
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            decoration: BoxDecoration(
              color: tokens.sub,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: tokens.bd),
            ),
            child: Row(
              children: [
                Icon(
                  checked.isVideoFile
                      ? Icons.videocam_outlined
                      : Icons.description_outlined,
                  size: 18,
                  color: tokens.primary,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        checked.name ?? '',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: tokens.fg,
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      Text(
                        [
                          _formatBytes(checked.size),
                          if (!checked.recording)
                            l10n.capsuleWidgetLinkNotRecordingTag
                          else if (!checked.isVideoFile)
                            l10n.capsuleWidgetLinkNotVideoTag
                          else
                            l10n.capsuleWidgetLinkVideoTag,
                        ].join(' · '),
                        style: TextStyle(color: tokens.mut, fontSize: 11.5),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ],
        if (checked != null && checked.kind == 'folder') ...[
          const SizedBox(height: 8),
          ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 160),
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  for (final item in checked.items)
                    _buildLinkFolderItem(tokens, l10n, item),
                ],
              ),
            ),
          ),
        ],
        const SizedBox(height: 12),
        FilledButton(
          key: const ValueKey('capsule-upload-link-submit'),
          onPressed: _isLinkReady && !busy ? _createFromLink : null,
          style: FilledButton.styleFrom(
            backgroundColor: tokens.primary,
            foregroundColor: tokens.primaryFg,
            minimumSize: const Size(0, 38),
            padding: const EdgeInsets.symmetric(horizontal: 16),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(10),
            ),
          ),
          child: Text(
            _linkCreating ? l10n.capsuleWidgetLinkCreating : l10n.createCapsule,
          ),
        ),
      ],
    );
  }

  Widget _buildLinkFolderItem(
    _StudioTokens tokens,
    L10n l10n,
    CapsuleLinkItem item,
  ) {
    final selectable = item.recording && item.isVideo;
    final selected = _linkSelectedPath == item.path;
    final meta = <String>[
      _formatBytes(item.size),
      if (!item.recording) l10n.capsuleWidgetLinkNotRecordingTag,
      if (item.recording && !item.isVideo) l10n.capsuleWidgetLinkNotVideoTag,
      if (item.audioOnly) l10n.capsuleWidgetLinkAudioOnlyTag,
    ].join(' · ');

    return InkWell(
      onTap: selectable
          ? () => setState(() => _linkSelectedPath = item.path)
          : null,
      borderRadius: BorderRadius.circular(8),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 4, horizontal: 4),
        child: Row(
          children: [
            Icon(
              selected
                  ? Icons.radio_button_checked
                  : Icons.radio_button_unchecked,
              size: 18,
              color: !selectable
                  ? tokens.bd
                  : selected
                  ? tokens.primary
                  : tokens.mut,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    item.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: selectable ? tokens.fg : tokens.mut,
                      fontSize: 12.5,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  Text(
                    meta,
                    style: TextStyle(color: tokens.mut, fontSize: 11),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildDropzone(
    _StudioTokens tokens,
    L10n l10n,
    bool isDragHighlight,
  ) {
    final borderColor = isDragHighlight
        ? tokens.primary
        : tokens.primary.withValues(alpha: 0.45);
    final fillColor = isDragHighlight ? tokens.primarySoft : tokens.sub;

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (_inlineHint != null) ...[
          Container(
            key: const ValueKey('capsule-upload-inline-error'),
            width: double.infinity,
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: tokens.errBg,
              borderRadius: BorderRadius.circular(10),
            ),
            child: Text(
              _inlineHint!,
              style: TextStyle(
                color: tokens.err,
                fontSize: 12,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
          const SizedBox(height: 10),
        ],
        CustomPaint(
          key: const ValueKey('capsule-upload-dropzone'),
          foregroundPainter: _DashedRRectPainter(
            color: borderColor,
            radius: 12,
            strokeWidth: 1.5,
          ),
          child: Material(
            color: fillColor,
            borderRadius: BorderRadius.circular(12),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              onTap: _pickBaseFile,
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 20,
                ),
                child: SizedBox(
                  width: double.infinity,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Container(
                        width: 40,
                        height: 40,
                        decoration: BoxDecoration(
                          color: tokens.primarySoft,
                          borderRadius: BorderRadius.circular(10),
                          border: Border.all(color: tokens.bd),
                        ),
                        child: Icon(
                          Icons.upload_file_outlined,
                          size: 20,
                          color: tokens.primary,
                        ),
                      ),
                      const SizedBox(height: 10),
                      Text(
                        isDragHighlight
                            ? l10n.capsuleWidgetDropRelease
                            : l10n.capsuleWidgetDropPrompt,
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          color: tokens.fg,
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        l10n.capsuleWidgetFormatsHint,
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          color: tokens.mut,
                          fontSize: 11.5,
                          height: 1.3,
                        ),
                      ),
                      const SizedBox(height: 14),
                      FilledButton(
                        key: const ValueKey('capsule-upload-pick-button'),
                        onPressed: _pickBaseFile,
                        style: FilledButton.styleFrom(
                          backgroundColor: tokens.primary,
                          foregroundColor: tokens.primaryFg,
                          minimumSize: const Size(0, 40),
                          padding: const EdgeInsets.symmetric(horizontal: 18),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(10),
                          ),
                        ),
                        child: Text(l10n.capsuleWidgetPickFile),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildUploading(_StudioTokens tokens, L10n l10n) {
    final ratio = _totalBytes > 0
        ? (_sentBytes / _totalBytes).clamp(0.0, 1.0)
        : 0.0;
    final percent = (ratio * 100).round();
    return Container(
      key: const ValueKey('capsule-upload-progress'),
      width: double.infinity,
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: tokens.sub,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: tokens.bd),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  _baseFileName,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: tokens.fg,
                    fontSize: 13.5,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Text(
                '$percent%',
                style: TextStyle(
                  color: tokens.primary,
                  fontSize: 13,
                  fontWeight: FontWeight.w700,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          ClipRRect(
            borderRadius: BorderRadius.circular(999),
            child: LinearProgressIndicator(
              value: _completing ? null : ratio,
              minHeight: 6,
              backgroundColor: tokens.primarySoft,
              color: tokens.primary,
            ),
          ),
          const SizedBox(height: 8),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Expanded(
                child: Text(
                  _completing
                      ? l10n.capsuleWidgetCompleting
                      : _totalBytes > 0
                      ? '${l10n.capsuleWidgetUploading} ${_formatBytes(_sentBytes)} / ${_formatBytes(_totalBytes)}'
                      : l10n.capsuleWidgetUploading,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: tokens.mut,
                    fontSize: 12,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ),
              TextButton(
                onPressed: _cancelBaseUpload,
                style: TextButton.styleFrom(
                  foregroundColor: tokens.mut,
                  visualDensity: VisualDensity.compact,
                ),
                child: Text(l10n.cancel),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildAttachments(
    _StudioTokens tokens,
    L10n l10n,
    bool isDragHighlight,
  ) {
    final borderColor = isDragHighlight
        ? tokens.primary
        : tokens.primary.withValues(alpha: 0.45);
    final fillColor = isDragHighlight ? tokens.primarySoft : tokens.sub;
    final busy = _hasActiveAttachment;

    return Column(
      key: const ValueKey('capsule-upload-attachments'),
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Container(
          key: const ValueKey('capsule-upload-base-ready'),
          width: double.infinity,
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(
            color: tokens.okBg,
            borderRadius: BorderRadius.circular(10),
          ),
          child: Row(
            children: [
              Icon(Icons.check_circle_outline, size: 18, color: tokens.ok),
              const SizedBox(width: 8),
              Expanded(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      _baseFileName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: tokens.ok,
                        fontSize: 13,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    Text(
                      l10n.capsuleWidgetBaseReady,
                      style: TextStyle(color: tokens.ok, fontSize: 11.5),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 10),
        CustomPaint(
          key: const ValueKey('capsule-upload-attachments-dropzone'),
          foregroundPainter: _DashedRRectPainter(
            color: borderColor,
            radius: 10,
            strokeWidth: 1.5,
          ),
          child: Material(
            color: fillColor,
            borderRadius: BorderRadius.circular(10),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              onTap: _pickAttachments,
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 12,
                ),
                child: Row(
                  children: [
                    Icon(
                      Icons.attach_file,
                      size: 18,
                      color: tokens.primary,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        isDragHighlight
                            ? l10n.capsuleWidgetAttachmentsDropRelease
                            : _attachments.isEmpty
                            ? l10n.capsuleWidgetAttachmentsDropPrompt
                            : l10n.capsuleWidgetAttachmentsAddMore,
                        style: TextStyle(
                          color: tokens.fg,
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    TextButton(
                      key: const ValueKey('capsule-upload-attachments-pick'),
                      onPressed: _pickAttachments,
                      style: TextButton.styleFrom(
                        foregroundColor: tokens.primary,
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                      ),
                      child: Text(l10n.capsuleWidgetAttachmentsPick),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
        if (_attachments.isNotEmpty) ...[
          const SizedBox(height: 10),
          ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 160),
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  for (final entry in _attachments)
                    _buildAttachmentRow(tokens, l10n, entry),
                ],
              ),
            ),
          ),
        ],
        const SizedBox(height: 12),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            if (_attachments.isEmpty) ...[
              FilledButton(
                key: const ValueKey('capsule-upload-attachments-primary-pick'),
                onPressed: busy ? null : _pickAttachments,
                style: FilledButton.styleFrom(
                  backgroundColor: tokens.primary,
                  foregroundColor: tokens.primaryFg,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(10),
                  ),
                ),
                child: Text(l10n.capsuleWidgetAttachmentsPick),
              ),
              OutlinedButton(
                key: const ValueKey('capsule-upload-skip'),
                onPressed: busy ? null : _skipAttachments,
                style: OutlinedButton.styleFrom(
                  foregroundColor: tokens.fg,
                  side: BorderSide(color: tokens.bd),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(10),
                  ),
                ),
                child: Text(l10n.capsuleWidgetSkip),
              ),
            ] else ...[
              if (_capsuleId != null)
                FilledButton(
                  key: const ValueKey('capsule-upload-open'),
                  onPressed: busy ? null : () => _openCapsule(_capsuleId!),
                  style: FilledButton.styleFrom(
                    backgroundColor: tokens.primary,
                    foregroundColor: tokens.primaryFg,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(10),
                    ),
                  ),
                  child: Text(l10n.capsuleWidgetOpenInCapsules),
                ),
              OutlinedButton(
                key: const ValueKey('capsule-upload-finish'),
                onPressed: busy ? null : _skipAttachments,
                style: OutlinedButton.styleFrom(
                  foregroundColor: tokens.fg,
                  side: BorderSide(color: tokens.bd),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(10),
                  ),
                ),
                child: Text(l10n.capsuleWidgetDoneButton),
              ),
            ],
          ],
        ),
      ],
    );
  }

  Widget _buildAttachmentRow(
    _StudioTokens tokens,
    L10n l10n,
    _AttachmentEntry entry,
  ) {
    final ratio = entry.totalBytes > 0
        ? (entry.sentBytes / entry.totalBytes).clamp(0.0, 1.0)
        : 0.0;
    final percent = (ratio * 100).round();

    return Container(
      key: ValueKey('capsule-attachment-row-${entry.id}'),
      width: double.infinity,
      margin: const EdgeInsets.only(bottom: 6),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: entry.status == _AttachmentStatus.error
            ? tokens.errBg
            : tokens.sub,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
          color: entry.status == _AttachmentStatus.error
              ? tokens.err.withValues(alpha: 0.35)
              : tokens.bd,
        ),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      entry.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: tokens.fg,
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    Text(
                      _formatBytes(entry.size),
                      style: TextStyle(color: tokens.mut, fontSize: 11),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              switch (entry.status) {
                _AttachmentStatus.pending => Text(
                  l10n.capsuleWidgetAttachmentPending,
                  style: TextStyle(color: tokens.mut, fontSize: 11.5),
                ),
                _AttachmentStatus.uploading => Text(
                  '$percent%',
                  style: TextStyle(
                    color: tokens.primary,
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
                _AttachmentStatus.done => Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.check, size: 15, color: tokens.ok),
                    const SizedBox(width: 4),
                    Text(
                      l10n.capsuleWidgetAttachmentDone,
                      style: TextStyle(
                        color: tokens.ok,
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                ),
                _AttachmentStatus.error => Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    TextButton(
                      key: ValueKey('capsule-attachment-retry-${entry.id}'),
                      onPressed: () => _retryAttachment(entry.id),
                      style: TextButton.styleFrom(
                        foregroundColor: tokens.primary,
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                      ),
                      child: Text(l10n.retry),
                    ),
                    IconButton(
                      tooltip: l10n.close,
                      onPressed: () => _removeAttachment(entry.id),
                      visualDensity: VisualDensity.compact,
                      padding: EdgeInsets.zero,
                      constraints: const BoxConstraints(
                        minWidth: 24,
                        minHeight: 24,
                      ),
                      icon: Icon(Icons.close, size: 15, color: tokens.mut),
                    ),
                  ],
                ),
              },
            ],
          ),
          if (entry.status == _AttachmentStatus.uploading) ...[
            const SizedBox(height: 6),
            ClipRRect(
              borderRadius: BorderRadius.circular(999),
              child: LinearProgressIndicator(
                value: entry.completing ? null : ratio,
                minHeight: 4,
                backgroundColor: tokens.primarySoft,
                color: tokens.primary,
              ),
            ),
          ],
          if (entry.status == _AttachmentStatus.error &&
              entry.error != null) ...[
            const SizedBox(height: 4),
            Text(
              entry.error!,
              style: TextStyle(color: tokens.err, fontSize: 11.5),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildConflict(_StudioTokens tokens, L10n l10n) => Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Container(
        width: double.infinity,
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: tokens.warnBg,
          borderRadius: BorderRadius.circular(10),
        ),
        child: Text(
          _message ?? l10n.capsuleWidgetDuplicate,
          style: TextStyle(
            color: tokens.warn,
            fontSize: 12.5,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
      const SizedBox(height: 10),
      Wrap(
        spacing: 8,
        runSpacing: 8,
        children: [
          if (_capsuleId != null)
            FilledButton(
              onPressed: () => _openCapsule(_capsuleId!),
              style: FilledButton.styleFrom(
                backgroundColor: tokens.primary,
                foregroundColor: tokens.primaryFg,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(10),
                ),
              ),
              child: Text(l10n.capsuleWidgetOpenExisting),
            ),
          OutlinedButton(
            onPressed: _pendingBaseFile != null
                ? () => _startBaseUpload(_pendingBaseFile!, force: true)
                : _pendingLinkUrl != null
                ? () => _createFromLink(force: true)
                : null,
            style: OutlinedButton.styleFrom(
              foregroundColor: tokens.fg,
              side: BorderSide(color: tokens.bd),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(10),
              ),
            ),
            child: Text(l10n.capsuleWidgetUploadAgain),
          ),
          TextButton(
            onPressed: _resetToPick,
            style: TextButton.styleFrom(foregroundColor: tokens.mut),
            child: Text(l10n.capsuleWidgetAnotherFile),
          ),
        ],
      ),
    ],
  );

  Widget _buildDone(_StudioTokens tokens, L10n l10n) => Column(
    key: const ValueKey('capsule-upload-done'),
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Container(
        width: double.infinity,
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: tokens.okBg,
          borderRadius: BorderRadius.circular(10),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              _baseFileName,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: tokens.ok,
                fontSize: 13,
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(height: 2),
            Text(
              l10n.capsuleWidgetDoneHint,
              style: TextStyle(color: tokens.ok, fontSize: 12),
            ),
          ],
        ),
      ),
      const SizedBox(height: 12),
      Wrap(
        spacing: 8,
        runSpacing: 8,
        children: [
          if (_capsuleId != null)
            FilledButton(
              onPressed: () => _openCapsule(_capsuleId!),
              style: FilledButton.styleFrom(
                backgroundColor: tokens.primary,
                foregroundColor: tokens.primaryFg,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(10),
                ),
              ),
              child: Text(l10n.capsuleWidgetOpenInCapsules),
            ),
          OutlinedButton(
            onPressed: _resetToPick,
            style: OutlinedButton.styleFrom(
              foregroundColor: tokens.fg,
              side: BorderSide(color: tokens.bd),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(10),
              ),
            ),
            child: Text(l10n.capsuleWidgetUploadAnother),
          ),
        ],
      ),
    ],
  );

  Widget _buildError(_StudioTokens tokens, L10n l10n) => Column(
    key: const ValueKey('capsule-upload-error'),
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Container(
        width: double.infinity,
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: tokens.errBg,
          borderRadius: BorderRadius.circular(10),
        ),
        child: Text(
          _message ?? l10n.capsuleWidgetUploadFailed,
          style: TextStyle(
            color: tokens.err,
            fontSize: 12.5,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
      const SizedBox(height: 10),
      Wrap(
        spacing: 8,
        runSpacing: 8,
        children: [
          if (_unsupportedServer)
            FilledButton(
              onPressed: _openFallbackMiniApp,
              style: FilledButton.styleFrom(
                backgroundColor: tokens.primary,
                foregroundColor: tokens.primaryFg,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(10),
                ),
              ),
              child: Text(l10n.capsuleWidgetFallbackOpen),
            )
          else if (_pendingBaseFile != null)
            FilledButton(
              onPressed: () => _startBaseUpload(_pendingBaseFile!),
              style: FilledButton.styleFrom(
                backgroundColor: tokens.primary,
                foregroundColor: tokens.primaryFg,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(10),
                ),
              ),
              child: Text(l10n.retry),
            ),
          OutlinedButton(
            onPressed: _resetToPick,
            style: OutlinedButton.styleFrom(
              foregroundColor: tokens.fg,
              side: BorderSide(color: tokens.bd),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(10),
              ),
            ),
            child: Text(l10n.capsuleWidgetAnotherFile),
          ),
        ],
      ),
    ],
  );
}

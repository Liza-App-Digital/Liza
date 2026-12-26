import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show MethodChannel;
import 'package:matrix/matrix.dart';
import 'package:matrix/encryption/utils/base64_unpadded.dart';
import 'package:path_provider/path_provider.dart';

import 'package:liza/utils/e2ee_media_proxy.dart';
import 'package:liza/utils/playback_correlation.dart';
import 'package:liza/utils/platform_infos.dart';

/// Токен отмены для всех стадий потокового E2EE fallback (AC-20, AC-28).
class E2eeFallbackCancelToken {
  bool _cancelled = false;
  final List<void Function()> _listeners = [];

  bool get isCancelled => _cancelled;

  void addListener(void Function() cb) {
    if (_cancelled) {
      cb();
      return;
    }
    _listeners.add(cb);
  }

  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    for (final cb in List<void Function()>.from(_listeners)) {
      try {
        cb();
      } catch (_) {}
    }
    _listeners.clear();
  }
}

class E2eeFallbackException implements Exception {
  final String code;
  final String detail;
  const E2eeFallbackException(this.code, [this.detail = '']);
  @override
  String toString() =>
      'E2eeFallbackException($code${detail.isEmpty ? '' : ': $detail'})';
}

/// Результат успешного потокового E2EE fallback: временный расшифрованный файл,
/// проверенный по `sha256` шифртекста. Владелец обязан вызвать [dispose] при
/// завершении/отмене воспроизведения.
class E2eeFallbackFile {
  final File file;
  final int bytesWritten;
  final int decryptMs;
  final int httpReqs;
  final int http206;
  final int? lastStatus;

  E2eeFallbackFile({
    required this.file,
    required this.bytesWritten,
    required this.decryptMs,
    required this.httpReqs,
    required this.http206,
    required this.lastStatus,
  });

  Future<void> dispose() async {
    try {
      if (await file.exists()) await file.delete();
    } catch (_) {}
  }
}

/// Безопасный потоковый E2EE fallback после сбоя/таймаута `E2eeMediaProxy`
/// (AC-05, AC-20, AC-28).
///
/// Инварианты:
/// - Читает шифртекст чанками `64 КБ`, считает streaming SHA-256 по шифртексту
///   и потоково расшифровывает AES-256-CTR прямо в приватный временный файл
///   (без удержания всего файла в RAM).
/// - Строго проверяет `Content-Range` (не ослабляет!); поддерживает `200`,
///   `206`, `416` и докачку при обрыве.
/// - Не отдаёт файл плееру до совпадения `sha256` с `content.file.hashes.sha256`.
/// - Проверяет лимит размера (250 МБ mobile / 500 МБ desktop) как по заголовку,
///   так и по фактическому счётчику байт (при неизвестном размере) и ловит `ENOSPC`.
/// - При отмене на любой стадии закрывает HTTP-клиент и удаляет временный файл.
class E2eeStreamingFallback {
  static const int chunkSizeBytes = 64 * 1024;
  static const int maxBytesMobile = 250 * 1024 * 1024;
  static const int maxBytesDesktop = 500 * 1024 * 1024;
  static const int maxResumeRetries = 3;
  static const String _subDirName = 'liza_e2ee_fallback';

  static int get defaultMaxBytes =>
      PlatformInfos.isMobile ? maxBytesMobile : maxBytesDesktop;

  /// Уборка осиротевших временных расшифрованных файлов при старте приложения (P1-8).
  /// Удаляет только файлы старше [minAge], чтобы не задеть активную загрузку,
  /// начатую сразу после старта.
  static Future<void> cleanupStaleFiles({
    Directory? tempDir,
    Duration minAge = const Duration(minutes: 10),
  }) async {
    try {
      final base = tempDir ?? await getTemporaryDirectory();
      final dir = Directory('${base.path}/$_subDirName');
      if (!await dir.exists()) return;
      final cutoff = DateTime.now().subtract(minAge);
      await for (final entity in dir.list()) {
        if (entity is! File) continue;
        try {
          final stat = await entity.stat();
          if (stat.modified.isBefore(cutoff)) {
            await entity.delete();
          }
        } catch (_) {}
      }
    } catch (_) {}
  }

  /// Имя нативного канала свободного места на диске (iOS `AppDelegate.swift`,
  /// Android `MainActivity.kt`) — P1-7 / AC-28.
  static const String storageChannelName = 'liza/storage';
  static const MethodChannel _storageChannel = MethodChannel(storageChannelName);

  /// Опциональный провайдер свободного места на диске (по умолчанию на iOS/Android
  /// подключается нативный `MethodChannel('liza/storage')` через [installNativeDiskSpaceProvider]).
  static Future<int?> Function(String dirPath)? freeDiskBytesProvider;

  /// Подключает нативный провайдер свободного места на iOS/Android (вызывается при старте в `main.dart`).
  static void installNativeDiskSpaceProvider() {
    if (!Platform.isIOS && !Platform.isAndroid) return;
    freeDiskBytesProvider ??= queryNativeFreeDiskBytes;
  }

  /// Проверить свободное место через нативный канал `liza/storage`.
  static Future<int?> queryNativeFreeDiskBytes(String dirPath) async {
    try {
      final v = await _storageChannel
          .invokeMethod<int>('getFreeDiskBytes', {'path': dirPath})
          .timeout(const Duration(seconds: 1));
      return (v != null && v >= 0) ? v : null;
    } catch (_) {
      return null;
    }
  }

  /// Измеряет доступное свободное место (байт) для [dirPath] на desktop POSIX-платформах (P1-7).
  /// На iOS/Android без подключённого нативного [freeDiskBytesProvider] и на Windows
  /// возвращает `null` (защита обеспечивается порогом `maxBytes` и обработкой `ENOSPC`).
  static Future<int?> _probeFreeDiskBytes(String dirPath) async {
    final custom = freeDiskBytesProvider;
    if (custom != null) {
      try {
        return await custom(dirPath);
      } catch (_) {
        return null;
      }
    }
    if (Platform.isWindows ||
        Platform.isIOS ||
        Platform.isAndroid ||
        Platform.environment.containsKey('FLUTTER_TEST')) {
      return null;
    }
    try {
      final res = await Process.run('df', ['-k', dirPath]).timeout(
        const Duration(seconds: 2),
      );
      if (res.exitCode != 0) return null;
      final lines = res.stdout.toString().trim().split('\n');
      if (lines.length < 2) return null;
      final cols = lines.last.trim().split(RegExp(r'\s+'));
      if (cols.length < 4) return null;
      final availKb = int.tryParse(cols[3]);
      return availKb != null && availKb >= 0 ? availKb * 1024 : null;
    } catch (_) {
      return null;
    }
  }

  static bool _isEnospc(FileSystemException fse) {
    final code = fse.osError?.errorCode;
    if (code == 28 || code == 112) return true; // POSIX ENOSPC / Win ERROR_DISK_FULL
    final msg = '${fse.message} ${fse.osError?.message ?? ''}'.toLowerCase();
    return msg.contains('no space') || msg.contains('disk full');
  }

  /// Потоково скачать, проверить SHA-256 и расшифровать E2EE-видео из [event].
  static Future<E2eeFallbackFile> downloadAndDecryptEvent({
    required Event event,
    required E2eeFallbackCancelToken cancelToken,
    String? attemptId,
    int sourceGeneration = 2,
    int? maxBytes,
    Duration stageStallTimeout = const Duration(seconds: 6),
    Duration totalDeadline = const Duration(seconds: 25),
    void Function(int received, int? total)? onProgress,
    HttpClient Function()? httpClientFactory,
    Directory? tempDir,
  }) async {
    final uri = await E2eeMediaProxy.resolveDownloadUri(event);
    final fileMap = event.content.tryGetMap<String, Object?>('file');
    if (fileMap == null) {
      throw const E2eeFallbackException('missing_file_map');
    }
    final keyMap = fileMap.tryGetMap<String, Object?>('key');
    final k = keyMap?.tryGet<String>('k');
    final iv = fileMap.tryGet<String>('iv');
    final hashes = fileMap.tryGetMap<String, Object?>('hashes');
    final expectedSha = hashes?.tryGet<String>('sha256');
    if (k == null || iv == null) {
      throw const E2eeFallbackException('missing_key_or_iv');
    }
    // P0-3 / AC-05: SHA-256 обязателен ДО начала загрузки.
    if (expectedSha == null || expectedSha.trim().isEmpty) {
      throw const E2eeFallbackException('sha256_missing');
    }
    final info = event.content.tryGetMap<String, dynamic>('info');
    final declaredSize = info?.tryGet<int>('size');
    final keyBytes = base64decodeUnpadded(base64.normalize(k));
    final ivBytes = base64decodeUnpadded(base64.normalize(iv));

    return downloadAndDecryptRaw(
      uri: uri,
      homeserverUri: event.room.client.homeserver,
      accessToken: event.room.client.accessToken,
      keyBytes: keyBytes,
      ivBytes: ivBytes,
      expectedSha256B64: expectedSha,
      declaredSize: declaredSize,
      cancelToken: cancelToken,
      attemptId: attemptId,
      sourceGeneration: sourceGeneration,
      maxBytes: maxBytes ?? defaultMaxBytes,
      stageStallTimeout: stageStallTimeout,
      totalDeadline: totalDeadline,
      onProgress: onProgress,
      httpClientFactory: httpClientFactory,
      tempDir: tempDir,
      allowLoopback: false,
    );
  }

  @visibleForTesting
  static Future<E2eeFallbackFile> downloadAndDecryptRaw({
    required Uri uri,
    required Uint8List keyBytes,
    required Uint8List ivBytes,
    required E2eeFallbackCancelToken cancelToken,
    Uri? homeserverUri,
    String? accessToken,
    String? expectedSha256B64,
    int? declaredSize,
    String? attemptId,
    int sourceGeneration = 2,
    int maxBytes = maxBytesMobile,
    Duration stageStallTimeout = const Duration(seconds: 6),
    Duration totalDeadline = const Duration(seconds: 25),
    void Function(int received, int? total)? onProgress,
    HttpClient Function()? httpClientFactory,
    Directory? tempDir,
    int? simulatedFreeDiskBytes,
    bool allowLoopback = true,
  }) async {
    if (cancelToken.isCancelled) {
      throw const E2eeFallbackException('cancelled');
    }
    // P0-3 / AC-05: обязательная проверка целостности — отсутствующий SHA-256 отклоняется до загрузки.
    if (expectedSha256B64 == null || expectedSha256B64.trim().isEmpty) {
      throw const E2eeFallbackException('sha256_missing');
    }
    if (declaredSize != null && declaredSize > maxBytes) {
      throw const E2eeFallbackException('file_too_large');
    }

    final baseDir = tempDir ?? await getTemporaryDirectory();
    final dir = Directory('${baseDir.path}/$_subDirName');
    if (!await dir.exists()) await dir.create(recursive: true);

    // P1-7: реальная проверка свободного места на диске (с запасом 256 МБ)
    // или инъекция в тестах через simulatedFreeDiskBytes.
    final freeBytes = simulatedFreeDiskBytes ?? await _probeFreeDiskBytes(dir.path);
    final needBytes = (declaredSize != null && declaredSize > 0 ? declaredSize : 0) +
        256 * 1024 * 1024;
    if (freeBytes != null && freeBytes < needBytes) {
      throw const E2eeFallbackException('disk_full');
    }

    final suffix = Random.secure().nextInt(1 << 30).toRadixString(16);
    final aidTag = (attemptId ?? 'noaid').replaceAll(RegExp(r'[^a-f0-9]'), '');
    final outFile = File(
      '${dir.path}/fb_${aidTag}_g${sourceGeneration}_${DateTime.now().microsecondsSinceEpoch}_$suffix.mp4',
    );

    final client = (httpClientFactory ?? HttpClient.new)();
    cancelToken.addListener(() => client.close(force: true));

    final overallWatch = Stopwatch()..start();
    final decryptWatch = Stopwatch();
    RandomAccessFile? raf;
    var httpReqs = 0;
    var http206 = 0;
    int? lastStatus;

    void checkLimits() {
      if (cancelToken.isCancelled) {
        throw const E2eeFallbackException('cancelled');
      }
      if (overallWatch.elapsed >= totalDeadline) {
        throw const E2eeFallbackException('fallback_deadline');
      }
    }

    try {
      raf = await outFile.open(mode: FileMode.write);
      final shaCollector = _DigestCollector();
      final shaSink = sha256.startChunkedConversion(shaCollector);

      var offset = 0;
      var encryptedProcessed = 0;
      var pending = <int>[];
      var expectedTotal = (declaredSize != null && declaredSize > 0)
          ? declaredSize
          : null;
      var retriesWithoutProgress = 0;

      while (expectedTotal == null || offset < expectedTotal) {
        checkLimits();
        httpReqs++;
        HttpClientRequest? req;
        StreamIterator<List<int>>? iter;
        final startOffsetThisAttempt = offset;
        try {
          req = await client.getUrl(uri).timeout(stageStallTimeout);
          req.followRedirects = false;
          // P1-6: единая проверка доверенного origin для Authorization + X-Liza-Playback.
          final hdrs = PlaybackCorrelation.buildHeaders(
            targetUri: uri,
            homeserverUri: homeserverUri,
            accessToken: accessToken,
            attemptId: attemptId,
            sourceGeneration: sourceGeneration,
            requestSeq: httpReqs,
            allowLoopback: allowLoopback,
          );
          hdrs.forEach((k, v) => req!.headers.set(k, v));
          if (offset > 0) {
            req.headers.set('range', 'bytes=$offset-');
          }

          final resp = await req.close().timeout(stageStallTimeout);
          lastStatus = resp.statusCode;
          checkLimits();

          int? responseEnd;
          if (resp.statusCode == HttpStatus.ok) {
            if (offset != 0) {
              // Сервер отдал 200 на ненулевой Range — не ослабляем проверку!
              throw const E2eeFallbackException('range_200_on_offset');
            }
            if (resp.contentLength > maxBytes) {
              throw const E2eeFallbackException('file_too_large');
            }
            if (resp.contentLength > 0) {
              if (expectedTotal != null && resp.contentLength != expectedTotal) {
                throw const E2eeFallbackException('size_mismatch');
              }
              expectedTotal ??= resp.contentLength;
              responseEnd = resp.contentLength - 1;
            }
          } else if (resp.statusCode == HttpStatus.partialContent) {
            http206++;
            final cr = resp.headers.value('content-range') ?? '';
            final m = RegExp(r'^bytes (\d+)-(\d+)/(\d+)$').firstMatch(cr);
            if (m == null) {
              throw const E2eeFallbackException('invalid_content_range');
            }
            final crStart = int.parse(m.group(1)!);
            final crEnd = int.parse(m.group(2)!);
            final crTotal = int.parse(m.group(3)!);
            if (crStart != offset ||
                crEnd < crStart ||
                crEnd >= crTotal ||
                (expectedTotal != null && crTotal != expectedTotal)) {
              throw const E2eeFallbackException('invalid_content_range');
            }
            if (crTotal > maxBytes) {
              throw const E2eeFallbackException('file_too_large');
            }
            expectedTotal ??= crTotal;
            responseEnd = crEnd;
          } else if (resp.statusCode == HttpStatus.requestedRangeNotSatisfiable) {
            throw const E2eeFallbackException('http_416');
          } else {
            throw E2eeFallbackException('http_${resp.statusCode}');
          }

          iter = StreamIterator(resp);
          while (true) {
            checkLimits();
            final hasNext = await iter.moveNext().timeout(stageStallTimeout);
            if (!hasNext) break;
            checkLimits();
            final rawChunk = iter.current;
            if (rawChunk.isEmpty) continue;

            // Режем входящие буферы на фиксированные 64 КБ куски для строгого контроля RAM.
            for (var p = 0; p < rawChunk.length; p += chunkSizeBytes) {
              final end = min(p + chunkSizeBytes, rawChunk.length);
              final slice = rawChunk is Uint8List
                  ? Uint8List.sublistView(rawChunk, p, end)
                  : Uint8List.fromList(rawChunk.sublist(p, end));
              if (offset + slice.length > maxBytes) {
                throw const E2eeFallbackException('file_too_large');
              }
              if (responseEnd != null && offset + slice.length > responseEnd + 1) {
                throw const E2eeFallbackException('range_body_overflow');
              }

              shaSink.add(slice);
              offset += slice.length;
              pending.addAll(slice);

              final aligned = (pending.length ~/ 16) * 16;
              if (aligned > 0) {
                final blockBytes = Uint8List.fromList(pending.sublist(0, aligned));
                pending = pending.sublist(aligned);
                decryptWatch.start();
                final chunkIv = E2eeMediaProxy.adjustIv(
                  ivBytes,
                  encryptedProcessed ~/ 16,
                );
                final plain = E2eeMediaProxy.decryptAesCtr(
                  input: blockBytes,
                  key: keyBytes,
                  iv: chunkIv,
                );
                decryptWatch.stop();
                encryptedProcessed += aligned;
                try {
                  await raf.writeFrom(plain);
                } on FileSystemException catch (fse) {
                  throw E2eeFallbackException(
                    _isEnospc(fse) ? 'disk_full' : 'io_write_failed',
                    fse.message,
                  );
                }
              }
              onProgress?.call(offset, expectedTotal);
            }
          }

          if (expectedTotal == null) {
            // Ответ без Content-Length завершился чистым EOF.
            expectedTotal = offset;
            break;
          }
          if (responseEnd != null && offset <= responseEnd) {
            throw const _ShortBodyRetry();
          }
          retriesWithoutProgress = 0;
        } on E2eeFallbackException {
          rethrow;
        } on FileSystemException catch (fse) {
          throw E2eeFallbackException(
            _isEnospc(fse) ? 'disk_full' : 'io_write_failed',
            fse.message,
          );
        } catch (e) {
          if (cancelToken.isCancelled) {
            throw const E2eeFallbackException('cancelled');
          }
          if (offset > startOffsetThisAttempt) {
            retriesWithoutProgress = 0;
          } else {
            retriesWithoutProgress++;
          }
          if (retriesWithoutProgress > maxResumeRetries) {
            throw E2eeFallbackException(
              e is TimeoutException ? 'stage_stall' : 'transport_failed',
              e.toString(),
            );
          }
        } finally {
          await iter?.cancel();
        }
      }

      // Финальный неполный 16-байтный блок.
      if (pending.isNotEmpty) {
        checkLimits();
        final tail = Uint8List.fromList(pending);
        pending = const [];
        decryptWatch.start();
        final chunkIv = E2eeMediaProxy.adjustIv(
          ivBytes,
          encryptedProcessed ~/ 16,
        );
        final plain = E2eeMediaProxy.decryptAesCtr(
          input: tail,
          key: keyBytes,
          iv: chunkIv,
        );
        decryptWatch.stop();
        try {
          await raf.writeFrom(plain);
        } on FileSystemException catch (fse) {
          throw E2eeFallbackException(
            _isEnospc(fse) ? 'disk_full' : 'io_write_failed',
            fse.message,
          );
        }
      }

      await raf.flush();
      await raf.close();
      raf = null;

      shaSink.close();
      checkLimits();

      // P1-7: строгая сверка итогового размера с declaredSize (в том числе при HTTP 200).
      if (declaredSize != null && declaredSize > 0 && offset != declaredSize) {
        throw const E2eeFallbackException('size_mismatch');
      }

      // P0-3 / AC-05: безусловная сверка SHA-256 шифртекста ДО отдачи файла плееру.
      final actual = base64
          .encode(shaCollector.digest!.bytes)
          .replaceAll('=', '');
      final expected = expectedSha256B64.trim().replaceAll('=', '');
      if (actual != expected) {
        throw const E2eeFallbackException('sha256_mismatch');
      }

      return E2eeFallbackFile(
        file: outFile,
        bytesWritten: offset,
        decryptMs: decryptWatch.elapsedMilliseconds,
        httpReqs: httpReqs,
        http206: http206,
        lastStatus: lastStatus,
      );
    } catch (_) {
      try {
        await raf?.close();
      } catch (_) {}
      try {
        if (await outFile.exists()) await outFile.delete();
      } catch (_) {}
      rethrow;
    } finally {
      client.close(force: true);
    }
  }
}

class _ShortBodyRetry implements Exception {
  const _ShortBodyRetry();
}

class _DigestCollector implements Sink<Digest> {
  Digest? digest;
  @override
  void add(Digest data) => digest = data;
  @override
  void close() {}
}

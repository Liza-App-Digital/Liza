import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:matrix/matrix.dart';

import 'package:liza/utils/mxc_uri_validator.dart';
import 'package:liza/utils/staged_media_sender.dart';
import 'package:liza/utils/upload_error_classifier.dart';
import 'package:liza/utils/upload_progress_tracker.dart';
import 'package:liza/utils/upload_stall_guard.dart';
import 'package:liza/utils/web_upload_transport.dart';

/// HTTP-клиент, считающий реальный прогресс отдачи тела запроса при
/// загрузке медиа в Matrix (`POST /_matrix/media/.../upload`), обеспечивающий
/// защиту от зависания ([UploadStallGuard]), активную отмену и строгую
/// валидацию подтверждения `mxc://` (LABA-3440).
///
/// На нативных платформах (`trackBodyProgress: true`) переразбивает тело на
/// чанки по 64 КБ поверх `IOClient` (backpressure от `IOSink.addStream`).
/// На Web (`trackBodyProgress: false`) использует прямой XHR-транспорт
/// ([defaultWebMediaUpload] / инжектируемый [webMediaUploader]) с реальным
/// `xhr.upload.onprogress`, `xhr.upload.onload` → [UploadPhase.waitingServer],
/// `UploadStallGuard` и немедленным `xhr.abort()` при отмене.
class UploadProgressHttpClient extends http.BaseClient {
  UploadProgressHttpClient(
    this._inner, {
    this.trackBodyProgress = true,
    WebMediaUploadFn? webMediaUploader,
  }) : _webMediaUploader = webMediaUploader ?? defaultWebMediaUpload;

  final http.Client _inner;

  /// `false` на Web (используется XHR-транспорт вместо побайтового rechunk).
  final bool trackBodyProgress;
  final WebMediaUploadFn? _webMediaUploader;

  /// Legacy-порог для загрузок без явной [UploadMediaRole] в Zone (аватары,
  /// прямые вызовы вне `StagedMediaSender`). Для явной роли
  /// [UploadMediaRole.main] прогресс трекается независимо от размера (AC-20);
  /// для [UploadMediaRole.thumbnail] — не трекается никогда (AC-24).
  static const int _minTrackedBytes = 1024 * 1024;

  /// Размер чанка переразбивки тела на IO.
  static const int _chunkSize = 64 * 1024;

  /// Короткий дедлайн для `GET /_matrix/.../media/.../config`, чтобы
  /// недоступный или медленный конфиг не подвешивал старт отправки (AC-43).
  static const Duration mediaConfigTimeout = Duration(seconds: 10);

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    final total = request.contentLength;
    final isUpload = _isMediaUpload(request);
    final isMediaConfig = _isMediaConfigRequest(request);
    final zoneTxid = UploadStallGuard.currentTxid;
    final zoneAttemptId = UploadStallGuard.currentAttemptId;
    final zoneRole = UploadStallGuard.currentMediaRole;
    final hasPendingThumbnail = UploadStallGuard.currentHasPendingThumbnail;

    bool isCanceled() {
      if (zoneTxid != null) {
        return isSendCanceled(zoneTxid);
      }
      return UploadProgressTracker.instance.isActiveCancelled;
    }

    // Отмену проверяем для ЛЮБОЙ media-загрузки до старта сети (AC-27).
    if ((isUpload || isMediaConfig) && isCanceled()) {
      throw MatrixException.fromJson({
        'errcode': 'M_UNKNOWN',
        'error': 'Upload canceled by user',
      });
    }
    if (isMediaConfig) {
      return _inner.send(request).timeout(mediaConfigTimeout);
    }
    if (!isUpload || request.finalized) {
      return _sendEventTracked(request);
    }

    if (!trackBodyProgress) {
      final webUploader = _webMediaUploader;
      if (webUploader != null) {
        return _sendViaWebUploader(
          request,
          webUploader: webUploader,
          zoneTxid: zoneTxid,
          zoneAttemptId: zoneAttemptId,
          zoneRole: zoneRole,
          hasPendingThumbnail: hasPendingThumbnail,
          total: total,
          isCanceled: isCanceled,
        );
      }
      return _sendObservedWithoutBodyChunking(
        request,
        zoneTxid,
        zoneAttemptId,
        zoneRole,
        hasPendingThumbnail,
        total,
      );
    }

    // Нативный IO-путь: сторож простоя + backpressure rechunk + активная отмена.
    final watch = UploadStallGuard.enabled
        ? UploadStallGuard.watch(
            txid: zoneTxid,
            size: total,
            attemptId: zoneAttemptId,
            role: zoneRole,
            hasPendingThumbnail: hasPendingThumbnail,
          )
        : null;
    final trackProgress = _shouldTrackProgress(zoneRole, total);
    var sent = 0;
    final counted = http.ByteStream(
      _rechunk(request.finalize())
          .map((chunk) {
            if (isCanceled()) {
              throw MatrixException.fromJson({
                'errcode': 'M_UNKNOWN',
                'error': 'Upload canceled by user',
              });
            }
            sent += chunk.length;
            watch?.onChunk(chunk.length);
            if (trackProgress && total != null && total > 0) {
              if (zoneTxid != null) {
                UploadProgressTracker.instance.reportProgressFor(
                  zoneTxid,
                  sent,
                  total,
                  attemptId: zoneAttemptId,
                );
              } else {
                UploadProgressTracker.instance.reportActiveProgress(
                  sent,
                  total,
                );
              }
            }
            return chunk;
          })
          .transform(
            StreamTransformer<List<int>, List<int>>.fromHandlers(
              handleDone: (sink) {
                watch?.onBodyDone();
                if (zoneTxid != null &&
                    zoneRole == UploadMediaRole.main &&
                    !isCanceled()) {
                  UploadProgressTracker.instance.reportPhase(
                    zoneTxid,
                    UploadPhase.waitingServer,
                    attemptId: zoneAttemptId,
                  );
                }
                sink.close();
              },
            ),
          ),
    );
    final proxy = _ProxyRequest(request.method, request.url, counted, watch)
      ..headers.addAll(request.headers)
      ..followRedirects = request.followRedirects
      ..maxRedirects = request.maxRedirects
      ..persistentConnection = request.persistentConnection
      ..contentLength = total;
    if (watch == null) {
      return _sendAndGuardTerminal(request, proxy, null);
    }
    return _sendWatched(
      request,
      proxy,
      watch,
      zoneTxid: zoneTxid,
      zoneAttemptId: zoneAttemptId,
      isCanceled: isCanceled,
    );
  }

  static bool _shouldTrackProgress(UploadMediaRole? role, int? total) {
    if (role == UploadMediaRole.thumbnail) return false;
    if (role == UploadMediaRole.main) return total == null || total > 0;
    return total != null && total >= _minTrackedBytes;
  }

  /// Web-путь загрузки медиа через XHR с реальным `upload.onprogress`,
  /// `UploadStallGuard`, фазой [UploadPhase.waitingServer] и немедленной
  /// отменой `xhr.abort()` даже при нуле сетевых событий (LABA-3440).
  Future<http.StreamedResponse> _sendViaWebUploader(
    http.BaseRequest request, {
    required WebMediaUploadFn webUploader,
    required String? zoneTxid,
    required int? zoneAttemptId,
    required UploadMediaRole? zoneRole,
    required bool hasPendingThumbnail,
    required int? total,
    required bool Function() isCanceled,
  }) async {
    final watch = UploadStallGuard.enabled
        ? UploadStallGuard.watch(
            txid: zoneTxid,
            size: total,
            attemptId: zoneAttemptId,
            role: zoneRole,
            hasPendingThumbnail: hasPendingThumbnail,
          )
        : null;
    final abortCompleter = Completer<void>();
    if (watch != null) {
      unawaited(
        watch.abortTrigger.then<void>((_) {
          if (!abortCompleter.isCompleted) abortCompleter.complete();
        }),
      );
    }

    VoidCallback? activeTransportAbort;
    void onCancel() {
      watch?.abortForCancel();
      if (!abortCompleter.isCompleted) abortCompleter.complete();
      final fn = activeTransportAbort;
      if (fn != null) {
        try {
          fn();
        } catch (_) {}
      }
    }

    if (zoneTxid != null) {
      final registered = UploadProgressTracker.instance.registerCancelHandler(
        zoneTxid,
        onCancel,
        attemptId: zoneAttemptId,
      );
      if (!registered) {
        throw MatrixException.fromJson({
          'errcode': 'M_UNKNOWN',
          'error': 'Upload canceled by user',
        });
      }
    }

    var lastLoaded = 0;
    try {
      final response = await webUploader(
        request,
        onProgress: (loaded, eventTotal, lengthComputable) {
          if (isCanceled()) {
            onCancel();
            return;
          }
          final delta = loaded - lastLoaded;
          if (delta > 0) {
            lastLoaded = loaded;
            // Продвигаем watchdog даже при `lengthComputable == false` (P1 / AC-31).
            watch?.onChunk(delta);
          }
          if (!lengthComputable) return;
          final effectiveTotal = eventTotal ?? total;
          if (effectiveTotal == null || effectiveTotal <= 0) return;
          if (!_shouldTrackProgress(zoneRole, effectiveTotal)) return;
          if (zoneTxid != null) {
            UploadProgressTracker.instance.reportProgressFor(
              zoneTxid,
              loaded,
              effectiveTotal,
              attemptId: zoneAttemptId,
            );
          } else {
            UploadProgressTracker.instance.reportActiveProgress(
              loaded,
              effectiveTotal,
            );
          }
        },
        onBodyDone: () {
          watch?.onBodyDone();
          if (zoneTxid != null &&
              zoneRole != UploadMediaRole.thumbnail &&
              !isCanceled()) {
            UploadProgressTracker.instance.reportPhase(
              zoneTxid,
              UploadPhase.waitingServer,
              attemptId: zoneAttemptId,
            );
          }
        },
        abortTrigger: abortCompleter.future,
        isCanceled: isCanceled,
        onRegisterAbort: (abortFn) {
          activeTransportAbort = abortFn;
          if (isCanceled()) {
            onCancel();
          }
        },
      );
      if (isCanceled()) {
        unawaited(response.stream.listen((_) {}).cancel());
        throw MatrixException.fromJson({
          'errcode': 'M_UNKNOWN',
          'error': 'Upload canceled by user',
        });
      }
      watch?.onResponse(response.statusCode);
      return await _guardAndConfirmUpload(request, response, watch);
    } catch (e) {
      watch?.onError(e);
      rethrow;
    } finally {
      if (zoneTxid != null) {
        UploadProgressTracker.instance.unregisterCancelHandler(
          zoneTxid,
          onCancel,
        );
      }
    }
  }

  /// Fallback-наблюдение без XHR (используется в VM unit-тестах с
  /// `trackBodyProgress: false` без инжекции `webMediaUploader`).
  Future<http.StreamedResponse> _sendObservedWithoutBodyChunking(
    http.BaseRequest request,
    String? txid,
    int? attemptId,
    UploadMediaRole? role,
    bool hasPendingThumbnail,
    int? total,
  ) async {
    final stats = txid == null ? null : UploadStallGuard.statsOrCreate(txid);
    final startedAt = UploadStallGuard.nowMs();
    stats?.recordUploadAttemptStart(total, attemptId: attemptId);
    final http.StreamedResponse response;
    try {
      response = await _inner.send(request);
    } catch (e) {
      stats?.recordUploadError(
        e,
        elapsedMs: UploadStallGuard.nowMs() - startedAt,
        attemptId: attemptId,
      );
      rethrow;
    }
    final elapsed = UploadStallGuard.nowMs() - startedAt;
    if (response.statusCode >= 200 && response.statusCode < 300) {
      final bodyBytes = await response.stream.toBytes();
      final mxc = parseValidatedUploadMxc(bodyBytes);
      if (mxc == null) {
        final err = const FormatException(
          'Invalid media upload response: missing or malformed content_uri',
        );
        stats?.recordUploadError(
          err,
          elapsedMs: elapsed,
          attemptId: attemptId,
        );
        throw err;
      }
      final readyForSend =
          !(role == UploadMediaRole.main && hasPendingThumbnail);
      stats?.recordUploadResponse(
        status: response.statusCode,
        elapsedMs: elapsed,
        bytesSent: role == UploadMediaRole.thumbnail ? null : total,
        confirmedMxc: readyForSend,
        attemptId: attemptId,
      );
      return http.StreamedResponse(
        Stream.value(bodyBytes),
        response.statusCode,
        contentLength: bodyBytes.length,
        request: response.request ?? request,
        headers: response.headers,
        reasonPhrase: response.reasonPhrase,
        isRedirect: response.isRedirect,
        persistentConnection: response.persistentConnection,
      );
    }
    stats?.recordUploadResponse(
      status: response.statusCode,
      elapsedMs: elapsed,
      confirmedMxc: false,
      attemptId: attemptId,
    );
    return _guardTerminal(request, response);
  }

  Future<http.StreamedResponse> _sendWatched(
    http.BaseRequest request,
    _ProxyRequest proxy,
    UploadWatch watch, {
    required String? zoneTxid,
    required int? zoneAttemptId,
    required bool Function() isCanceled,
  }) async {
    var wonByTimeout = false;
    void onCancel() {
      watch.abortForCancel();
    }

    if (zoneTxid != null) {
      final registered = UploadProgressTracker.instance.registerCancelHandler(
        zoneTxid,
        onCancel,
        attemptId: zoneAttemptId,
      );
      if (!registered) {
        throw MatrixException.fromJson({
          'errcode': 'M_UNKNOWN',
          'error': 'Upload canceled by user',
        });
      }
    }

    try {
      var responseStreamClosed = false;
      void closeResponseStreamOnce(http.StreamedResponse r) {
        if (responseStreamClosed) return;
        responseStreamClosed = true;
        unawaited(r.stream.listen((_) {}).cancel());
      }

      final sendFuture = _inner.send(proxy).then((r) {
        if (wonByTimeout || isCanceled()) {
          closeResponseStreamOnce(r);
          return r;
        }
        watch.onResponse(r.statusCode);
        return r;
      });
      unawaited(sendFuture.then<void>((_) {}, onError: (_) {}));
      final response = await Future.any([
        sendFuture,
        watch.abortTrigger.then<http.StreamedResponse>(
          (_) => Future.delayed(
            isCanceled() ? Duration.zero : const Duration(seconds: 1),
            () {
              wonByTimeout = true;
              if (isCanceled()) {
                throw MatrixException.fromJson({
                  'errcode': 'M_UNKNOWN',
                  'error': 'Upload canceled by user',
                });
              }
              throw http.RequestAbortedException(request.url);
            },
          ),
        ),
      ]);
      if (isCanceled()) {
        closeResponseStreamOnce(response);
        throw MatrixException.fromJson({
          'errcode': 'M_UNKNOWN',
          'error': 'Upload canceled by user',
        });
      }
      return await _guardAndConfirmUpload(request, response, watch);
    } catch (e) {
      wonByTimeout = true;
      watch.onError(e);
      rethrow;
    } finally {
      if (zoneTxid != null) {
        UploadProgressTracker.instance.unregisterCancelHandler(
          zoneTxid,
          onCancel,
        );
      }
    }
  }

  /// Ошибки и коды `PUT /send/…/<txid>` — фаза `send_event` в статистике
  /// отправки. Проверяет отмену непосредственно перед КАЖДЫМ фактическим `PUT`,
  /// включая внутренние повторы `room.sendEvent()` (LABA-3440 P0-1 / AC-37, AC-38).
  Future<http.StreamedResponse> _sendEventTracked(
    http.BaseRequest request,
  ) async {
    final txid = _sendEventTxid(request);
    if (txid == null) return _sendAndGuardTerminal(request, request, null);
    final zoneTxid = UploadStallGuard.currentTxid;
    final zoneAttemptId = UploadStallGuard.currentAttemptId;
    final canceled =
        isSendCanceled(txid) || (zoneTxid != null && isSendCanceled(zoneTxid));
    if (canceled) {
      throw MatrixException.fromJson({
        'errcode': 'M_UNKNOWN',
        'error': 'Upload canceled by user',
      });
    }
    CanceledPutReconciler.instance.markPutDispatched(txid);
    if (zoneTxid != null && zoneTxid != txid) {
      CanceledPutReconciler.instance.markPutDispatched(zoneTxid);
    }
    try {
      final response = await _inner.send(request);
      if (response.statusCode >= 400) {
        UploadStallGuard.statsOrCreate(
          txid,
        ).recordSendEventStatus(response.statusCode);
      } else if (response.statusCode >= 200 && response.statusCode < 300) {
        UploadStallGuard.statsOrCreate(
          txid,
        ).recordSendEventConfirmed(attemptId: zoneAttemptId);
      }
      return response;
    } catch (e) {
      UploadStallGuard.statsOrCreate(txid).recordSendEventError(e);
      rethrow;
    }
  }

  static String? _sendEventTxid(http.BaseRequest request) {
    if (request.method != 'PUT') return null;
    final seg = request.url.pathSegments;
    final i = seg.lastIndexOf('send');
    if (i < 2 || seg[i - 2] != 'rooms' || seg.length != i + 3) return null;
    return seg[i + 2];
  }

  Future<http.StreamedResponse> _sendAndGuardTerminal(
    http.BaseRequest request,
    http.BaseRequest toSend,
    UploadWatch? watch,
  ) async {
    final response = await _inner.send(toSend);
    if (_isMediaUpload(request)) {
      return _guardAndConfirmUpload(request, response, watch);
    }
    return response;
  }

  /// Перехватывает терминальные 403/413 и на `2xx` строго валидирует
  /// `content_uri` (`mxc://...`) ДО подтверждения `uploadDone = true`
  /// (LABA-3440 P0-4 / AC-17 / AC-30).
  Future<http.StreamedResponse> _guardAndConfirmUpload(
    http.BaseRequest request,
    http.StreamedResponse response,
    UploadWatch? watch,
  ) async {
    if (!_isMediaUpload(request)) return response;
    if (isTerminalUploadStatus(response.statusCode)) {
      return _guardTerminal(request, response);
    }
    if (response.statusCode >= 200 && response.statusCode < 300) {
      final bodyBytes = await response.stream.toBytes();
      final mxc = parseValidatedUploadMxc(bodyBytes);
      if (mxc == null) {
        throw const FormatException(
          'Invalid media upload response: missing or malformed content_uri',
        );
      }
      watch?.onMxcConfirmed();
      return http.StreamedResponse(
        Stream.value(bodyBytes),
        response.statusCode,
        contentLength: bodyBytes.length,
        request: response.request ?? request,
        headers: response.headers,
        reasonPhrase: response.reasonPhrase,
        isRedirect: response.isRedirect,
        persistentConnection: response.persistentConnection,
      );
    }
    return response;
  }

  Future<http.StreamedResponse> _guardTerminal(
    http.BaseRequest request,
    http.StreamedResponse response,
  ) async {
    if (_isMediaUpload(request) &&
        isTerminalUploadStatus(response.statusCode)) {
      final body = await response.stream.toBytes();
      final matrixException = parseUploadError(response.statusCode, body);
      if (matrixException != null) throw matrixException;
    }
    return response;
  }

  @override
  void close() => _inner.close();

  static Stream<List<int>> _rechunk(Stream<List<int>> source) async* {
    await for (final chunk in source) {
      if (chunk.length <= _chunkSize) {
        yield chunk;
        continue;
      }
      for (var offset = 0; offset < chunk.length; offset += _chunkSize) {
        final end = offset + _chunkSize < chunk.length
            ? offset + _chunkSize
            : chunk.length;
        yield chunk.sublist(offset, end);
      }
    }
  }

  static bool isMediaUploadRequest(http.BaseRequest request) =>
      _isMediaUpload(request);

  static bool _isMediaUpload(http.BaseRequest request) {
    final path = request.url.path;
    return request.method == 'POST' &&
        path.contains('/_matrix/media/') &&
        (path.endsWith('/upload') || path.contains('/upload/'));
  }

  static bool _isMediaConfigRequest(http.BaseRequest request) {
    if (request.method != 'GET') return false;
    final path = request.url.path;
    return (path.contains('/_matrix/media/') ||
            path.contains('/_matrix/client/v1/media/')) &&
        path.endsWith('/config');
  }
}

/// `BaseRequest` с уже готовым телом: `finalize()` отдаёт переданный
/// поток-счётчик напрямую, сохраняя backpressure от потребителя.
class _ProxyRequest extends http.BaseRequest implements http.Abortable {
  _ProxyRequest(super.method, super.url, this._body, this._watch);

  final http.ByteStream _body;
  final UploadWatch? _watch;

  @override
  Future<void>? get abortTrigger => _watch?.abortTrigger;

  @override
  http.ByteStream finalize() {
    super.finalize();
    return _body;
  }
}

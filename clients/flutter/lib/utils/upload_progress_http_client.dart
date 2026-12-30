import 'dart:async';

import 'package:http/http.dart' as http;
import 'package:matrix/matrix.dart';

import 'package:liza/utils/pending_media_ledger.dart';
import 'package:liza/utils/upload_error_classifier.dart';
import 'package:liza/utils/upload_progress_tracker.dart';
import 'package:liza/utils/upload_stall_guard.dart';

/// HTTP-клиент, считающий реальный прогресс отдачи тела запроса при
/// загрузке медиа в Matrix (`POST /_matrix/media/.../upload`).
///
/// matrix-dart-sdk 4.1.0 не отдаёт прогресс upload (нет колбэка в
/// `Client.uploadContent`), поэтому перехватываем на HTTP-уровне:
/// оборачиваем тело запроса потоком-счётчиком.
///
/// **Важно — переразбивка тела на чанки.** `room.sendFileEvent` отдаёт
/// файл одним `Uint8List`; `BaseRequest.finalize()` эмитит его **одним
/// событием** на весь объём. Без переразбивки `.map`-счётчик сработал бы
/// один раз и прыгнул бы 0→100% мгновенно (ровно баг «показывает 100%, а
/// по факту не загрузилось»). Поэтому режем тело на чанки по 64 КБ:
/// `IOClient` тянет их со скоростью сокета (backpressure — `addStream`
/// у `IOSink` ставит источник на паузу, пока сокет не освободится), и
/// процент растёт постепенно, отражая фактическую отдачу.
///
/// Прогресс уходит в [UploadProgressTracker] для активного `txid` — его
/// выставляет `send_file_dialog` через `markActive(...)` перед отправкой.
///
/// На Web клиент в цепочку не ставится: `BrowserClient` буферизует тело
/// целиком перед XHR, счётчик мгновенно дошёл бы до 100%. Там остаётся
/// псевдо-прогресс (см. `createHTTPClient`).
class UploadProgressHttpClient extends http.BaseClient {
  UploadProgressHttpClient(this._inner, {this.trackBodyProgress = true});

  final http.Client _inner;

  /// `false` на Web (`BrowserClient` буферизует тело целиком перед `fetch`):
  /// не переразбиваем поток и не пишем ложный побайтовый прогресс, но сохраняем
  /// телеметрию стадий (`SendNetStats`), терминальный guard 403/413, пер-txid
  /// отмену и трекинг `PUT /send` (LABA-3374).
  final bool trackBodyProgress;

  /// Мелкие upload-ы (thumbnail видео, аватары) не трекаем — прогресс по
  /// ним только мигал бы. Порог — 1 МБ.
  static const int _minTrackedBytes = 1024 * 1024;

  /// Размер чанка переразбивки тела. 64 КБ — мелко достаточно для плавного
  /// прогресса, крупно достаточно чтобы не плодить события.
  static const int _chunkSize = 64 * 1024;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    final total = request.contentLength;
    final isUpload = _isMediaUpload(request);
    final zoneTxid = UploadStallGuard.currentTxid;
    bool isCancelled() {
      if (zoneTxid != null) {
        return UploadProgressTracker.instance.isCancelled(zoneTxid) ||
            PendingMediaLedger.instance.isCanceled(zoneTxid);
      }
      return UploadProgressTracker.instance.isActiveCancelled;
    }
    // Отмену проверяем для ЛЮБОЙ media-загрузки, даже мелкой (< _minTrackedBytes
    // не трекаем прогресс, но отменить обязаны): если крестик нажат до начала
    // отдачи — рвём терминально, не доходя до `_inner.send`.
    if (isUpload && isCancelled()) {
      throw MatrixException.fromJson({
        'errcode': 'M_UNKNOWN',
        'error': 'Upload canceled by user',
      });
    }
    if (!isUpload || request.finalized) {
      return _sendEventTracked(request);
    }

    if (!trackBodyProgress) {
      return _sendObservedWithoutBodyChunking(request, zoneTxid, total);
    }

    // Сторож простоя — для КАЖДОЙ media-заливки, независимо от размера:
    // голосовые почти всегда меньше 1 МБ и раньше шли мимо счётчика целиком.
    final watch = UploadStallGuard.enabled
        ? UploadStallGuard.watch(txid: zoneTxid, size: total)
        : null;
    final trackProgress = total != null && total >= _minTrackedBytes;
    var sent = 0;
    final counted = http.ByteStream(
      _rechunk(request.finalize())
          .map((chunk) {
            // Пользователь нажал крестик на бабле → обрываем отдачу. Бросаем
            // именно MatrixException: retry-цикл `room.sendFileEvent` ловит её
            // как терминальную (ставит EventStatus.error и пробрасывает дальше),
            // тогда как обычное исключение он бы ретраил до
            // `sendTimelineEventTimeout`. См. UploadProgressTracker.requestCancel.
            if (isCancelled()) {
              throw MatrixException.fromJson({
                'errcode': 'M_UNKNOWN',
                'error': 'Upload canceled by user',
              });
            }
            sent += chunk.length;
            watch?.onChunk(chunk.length);
            if (trackProgress) {
              if (zoneTxid != null) {
                UploadProgressTracker.instance.reportProgressFor(
                  zoneTxid,
                  sent,
                  total,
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
    if (watch == null) return _sendAndGuardTerminal(request, proxy);
    return _sendWatched(request, proxy, watch);
  }

  /// Наблюдение за media upload на Web без побайтового прогресса и нативного
  /// сторожа простоя: обновляет `SendNetStats` (убирает ложный `fail_phase=
  /// prepare`), перехватывает 403/413 и фиксирует сетевую ошибку.
  Future<http.StreamedResponse> _sendObservedWithoutBodyChunking(
    http.BaseRequest request,
    String? txid,
    int? total,
  ) async {
    final stats = txid == null ? null : UploadStallGuard.statsOrCreate(txid);
    final startedAt = UploadStallGuard.nowMs();
    stats?.recordUploadAttemptStart(total);
    final http.StreamedResponse response;
    try {
      response = await _inner.send(request);
    } catch (e) {
      stats?.recordUploadError(
        e,
        elapsedMs: UploadStallGuard.nowMs() - startedAt,
      );
      rethrow;
    }
    // Записываем HTTP-ответ и проверяем терминальный статус ПОСЛЕ try/catch
    // транспорта, чтобы 403/413 не учитывался дважды в errors и не портил
    // фазу `upload_wait` (LABA-3374 P1-9).
    final elapsed = UploadStallGuard.nowMs() - startedAt;
    stats?.recordUploadResponse(
      status: response.statusCode,
      elapsedMs: elapsed,
      bytesSent: total,
    );
    return _guardTerminal(request, response);
  }

  Future<http.StreamedResponse> _sendWatched(
    http.BaseRequest request,
    _ProxyRequest proxy,
    UploadWatch watch,
  ) async {
    var wonByTimeout = false;
    try {
      // Гонка с триггером: транспорт, не умеющий `Abortable`, всё равно не
      // удержит заход дольше сторожа. Если победил таймаут отмены, а поздний
      // ответ всё же пришёл — отменяем его поток, освобождая GracefulCloseClient
      // (LABA-3372/3374 NEW-P1-2).
      final sendFuture = _inner.send(proxy).then((r) {
        if (wonByTimeout) {
          unawaited(r.stream.listen((_) {}).cancel());
          return r;
        }
        watch.onResponse(r.statusCode);
        return r;
      });
      unawaited(sendFuture.then<void>((_) {}, onError: (_) {}));
      final response = await Future.any([
        sendFuture,
        watch.abortTrigger.then<http.StreamedResponse>(
          (_) => Future.delayed(const Duration(seconds: 1), () {
            wonByTimeout = true;
            throw http.RequestAbortedException(request.url);
          }),
        ),
      ]);
      return await _guardTerminal(request, response);
    } catch (e) {
      wonByTimeout = true;
      watch.onError(e);
      rethrow;
    }
  }

  /// Ошибки и коды `PUT /send/…/<txid>` — фаза `send_event` в статистике
  /// отправки (txid в пути есть и у текста, zone не нужна).
  Future<http.StreamedResponse> _sendEventTracked(
    http.BaseRequest request,
  ) async {
    final txid = _sendEventTxid(request);
    if (txid == null) return _sendAndGuardTerminal(request, request);
    // Проверяем отмену/tombstone перед КАЖДЫМ `PUT /send/.../<txid>`
    // (LABA-3373 / 3374 P0-4): если пользователь отменил отправку после
    // `POST /upload`, но до `PUT /send`, событие НЕ должно уйти на сервер.
    final zoneTxid = UploadStallGuard.currentTxid;
    final canceled =
        UploadProgressTracker.instance.isCancelled(txid) ||
        PendingMediaLedger.instance.isCanceled(txid) ||
        (zoneTxid != null &&
            (UploadProgressTracker.instance.isCancelled(zoneTxid) ||
                PendingMediaLedger.instance.isCanceled(zoneTxid)));
    if (canceled) {
      throw MatrixException.fromJson({
        'errcode': 'M_UNKNOWN',
        'error': 'Upload canceled by user',
      });
    }
    try {
      final response = await _inner.send(request);
      if (response.statusCode >= 400) {
        UploadStallGuard.statsOrCreate(
          txid,
        ).recordSendEventStatus(response.statusCode);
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

  /// Отправить [toSend] и перехватить ТЕРМИНАЛЬНЫЙ upstream-ответ upload
  /// (`403`/`413`): вычитать тело, бросить `MatrixException`, чтобы SDK-цикл
  /// `sendFileEvent` ушёл в терминальную ветку (одна попытка, `EventStatus.error`),
  /// а не ретраил минуту на не-JSON/пустом теле. `2xx` и прочие статусы
  /// (`5xx`/`429`) возвращаются нетронутыми — стрим ответа читает сам SDK.
  ///
  /// broken-pipe (сокет рвётся ДО ответа) сюда не попадает: `_inner.send`
  /// бросит `ClientException` раньше — это транзиентное, ретрай уместен.
  Future<http.StreamedResponse> _sendAndGuardTerminal(
    http.BaseRequest request,
    http.BaseRequest toSend,
  ) async => _guardTerminal(request, await _inner.send(toSend));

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

  /// Режет крупные чанки тела на куски по [_chunkSize]. `async*` сохраняет
  /// backpressure: когда `IOClient` приостанавливает потребление (сокет
  /// занят), генератор тоже встаёт на паузу — прогресс не убегает вперёд.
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

  static bool _isMediaUpload(http.BaseRequest request) {
    final path = request.url.path;
    return path.contains('/_matrix/media/') &&
        (path.endsWith('/upload') || path.contains('/upload/'));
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

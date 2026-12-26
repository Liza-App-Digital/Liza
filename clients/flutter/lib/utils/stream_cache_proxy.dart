import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:matrix/matrix.dart';

import 'package:liza/utils/playback_correlation.dart';

/// Метрики экспериментального non-E2EE stream-cache (P1.1).
class StreamCacheMetrics {
  final int httpReqs;
  final int http206;
  final int? lastStatus;
  final int upstreamBytes;
  final int downstreamBytes;
  final int cacheHitBytes;
  final int? ttfbP50Ms;
  final int? ttfbMaxMs;

  const StreamCacheMetrics({
    required this.httpReqs,
    required this.http206,
    required this.lastStatus,
    required this.upstreamBytes,
    required this.downstreamBytes,
    required this.cacheHitBytes,
    required this.ttfbP50Ms,
    required this.ttfbMaxMs,
  });

  /// Отношение скачанных с сервера байт к отданным плееру в процентах (100 = без дублей).
  int? get reDownloadRatioPct {
    if (downstreamBytes <= 0) return null;
    return (upstreamBytes * 100) ~/ downstreamBytes;
  }
}

/// Экспериментальный локальный stream-cache proxy для non-E2EE видео (P1.1).
///
/// Включается строго под feature-flag `--dart-define=LIZA_NON_E2EE_STREAM_CACHE=true`
/// (по умолчанию `false` — прямой HTTP в libmpv остаётся контрольной группой).
///
/// Зачем:
/// - Поглощает backward-seek libmpv (~1–1.3 МБ, инцидент #2154) из ограниченного
///   кольцевого кэша в памяти (≤ [maxCacheBytesPerSession]) без повторного HTTP Range.
/// - Изолирует сессии по `accountScope` + случайному `sessionId`.
/// - Проставляет `X-Liza-Playback: <attempt_id>;g=<gen>;r=<seq>` на каждый upstream Range.
class StreamCacheProxy {
  static const bool enabledByFlag = bool.fromEnvironment(
    'LIZA_NON_E2EE_STREAM_CACHE',
    defaultValue: false,
  );

  static const int maxCacheBytesPerSession = 32 * 1024 * 1024;
  static const int blockSize = 256 * 1024;

  static final StreamCacheProxy instance = StreamCacheProxy._();
  StreamCacheProxy._();

  HttpServer? _server;
  Future<void>? _starting;
  HttpClient? _upstream;
  final _sessions = <String, _CacheSession>{};
  final _random = Random.secure();

  String? get baseUrl =>
      _server == null ? null : 'http://127.0.0.1:${_server!.port}';

  Future<void> ensureStarted() => _starting ??= _doStart();

  Future<void> _doStart() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server = server;
    _upstream = HttpClient()
      ..connectionTimeout = const Duration(seconds: 15)
      ..idleTimeout = const Duration(seconds: 60);
    server.listen(
      (req) => unawaited(
        _handle(req).catchError((Object e, StackTrace s) {
          Logs().w('StreamCacheProxy request error: $e');
        }),
      ),
    );
  }

  String _newId() => base64Url
      .encode(List.generate(24, (_) => _random.nextInt(256)))
      .replaceAll('=', '');

  Future<String> registerSession({
    required Uri upstreamUri,
    required String accountScope,
    Uri? homeserverUri,
    String? accessToken,
    String mimetype = 'video/mp4',
    int? knownSize,
    String? attemptId,
    int sourceGeneration = 1,
    int maxCacheBytes = maxCacheBytesPerSession,
    bool allowLoopback = false,
  }) async {
    await ensureStarted();
    final id = _newId();
    _sessions[id] = _CacheSession(
      upstreamUri: upstreamUri,
      homeserverUri: homeserverUri,
      accountScope: accountScope,
      accessToken: accessToken,
      mimetype: mimetype,
      knownSize: knownSize,
      attemptId: attemptId,
      sourceGeneration: sourceGeneration,
      maxCacheBytes: maxCacheBytes,
      allowLoopback: allowLoopback,
    );
    return '$baseUrl/${Uri.encodeComponent(id)}';
  }

  StreamCacheMetrics? metrics(String sessionId) =>
      _sessions[sessionId]?.metrics;

  Future<void> cancelSession(String sessionId) async {
    final s = _sessions.remove(sessionId);
    if (s == null) return;
    s.cancelled = true;
    for (final req in List<HttpClientRequest>.from(s.inflight)) {
      try {
        req.abort();
      } catch (_) {}
    }
    s.inflight.clear();
    for (final sub in List<StreamIterator<List<int>>>.from(s.activeBodies)) {
      try {
        await sub.cancel();
      } catch (_) {}
    }
    s.activeBodies.clear();
    s.blocks.clear();
    s.cachedBytes = 0;
  }

  Future<void> cancelAllForAccount(String accountScope) async {
    final ids = _sessions.entries
        .where((e) => e.value.accountScope == accountScope)
        .map((e) => e.key)
        .toList();
    for (final id in ids) {
      await cancelSession(id);
    }
  }

  Future<void> stop() async {
    for (final id in _sessions.keys.toList()) {
      await cancelSession(id);
    }
    await _server?.close(force: true);
    _server = null;
    _starting = null;
    _upstream?.close(force: true);
    _upstream = null;
  }

  Future<void> _handle(HttpRequest request) async {
    final id = request.uri.pathSegments.firstOrNull;
    final session = id == null ? null : _sessions[id];
    if (session == null || session.cancelled) {
      request.response.statusCode = HttpStatus.notFound;
      await request.response.close();
      return;
    }

    final rangeHeader = request.headers.value('range');
    var rangeStart = 0;
    int? rangeEnd;
    var isRange = false;
    if (rangeHeader != null) {
      final m = RegExp(r'^bytes=(\d+)-(\d*)$').firstMatch(rangeHeader);
      if (m == null) {
        request.response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
        await request.response.close();
        return;
      }
      rangeStart = int.parse(m.group(1)!);
      final endStr = m.group(2)!;
      if (endStr.isNotEmpty) rangeEnd = int.parse(endStr);
      isRange = true;
    }

    // Проверяем, покрывает ли кэш весь запрошенный диапазон (типичный backward-seek libmpv).
    final known = session.knownSize;
    if (known != null && known > 0) {
      if (rangeStart >= known) {
        request.response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
        request.response.headers.set('content-range', 'bytes */$known');
        await request.response.close();
        return;
      }
      final effEnd = min(rangeEnd ?? (known - 1), known - 1);
      final cached = session.readCached(rangeStart, effEnd);
      if (cached != null) {
        session.cacheHitBytes += cached.length;
        session.downstreamBytes += cached.length;
        request.response.statusCode = isRange
            ? HttpStatus.partialContent
            : HttpStatus.ok;
        request.response.headers.contentType = ContentType.parse(
          session.mimetype,
        );
        request.response.headers.set('accept-ranges', 'bytes');
        request.response.headers.contentLength = cached.length;
        if (isRange) {
          request.response.headers.set(
            'content-range',
            'bytes $rangeStart-$effEnd/$known',
          );
        }
        request.response.add(cached);
        await request.response.close();
        return;
      }
    }

    // Промах кэша → запрос в upstream с корреляцией и наполнением блочного LRU-кэша.
    final client = _upstream;
    if (client == null || session.cancelled) {
      request.response.statusCode = HttpStatus.serviceUnavailable;
      await request.response.close();
      return;
    }

    final seq = ++session.httpReqs;
    final clock = Stopwatch()..start();
    HttpClientRequest? upReq;
    StreamIterator<List<int>>? bodyIter;
    var headersCommitted = false;
    try {
      upReq = await client.getUrl(session.upstreamUri);
      if (session.cancelled) {
        upReq.abort();
        request.response.statusCode = HttpStatus.serviceUnavailable;
        await request.response.close();
        return;
      }
      upReq.followRedirects = false;
      session.inflight.add(upReq);
      // P1-6: единая политика origin для Authorization + X-Liza-Playback.
      final hdrs = PlaybackCorrelation.buildHeaders(
        targetUri: session.upstreamUri,
        homeserverUri: session.homeserverUri,
        accessToken: session.accessToken,
        attemptId: session.attemptId,
        sourceGeneration: session.sourceGeneration,
        requestSeq: seq,
        allowLoopback: session.allowLoopback,
      );
      hdrs.forEach((k, v) => upReq!.headers.set(k, v));
      if (rangeHeader != null) {
        upReq.headers.set('range', rangeHeader);
      }

      final upResp = await upReq.close();
      if (session.cancelled) {
        // P1-10: при отмене НЕ вычитываем тело через drain(), а немедленно рвём подписку/запрос.
        upReq.abort();
        unawaited(upResp.listen((_) {}).cancel());
        request.response.statusCode = HttpStatus.serviceUnavailable;
        await request.response.close();
        return;
      }
      session.ttfbs.add(clock.elapsedMilliseconds);
      session.lastStatus = upResp.statusCode;
      if (upResp.statusCode == HttpStatus.partialContent) session.http206++;

      if (upResp.statusCode != HttpStatus.ok &&
          upResp.statusCode != HttpStatus.partialContent) {
        request.response.statusCode = upResp.statusCode;
        await upResp.drain<void>();
        await request.response.close();
        return;
      }

      var actualStart = rangeStart;
      int? expectedEnd;
      if (upResp.statusCode == HttpStatus.partialContent) {
        final cr = upResp.headers.value('content-range') ?? '';
        final m = RegExp(r'^bytes (\d+)-(\d+)/(\d+)$').firstMatch(cr);
        if (m == null) {
          await upResp.drain<void>();
          request.response.statusCode = HttpStatus.badGateway;
          await request.response.close();
          return;
        }
        final crStart = int.parse(m.group(1)!);
        final crEnd = int.parse(m.group(2)!);
        final crTotal = int.parse(m.group(3)!);
        final maxExpectedEnd = rangeEnd != null
            ? min(rangeEnd, crTotal - 1)
            : crTotal - 1;
        if (crStart != rangeStart ||
            crEnd < crStart ||
            crEnd >= crTotal ||
            crEnd != maxExpectedEnd ||
            (session.knownSize != null && crTotal != session.knownSize)) {
          upReq.abort();
          unawaited(upResp.listen((_) {}).cancel());
          request.response.statusCode = HttpStatus.badGateway;
          await request.response.close();
          return;
        }
        actualStart = crStart;
        expectedEnd = crEnd;
        session.knownSize ??= crTotal;
        request.response.statusCode = HttpStatus.partialContent;
        request.response.headers.set('content-range', cr);
      } else {
        if (isRange && rangeStart != 0) {
          await upResp.drain<void>();
          request.response.statusCode = HttpStatus.badGateway;
          await request.response.close();
          return;
        }
        actualStart = 0;
        if (upResp.contentLength > 0) {
          session.knownSize ??= upResp.contentLength;
          expectedEnd = upResp.contentLength - 1;
        }
        request.response.statusCode = HttpStatus.ok;
      }

      request.response.headers.contentType = ContentType.parse(session.mimetype);
      request.response.headers.set('accept-ranges', 'bytes');
      if (upResp.contentLength >= 0) {
        request.response.headers.contentLength = upResp.contentLength;
      }
      headersCommitted = true;

      // P1-10: храним и отменяем StreamIterator тела при отмене сессии,
      // а блоки 256 КиБ собираем из произвольных сетевых чанков.
      final accumulator = _BlockAccumulator(session, actualStart);
      bodyIter = StreamIterator(upResp);
      session.activeBodies.add(bodyIter);
      var pos = actualStart;
      while (await bodyIter.moveNext()) {
        if (session.cancelled) break;
        final chunk = bodyIter.current;
        if (chunk.isEmpty) continue;
        if (expectedEnd != null && pos + chunk.length > expectedEnd + 1) {
          break;
        }
        session.upstreamBytes += chunk.length;
        session.downstreamBytes += chunk.length;
        accumulator.add(pos, chunk);
        pos += chunk.length;
        request.response.add(chunk);
        await request.response.flush();
      }
      if (!session.cancelled && expectedEnd != null && pos <= expectedEnd) {
        // P1-10: короткое тело от upstream — обрываем downstream, чтобы libmpv
        // не получил тихий EOF на усечённом диапазоне.
        request.response.deadline = Duration.zero;
        return;
      }
      await request.response.close();
    } catch (_) {
      try {
        if (!headersCommitted) {
          request.response.statusCode = HttpStatus.badGateway;
        }
        await request.response.close();
      } catch (_) {}
    } finally {
      if (bodyIter != null) {
        session.activeBodies.remove(bodyIter);
        unawaited(bodyIter.cancel());
      }
      if (upReq != null) session.inflight.remove(upReq);
    }
  }
}

/// Собирает произвольные сетевые чанки в выровненные блоки [StreamCacheProxy.blockSize] (P1-10).
class _BlockAccumulator {
  final _CacheSession _session;
  int _curBlockIdx = -1;
  int _curFill = 0;
  Uint8List? _buf;

  _BlockAccumulator(this._session, int startOffset) {
    final rem = startOffset % StreamCacheProxy.blockSize;
    if (rem == 0) {
      _curBlockIdx = startOffset ~/ StreamCacheProxy.blockSize;
      _curFill = 0;
      _buf = Uint8List(StreamCacheProxy.blockSize);
    }
  }

  void add(int offset, List<int> chunk) {
    if (_session.maxCacheBytes <= 0 || chunk.isEmpty) return;
    var p = 0;
    var curOff = offset;
    while (p < chunk.length) {
      final blockIdx = curOff ~/ StreamCacheProxy.blockSize;
      final inBlock = curOff % StreamCacheProxy.blockSize;
      if (_buf == null || blockIdx != _curBlockIdx || inBlock != _curFill) {
        if (inBlock == 0) {
          _curBlockIdx = blockIdx;
          _curFill = 0;
          _buf = Uint8List(StreamCacheProxy.blockSize);
        } else {
          // Ждём начала следующего выровненного блока.
          final skip = min(
            StreamCacheProxy.blockSize - inBlock,
            chunk.length - p,
          );
          p += skip;
          curOff += skip;
          _buf = null;
          continue;
        }
      }
      final take = min(
        StreamCacheProxy.blockSize - _curFill,
        chunk.length - p,
      );
      _buf!.setRange(_curFill, _curFill + take, chunk, p);
      _curFill += take;
      p += take;
      curOff += take;
      if (_curFill == StreamCacheProxy.blockSize) {
        _session._putBlock(_curBlockIdx, _buf!);
        _curBlockIdx++;
        _curFill = 0;
        _buf = Uint8List(StreamCacheProxy.blockSize);
      }
    }
  }
}

class _CacheSession {
  final Uri upstreamUri;
  final Uri? homeserverUri;
  final String accountScope;
  final String? accessToken;
  final String mimetype;
  int? knownSize;
  final String? attemptId;
  final int sourceGeneration;
  final int maxCacheBytes;
  final bool allowLoopback;

  bool cancelled = false;
  final inflight = <HttpClientRequest>{};
  final activeBodies = <StreamIterator<List<int>>>{};
  final blocks = <int, Uint8List>{};
  int cachedBytes = 0;

  int httpReqs = 0;
  int http206 = 0;
  int? lastStatus;
  int upstreamBytes = 0;
  int downstreamBytes = 0;
  int cacheHitBytes = 0;
  final ttfbs = <int>[];

  _CacheSession({
    required this.upstreamUri,
    required this.homeserverUri,
    required this.accountScope,
    required this.accessToken,
    required this.mimetype,
    required this.knownSize,
    required this.attemptId,
    required this.sourceGeneration,
    required this.maxCacheBytes,
    required this.allowLoopback,
  });

  void _putBlock(int idx, Uint8List bytes) {
    final prev = blocks.remove(idx);
    if (prev != null) cachedBytes -= prev.length;
    while (blocks.isNotEmpty && cachedBytes + bytes.length > maxCacheBytes) {
      final oldestKey = blocks.keys.first;
      final removed = blocks.remove(oldestKey);
      if (removed != null) cachedBytes -= removed.length;
    }
    if (bytes.length <= maxCacheBytes) {
      blocks[idx] = bytes;
      cachedBytes += bytes.length;
    }
  }

  Uint8List? readCached(int start, int end) {
    if (end < start) return null;
    final firstBlock = start ~/ StreamCacheProxy.blockSize;
    final lastBlock = end ~/ StreamCacheProxy.blockSize;
    for (var b = firstBlock; b <= lastBlock; b++) {
      if (!blocks.containsKey(b)) return null;
    }
    final totalLen = end - start + 1;
    final out = Uint8List(totalLen);
    var dst = 0;
    for (var b = firstBlock; b <= lastBlock; b++) {
      final blk = blocks.remove(b)!;
      blocks[b] = blk; // refresh LRU
      final blkStart = b * StreamCacheProxy.blockSize;
      final copyStart = max(start, blkStart) - blkStart;
      final copyEnd = min(end + 1, blkStart + blk.length) - blkStart;
      final len = copyEnd - copyStart;
      out.setRange(dst, dst + len, blk, copyStart);
      dst += len;
    }
    return out;
  }

  StreamCacheMetrics get metrics {
    int? p50;
    int? maxVal;
    if (ttfbs.isNotEmpty) {
      final sorted = List<int>.of(ttfbs)..sort();
      p50 = sorted[sorted.length ~/ 2];
      maxVal = sorted.last;
    }
    return StreamCacheMetrics(
      httpReqs: httpReqs,
      http206: http206,
      lastStatus: lastStatus,
      upstreamBytes: upstreamBytes,
      downstreamBytes: downstreamBytes,
      cacheHitBytes: cacheHitBytes,
      ttfbP50Ms: p50,
      ttfbMaxMs: maxVal,
    );
  }
}

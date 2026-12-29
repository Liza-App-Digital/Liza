import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';

/// QoE-маяк медиа (спека 2026-11-24 + QoE v2 2026-12-25): одна запись на попытку
/// просмотра или отправки видео → `POST /liza/telemetry/v1/media`.
///
/// Модель чистая — без Player, Room и сети: хост (просмотрщик, трекер отправки)
/// сообщает факты, модель копит измерения и РОВНО ОДИН раз отдаёт финал в
/// [MediaQoe.sink]. В запись не попадают ни ключи/iv, ни mxc, ни сырые
/// eventId/roomId, ни URL и имя файла — только числа, закрытые enum-ы, короткий
/// host и хэш-метки чата/сообщения [MediaQoe.tags].
abstract interface class MediaQoeSink {
  /// Попытка началась. Запись хранится до [finished]: если приложение убьют
  /// раньше, при следующем старте она уйдёт как `abandoned_unknown` (либо
  /// с `startup_sla_breached=true`, если нарушение SLA 20 с уже зафиксировано).
  void opened(Map<String, Object> event);

  /// Итог попытки (та же `attempt_id`, что в [opened]).
  void finished(Map<String, Object> event);

  /// Попытка снята без итога (не учитывается вовсе).
  void dropped(String attemptId);
}

/// Уровень доказательства первого видеокадра (AC-01, AC-14, AC-22, AC-29).
enum FrameEvidence {
  /// Подтверждённый вывод видеокадра backend-ом/текстурой → даёт подтверждённый TTFF.
  rendered('rendered'),

  /// Видеодекодер декодирует кадры, но вывода на экран нет → НЕ подтверждённый TTFF.
  decodedUnverified('decoded_unverified'),

  /// Платформа не даёт достоверного render-сигнала, но параметры видео и позиция идут.
  unknown('unknown'),

  /// Видеокадр не получен.
  none('none');

  const FrameEvidence(this.wire);
  final String wire;
}

abstract final class MediaQoe {
  /// Приёмник событий; null — маяк выключен (тесты, фоновые изоляты).
  static MediaQoeSink? sink;

  /// Тип сети на момент события; обновляет [MediaQoeReporter].
  static String net = 'unknown';

  /// Счётчики открытий поверхностей воспроизведения для знаменателя покрытия (AC-12).
  static final Map<String, int> _surfaceOpens = {
    'viewer': 0,
    'story': 0,
    'inline_bot': 0,
  };

  static void recordSurfaceOpen(String surface) {
    if (_surfaceOpens.containsKey(surface)) {
      _surfaceOpens[surface] = (_surfaceOpens[surface] ?? 0) + 1;
    }
  }

  /// Забрать и обнулить накопленные счётчики открытий поверхностей для отправки.
  static Map<String, int> takeSurfaceOpens() {
    final out = <String, int>{};
    for (final entry in _surfaceOpens.entries) {
      if (entry.value > 0) {
        out[entry.key] = entry.value;
        _surfaceOpens[entry.key] = 0;
      }
    }
    return out;
  }

  static final _random = Random.secure();

  static String newAttemptId() {
    final bytes = List<int>.generate(16, (_) => _random.nextInt(256));
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    return bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  }

  static final _mime = RegExp(r'^(video|audio|image)/[a-z0-9.+-]{1,40}$');
  static final _host = RegExp(r'^[a-z0-9.-]{1,64}$');
  static final _token = RegExp(r'^[a-zA-Z0-9._-]{1,32}$');
  static final _errCode = RegExp(r'^[a-z0-9_-]{1,40}$');

  // Типоспецифичные потолки (P1-2 / AC-09).
  static const int maxDurationMs = 86400000;
  static const int maxBytes = 100000000000; // 10^11 (~100 ГБ)
  static const int maxCount = 10000000; // 10^7
  static const int maxDim = 16384;

  static int? clampInt(int? value, int maxVal) {
    if (value == null || value < 0) return null;
    return value > maxVal ? maxVal : value;
  }

  static String? safeLowerToken(String? value, {int maxLen = 32}) {
    if (value == null) return null;
    final cleaned = value
        .trim()
        .toLowerCase()
        .replaceAll(RegExp(r'[^a-z0-9_.-]+'), '_')
        .replaceAll(RegExp(r'^_+|_+$'), '');
    if (cleaned.isEmpty) return null;
    return cleaned.length > maxLen ? cleaned.substring(0, maxLen) : cleaned;
  }

  static final _flightToken = RegExp(r'^[a-zA-Z0-9._:-]{1,32}$');

  /// Приводит `flight` к строгому контракту `media_qoe_protocol.py` (P1-3):
  /// ≤ 30 events, ≤ 60 samples, ≤ 24 upstream, ≤ 4096 UTF-8 байт.
  static Map<String, Object>? sanitizeFlight(Map<String, Object>? raw) {
    if (raw == null) return null;
    final out = <String, Object>{};
    for (final k in const ['elapsed_s', 'from_open_s']) {
      final v = raw[k];
      if (v is int && v >= 0 && v <= 86400) out[k] = v;
    }
    var truncated = raw['truncated'] == true;
    final events = <List<Object>>[];
    if (raw['events'] is List) {
      final list = raw['events'] as List;
      final start = list.length > 30 ? list.length - 30 : 0;
      if (start > 0) truncated = true;
      for (var i = start; i < list.length; i++) {
        final item = list[i];
        if (item is List &&
            item.length == 2 &&
            item[0] is int &&
            (item[0] as int) >= 0 &&
            (item[0] as int) <= 86400 &&
            item[1] is String &&
            _flightToken.hasMatch(item[1] as String)) {
          events.add([item[0] as int, item[1] as String]);
        }
      }
    }
    final samples = <List<int>>[];
    if (raw['samples'] is List) {
      final list = raw['samples'] as List;
      final start = list.length > 60 ? list.length - 60 : 0;
      if (start > 0) truncated = true;
      for (var i = start; i < list.length; i++) {
        final item = list[i];
        if (item is List && item.length == 5) {
          final nums = <int>[];
          var ok = true;
          for (final x in item) {
            if (x is int && x >= 0 && x <= maxCount) {
              nums.add(x);
            } else {
              ok = false;
              break;
            }
          }
          if (ok) samples.add(nums);
        }
      }
    }
    final upstream = <Map<String, Object>>[];
    if (raw['upstream'] is List) {
      final list = raw['upstream'] as List;
      final start = list.length > 24 ? list.length - 24 : 0;
      if (start > 0) truncated = true;
      for (var i = start; i < list.length; i++) {
        final item = list[i];
        if (item is! Map) continue;
        final clean = <String, Object>{};
        for (final entry in const {
          't': maxDurationMs,
          'r': maxCount,
          's': 999,
          'ttfb': maxDurationMs,
          'kb': maxCount,
          'ms': maxDurationMs,
        }.entries) {
          final v = item[entry.key];
          if (v is int && v >= 0 && v <= entry.value) clean[entry.key] = v;
        }
        final end = item['end'];
        if (end is String && _flightToken.hasMatch(end)) clean['end'] = end;
        upstream.add(clean);
      }
    }
    Map<String, Object> build() => {
      ...out,
      if (raw['frame_shown'] is bool) 'frame_shown': raw['frame_shown'] as bool,
      if (raw['attempt_swapped'] is bool)
        'attempt_swapped': raw['attempt_swapped'] as bool,
      'events': events,
      'samples': samples,
      'upstream': upstream,
      'truncated': truncated,
    };
    var result = build();
    while (utf8.encode(jsonEncode(result)).length > 4096) {
      truncated = true;
      if (samples.isNotEmpty) {
        samples.removeAt(0);
      } else if (upstream.isNotEmpty) {
        upstream.removeAt(0);
      } else if (events.isNotEmpty) {
        events.removeAt(0);
      } else {
        return null;
      }
      result = build();
    }
    return result;
  }

  static String? safeMime(String? value) {
    final v = value?.toLowerCase().split(';').first.trim();
    return v != null && _mime.hasMatch(v) ? v : null;
  }

  /// Для отправки меряем и документы. Значение — из закрытого набора (его же
  /// принимает сервер): сырой тип файла на сервер не уходит.
  static String? sendMime(String? value) {
    final media = safeMime(value);
    if (media != null) return media;
    final v = value?.toLowerCase().split(';').first.trim();
    if (v == null || !v.contains('/')) return null;
    return switch (v) {
      'application/pdf' || 'application/zip' => v,
      'application/msword' ||
      'application/vnd.openxmlformats-officedocument.wordprocessingml.document' =>
        'application/msword',
      'application/vnd.ms-excel' ||
      'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet' =>
        'application/vnd.ms-excel',
      'application/vnd.ms-powerpoint' ||
      'application/vnd.openxmlformats-officedocument.presentationml.presentation' =>
        'application/vnd.ms-powerpoint',
      _ => 'application/octet-stream',
    };
  }

  static String? safeHost(String? value) {
    final v = value?.toLowerCase();
    return v != null && _host.hasMatch(v) ? v : null;
  }

  static String? safeToken(String? value) {
    final v = value?.trim();
    return v != null && _token.hasMatch(v) ? v : null;
  }

  static String? safeErr(String? value) {
    final v = value
        ?.toLowerCase()
        .replaceAll('5xx', 'server')
        .replaceAll('4xx', 'client')
        .replaceAll('-', '_')
        .trim();
    return v != null && _errCode.hasMatch(v) ? v : null;
  }

  /// Метки чата и сообщения: sha256[:32] — тот же вектор, что
  /// `PushJournal.hash128`. Сырой id на сервер не уходит.
  static Map<String, Object> tags({String? roomId, String? eventId}) {
    try {
      return {
        if (roomId != null && roomId.isNotEmpty) 'room_tag': hash128(roomId),
        if (eventId != null && eventId.isNotEmpty)
          'content_tag': hash128(eventId),
      };
    } catch (_) {
      return const {};
    }
  }

  static String hash128(String value) =>
      sha256.convert(utf8.encode(value)).toString().substring(0, 32);

  /// Ошибки маяка никогда не доходят до плеера или отправки.
  static void _deliver(void Function(MediaQoeSink s) action) {
    final s = sink;
    if (s == null) return;
    try {
      action(s);
    } catch (_) {}
  }
}

/// Исходы просмотра (имена на проводе — snake_case, закрытый enum сервера).
enum MediaQoeViewOutcome {
  success('success'),
  vsf('vsf'),
  ebvs('ebvs'),
  vpf('vpf'),
  swappedOk('swapped_ok'),
  swappedFailed('swapped_failed'),
  userRetry('user_retry'),
  startupTimeout('startup_timeout'),
  startupTimeoutRecovered('startup_timeout_recovered'),
  unverifiedPlay('unverified_play');

  const MediaQoeViewOutcome(this.wire);
  final String wire;
}

/// Одна попытка просмотра: от старта воспроизведения до итога.
///
/// Ортогональные признаки (AC-01..AC-03, AC-14, AC-15, AC-22, AC-26, AC-29, AC-30, AC-35):
/// - `startupSlaBreached`: превышен ли 20-с дедлайн старта (необратимо!);
/// - `recoveryResult`: `none | recovered | failed | aborted`;
/// - `playbackFailed`: произошла ли терминальная ошибка воспроизведения;
/// - `frameEvidence`: `rendered | decoded_unverified | unknown | none`;
/// - `firstFrameMs`: строго `null`, если `frameEvidence != rendered`.
class MediaQoeViewSession {
  MediaQoeViewSession({
    required this.surface,
    String? mime,
    int? sizeBytes,
    bool? e2ee,
    String? host,
    String? homeserverHost,
    bool? isMmrHost,
    String? seekableMode,
    String? roomId,
    String? eventId,
    int Function()? wallClockMs,
    Stopwatch? clock,
  }) : attemptId = MediaQoe.newAttemptId(),
       _clock = clock ?? (Stopwatch()..start()),
       tsMs = (wallClockMs ?? _wallNow)() {
    _base = {
      'attempt_id': attemptId,
      'kind': 'view',
      'ts_ms': tsMs,
      'surface': surface,
      'mime': ?MediaQoe.safeMime(mime),
      if (MediaQoe.clampInt(sizeBytes, MediaQoe.maxBytes) case final int sb)
        'size_bytes': sb,
      'e2ee': ?e2ee,
      'host': ?MediaQoe.safeHost(host),
      'media_origin_host': ?MediaQoe.safeHost(host),
      'homeserver_host': ?MediaQoe.safeHost(homeserverHost),
      'is_mmr_host': ?isMmrHost,
      if (seekableMode == 'native_range' || seekableMode == 'sequential')
        'seekable_mode': seekableMode!,
      ...MediaQoe.tags(roomId: roomId, eventId: eventId),
    };
    _persistOpen();
  }

  static int _wallNow() => DateTime.now().millisecondsSinceEpoch;

  final String attemptId;
  final String surface;
  final int tsMs;
  final Stopwatch _clock;
  late final Map<String, Object> _base;

  // --- Состояние старта, кадра и восстановления ---
  int? _tUriMs;
  int? _tOpenCmdMs;
  int? _tTracksReadyMs;
  int? _tVideoParamsMs;
  int? _tFirstDecodedMs;
  int? _tFirstFrameMs;
  int? _tPlaybackProgressMs;
  int? _playbackStartMs;

  FrameEvidence _frameEvidence = FrameEvidence.none;
  bool _startupSlaBreached = false;
  bool _swapped = false;
  bool _fallbackActive = false;
  String _recoveryResult = 'none'; // none | recovered | failed | aborted
  bool _playbackFailed = false;
  bool _audioOnlySuspected = false;

  String? _path;
  String? _variantSelected;
  int _sourceGeneration = 1;
  int? _bwEstBps;

  // Скорости: раздельно до старта и во время проигрывания (+ нули на старте).
  int _netSum = 0;
  int _netSamples = 0;
  int _startupNetSum = 0;
  int _startupNetSamples = 0;
  int _playNetSum = 0;
  int _playNetSamples = 0;
  int _zeroSpeedTicks = 0;

  int _stallCount = 0;
  int _stallMs = 0;
  int? _stallSince;

  int _bgMs = 0;
  int? _bgSince;

  // Tier 2: декодер и транспорт
  String? _videoCodec;
  String? _audioCodec;
  String? _pixFmt;
  String? _hwdec;
  String? _voBackend;
  int? _videoW;
  int? _videoH;
  int? _videoBitrate;
  int? _droppedFrames;
  int? _decoderDroppedFrames;
  String? _mpvErrClass;

  int? _httpReqs;
  int? _http206;
  int? _httpStatusLast;
  int? _httpBytesRx;
  int? _upstreamTtfbP50Ms;
  int? _upstreamTtfbMaxMs;
  int? _decryptMs;
  int? _reDownloadRatioPct;
  String? _proxyPhaseEnd;
  String? _proxyErr;
  String? _errorKind;

  // Tier 3: компактный flight (прикладывается при проблемных/медленных попытках).
  Map<String, Object>? _flight;

  bool _finished = false;
  bool get finished => _finished;

  /// Подтверждённый рендер первого кадра (`frame_evidence == rendered`).
  bool get frameShown => _tFirstFrameMs != null;

  /// Воспроизведение стартовало (либо подтверждённый кадр, либо unverified play).
  bool get startedForUx =>
      _tFirstFrameMs != null ||
      _frameEvidence == FrameEvidence.unknown ||
      _frameEvidence == FrameEvidence.decodedUnverified;

  bool get startupSlaBreached => _startupSlaBreached;
  FrameEvidence get frameEvidence => _frameEvidence;
  int get sourceGeneration => _sourceGeneration;

  int get _now => _clock.elapsedMilliseconds;

  void _persistOpen() {
    MediaQoe._deliver(
      (s) => s.opened({
        ..._base,
        'outcome': 'abandoned_unknown',
        'net': MediaQoe.net,
        if (_startupSlaBreached) 'startup_sla_breached': true,
        if (_startupSlaBreached) 'startup_result': 'timeout',
        if (_path != null) 'path': _path!,
        'source_generation': _sourceGeneration,
      }),
    );
  }

  // --- Этапы старта ---

  void markUriResolved() {
    if (!_finished) _tUriMs ??= _now;
  }

  void markOpenIssued() {
    if (!_finished) _tOpenCmdMs ??= _now;
  }

  void markTracksReady() {
    if (!_finished) _tTracksReadyMs ??= _now;
  }

  void markVideoParamsReady({int? width, int? height}) {
    if (_finished) return;
    _tVideoParamsMs ??= _now;
    if (width != null && width > 0) {
      _videoW = MediaQoe.clampInt(width, MediaQoe.maxDim);
    }
    if (height != null && height > 0) {
      _videoH = MediaQoe.clampInt(height, MediaQoe.maxDim);
    }
  }

  /// Видеодекодер выдал кадр, но вывод на экран не подтверждён (AC-29).
  void markFirstDecoded() {
    if (_finished) return;
    _tFirstDecodedMs ??= _now;
    if (_frameEvidence == FrameEvidence.none) {
      _frameEvidence = FrameEvidence.decodedUnverified;
    }
  }

  /// Подтверждённый вывод первого видеокадра (AC-01, AC-29).
  void markFirstFrameRendered() {
    if (_finished) return;
    _frameEvidence = FrameEvidence.rendered;
    _tFirstFrameMs ??= _now;
    _playbackStartMs ??= _tFirstFrameMs;
    if (_fallbackActive) {
      _fallbackActive = false;
      _recoveryResult = 'recovered';
    }
  }

  /// Продвижение воспроизведения (`position > 0`). Если backend не даёт строгого
  /// render-сигнала, выставляет `unknown` без заполнения подтверждённого TTFF (AC-14).
  void markPlaybackProgress({
    required bool renderSignalAvailable,
    bool hasVideoTrack = true,
  }) {
    if (_finished) return;
    _tPlaybackProgressMs ??= _now;
    _playbackStartMs ??= _now;
    if (!renderSignalAvailable &&
        hasVideoTrack &&
        _tFirstFrameMs == null &&
        _frameEvidence == FrameEvidence.none) {
      _frameEvidence = FrameEvidence.unknown;
      if (_fallbackActive) {
        _fallbackActive = false;
        _recoveryResult = 'recovered';
      }
    }
  }

  /// Совместимость со старым вызовом:
  /// - `byDeadline: false` → подтверждённый вывод первого кадра (`rendered`).
  /// - `byDeadline: true` → **НЕ** кадр, а нарушение 20-с дедлайна старта (AC-01)!
  void markFirstFrame({required bool byDeadline}) {
    if (_finished) return;
    if (byDeadline) {
      markStartupTimeout();
    } else {
      markFirstFrameRendered();
    }
  }

  /// Необратимая фиксация нарушения 20-с SLA старта (AC-01, AC-03, AC-35).
  /// Немедленно обновляет `open`-запись в outbox на диске, чтобы убийство
  /// приложения между 20-й и 35-й с не потеряло нарушение SLA.
  void markStartupTimeout({bool audioOnlyStall = false}) {
    if (_finished) return;
    if (audioOnlyStall) {
      _audioOnlySuspected = true;
      _errorKind ??= 'audio_only_stall';
    }
    if (_startupSlaBreached) return;
    _startupSlaBreached = true;
    _persistOpen();
  }

  /// Автоматический переход на запасной источник (`source_generation` растёт).
  void markSwapped({int? generation}) {
    if (_finished) return;
    _swapped = true;
    _fallbackActive = true;
    _sourceGeneration = generation ?? (_sourceGeneration + 1);
  }

  void markFallbackFailed() {
    if (_finished) return;
    _fallbackActive = false;
    _recoveryResult = 'failed';
  }

  void setPath(String path) {
    if (!_finished &&
        const {'prefetch', 'proxy', 'stream', 'download'}.contains(path)) {
      _path = path;
    }
  }

  void setVariant(String variant, {int? bwEstBps}) {
    if (_finished) return;
    if (const {
      'original',
      '720p',
      '480p',
      '360p',
      'prefetch',
    }.contains(variant)) {
      _variantSelected = variant;
    }
    if (bwEstBps != null && bwEstBps >= 0) {
      _bwEstBps = MediaQoe.clampInt(bwEstBps, MediaQoe.maxBytes);
    }
  }

  void setDecoderMetrics({
    String? videoCodec,
    String? audioCodec,
    String? pixFmt,
    String? hwdec,
    String? voBackend,
    int? videoBitrate,
    int? droppedFrames,
    int? decoderDroppedFrames,
    String? mpvErrClass,
  }) {
    if (_finished) return;
    _videoCodec = MediaQoe.safeToken(videoCodec) ?? _videoCodec;
    _audioCodec = MediaQoe.safeToken(audioCodec) ?? _audioCodec;
    _pixFmt = MediaQoe.safeToken(pixFmt) ?? _pixFmt;
    _hwdec = MediaQoe.safeLowerToken(hwdec, maxLen: 32) ?? _hwdec;
    _voBackend = MediaQoe.safeToken(voBackend) ?? _voBackend;
    if (videoBitrate != null && videoBitrate >= 0) {
      _videoBitrate = MediaQoe.clampInt(videoBitrate, MediaQoe.maxBytes);
    }
    if (droppedFrames != null && droppedFrames >= 0) {
      _droppedFrames = MediaQoe.clampInt(droppedFrames, MediaQoe.maxCount);
    }
    if (decoderDroppedFrames != null && decoderDroppedFrames >= 0) {
      _decoderDroppedFrames = MediaQoe.clampInt(
        decoderDroppedFrames,
        MediaQoe.maxCount,
      );
    }
    _mpvErrClass = MediaQoe.safeLowerToken(mpvErrClass, maxLen: 32) ?? _mpvErrClass;
  }

  void setTransportMetrics({
    int? httpReqs,
    int? http206,
    int? httpStatusLast,
    int? httpBytesRx,
    int? upstreamTtfbP50Ms,
    int? upstreamTtfbMaxMs,
    int? decryptMs,
    int? reDownloadRatioPct,
    String? proxyPhaseEnd,
    String? proxyErr,
  }) {
    if (_finished) return;
    if (httpReqs != null) {
      _httpReqs = MediaQoe.clampInt(httpReqs, MediaQoe.maxCount);
    }
    if (http206 != null) {
      _http206 = MediaQoe.clampInt(http206, MediaQoe.maxCount);
    }
    if (httpStatusLast != null) {
      _httpStatusLast = MediaQoe.clampInt(httpStatusLast, 999);
    }
    if (httpBytesRx != null) {
      _httpBytesRx = MediaQoe.clampInt(httpBytesRx, MediaQoe.maxBytes);
    }
    if (upstreamTtfbP50Ms != null) {
      _upstreamTtfbP50Ms = MediaQoe.clampInt(
        upstreamTtfbP50Ms,
        MediaQoe.maxDurationMs,
      );
    }
    if (upstreamTtfbMaxMs != null) {
      _upstreamTtfbMaxMs = MediaQoe.clampInt(
        upstreamTtfbMaxMs,
        MediaQoe.maxDurationMs,
      );
    }
    if (decryptMs != null) {
      _decryptMs = MediaQoe.clampInt(decryptMs, MediaQoe.maxDurationMs);
    }
    if (reDownloadRatioPct != null) {
      _reDownloadRatioPct = MediaQoe.clampInt(
        reDownloadRatioPct,
        MediaQoe.maxCount,
      );
    }
    if (proxyPhaseEnd != null &&
        const {
          'idle',
          'connecting',
          'streaming',
          'retrying',
          'completed',
          'failed',
          'cancelled',
        }.contains(proxyPhaseEnd)) {
      _proxyPhaseEnd = proxyPhaseEnd;
    }
    _proxyErr = MediaQoe.safeErr(proxyErr) ?? _proxyErr;
  }

  void attachFlight(Map<String, Object>? flight) {
    if (!_finished && flight != null) {
      _flight = MediaQoe.sanitizeFlight(flight);
    }
  }

  /// Сэмпл скорости входа плеера (байт/с). Раздельно копится для фазы старта
  /// и фазы воспроизведения + подсчитываются нулевые тики на старте.
  void addNetSample(int? bytesPerSecond) {
    if (_finished || bytesPerSecond == null) return;
    if (bytesPerSecond <= 0) {
      if (!startedForUx && !_startupSlaBreached) _zeroSpeedTicks++;
      return;
    }
    _netSum += bytesPerSecond;
    _netSamples++;
    if (!startedForUx && !_startupSlaBreached) {
      _startupNetSum += bytesPerSecond;
      _startupNetSamples++;
    } else {
      _playNetSum += bytesPerSecond;
      _playNetSamples++;
    }
  }

  /// Переход «пауза за буфером» по сэмплам монитора (только после старта).
  void stallChanged(bool paused) {
    if (_finished) return;
    if (paused && _stallSince == null && startedForUx) {
      _stallSince = _now;
      _stallCount++;
    } else if (!paused && _stallSince != null) {
      _stallMs += _now - _stallSince!;
      _stallSince = null;
    }
  }

  void backgroundChanged(bool suspended) {
    if (_finished) return;
    if (suspended && _bgSince == null) {
      _bgSince = _now;
    } else if (!suspended && _bgSince != null) {
      _bgMs += _now - _bgSince!;
      _bgSince = null;
    }
  }

  // --- Терминальные переходы (полная таблица AC-30) ---

  /// Провал (error-overlay / жёсткий таймаут).
  void finishError({String? errorKind}) {
    if (_finished) return;
    final safe = MediaQoe.safeErr(errorKind);
    if (safe != null) _errorKind = safe;
    _playbackFailed = true;
    if (_fallbackActive) {
      _fallbackActive = false;
      _recoveryResult = 'failed';
    }
    final outcome = _resolveOutcome(exitReason: 'error');
    _finish(outcome, exitReason: 'error');
  }

  /// Пользователь ушёл (закрыл просмотрщик, свайпнул карусель, dispose).
  void finishExit({String exitReason = 'close'}) {
    if (_finished) return;
    final reason = const {'close', 'swipe', 'disposed'}.contains(exitReason)
        ? exitReason
        : 'close';
    if (_fallbackActive) {
      _fallbackActive = false;
      _recoveryResult = 'aborted';
    }
    final outcome = _resolveOutcome(exitReason: reason);
    _finish(outcome, exitReason: reason);
  }

  /// Пользователь нажал «Повторить» (новая попытка получит новый `attempt_id`).
  void finishRetry() {
    if (_finished) return;
    if (_fallbackActive) {
      _fallbackActive = false;
      _recoveryResult = 'aborted';
    }
    final outcome = _resolveOutcome(exitReason: 'retry');
    _finish(outcome, exitReason: 'retry');
  }

  MediaQoeViewOutcome _resolveOutcome({required String exitReason}) {
    // 1. Нарушение 20-с SLA старта (AC-01, AC-03, AC-26, AC-30):
    //    даже если после 20 с видео восстановилось (и/или потом упало),
    //    нарушение SLA НИКОГДА не стирается под обычный success.
    if (_startupSlaBreached) {
      if (_frameEvidence == FrameEvidence.rendered) {
        return MediaQoeViewOutcome.startupTimeoutRecovered;
      }
      return MediaQoeViewOutcome.startupTimeout;
    }

    // 2. Ошибка без нарушения 20-с таймаута:
    if (exitReason == 'error') {
      if (_swapped && !startedForUx) {
        return MediaQoeViewOutcome.swappedFailed;
      }
      if (startedForUx) {
        return MediaQoeViewOutcome.vpf;
      }
      return MediaQoeViewOutcome.vsf;
    }

    // 3. Не было старта до выхода/повтора:
    if (!startedForUx) {
      return exitReason == 'retry'
          ? MediaQoeViewOutcome.userRetry
          : MediaQoeViewOutcome.ebvs;
    }

    // 4. Воспроизведение шло, но без подтверждённого render-сигнала (AC-14, AC-29):
    if (_frameEvidence != FrameEvidence.rendered) {
      return MediaQoeViewOutcome.unverifiedPlay;
    }

    // 5. Подтверждённый старт:
    return _swapped
        ? MediaQoeViewOutcome.swappedOk
        : MediaQoeViewOutcome.success;
  }

  String _startupResultWire() {
    if (_startupSlaBreached) return 'timeout';
    if (_frameEvidence == FrameEvidence.rendered) return 'started';
    if (_frameEvidence == FrameEvidence.unknown ||
        _frameEvidence == FrameEvidence.decodedUnverified) {
      return 'unknown';
    }
    if (_playbackFailed) return 'failed';
    return 'abandoned';
  }

  bool _isDiagnosticAttempt(MediaQoeViewOutcome outcome, int now) {
    if (outcome != MediaQoeViewOutcome.success &&
        outcome != MediaQoeViewOutcome.unverifiedPlay) {
      return true;
    }
    if (_startupSlaBreached || _swapped || _playbackFailed) return true;
    if ((_tFirstFrameMs ?? 0) > 5000) return true;
    if (outcome == MediaQoeViewOutcome.ebvs && now >= 5000) return true;
    return false;
  }

  Map<String, Object> _event(
    MediaQoeViewOutcome outcome, {
    required String exitReason,
  }) {
    final now = MediaQoe.clampInt(_now, MediaQoe.maxDurationMs) ?? 0;
    final stallMs =
        MediaQoe.clampInt(
          _stallMs + (_stallSince == null ? 0 : _now - _stallSince!),
          MediaQoe.maxDurationMs,
        ) ??
        0;
    final bgMs =
        MediaQoe.clampInt(
          _bgMs + (_bgSince == null ? 0 : _now - _bgSince!),
          MediaQoe.maxDurationMs,
        ) ??
        0;
    final includeTier2 = _isDiagnosticAttempt(outcome, now);
    final ev = <String, Object>{
      ..._base,
      'outcome': outcome.wire,
      'net': MediaQoe.net,
      'watch_ms': now,
      'startup_sla_breached': _startupSlaBreached,
      'startup_result': _startupResultWire(),
      'recovery_result': _recoveryResult,
      'playback_failed': _playbackFailed,
      'exit_reason': exitReason,
      'frame_evidence': _frameEvidence.wire,
      'swapped': _swapped,
      'source_generation': _sourceGeneration,
      if (_tFirstFrameMs != null) ...{
        'ttff_ms': MediaQoe.clampInt(_tFirstFrameMs, MediaQoe.maxDurationMs)!,
        't_first_frame_ms': MediaQoe.clampInt(
          _tFirstFrameMs,
          MediaQoe.maxDurationMs,
        )!,
        'frame_by_deadline': false,
      },
      if (outcome == MediaQoeViewOutcome.ebvs) 'exit_before_frame_ms': now,
      if (_tUriMs != null)
        't_uri_ms': MediaQoe.clampInt(_tUriMs, MediaQoe.maxDurationMs)!,
      if (_tOpenCmdMs != null)
        't_open_cmd_ms': MediaQoe.clampInt(_tOpenCmdMs, MediaQoe.maxDurationMs)!,
      if (_tTracksReadyMs != null)
        't_tracks_ready_ms': MediaQoe.clampInt(
          _tTracksReadyMs,
          MediaQoe.maxDurationMs,
        )!,
      if (_tVideoParamsMs != null)
        't_video_params_ms': MediaQoe.clampInt(
          _tVideoParamsMs,
          MediaQoe.maxDurationMs,
        )!,
      if (_tFirstDecodedMs != null)
        't_first_decoded_ms': MediaQoe.clampInt(
          _tFirstDecodedMs,
          MediaQoe.maxDurationMs,
        )!,
      if (_tPlaybackProgressMs != null)
        't_playback_progress_ms': MediaQoe.clampInt(
          _tPlaybackProgressMs,
          MediaQoe.maxDurationMs,
        )!,
      if (_playbackStartMs != null)
        'playback_start_ms': MediaQoe.clampInt(
          _playbackStartMs,
          MediaQoe.maxDurationMs,
        )!,
      'stall_count': MediaQoe.clampInt(_stallCount, MediaQoe.maxCount)!,
      'stall_ms': stallMs,
      'bg_ms': bgMs,
      'path': ?_path,
      'variant_selected': ?_variantSelected,
      'error_kind': ?_errorKind,
      if (_audioOnlySuspected) 'audio_only_suspected': true,
      if (_netSamples > 0)
        'net_bytes_per_s': MediaQoe.clampInt(
          _netSum ~/ _netSamples,
          MediaQoe.maxBytes,
        )!,
      if (_startupNetSamples > 0)
        'net_bytes_per_s_startup': MediaQoe.clampInt(
          _startupNetSum ~/ _startupNetSamples,
          MediaQoe.maxBytes,
        )!,
      if (_playNetSamples > 0)
        'net_bytes_per_s_play': MediaQoe.clampInt(
          _playNetSum ~/ _playNetSamples,
          MediaQoe.maxBytes,
        )!,
      if (_zeroSpeedTicks > 0)
        'zero_speed_ticks': MediaQoe.clampInt(
          _zeroSpeedTicks,
          MediaQoe.maxCount,
        )!,
    };

    if (includeTier2) {
      ev.addAll({
        'video_codec': ?_videoCodec,
        'audio_codec': ?_audioCodec,
        'pix_fmt': ?_pixFmt,
        'hwdec': ?_hwdec,
        'vo_backend': ?_voBackend,
        'video_w': ?_videoW,
        'video_h': ?_videoH,
        'video_bitrate': ?_videoBitrate,
        'dropped_frames': ?_droppedFrames,
        'decoder_dropped_frames': ?_decoderDroppedFrames,
        'mpv_err_class': ?_mpvErrClass,
        'http_reqs': ?_httpReqs,
        'http_206': ?_http206,
        'http_status_last': ?_httpStatusLast,
        'http_bytes_rx': ?_httpBytesRx,
        'upstream_ttfb_p50_ms': ?_upstreamTtfbP50Ms,
        'upstream_ttfb_max_ms': ?_upstreamTtfbMaxMs,
        'decrypt_ms': ?_decryptMs,
        're_download_ratio_pct': ?_reDownloadRatioPct,
        'proxy_phase_end': ?_proxyPhaseEnd,
        'proxy_err': ?_proxyErr,
        'bw_est_bps': ?_bwEstBps,
        if (_flight != null) 'flight': _flight!,
      });
    }
    return ev;
  }

  void _finish(MediaQoeViewOutcome outcome, {required String exitReason}) {
    if (_finished) return;
    _finished = true;
    final event = _event(outcome, exitReason: exitReason);
    MediaQoe._deliver((s) => s.finished(event));
  }
}

class _SendAttempt {
  _SendAttempt(this.base) : clock = Stopwatch()..start();
  final Map<String, Object> base;
  final Stopwatch clock;
  Map<String, Object> tags = const {};
  final phaseMs = <String, int>{};
  String? phase;
  int phaseSince = 0;

  void enter(String next) {
    final now = clock.elapsedMilliseconds;
    final current = phase;
    if (current != null) {
      phaseMs[current] = (phaseMs[current] ?? 0) + now - phaseSince;
    }
    phase = next;
    phaseSince = now;
  }
}

/// Попытки отправки по txid. Ключ — (txid, attempt): после итога/снятия
/// повтор того же txid — новая попытка с новым `attempt_id`.
class MediaQoeSendTracker {
  MediaQoeSendTracker({int Function()? wallClockMs})
    : _wall = wallClockMs ?? (() => DateTime.now().millisecondsSinceEpoch);

  final int Function() _wall;
  final _open = <String, _SendAttempt>{};

  static const _phaseFields = {
    'preparing': 'prepare_ms',
    'compressing': 'compress_ms',
    'uploading': 'upload_ms',
    'waitingNetwork': 'wait_network_ms',
  };

  bool isOpen(String txid) => _open.containsKey(txid);

  /// Начало попытки. Повторный вызов на открытой попытке (retry на 429
  /// внутри SDK) — та же попытка.
  void begin(
    String txid, {
    String? mime,
    int? sizeBytes,
    bool? e2ee,
    bool? album,
  }) {
    if (_open.containsKey(txid)) return;
    final safeMime = MediaQoe.sendMime(mime);
    if (safeMime == null || safeMime.startsWith('audio/')) return;
    final attempt = _SendAttempt({
      'attempt_id': MediaQoe.newAttemptId(),
      'kind': 'send',
      'ts_ms': _wall(),
      'mime': safeMime,
      if (MediaQoe.clampInt(sizeBytes, MediaQoe.maxBytes) case final int sb)
        'size_bytes': sb,
      'e2ee': ?e2ee,
      'album': ?album,
    })..enter('preparing');
    _open[txid] = attempt;
    MediaQoe._deliver(
      (s) => s.opened({
        ...attempt.base,
        'outcome': 'abandoned_unknown',
        'net': MediaQoe.net,
      }),
    );
  }

  /// Смена этапа: `UploadPhase.name`.
  void phase(String txid, String phase) {
    final attempt = _open[txid];
    if (attempt == null || !_phaseFields.containsKey(phase)) return;
    if (attempt.phase != phase) attempt.enter(phase);
  }

  /// Сервер принял событие: метки чата и сообщения — только для итога `sent`
  /// (event_id до подтверждения не существует).
  void identified(String txid, {String? roomId, String? eventId}) {
    final attempt = _open[txid];
    if (attempt != null) {
      attempt.tags = MediaQoe.tags(roomId: roomId, eventId: eventId);
    }
  }

  void sent(String txid) => _finish(txid, 'sent');

  void failed(String txid, {String? errorKind}) =>
      _finish(txid, 'failed_terminal', errorKind: errorKind);

  void canceled(String txid) => _finish(txid, 'canceled');

  /// Снятие без итога (unregister без статуса) — не учитываем.
  void drop(String txid) {
    final attempt = _open.remove(txid);
    if (attempt == null) return;
    final id = attempt.base['attempt_id'] as String;
    MediaQoe._deliver((s) => s.dropped(id));
  }

  void _finish(String txid, String outcome, {String? errorKind}) {
    final attempt = _open.remove(txid);
    if (attempt == null) return;
    attempt.enter('done');
    final total =
        MediaQoe.clampInt(
          attempt.clock.elapsedMilliseconds,
          MediaQoe.maxDurationMs,
        ) ??
        0;
    final uploadMs = attempt.phaseMs['uploading'];
    final size = attempt.base['size_bytes'] as int?;
    final kind = MediaQoe.safeErr(errorKind);
    final event = <String, Object>{
      ...attempt.base,
      'outcome': outcome,
      'net': MediaQoe.net,
      'duration_ms': total,
      for (final e in _phaseFields.entries)
        if (attempt.phaseMs[e.key] case final int ms)
          e.value: MediaQoe.clampInt(ms, MediaQoe.maxDurationMs)!,
      if (outcome == 'sent') ...attempt.tags,
      if (outcome == 'sent' && size != null) 'bytes': size,
      if (outcome == 'sent' && size != null && uploadMs != null && uploadMs > 0)
        'net_bytes_per_s': MediaQoe.clampInt(
          size * 1000 ~/ uploadMs,
          MediaQoe.maxBytes,
        )!,
      if (kind != null) 'error_kind': kind,
    };
    MediaQoe._deliver((s) => s.finished(event));
  }
}

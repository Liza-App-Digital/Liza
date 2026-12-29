import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:http_parser/http_parser.dart';
import 'package:matrix/matrix.dart';

import 'package:liza/utils/result_screen.dart';

import 'package:liza/config/app_config.dart';
import 'package:liza/utils/app_foreground_clock.dart';
import 'package:liza/utils/custom_http_client.dart';
import 'package:liza/utils/journey.dart';
import 'package:liza/utils/matrix_sdk_extensions/event_extension.dart';
import 'package:liza/utils/media_qoe_session.dart';
import 'package:liza/utils/net_error_class.dart';
import 'package:liza/utils/reach_probe.dart';

enum TranscriptionErrorKind {
  network,
  timeout,
  auth,
  server,
  serviceBusy,
  decrypt,
  parse,
  // 422 audio_empty/bad_audio: файл пустой или битый ещё у отправителя
  // (RL-voice-empty-recording-guard). Повтор бесполезен — это не «ошибка сервера».
  emptyAudio,
  // 413 audio_too_long/file_too_large: запись длиннее лимита сервера (300 с).
  // Ожидаемый отказ по входу, не сбой сервиса — в мониторинг не идёт.
  tooLong,
}

class TranscriptionException implements Exception {
  final TranscriptionErrorKind kind;
  final String message;
  final int? statusCode;

  /// `server_reason` «Эталона»: причина отказа из тела ответа или вывод клиента
  /// (`job_lost`, `rate_limited`) — значение из [TranscriptionService.serverReasons].
  final String? serverReason;

  const TranscriptionException(
    this.kind,
    this.message, {
    this.statusCode,
    this.serverReason,
  });

  @override
  String toString() => 'TranscriptionException($kind): $message';
}

class TranscriptionService {
  final Client client;
  final Map<String, String> _cache = {};
  final List<String> _cacheOrder = [];
  // После обрыва GET сохраняем только адрес задачи, без записи и токена.
  final _accepted = <String, String>{};
  final Map<String, Future<String>> _pending = {};
  final http.Client _httpClient;

  static const int _maxCacheSize = 200;
  // 300с покрывает worst-case обработки голосового на максимальной
  // разрешённой длине записи (300с, см. maxRecordingDuration в
  // recording_view_model.dart) — по замерам на проде end-to-end время
  // растёт примерно как 0.8×длительность_аудио + 10с.
  static const Duration _requestTimeout = Duration(seconds: 300);

  // Авто-расшифровка в личке с ИИ-ботом (RL-ai-dm-voice-auto-transcript):
  // сервер даёт человеку 10 запросов/мин, автоматика берёт не больше 4 —
  // остальное остаётся ручной 🎤. По одному за раз: при открытии чата с
  // десятком голосовых запросы идут очередью, а не залпом.
  static const int autoPerMinute = 4;
  @visibleForTesting
  Duration autoWindow = const Duration(minutes: 1);
  Future<void> _autoChain = Future.value();
  final List<DateTime> _autoStarts = [];
  final Map<String, Future<String?>> _autoQueued = {};
  // Неудачная авто-попытка не повторяется до конца сессии: иначе каждый
  // перестроенный пузырь (скролл) заново бился бы в 429/недоступный сервис.
  final Set<String> _autoFailed = {};

  /// Подмена сетевой части в тестах (скачивание + POST в transcribe).
  @visibleForTesting
  Future<String> Function(Event event)? debugFetch;

  TranscriptionService(
    this.client, {
    @visibleForTesting http.Client? httpClient,
  }) : _httpClient = httpClient ?? CustomHttpClient.createHTTPClient();

  /// Опрос задачи (`Prefer: respond-async`, LABA-3012): долгое соединение на
  /// десятки секунд рвёт сеть человека (Петр 08.12: обрыв на 15,8 с, сервер
  /// задачу довёл), короткие GET — нет.
  ///
  /// Бюджет — время на ЭКРАНЕ ([AppForegroundClock]): в фоне таймеры стоят, ОС
  /// рвёт сокеты, и сон не должен съедать ожидание. Потолок по настенным часам
  /// не даёт спиннеру висеть бесконечно, если приложение то и дело засыпает.
  /// Число опросов бюджетом не служит: каждый GET может длиться до 20 с, и
  /// 150 опросов давали спиннер на 50+ минут.
  @visibleForTesting
  Duration pollInterval = const Duration(seconds: 2);
  @visibleForTesting
  Duration pollBudget = const Duration(seconds: 300);
  @visibleForTesting
  Duration pollCeiling = const Duration(minutes: 15);
  static const Duration _pollTimeout = Duration(seconds: 20);

  /// Подряд идущие обрывы опроса, которые не прерывают ожидание: задача на
  /// сервере жива, а мобильная сеть/VPN роняет отдельные GET.
  static const int maxPollFailures = 5;

  /// Проба доступности после сетевого провала (`reach` «Эталона»). Подменяется
  /// в тестах; на итог расшифровки не влияет.
  @visibleForTesting
  Future<String> Function(Uri homeserver)? reachProbe;

  /// Закрытый список `server_reason` сервера «Эталона».
  static const serverReasons = {
    'stale',
    'enqueue_failed',
    'blob_missing',
    'provider_unavailable',
    'provider_rate_limited',
    'internal_error',
    'other',
    'queue_unavailable',
    'service_busy',
    'job_lost',
    'rate_limited',
  };

  /// 422 `audio_empty`/`bad_audio` от transcribe — брак самого файла, не сбой
  /// сервера (RL-voice-empty-recording-guard); 413 — запись длиннее лимита
  /// (RL-transcribe-too-long-not-server-error).
  @visibleForTesting
  static TranscriptionException? rejectedInput(http.Response response) =>
      switch (response.statusCode) {
        422 => const TranscriptionException(
          TranscriptionErrorKind.emptyAudio,
          'Аудио пустое или повреждено',
          statusCode: 422,
        ),
        413 => const TranscriptionException(
          TranscriptionErrorKind.tooLong,
          'Голосовое длиннее лимита расшифровки',
          statusCode: 413,
        ),
        _ => null,
      };

  static String _keyOf(Event event) => '${event.room.id}:${event.eventId}';

  /// Уже известная расшифровка — синхронно, чтобы пересозданный пузырь
  /// (desktop/Web без keep-alive) показал текст в первом же кадре.
  String? cachedText(Event event) => _cache[_keyOf(event)];

  /// Авто-расшифровка: очередь по одному, не больше [autoPerMinute] в минуту.
  /// Возвращает null, если событие уже проваливалось в этой сессии. Первую
  /// ошибку пробрасывает (вызывающий решает, докладывать ли в мониторинг).
  Future<String?> autoTranscribe(Event event) {
    final key = _keyOf(event);
    final cached = _cache[key];
    if (cached != null) return Future.value(cached);
    if (_autoFailed.contains(key)) return Future.value(null);
    final queued = _autoQueued[key];
    if (queued != null) return queued;

    final completer = Completer<String?>();
    _autoQueued[key] = completer.future;
    _autoChain = _autoChain.then((_) async {
      try {
        if (_cache[key] == null) await _waitAutoSlot();
        completer.complete(await transcribe(event));
      } catch (e, s) {
        _autoFailed.add(key);
        completer.completeError(e, s);
      } finally {
        _autoQueued.remove(key);
      }
    });
    return completer.future;
  }

  Future<void> _waitAutoSlot() async {
    while (true) {
      final now = DateTime.now();
      _autoStarts.removeWhere((t) => now.difference(t) >= autoWindow);
      if (_autoStarts.length < autoPerMinute) {
        _autoStarts.add(now);
        return;
      }
      await Future.delayed(autoWindow - now.difference(_autoStarts.first));
    }
  }

  Future<String> transcribe(Event event) async {
    final cacheKey = _keyOf(event);

    final cached = _cache[cacheKey];
    if (cached != null) return cached;

    final pending = _pending[cacheKey];
    if (pending != null) return pending;

    // Попытка «Эталона» — только после промаха кэша и без дублей для
    // присоединившихся к уже идущему запросу.
    final attempt = Journey.start('transcribe', stage: 'download');
    final mark = AppForegroundClock.mark();
    final start = Journey.clock();
    final trace = TranscribeTrace();
    final fetch = debugFetch;
    final future = fetch == null
        ? _doTranscribe(event, cacheKey, attempt, trace)
        : fetch(event).then((text) {
            _addToCache(cacheKey, text);
            return text;
          });
    _pending[cacheKey] = future;
    try {
      final text = await future;
      _finishJourney(attempt, event, trace, text: text);
      if (text.isNotEmpty) {
        ResultScreen.ready(event, 'transcribe', start, mark, audio: true);
      }
      return text;
    } catch (e) {
      _finishJourney(attempt, event, trace, error: e);
      rethrow;
    } finally {
      _pending.remove(cacheKey);
    }
  }

  void _finishJourney(
    JourneyAttempt attempt,
    Event event,
    TranscribeTrace trace, {
    String? text,
    Object? error,
  }) {
    try {
      final (outcome, fields) = transcribeJourneyOutcome(
        text: text,
        error: error,
      );
      final audioMs = event.content
          .tryGetMap<String, Object?>('info')
          ?.tryGet<int>('duration');
      final all = <String, Object>{
        ...fields,
        ...MediaQoe.tags(roomId: event.room.id, eventId: event.eventId),
        ...trace.fields(error),
        'latency_ms': attempt.elapsedMs,
        if (audioMs != null && audioMs >= 0) 'audio_ms': audioMs,
      };
      final homeserver = client.homeserver;
      final errClass = all['err_class'];
      // Сетевой провал: наша ли инфраструктура лежит или у человека нет сети
      // вообще. Итог в журнал — после пробы (≤5 с); пузырю ошибка уже ушла.
      if (homeserver == null ||
          errClass is! String ||
          !netTransportErrorClasses.contains(errClass)) {
        attempt.finish(outcome, all);
        return;
      }
      final probe = reachProbe ?? ReachProbe.check;
      unawaited(
        probe(
          homeserver,
        ).then<String>((r) => r, onError: (_) => 'unknown').then((reach) {
          attempt.finish(outcome, {
            ...all,
            'reach': reach,
            'all_down': reach == 'all_down',
          });
        }),
      );
    } catch (_) {}
  }

  /// Итог расшифровки → исход и поля `transcribe` (без latency/audio).
  /// 413 `audio_too_long` клиент сейчас кладёт в общий `server` — здесь его
  /// отличаем по статусу; 422 — брак файла, а не сбой сервиса.
  @visibleForTesting
  static (String, Map<String, Object>) transcribeJourneyOutcome({
    String? text,
    Object? error,
  }) {
    if (error == null) {
      return (
        (text ?? '').trim().isEmpty ? 'empty' : 'ok',
        {'http_status': 200},
      );
    }
    final status = error is TranscriptionException ? error.statusCode : null;
    final fields = <String, Object>{'http_status': ?status};
    if (status == 413) return ('too_long', fields);
    if (error is! TranscriptionException) {
      return ('failed', {...fields, 'error_kind': 'other'});
    }
    final kind = switch (error.kind) {
      _ when status == 429 => 'rate_limited',
      TranscriptionErrorKind.emptyAudio => 'empty_audio',
      TranscriptionErrorKind.tooLong => 'too_long',
      TranscriptionErrorKind.serviceBusy => 'service_busy',
      final k => k.name,
    };
    return ('failed', {...fields, 'error_kind': kind});
  }

  Future<String> _doTranscribe(
    Event event,
    String cacheKey,
    JourneyAttempt attempt,
    TranscribeTrace trace,
  ) async {
    final known = _accepted[cacheKey];
    if (known != null) {
      trace.resumed = true;
      return _pollText(known, event, cacheKey, attempt, trace, null);
    }
    final matrixFile = await _download(event, trace);
    // Стадия 2: отправить на сервер и дождаться итога
    attempt.stage('http');
    trace.phase = 'upload';
    final post = Stopwatch()..start();
    final http.Response response;
    try {
      response = await _post(event, matrixFile, trace);
    } finally {
      trace.postMs = post.elapsedMilliseconds;
    }
    trace.isAsync = response.statusCode == 202;
    if (response.statusCode == 202) {
      trace.noteAccepted(response);
      return _pollText(
        _jobIdOf(response),
        event,
        cacheKey,
        attempt,
        trace,
        matrixFile,
      );
    }
    trace.phase = 'server_job';
    return _textFrom(response, cacheKey);
  }

  Future<MatrixFile> _download(Event event, TranscribeTrace trace) async {
    // Стадия 1: скачать и расшифровать вложение
    MatrixFile matrixFile;
    final download = Stopwatch()..start();
    try {
      try {
        matrixFile = await event.downloadAndDecryptAttachmentHealed();
      } catch (e) {
        // Одна повторная попытка на транспортный обрыв: на мобильной сети
        // соединение с хранилищем регулярно не поднимается за 15 с
        // (`CustomHttpClient.connectionTimeout`) — Эталон 09.12: 3 из 4 отказов
        // Новокшонова, `last_stage=download`, ровно ~15 с. HTTP-коды и
        // настоящий decrypt не повторяем (RL-media-http-error-gate).
        if (!isRetryableDownloadFailure(e)) rethrow;
        Logs().w('[Transcribe] Сетевой обрыв загрузки, повтор: $e');
        trace.retriedDownload = true;
        trace.transportRetries++;
        await _waitForNetwork(e);
        matrixFile = await event.downloadAndDecryptAttachmentHealed();
      }
    } catch (e) {
      Logs().w('[Transcribe] Ошибка загрузки/расшифровки: $e');
      // Стадия 1 — это СКАЧАТЬ и расшифровать: сетевой обрыв здесь так же
      // штатен, как sha256-mismatch. Раньше оба заворачивались в `decrypt` →
      // алёрт врал `reason=transcription-decrypt`, а пользователь читал «Не
      // удалось расшифровать» при живом файле и моргнувшей сети (инцидент
      // 2026-09-09, issue GlitchTip #111). Классифицируем по ТИПУ ошибки.
      final kind = stageOneKindFor(e);
      trace.phase = kind == TranscriptionErrorKind.decrypt
          ? 'decrypt'
          : 'download';
      if (kind != TranscriptionErrorKind.decrypt) trace.cause = e;
      throw TranscriptionException(kind, e.toString());
    } finally {
      trace.downloadMs = download.elapsedMilliseconds;
    }
    trace.fileBytes = matrixFile.bytes.length;

    return matrixFile;
  }

  void _rememberJob(String key, String job) {
    _accepted[key] = job;
    if (_accepted.length > _maxCacheSize) {
      _accepted.remove(_accepted.keys.first);
    }
  }

  Future<String> _pollText(
    String job,
    Event event,
    String key,
    JourneyAttempt attempt,
    TranscribeTrace trace,
    MatrixFile? file,
  ) async {
    attempt.stage('poll');
    trace.phase = 'poll';
    trace.isAsync = true;
    _rememberJob(key, job);
    final timer = Stopwatch()..start();
    try {
      final response = await _awaitJob(job, event, file, trace);
      if (response.statusCode < 500 && response.statusCode != 429 ||
          trace.finishedJob) {
        _accepted.remove(key);
      }
      trace.phase = 'server_job';
      return _textFrom(response, key);
    } finally {
      trace.pollMs = timer.elapsedMilliseconds;
    }
  }

  Uri _endpoint(String path) =>
      Uri(scheme: 'https', host: AppConfig.transcribeHost, path: path);

  Map<String, String> _authHeaders() => {
    'Authorization': 'Bearer ${client.accessToken}',
    if (_serverName() case final name?) 'X-Matrix-Server-Name': name,
  };

  /// POST собирается заново на каждый заход: `MultipartRequest` отправляется
  /// один раз. Сервер идемпотентен (`create_or_join_job` по event+room+sha256):
  /// повтор присоединится к той же задаче или вернёт кэш.
  Future<http.Response> _post(
    Event event,
    MatrixFile file,
    TranscribeTrace trace,
  ) {
    final uri = _endpoint('/v1/transcribe');
    return _withTransportRetry(
      () async {
        final request = http.MultipartRequest('POST', uri)
          ..headers.addAll(_authHeaders())
          ..headers['Prefer'] = 'respond-async'
          ..fields['event_id'] = event.eventId
          ..fields['room_id'] = event.room.id
          ..files.add(
            http.MultipartFile.fromBytes(
              'file',
              file.bytes,
              filename: file.name,
              contentType: _mediaTypeFromName(file.name),
            ),
          );
        final deadline = Stopwatch()..start();
        final streamed = await _httpClient
            .send(request)
            .timeout(_requestTimeout, onTimeout: () => throw _timeout(uri));
        // Чтение тела ответа ограничиваем оставшимся бюджетом _requestTimeout,
        // иначе зависший response stream мог висеть бесконечно (P-12).
        final remaining = _requestTimeout - deadline.elapsed;
        if (remaining <= Duration.zero) throw _timeout(uri);
        return http.Response.fromStream(
          streamed,
        ).timeout(remaining, onTimeout: () => throw _timeout(uri));
      },
      uri,
      trace,
    );
  }

  /// 202 → опрос `GET /v1/jobs/{id}` до done/failed. Итог задачи сервер кладёт
  /// в тело с настоящим кодом в `http_status` — превращаем его в обычный ответ,
  /// чтобы синхронный путь и опрос разбирал ОДИН [_textFrom].
  Future<http.Response> _awaitJob(
    String jobId,
    Event event,
    MatrixFile? file,
    TranscribeTrace trace,
  ) async {
    final clock = AppForegroundClock.mark();
    // Статус по последнему ответу; у 202 без поля задача стоит в очереди.
    Object status = trace.initialStatus ?? 'queued';
    if (status != 'queued') trace.queuedMs ??= 0;
    var reposted = false;
    var failures = 0;
    void noteStatus(Object? next) {
      if (status == 'queued' && next != 'queued' && next != null) {
        trace.queuedMs ??= clock.elapsedMs;
      }
      if (next != null) status = next;
    }

    while (clock.foregroundMs < pollBudget.inMilliseconds &&
        clock.elapsedMs < pollCeiling.inMilliseconds) {
      await Future<void>.delayed(pollInterval);
      final uri = _endpoint('/v1/jobs/$jobId');
      trace.polls++;
      final http.Response r;
      try {
        r = await _httpClient
            .get(uri, headers: _authHeaders())
            .timeout(_pollTimeout);
      } catch (e) {
        // Обрыв или таймаут ОДНОГО опроса — не итог: задача на сервере идёт.
        trace.cause = e;
        if (++failures > maxPollFailures) {
          Logs().w('[Transcribe] $failures обрывов опроса подряд: $e');
          throw TranscriptionException(
            TranscriptionErrorKind.network,
            e.toString(),
          );
        }
        trace.transportRetries++;
        Logs().w('[Transcribe] Обрыв опроса $uri ($failures подряд): $e');
        continue;
      }
      failures = 0;
      trace.cause = null;
      if (r.statusCode == 404) {
        _accepted.remove(_keyOf(event));
        if (reposted) {
          // Задача пропала и после повторной постановки — итог сервера.
          trace.phase = 'server_job';
          throw const TranscriptionException(
            TranscriptionErrorKind.server,
            'Сервер потерял задачу расшифровки',
            statusCode: 404,
            serverReason: 'job_lost',
          );
        }
        // Задачи нет (перезапуск хранилища, чужая задача у старого сервера):
        // один повторный POST вернёт кэш или новую задачу.
        reposted = true;
        trace.reposts++;
        trace.phase = 'upload';
        final source = file ?? await _download(event, trace);
        final again = await _post(event, source, trace);
        // 429/503/200 — итог: при 429 повтор лишь сжёг бы лимит 10/мин.
        if (again.statusCode != 202) return again;
        trace.phase = 'poll';
        trace.noteAccepted(again);
        jobId = _jobIdOf(again);
        _rememberJob(_keyOf(event), jobId);
        noteStatus(_jsonOrNull(again.body)?['status']);
        continue;
      }
      if (r.statusCode != 200) return r;
      final body = _jsonOrNull(r.body);
      noteStatus(body?['status']);
      if (status == 'done' || status == 'failed') {
        trace.finishedJob = true;
        final code = body?['http_status'];
        return http.Response.bytes(
          r.bodyBytes,
          code is int ? code : 500,
          headers: r.headers,
        );
      }
    }
    if (status == 'queued') {
      // До конца бюджета задача так и не взята в работу — очередь сервиса, а
      // не «превышено время»: человеку честнее «сервис занят, попробуйте позже».
      trace.queuedMs ??= clock.elapsedMs;
      Logs().w('[Transcribe] Задача $jobId простояла в очереди весь бюджет');
      throw const TranscriptionException(
        TranscriptionErrorKind.serviceBusy,
        'Сервис транскрибации занят: задача не дождалась очереди',
      );
    }
    Logs().w('[Transcribe] Задача $jobId не завершилась за отведённое время');
    throw const TranscriptionException(
      TranscriptionErrorKind.timeout,
      'Превышено время ожидания ответа от сервера транскрибации',
    );
  }

  static String _jobIdOf(http.Response accepted) {
    final id = _jsonOrNull(accepted.body)?['job_id'];
    if (id is String && id.isNotEmpty) return id;
    throw const TranscriptionException(
      TranscriptionErrorKind.parse,
      'Сервер принял задачу без job_id',
    );
  }

  static Map<String, dynamic>? _jsonOrNull(String body) {
    try {
      final decoded = jsonDecode(body);
      return decoded is Map<String, dynamic> ? decoded : null;
    } catch (_) {
      return null;
    }
  }

  static TranscriptionException _timeout(Uri uri) {
    Logs().w('[Transcribe] Таймаут запроса к $uri');
    return const TranscriptionException(
      TranscriptionErrorKind.timeout,
      'Превышено время ожидания ответа от сервера транскрибации',
    );
  }

  // При отказе соединения оба обращения укладывались в 1,2 с.
  // Даём маршруту восстановиться, не увеличивая число запросов.
  Future<void> _waitForNetwork(Object error) {
    final delay = switch (netErrorClass(error)) {
      'refused' || 'dns' || 'closed' => 3,
      _ => 1,
    };
    return Future<void>.delayed(Duration(seconds: delay));
  }

  /// Один повтор на транспортный обрыв (сокет, TLS, закрытое соединение).
  /// Таймаут и любой HTTP-ответ не повторяются: ответ — это итог сервера, а
  /// не сбой сети (RL-media-http-error-gate). POST тяжёлый и мог уже дойти до
  /// сервера (и записаться в лимит 10/мин) — поэтому повтор ровно один.
  Future<http.Response> _withTransportRetry(
    Future<http.Response> Function() send,
    Uri uri,
    TranscribeTrace trace,
  ) async {
    for (var attempt = 0; ; attempt++) {
      try {
        final response = await send();
        trace.cause = null;
        return response;
      } on TranscriptionException catch (e) {
        if (e.kind == TranscriptionErrorKind.timeout) {
          trace.cause = TimeoutException(e.message);
        }
        rethrow;
      } catch (e) {
        trace.cause = e;
        if (attempt == 0 && mediaFailureKind(e) == 'network') {
          Logs().w('[Transcribe] Сетевой обрыв запроса к $uri, повтор: $e');
          trace.retriedUpload = true;
          trace.transportRetries++;
          await _waitForNetwork(e);
          continue;
        }
        Logs().w('[Transcribe] Сетевая ошибка при запросе к $uri: $e');
        throw TranscriptionException(
          TranscriptionErrorKind.network,
          e.toString(),
        );
      }
    }
  }

  /// `reason` из тела отказа (сервер > LABA-3012); у старого сервера — код
  /// ошибки (`error`/`error_info.code`), если он из закрытого списка.
  static String? _serverReasonOf(http.Response response) {
    final body = _jsonOrNull(response.body);
    if (body == null) return null;
    final detail = body['detail'];
    final payload = detail is Map<String, dynamic> ? detail : body;
    final info = payload['error_info'];
    for (final v in [
      payload['reason'],
      if (info is Map<String, dynamic>) info['code'],
      payload['error'],
    ]) {
      if (v is String && serverReasons.contains(v)) return v;
    }
    return null;
  }

  /// Разбор итога: синхронный ответ POST и итог задачи из опроса.
  String _textFrom(http.Response response, String cacheKey) {
    final snippet = response.body.substring(
      0,
      response.body.length.clamp(0, 500),
    );
    if (response.statusCode == 401 || response.statusCode == 403) {
      Logs().w(
        '[Transcribe] Ошибка авторизации: ${response.statusCode} — $snippet',
      );
      throw TranscriptionException(
        TranscriptionErrorKind.auth,
        'Ошибка авторизации (${response.statusCode})',
        statusCode: response.statusCode,
      );
    }

    // 429 — лимит 10/мин на человека: «сервис занят, попробуйте позже», а не
    // «ошибка сервера». Повторный POST здесь не делается (сжёг бы лимит).
    if (response.statusCode == 429) {
      Logs().w('[Transcribe] Лимит запросов: $snippet');
      throw TranscriptionException(
        TranscriptionErrorKind.serviceBusy,
        'Слишком много запросов к транскрибации (429)',
        statusCode: 429,
        serverReason: 'rate_limited',
      );
    }

    if (response.statusCode == 503) {
      Logs().w('[Transcribe] Сервис занят: $snippet');
      throw TranscriptionException(
        TranscriptionErrorKind.serviceBusy,
        'Сервис транскрибации занят (${response.statusCode})',
        statusCode: response.statusCode,
        serverReason: _serverReasonOf(response),
      );
    }

    final rejected = rejectedInput(response);
    if (rejected != null) {
      Logs().w('[Transcribe] Аудио пустое или битое: $snippet');
      throw rejected;
    }

    if (response.statusCode != 200) {
      Logs().w('[Transcribe] Сервер вернул ${response.statusCode}: $snippet');
      throw TranscriptionException(
        TranscriptionErrorKind.server,
        'Сервер вернул ошибку (${response.statusCode})',
        statusCode: response.statusCode,
        serverReason: response.statusCode >= 500
            ? _serverReasonOf(response) ?? 'other'
            : _serverReasonOf(response),
      );
    }

    // Стадия 3: разобрать ответ
    try {
      final body = jsonDecode(response.body) as Map<String, dynamic>;
      // FastAPI HTTPException оборачивает тело в "detail"; прямой JSONResponse — нет
      final payload = body['detail'] is Map<String, dynamic>
          ? body['detail'] as Map<String, dynamic>
          : body;
      if (payload.containsKey('message')) {
        throw TranscriptionException(
          TranscriptionErrorKind.server,
          payload['message'] as String,
        );
      }
      final text = body['text'] as String;
      _addToCache(cacheKey, text);
      return text;
    } on TranscriptionException {
      rethrow;
    } catch (e) {
      Logs().w('[Transcribe] Ошибка разбора ответа: $e — тело: $snippet');
      throw TranscriptionException(TranscriptionErrorKind.parse, e.toString());
    }
  }

  /// Повторять ли скачивание: только транспортный обрыв и таймаут.
  @visibleForTesting
  static bool isRetryableDownloadFailure(Object error) {
    final kind = mediaFailureKind(error);
    return kind == 'network' || kind == 'timeout';
  }

  /// Отображение класса сбоя получения вложения ([mediaFailureKind]) в вид
  /// ошибки транскрибации. Чистая и статическая — страж
  /// `ledger:RL-media-failure-kind` проверяет РЕАЛЬНОЕ правило, а не реплику.
  /// `decrypt` остаётся только за настоящим сбоем расшифровки; всё, что не
  /// опознано (`sdk`/`other`), тоже идёт в `decrypt` — это консервативный
  /// фолбэк прежнего поведения, а не новая ложь про сеть.
  @visibleForTesting
  static TranscriptionErrorKind stageOneKindFor(Object error) {
    switch (mediaFailureKind(error)) {
      case 'network':
      case 'http':
        return TranscriptionErrorKind.network;
      case 'timeout':
        return TranscriptionErrorKind.timeout;
      default:
        return TranscriptionErrorKind.decrypt;
    }
  }

  MediaType _mediaTypeFromName(String? name) {
    if (name == null) return MediaType('application', 'octet-stream');
    final ext = name.split('.').last.toLowerCase();
    switch (ext) {
      case 'm4a':
        return MediaType('audio', 'mp4');
      case 'ogg':
        return MediaType('audio', 'ogg');
      case 'wav':
        return MediaType('audio', 'wav');
      case 'mp3':
        return MediaType('audio', 'mpeg');
      default:
        return MediaType('application', 'octet-stream');
    }
  }

  String? _serverName() {
    final userId = client.userID;
    if (userId == null) return null;
    final colon = userId.indexOf(':');
    if (colon < 0 || colon == userId.length - 1) return null;
    return userId.substring(colon + 1);
  }

  void _addToCache(String key, String value) {
    _cache[key] = value;
    _cacheOrder.add(key);
    while (_cacheOrder.length > _maxCacheSize) {
      final evicted = _cacheOrder.removeAt(0);
      _cache.remove(evicted);
    }
  }

  void clearCache() {
    _accepted.clear();
    _cache.clear();
    _cacheOrder.clear();
  }
}

/// Сводка одной попытки расшифровки → поля `transcribe` «Эталона» (LABA-3012):
/// на какой фазе и с каким классом ошибки кончилась попытка, сколько опросов,
/// обрывов и повторных постановок понадобилось.
@visibleForTesting
class TranscribeTrace {
  String? initialStatus;
  bool finishedJob = false;
  bool resumed = false;
  bool retriedDownload = false;
  bool retriedUpload = false;
  int? pollMs;
  bool? isAsync;
  bool? joined;
  int polls = 0;
  int transportRetries = 0;
  int reposts = 0;
  int? downloadMs;
  int? postMs;
  int? queuedMs;
  int? fileBytes;
  String phase = 'download';

  /// Последний транспортный сбой; сбрасывается удачным ответом.
  Object? cause;

  /// `joined` из тела 202 (сервер > LABA-3012). Старый сервер поля не шлёт —
  /// тогда в журнале его нет, а не ложное false.
  void noteAccepted(http.Response accepted) {
    try {
      final body = jsonDecode(accepted.body) as Map<String, dynamic>;
      initialStatus = body['status'] as String?;
      final j = body['joined'];
      if (j is bool) joined = j;
    } catch (_) {}
  }

  Map<String, Object> fields(Object? error) {
    final status = error is TranscriptionException ? error.statusCode : null;
    final cause = this.cause;
    final errClass = status != null && status >= 400
        ? netErrorClass(error!, httpStatus: status)
        : cause != null &&
              error is TranscriptionException &&
              (error.kind == TranscriptionErrorKind.network ||
                  error.kind == TranscriptionErrorKind.timeout)
        ? netErrorClass(cause)
        : null;
    final reason = error is TranscriptionException ? error.serverReason : null;
    return {
      if (resumed) 'resumed_job': true,
      if (retriedDownload) 'retried_download': true,
      if (retriedUpload) 'retried_upload': true,
      'poll_ms': ?pollMs,
      'async': ?isAsync,
      'joined': ?joined,
      if (isAsync == true) ...{'polls': polls, 'reposts': reposts},
      'transport_retries': transportRetries,
      'download_ms': ?downloadMs,
      'post_ms': ?postMs,
      'queued_ms': ?queuedMs,
      'file_bytes': ?fileBytes,
      if (error != null) 'fail_phase': phase,
      'err_class': ?errClass,
      if (reason != null && TranscriptionService.serverReasons.contains(reason))
        'server_reason': reason,
    };
  }
}

// ignore_for_file: depend_on_referenced_packages

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:matrix/matrix.dart';

import 'package:liza/utils/app_foreground_clock.dart';
import 'package:liza/utils/journey.dart';
import 'package:liza/utils/pending_send_echo.dart';
import 'package:liza/utils/transcription_service.dart';

import 'media_qoe_test_support.dart';
import 'test_client.dart';

/// ledger:RL-laba3012-voice-send
///
/// LABA-3012: долгий синхронный POST расшифровки рвался в сети человека
/// (Петр, iOS 3826, 08.12: Envoy `status 0, 15775ms, DC`, сервер задачу
/// довёл). Клиент ставит задачу (`Prefer: respond-async`) и опрашивает её
/// короткими GET.
void main() {
  late Client client;
  late Room room;
  const roomId = '!tr:example.invalid';
  const txid = 'txn-transcribe-1';

  setUpAll(() async {
    client = await prepareTestClient(loggedIn: true);
    await client.database.transaction(
      () => client.handleSync(
        buildPendingAttachmentSync(
          roomId: roomId,
          senderId: client.userID!,
          txid: txid,
          msgtype: MessageTypes.Audio,
          name: 'voice.ogg',
          info: {'mimetype': 'audio/ogg', 'size': 3},
        ),
      ),
    );
    room = client.getRoomById(roomId)!;
    room.pendingSendFiles[txid] = MatrixFile(
      bytes: Uint8List.fromList([1, 2, 3]),
      name: 'voice.ogg',
      mimeType: 'audio/ogg',
    );
  });

  tearDownAll(() => client.dispose(closeDatabase: true));

  // Часы переднего плана — управляемые: бюджет опроса считается по ним.
  late DateTime now;
  late RecordingSink sink;
  setUp(() {
    AppForegroundClock.resetForTest();
    now = DateTime(2026, 12, 11, 12);
    AppForegroundClock.now = () => now;
    sink = RecordingSink();
    Journey.sink = sink;
    Journey.resetForTest();
  });
  tearDown(() {
    Journey.sink = null;
    AppForegroundClock.resetForTest();
  });

  /// Итог попытки «Эталона»; после сетевого провала он пишется после пробы.
  Future<Map<String, Object>> journey() async {
    for (var i = 0; i < 10 && sink.finishes.isEmpty; i++) {
      await Future<void>.delayed(Duration.zero);
    }
    expect(sink.finishes, hasLength(1));
    return sink.finishes.single;
  }

  http.Response json(int code, Map<String, Object?> body) => http.Response(
    jsonEncode(body),
    code,
    headers: {'content-type': 'application/json; charset=utf-8'},
  );

  /// Сценарий сервера: очереди ответов на POST и GET. Элемент — ответ или
  /// исключение (транспортный обрыв).
  ({TranscriptionService service, List<String> calls, List<Uri> probes}) serve({
    required List<Object> posts,
    List<Object> gets = const [],
    Duration perGet = Duration.zero,
    void Function(int get)? onGet,
  }) {
    final probes = <Uri>[];
    var getN = 0;
    final calls = <String>[];
    final postQ = [...posts];
    final getQ = [...gets];
    final mock = MockClient((request) async {
      calls.add('${request.method} ${request.url.path}');
      if (request.method == 'POST') {
        expect(request.headers['Prefer'], 'respond-async');
      }
      if (request.method == 'GET') {
        now = now.add(perGet);
        onGet?.call(++getN);
      }
      final next = request.method == 'POST'
          ? postQ.removeAt(0)
          : getQ.removeAt(0);
      if (next is Exception) throw next;
      return next as http.Response;
    });
    final service = TranscriptionService(client, httpClient: mock)
      ..pollInterval = Duration.zero
      ..reachProbe = (uri) async {
        probes.add(uri);
        return 'home_down';
      };
    return (service: service, calls: calls, probes: probes);
  }

  Future<Event> voice() async => (await room.getEventById(txid))!;
  final accepted = json(202, {'job_id': 'j1', 'status': 'queued'});
  final processing = json(200, {'job_id': 'j1', 'status': 'processing'});
  http.Response done(String text) => json(200, {
    'job_id': 'j1',
    'status': 'done',
    'text': text,
    'cached': false,
    'http_status': 200,
  });

  Future<Object?> failureOf(Future<String> f) async {
    try {
      await f;
      return null;
    } catch (e) {
      return e;
    }
  }

  test('AC-1: 202 → processing → done даёт текст (кириллица цела)', () async {
    // AC:RL-laba3012-voice-send/1
    final s = serve(
      posts: [accepted],
      gets: [processing, processing, done('Привет, проверка')],
    );
    expect(await s.service.transcribe(await voice()), 'Привет, проверка');
    expect(s.calls, [
      'POST /v1/transcribe',
      'GET /v1/jobs/j1',
      'GET /v1/jobs/j1',
      'GET /v1/jobs/j1',
    ]);
  });

  test('AC-1: failed с 422 → emptyAudio, failed с 500 → server 500', () async {
    // AC:RL-laba3012-voice-send/1
    var s = serve(
      posts: [accepted],
      gets: [
        json(200, {
          'job_id': 'j1',
          'status': 'failed',
          'error': 'audio_empty',
          'message': 'Audio is empty or too short',
          'http_status': 422,
        }),
      ],
    );
    var e = await failureOf(s.service.transcribe(await voice()));
    expect(
      (e as TranscriptionException).kind,
      TranscriptionErrorKind.emptyAudio,
    );

    s = serve(
      posts: [accepted],
      gets: [
        json(200, {
          'job_id': 'j1',
          'status': 'failed',
          'error': 'internal_error',
          'message': 'Internal server error',
          'http_status': 500,
        }),
      ],
    );
    e = await failureOf(s.service.transcribe(await voice()));
    expect((e as TranscriptionException).kind, TranscriptionErrorKind.server);
  });

  test('AC-2: обрыв POST → один повтор; обрыв GET → один повтор', () async {
    // AC:RL-laba3012-voice-send/2
    final s = serve(
      posts: [const SocketException('reset'), accepted],
      gets: [http.ClientException('closed'), done('ok')],
    );
    expect(await s.service.transcribe(await voice()), 'ok');
    expect(s.calls.where((c) => c.startsWith('POST')), hasLength(2));
    expect(s.calls.where((c) => c.startsWith('GET')), hasLength(2));
  });

  test(
    'AC-2: второй обрыв подряд — сетевая ошибка, без третьей попытки',
    () async {
      final s = serve(
        posts: [const SocketException('a'), const SocketException('b')],
      );
      final e = await failureOf(s.service.transcribe(await voice()));
      expect(
        (e as TranscriptionException).kind,
        TranscriptionErrorKind.network,
      );
      expect(s.calls, hasLength(2));
    },
  );

  test(
    'LABA-3378: после обрыва повтор и параллельный тап продолжают один job',
    () async {
      final s = serve(
        posts: [accepted],
        gets: [
          ...List.filled(6, const SocketException('Connection reset')),
          done('готово'),
        ],
      );
      final event = await voice();
      await failureOf(s.service.transcribe(event));
      await journey();
      sink.finishes.clear();
      expect(
        await Future.wait([
          s.service.transcribe(event),
          s.service.transcribe(event),
        ]),
        ['готово', 'готово'],
      );
      expect(await s.service.transcribe(event), 'готово');
      expect(s.calls.where((c) => c.startsWith('POST')), hasLength(1));
      expect(s.calls.where((c) => c == 'GET /v1/jobs/j1'), hasLength(7));
      expect((await journey())['resumed_job'], isTrue);
    },
  );

  test(
    'LABA-3378: слишком длинная запись завершается без повторного POST',
    () async {
      final s = serve(
        posts: [
          json(413, {'error': 'audio_too_long'}),
        ],
      );
      final error = await failureOf(s.service.transcribe(await voice()));
      expect(
        (error as TranscriptionException).kind,
        TranscriptionErrorKind.tooLong,
      );
      expect(s.calls, hasLength(1));
      expect((await journey())['outcome'], 'too_long');
    },
  );

  test('AC-3: 404 на GET → один повторный POST (кэш), без цикла', () async {
    // AC:RL-laba3012-voice-send/3
    var s = serve(
      posts: [
        accepted,
        json(200, {'text': 'из кэша', 'cached': true}),
      ],
      gets: [
        json(404, {
          'detail': {'error': 'not_found'},
        }),
      ],
    );
    expect(await s.service.transcribe(await voice()), 'из кэша');

    s = serve(
      posts: [accepted, accepted],
      gets: [
        json(404, {
          'detail': {'error': 'not_found'},
        }),
        json(404, {
          'detail': {'error': 'not_found'},
        }),
      ],
    );
    final e = await failureOf(s.service.transcribe(await voice()));
    expect((e as TranscriptionException).statusCode, 404);
    // AC:RL-laba3012-voice-send/22 — второй 404 — потерянная задача.
    expect(e.kind, TranscriptionErrorKind.server);
    expect(e.serverReason, 'job_lost');
    expect(s.calls.where((c) => c.startsWith('POST')), hasLength(2));
    final j = sink.finishes.last;
    expect(j['server_reason'], 'job_lost');
    expect(j['fail_phase'], 'server_job');
    expect(j['reposts'], 1);
  });

  test(
    'AC-4: 200 на POST (старый сервер / чужая задача) — синхронный разбор',
    () async {
      // AC:RL-laba3012-voice-send/4
      final s = serve(
        posts: [
          json(200, {'text': 'сразу', 'cached': false}),
        ],
      );
      expect(await s.service.transcribe(await voice()), 'сразу');
      expect(s.calls, ['POST /v1/transcribe']);
    },
  );

  test('AC-5: HTTP-ошибки не повторяются ни на POST, ни на GET', () async {
    // AC:RL-laba3012-voice-send/5
    var s = serve(
      posts: [
        json(500, {'error': 'x', 'message': 'x'}),
      ],
    );
    var e = await failureOf(s.service.transcribe(await voice()));
    expect((e as TranscriptionException).statusCode, 500);
    expect(s.calls, hasLength(1));

    s = serve(posts: [accepted], gets: [json(502, {})]);
    e = await failureOf(s.service.transcribe(await voice()));
    expect((e as TranscriptionException).statusCode, 502);
    expect(s.calls, hasLength(2));
  });

  test(
    'AC-6/21: processing до конца бюджета → timeout; бюджет — 300 с на экране',
    () async {
      // AC:RL-laba3012-voice-send/6
      // AC:RL-laba3012-voice-send/21
      final s = serve(
        posts: [accepted],
        gets: List.filled(400, processing),
        perGet: const Duration(seconds: 10),
      );
      final e = await failureOf(s.service.transcribe(await voice()));
      expect(
        (e as TranscriptionException).kind,
        TranscriptionErrorKind.timeout,
      );
      // 300 с по 10 с на опрос — 30 GET, а не 150 (счётчик опросов убран).
      expect(s.calls.where((c) => c.startsWith('GET')), hasLength(30));
      final j = await journey();
      expect(j['fail_phase'], 'poll');
      expect(j['polls'], 30);
      expect(j.containsKey('err_class'), isFalse);
      expect(s.probes, isEmpty);
    },
  );

  test(
    'AC-6: фон посреди опроса бюджет не тратит, попытка помечена bg_during',
    () async {
      // AC:RL-laba3012-voice-send/6
      final s = serve(
        posts: [accepted],
        gets: [...List.filled(25, processing), done('после сна')],
        perGet: const Duration(seconds: 10),
        onGet: (n) {
          if (n == 3) {
            AppForegroundClock.onStateChange(AppLifecycleState.paused);
            now = now.add(const Duration(minutes: 10));
            AppForegroundClock.onStateChange(AppLifecycleState.resumed);
          }
        },
      );
      // 26 опросов × 10 с = 260 с на экране + 10 мин в фоне: без вычета сна
      // бюджет кончился бы на 3-м опросе.
      expect(await s.service.transcribe(await voice()), 'после сна');
      final j = await journey();
      expect(j['outcome'], 'ok');
      expect(j['bg_during'], isTrue);
      expect(j.containsKey('suspended'), isFalse);
    },
  );

  test('AC-21: потолок 15 мин по настенным часам — даже при сне', () async {
    // AC:RL-laba3012-voice-send/21
    final s = serve(
      posts: [accepted],
      gets: List.filled(50, processing),
      perGet: const Duration(seconds: 1),
      onGet: (n) {
        if (n == 2) {
          AppForegroundClock.onStateChange(AppLifecycleState.paused);
          now = now.add(const Duration(minutes: 16));
          AppForegroundClock.onStateChange(AppLifecycleState.resumed);
        }
      },
    );
    final e = await failureOf(s.service.transcribe(await voice()));
    expect((e as TranscriptionException).kind, TranscriptionErrorKind.timeout);
    expect(s.calls.where((c) => c.startsWith('GET')), hasLength(2));
  });

  test(
    'AC-21: задача в queued до конца бюджета → serviceBusy, не timeout',
    () async {
      // AC:RL-laba3012-voice-send/21
      final queued = json(200, {'job_id': 'j1', 'status': 'queued'});
      final s = serve(
        posts: [accepted],
        gets: List.filled(40, queued),
        perGet: const Duration(seconds: 10),
      );
      final e = await failureOf(s.service.transcribe(await voice()));
      expect(
        (e as TranscriptionException).kind,
        TranscriptionErrorKind.serviceBusy,
      );
      final j = await journey();
      expect(j['error_kind'], 'service_busy');
      expect(j['queued_ms'], 300000);
    },
  );

  test(
    'AC-20: 3 обрыва опроса подряд → текст; 5 подряд — ещё терпим',
    () async {
      // AC:RL-laba3012-voice-send/20
      for (final n in [3, 5]) {
        sink.finishes.clear();
        final s = serve(
          posts: [accepted],
          gets: [
            processing,
            for (var i = 0; i < n; i++) http.ClientException('closed $i'),
            done('дошло'),
          ],
        );
        expect(
          await s.service.transcribe(await voice()),
          'дошло',
          reason: '$n',
        );
        final j = await journey();
        expect(j['transport_retries'], n);
        expect(j['polls'], n + 2);
        expect(s.probes, isEmpty);
      }
    },
  );

  test(
    'AC-20: 6 обрывов опроса подряд → network, проба доступности в журнале',
    () async {
      // AC:RL-laba3012-voice-send/20
      final s = serve(
        posts: [accepted],
        gets: [
          for (var i = 0; i < 6; i++) const SocketException('Connection reset'),
          done('не дойдёт'),
        ],
      );
      final e = await failureOf(s.service.transcribe(await voice()));
      expect(
        (e as TranscriptionException).kind,
        TranscriptionErrorKind.network,
      );
      expect(s.calls.where((c) => c.startsWith('GET')), hasLength(6));
      final j = await journey();
      expect(j['fail_phase'], 'poll');
      expect(j['err_class'], 'closed');
      expect(j['reach'], 'home_down');
      expect(j['all_down'], isFalse);
      expect(s.probes, hasLength(1));
    },
  );

  test(
    'AC-22: 429 на POST → serviceBusy/rate_limited, повторного POST нет',
    () async {
      // AC:RL-laba3012-voice-send/22
      final limited = json(429, {
        'error': 'rate_limited',
        'message': 'Too many requests. Try again later.',
      });
      var s = serve(posts: [limited]);
      var e = await failureOf(s.service.transcribe(await voice()));
      expect(
        (e as TranscriptionException).kind,
        TranscriptionErrorKind.serviceBusy,
      );
      expect(e.statusCode, 429);
      expect(s.calls, ['POST /v1/transcribe']);
      final j = await journey();
      expect(j['error_kind'], 'rate_limited');
      expect(j['server_reason'], 'rate_limited');
      expect(j['err_class'], 'http4xx');
      expect(j['async'], isFalse);

      // 404 → повторный POST получил 429 — на этом всё, без третьего POST.
      sink.finishes.clear();
      s = serve(
        posts: [accepted, limited],
        gets: [
          json(404, {
            'detail': {'error': 'not_found'},
          }),
        ],
      );
      e = await failureOf(s.service.transcribe(await voice()));
      expect(
        (e as TranscriptionException).kind,
        TranscriptionErrorKind.serviceBusy,
      );
      expect(s.calls.where((c) => c.startsWith('POST')), hasLength(2));
    },
  );

  test(
    'AC-23: поля попытки по контракту — новый сервер (joined, reason)',
    () async {
      // AC:RL-laba3012-voice-send/23
      var s = serve(
        posts: [
          json(202, {'job_id': 'j1', 'status': 'processing', 'joined': true}),
        ],
        gets: [processing, done('текст')],
      );
      expect(await s.service.transcribe(await voice()), 'текст');
      var j = await journey();
      expect(j['async'], isTrue);
      expect(j['joined'], isTrue);
      expect(j['polls'], 2);
      expect(j['reposts'], 0);
      expect(j['transport_retries'], 0);
      expect(j['file_bytes'], 3);
      for (final k in ['download_ms', 'post_ms']) {
        expect(j[k], isA<int>(), reason: k);
      }
      // Задача сразу в работе — в очереди не стояла.
      expect(j['queued_ms'], 0);
      expect(j['bg_during'], isFalse);
      expect(j['room_tag'], matches(RegExp(r'^[0-9a-f]{32}$')));
      expect(j['content_tag'], matches(RegExp(r'^[0-9a-f]{32}$')));
      expect(j.containsKey('fail_phase'), isFalse);

      sink.finishes.clear();
      s = serve(
        posts: [
          json(500, {
            'error': 'internal_error',
            'message': 'Internal server error',
            'reason': 'provider_unavailable',
          }),
        ],
      );
      await failureOf(s.service.transcribe(await voice()));
      j = await journey();
      expect(j['server_reason'], 'provider_unavailable');
      expect(j['fail_phase'], 'server_job');
      expect(j['err_class'], 'http5xx');
      expect(s.probes, isEmpty);
    },
  );

  test(
    'AC-23: старый сервер — 202 без joined, 500/503 без reason, 200 без Prefer',
    () async {
      // AC:RL-laba3012-voice-send/23
      var s = serve(posts: [accepted], gets: [done('ок')]);
      expect(await s.service.transcribe(await voice()), 'ок');
      var j = await journey();
      expect(j['async'], isTrue);
      expect(j.containsKey('joined'), isFalse);

      sink.finishes.clear();
      s = serve(
        posts: [
          json(200, {'text': 'синхронно', 'cached': false}),
        ],
      );
      expect(await s.service.transcribe(await voice()), 'синхронно');
      j = await journey();
      expect(j['async'], isFalse);
      expect(j.containsKey('polls'), isFalse);

      sink.finishes.clear();
      s = serve(posts: [json(502, {})]);
      var e = await failureOf(s.service.transcribe(await voice()));
      expect((e as TranscriptionException).kind, TranscriptionErrorKind.server);
      j = await journey();
      expect(j['server_reason'], 'other');

      sink.finishes.clear();
      s = serve(
        posts: [
          json(503, {'error': 'service_busy', 'message': 'busy'}),
        ],
      );
      e = await failureOf(s.service.transcribe(await voice()));
      expect(
        (e as TranscriptionException).kind,
        TranscriptionErrorKind.serviceBusy,
      );
      j = await journey();
      expect(j['server_reason'], 'service_busy');
      expect(j['error_kind'], 'service_busy');

      // Задача упала у старого сервера: код в error_info.code.
      sink.finishes.clear();
      s = serve(
        posts: [accepted],
        gets: [
          json(200, {
            'job_id': 'j1',
            'status': 'failed',
            'error': 'internal_error',
            'message': 'Internal server error',
            'http_status': 500,
            'error_info': {'code': 'stale', 'message': '', 'retryable': true},
          }),
        ],
      );
      await failureOf(s.service.transcribe(await voice()));
      j = await journey();
      expect(j['server_reason'], 'stale');
      expect(j['fail_phase'], 'server_job');
    },
  );

  test('AC-23: обрыв POST дважды → upload/closed, проба доступности', () async {
    // AC:RL-laba3012-voice-send/23
    final s = serve(
      posts: [const SocketException('reset'), const SocketException('reset')],
    );
    await failureOf(s.service.transcribe(await voice()));
    final j = await journey();
    expect(j['fail_phase'], 'upload');
    expect(j['retried_upload'], isTrue);
    expect(j['post_ms'], greaterThanOrEqualTo(2900));
    expect(j['err_class'], 'closed');
    expect(j['transport_retries'], 1);
    expect(j['reach'], 'home_down');
  });
}

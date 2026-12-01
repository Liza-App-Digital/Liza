// ledger:RL-etalon-client-points
// Попытка «Эталона» transcribe: реальный TranscriptionService.transcribe,
// сеть подменена debugFetch.
import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';

import 'package:liza/utils/journey.dart';
import 'package:liza/utils/transcription_service.dart';

import 'media_qoe_test_support.dart';
import 'test_client.dart';

void main() {
  late Client client;
  late RecordingSink sink;
  var seq = 0;

  setUp(() async {
    client = await prepareTestClient(loggedIn: true);
    sink = RecordingSink();
    Journey.sink = sink;
    Journey.resetForTest();
  });

  tearDown(() async {
    Journey.sink = null;
    await client.dispose(closeDatabase: true);
  });

  Event voice() => Event(
    eventId: '\$t${seq++}',
    senderId: '@a:example.invalid',
    originServerTs: DateTime.now(),
    type: EventTypes.Message,
    content: {
      'msgtype': MessageTypes.Audio,
      'body': 'voice',
      'url': 'mxc://x/t',
      'info': {'duration': 3000},
      'org.matrix.msc3245.voice': <String, dynamic>{},
    },
    room: Room(id: '!t:example.invalid', client: client),
  );

  Future<Map<String, Object>> run(Future<String> Function(Event) fetch) async {
    final service = TranscriptionService(client)..debugFetch = fetch;
    try {
      await service.transcribe(voice());
    } catch (_) {}
    expect(sink.finishes, hasLength(1));
    return sink.finishes.single;
  }

  test('413 → too_long — AC:RL-etalon-client-points/6', () async {
    final f = await run(
      (_) async => throw const TranscriptionException(
        TranscriptionErrorKind.server,
        'x',
        statusCode: 413,
      ),
    );
    expect(f['outcome'], 'too_long'); // AC:RL-etalon-client-points/6
    expect(f['http_status'], 413);
    expect(f['audio_ms'], 3000);
    expect(f.containsKey('latency_ms'), isTrue);
  });

  test(
    '422 audio_empty → failed/empty_audio — AC:RL-etalon-client-points/6',
    () async {
      final f = await run(
        (_) async => throw const TranscriptionException(
          TranscriptionErrorKind.emptyAudio,
          'x',
          statusCode: 422,
        ),
      );
      expect(f['outcome'], 'failed'); // AC:RL-etalon-client-points/6
      expect(f['error_kind'], 'empty_audio');
      expect(f['http_status'], 422);
    },
  );

  test(
    'пустой текст → empty, непустой → ok — AC:RL-etalon-client-points/6',
    () async {
      expect(
        (await run((_) async => '  '))['outcome'],
        'empty',
      ); // AC:RL-etalon-client-points/6
      sink.finishes.clear();
      expect((await run((_) async => 'привет'))['outcome'], 'ok');
    },
  );

  test(
    'попадание в кэш и присоединение к идущему запросу — не попытка',
    () async {
      final service = TranscriptionService(client)
        ..debugFetch = (_) async => 'текст';
      final e = voice();
      await Future.wait([service.transcribe(e), service.transcribe(e)]);
      await service.transcribe(e);
      expect(sink.finishes, hasLength(1));
      expect(sink.finishes.single['outcome'], 'ok');
    },
  );

  test('error_kind любой ошибки — короткий [a-z0-9_]', () {
    final re = RegExp(r'^[a-z0-9_]{1,40}$');
    for (final kind in TranscriptionErrorKind.values) {
      for (final status in [null, 429, 500, 503]) {
        final (outcome, fields) = TranscriptionService.transcribeJourneyOutcome(
          error: TranscriptionException(kind, 'x', statusCode: status),
        );
        expect(Journey.outcomes['transcribe'], contains(outcome));
        expect(re.hasMatch('${fields['error_kind']}'), isTrue, reason: '$kind');
      }
    }
    final (o, f) = TranscriptionService.transcribeJourneyOutcome(
      error: StateError('boom'),
    );
    expect((o, f['error_kind']), ('failed', 'other'));
  });
}

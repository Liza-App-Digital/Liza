// ignore_for_file: depend_on_referenced_packages

import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:matrix/matrix.dart';

import 'package:liza/utils/app_foreground_clock.dart';
import 'package:liza/utils/journey.dart';
import 'package:liza/utils/transcription_service.dart';

import 'media_qoe_test_support.dart';
import 'test_client.dart';

/// ledger:RL-new-request-voice-dictation
///
/// LABA-3257: диктовка на экране «Новый запрос» — расшифровка записи без
/// события. Сервис transcribe ключует задачу по (event_id, room_id, sha256):
/// у диктовки ключи синтетические, по одному на запись, кэш клиента не
/// задействован (он по событиям).
void main() {
  late Client client;

  setUpAll(() async => client = await prepareTestClient(loggedIn: true));
  tearDownAll(() => client.dispose(closeDatabase: true));

  late RecordingSink sink;
  setUp(() {
    AppForegroundClock.resetForTest();
    sink = RecordingSink();
    Journey.sink = sink;
    Journey.resetForTest();
  });
  tearDown(() {
    Journey.sink = null;
    AppForegroundClock.resetForTest();
  });

  http.Response json(int code, Map<String, Object?> body) => http.Response(
    jsonEncode(body),
    code,
    headers: {'content-type': 'application/json; charset=utf-8'},
  );

  final bytes = Uint8List.fromList(List.filled(32, 5));

  ({TranscriptionService service, List<String> forms}) serve(
    List<http.Response> posts, {
    List<http.Response> gets = const [],
  }) {
    final forms = <String>[];
    final postQ = [...posts];
    final getQ = [...gets];
    final service = TranscriptionService(
      client,
      httpClient: MockClient((request) async {
        if (request.method == 'POST') {
          forms.add(latin1.decode(request.bodyBytes));
          return postQ.removeAt(0);
        }
        return getQ.removeAt(0);
      }),
    )..pollInterval = Duration.zero;
    return (service: service, forms: forms);
  }

  String field(String form, String name) =>
      RegExp('name="$name"\\r\\n\\r\\n([^\\r]*)').firstMatch(form)!.group(1)!;

  test(
    'AC-2: 202 → done — текст записи; ключи синтетические и разные',
    () async {
      // AC:RL-new-request-voice-dictation/2
      final done = json(200, {
        'job_id': 'j1',
        'status': 'done',
        'text': 'план на неделю',
        'http_status': 200,
      });
      final accepted = json(202, {'job_id': 'j1', 'status': 'queued'});
      final s = serve([accepted, accepted], gets: [done, done]);

      expect(
        await s.service.transcribeRecording(bytes, 'rec.m4a'),
        'план на неделю',
      );
      expect(
        await s.service.transcribeRecording(bytes, 'rec.m4a'),
        'план на неделю',
      );

      expect(
        s.forms,
        hasLength(2),
        reason: 'повтор той же записи — снова на сервер',
      );
      final ids = [for (final f in s.forms) field(f, 'event_id')];
      expect(ids.every((id) => id.startsWith('dictation:')), isTrue);
      expect(ids.toSet(), hasLength(2), reason: 'ключ задачи — свой на запись');
      expect(field(s.forms.first, 'room_id'), 'dictation');

      expect(sink.finishes, hasLength(2));
      final finish = sink.finishes.first;
      expect(finish.containsKey('room_tag'), isFalse);
      expect(finish.containsKey('content_tag'), isFalse);
      expect(
        finish.containsKey('source'),
        isFalse,
        reason: 'схема Эталона закрыта',
      );
    },
  );

  test('AC-5: 429 → serviceBusy, 422 → emptyAudio', () async {
    // AC:RL-new-request-voice-dictation/5
    Future<TranscriptionErrorKind?> kindOf(http.Response post) async {
      try {
        await serve([post]).service.transcribeRecording(bytes, 'rec.m4a');
        return null;
      } on TranscriptionException catch (e) {
        return e.kind;
      }
    }

    expect(
      await kindOf(json(429, {'errcode': 'M_LIMIT_EXCEEDED'})),
      TranscriptionErrorKind.serviceBusy,
    );
    expect(
      await kindOf(
        json(422, {'error': 'audio_empty', 'message': 'Audio is empty'}),
      ),
      TranscriptionErrorKind.emptyAudio,
    );
  });
}

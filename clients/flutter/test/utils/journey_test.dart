// ledger:RL-etalon-core
import 'package:flutter_test/flutter_test.dart';

import 'package:liza/utils/journey.dart';

import 'media_qoe_test_support.dart';

void main() {
  group('AC:RL-etalon-core/11 — попытка журнала', _attempt);
}

void _attempt() {
  late RecordingSink sink;
  var now = 1000;

  setUp(() {
    sink = RecordingSink();
    Journey.sink = sink;
    Journey.resetForTest();
    now = 1000;
    Journey.clock = () => now;
  });

  tearDown(() {
    Journey.sink = null;
    Journey.clock = () => DateTime.now().millisecondsSinceEpoch;
  });

  test('старт пишет на диск abandoned_unknown ДО операции', () {
    final a = Journey.start('voice_record');
    expect(sink.opens, hasLength(1));
    expect(sink.opens.single['outcome'], 'abandoned_unknown');
    expect(sink.opens.single['attempt_id'], a.attemptId);
    expect(sink.opens.single['last_stage'], 'start');
  });

  test('стадия переоткрывает запись с новой last_stage', () {
    final a = Journey.start('voice_record')..stage('recording');
    expect(sink.drops, [a.attemptId]);
    expect(sink.opens.last['last_stage'], 'recording');
    a.stage('recording');
    expect(sink.opens, hasLength(2), reason: 'та же стадия — без записи');
  });

  test('у попытки ровно один исход, длительность от старта', () {
    final a = Journey.start('voice_record');
    now = 4500;
    a.finish('sent', {'timer_ms': 3000});
    a.finish('canceled');
    a.stage('late');
    expect(sink.finishes, hasLength(1));
    final e = sink.finishes.single;
    expect(e['outcome'], 'sent');
    expect(e['duration_ms'], 3500);
    expect(e['timer_ms'], 3000);
    expect(e['ts_ms'], 1000);
    expect(a.done, isTrue);
  });

  test('длительность не отрицательна при откате часов', () {
    final a = Journey.start('msg_send');
    now = 10;
    a.finish('sent');
    expect(sink.finishes.single['duration_ms'], 0);
  });

  test('сбой приёмника не доходит до вызывающего кода', () {
    Journey.sink = ThrowingSink();
    final a = Journey.start('voice_record')..stage('recording');
    expect(() => a.finish('sent'), returnsNormally);
    expect(() => Journey.record('census', 'ok'), returnsNormally);
  });

  test('без приёмника журнал молчит', () {
    Journey.sink = null;
    expect(() => Journey.start('x').finish('sent'), returnsNormally);
  });

  test('record — мгновенный итог со своим attempt_id', () {
    Journey.record('census', 'ok', {'accounts': 2});
    Journey.record('census', 'ok', {'accounts': 2});
    expect(sink.finishes, hasLength(2));
    expect(
      sink.finishes[0]['attempt_id'],
      isNot(sink.finishes[1]['attempt_id']),
    );
    expect(sink.finishes[0]['accounts'], 2);
  });

  test('кодек голосового сводится к закрытому перечислению сервера', () {
    expect(journeyVoiceCodec('Opus'), 'opus');
    expect(journeyVoiceCodec('mp4a'), 'aac');
    expect(journeyVoiceCodec('AAC-LC'), 'aac');
    expect(journeyVoiceCodec('lpcm'), 'pcm');
    expect(journeyVoiceCodec('sowt'), 'pcm');
    expect(journeyVoiceCodec('vorbis'), 'other');
  });
}

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import 'package:liza/utils/media_qoe_outbox.dart';
import 'package:liza/utils/media_qoe_reporter.dart';
import 'package:liza/utils/media_qoe_session.dart';
import 'package:liza/utils/mp4_send_prep.dart';
import 'package:liza/utils/playback_correlation.dart';
import 'package:liza/utils/video_flight_recorder.dart';
import 'package:liza/utils/video_startup_budget.dart';

import 'media_qoe_test_support.dart';

Map<String, Object> _ev(String id, {String outcome = 'success'}) => {
  'attempt_id': id.padLeft(32, '0'),
  'kind': 'view',
  'ts_ms': 1798102800000,
  'outcome': outcome,
  'net': 'wifi',
};

const _cyrillicClient = <String, Object>{
  'platform': 'macos',
  'os': 'Версия 27.0.1 (Выпуск 26A434)',
  'model': 'Mac16,1',
  'build': '3841',
  'version': '2.4.1',
};

void main() {
  late RecordingSink sink;
  late FakeStopwatch clock;

  setUp(() {
    sink = RecordingSink();
    clock = FakeStopwatch();
    MediaQoe.sink = sink;
    MediaQoe.net = 'wifi';
  });

  tearDown(() {
    MediaQoe.sink = null;
    MediaQoe.net = 'unknown';
  });

  MediaQoeViewSession makeSession() => MediaQoeViewSession(
    surface: 'viewer',
    mime: 'video/mp4',
    sizeBytes: 8021533,
    e2ee: true,
    host: 'synapse.liza.laba.prodamus.tech',
    homeserverHost: 'synapse.liza.laba.prodamus.tech',
    isMmrHost: true,
    seekableMode: 'native_range',
    wallClockMs: () => 1798102800000,
    clock: clock,
  );

  group('AC-01..AC-03, AC-14, AC-22, AC-26, AC-29, AC-30, AC-35 — таблица исходов', () {
    test('timeout → recovered → error сохраняет И нарушение SLA, И playback_failed', () {
      final s = makeSession();
      clock.ms = 9000;
      s.markSwapped();
      clock.ms = 20000;
      s.markStartupTimeout();
      // AC-35: в точке 20 с open-запись в outbox обновлена флагом startup_sla_breached.
      expect(sink.opens.last['startup_sla_breached'], isTrue);
      clock.ms = 24000;
      s.markFirstFrameRendered();
      clock.ms = 40000;
      s.finishError(errorKind: 'libmpv-fatal');

      final fin = sink.finishes.single;
      expect(fin['outcome'], 'startup_timeout_recovered');
      expect(fin['startup_sla_breached'], isTrue);
      expect(fin['recovery_result'], 'recovered');
      expect(fin['playback_failed'], isTrue);
      expect(fin['exit_reason'], 'error');
      expect(fin['ttff_ms'], 24000);
    });

    test('поздний кадр на исходном источнике сохраняет TTFF и нарушение SLA', () {
      final s = makeSession();
      clock.ms = 20000;
      s.markStartupTimeout();
      clock.ms = 24000;
      s.markFirstFrameRendered();
      s.finishExit();

      final fin = sink.finishes.single;
      expect(fin['outcome'], 'startup_timeout_recovered');
      expect(fin['ttff_ms'], 24000);
      expect(fin['startup_sla_breached'], isTrue);
      expect(fin['swapped'], isFalse);
      expect(fin['recovery_result'], 'none');
    });

    test('поздний старт без подтверждения кадра оставляет startup_timeout', () {
      final s = makeSession()..markSwapped();
      clock.ms = 20000;
      s.markStartupTimeout();
      clock.ms = 24000;
      s.markPlaybackProgress(renderSignalAvailable: false);
      s.finishExit();

      final fin = sink.finishes.single;
      expect(fin['outcome'], 'startup_timeout');
      expect(fin['startup_sla_breached'], isTrue);
      expect(fin['frame_evidence'], 'unknown');
      expect(fin.containsKey('ttff_ms'), isFalse);
    });

    test('decoded_unverified (кадры дропаются без вывода) не даёт success и TTFF', () {
      final s = makeSession();
      clock.ms = 1200;
      s
        ..markVideoParamsReady(width: 1920, height: 1080)
        ..markFirstDecoded()
        ..markPlaybackProgress(renderSignalAvailable: true);
      clock.ms = 10000;
      s.finishExit();
      final fin = sink.finishes.single;
      expect(fin['outcome'], 'unverified_play');
      expect(fin['frame_evidence'], 'decoded_unverified');
      expect(fin['t_first_decoded_ms'], 1200);
      expect(fin.containsKey('ttff_ms'), isFalse);
    });

    test('backend без render-сигнала: unverified_play без TTFF, ошибка → vpf', () {
      final s1 = makeSession();
      clock.ms = 800;
      s1
        ..markVideoParamsReady(width: 1280, height: 720)
        ..markPlaybackProgress(renderSignalAvailable: false);
      s1.finishExit();
      expect(sink.finishes.last['outcome'], 'unverified_play');
      expect(sink.finishes.last['frame_evidence'], 'unknown');
      expect(sink.finishes.last.containsKey('ttff_ms'), isFalse);

      final s2 = makeSession();
      s2
        ..markVideoParamsReady(width: 1280, height: 720)
        ..markPlaybackProgress(renderSignalAvailable: false);
      s2.finishError(errorKind: 'io-error');
      expect(sink.finishes.last['outcome'], 'vpf');
      expect(sink.finishes.last['playback_failed'], isTrue);
    });

    test('свайп во время активного fallback фиксирует recovery_result=aborted и ebvs', () {
      final s = makeSession();
      clock.ms = 9000;
      s.markSwapped();
      clock.ms = 12000;
      s.finishExit(exitReason: 'swipe');
      final fin = sink.finishes.single;
      expect(fin['outcome'], 'ebvs');
      expect(fin['exit_reason'], 'swipe');
      expect(fin['recovery_result'], 'aborted');
      expect(fin.containsKey('ttff_ms'), isFalse);
    });

    test('раздельные скорости startup vs play + zero_speed_ticks', () {
      final s = makeSession();
      s
        ..addNetSample(0)
        ..addNetSample(0)
        ..addNetSample(100000);
      clock.ms = 1000;
      s.markFirstFrameRendered();
      s.addNetSample(900000);
      s.finishExit();
      final fin = sink.finishes.single;
      expect(fin['zero_speed_ticks'], 2);
      expect(fin['net_bytes_per_s_startup'], 100000);
      expect(fin['net_bytes_per_s_play'], 900000);
    });
  });

  group('AC-15, AC-21 — единый монотонный VideoStartupBudget (4/9/20/35/6с)', () {
    test('ветка A без fallback: 4с снимок → 20с остановка', () {
      final b = VideoStartupBudget();
      expect(b.tick(const Duration(seconds: 4), canFallback: false),
          StartupBudgetAction.diagnosticSnapshot);
      expect(b.tick(const Duration(seconds: 16), canFallback: false),
          StartupBudgetAction.slaTimeoutStop);
      expect(b.slaBreached, isTrue);
      expect(b.terminated, isTrue);
    });

    test('ветка B с fallback: 9с fallback → 20с продолжение → 35с жёсткий стоп', () {
      final b = VideoStartupBudget();
      expect(b.tick(const Duration(seconds: 4), canFallback: true),
          StartupBudgetAction.diagnosticSnapshot);
      expect(b.tick(const Duration(seconds: 5), canFallback: true),
          StartupBudgetAction.triggerFallback);
      expect(b.fallbackActive, isTrue);
      // Прогресс каждые 5 с не даёт сработать сторожу 6 с, но потолок 35 с абсолютен.
      b.reportProgress(units: 1000, stage: FallbackStage.download);
      expect(b.tick(const Duration(seconds: 5), canFallback: true),
          StartupBudgetAction.none);
      b.reportProgress(units: 2000, stage: FallbackStage.download);
      expect(b.tick(const Duration(seconds: 5), canFallback: true),
          StartupBudgetAction.none);
      b.reportProgress(units: 2500, stage: FallbackStage.download);
      expect(b.tick(const Duration(seconds: 1), canFallback: true),
          StartupBudgetAction.slaTimeoutContinueFallback);
      expect(b.slaBreached, isTrue);
      expect(b.terminated, isFalse);
      b.reportProgress(units: 3000, stage: FallbackStage.verifyAndDecrypt);
      expect(b.tick(const Duration(seconds: 5), canFallback: true),
          StartupBudgetAction.none);
      b.reportProgress(units: 4000, stage: FallbackStage.verifyAndDecrypt);
      expect(b.tick(const Duration(seconds: 5), canFallback: true),
          StartupBudgetAction.none);
      b.reportProgress(units: 5000, stage: FallbackStage.open);
      expect(b.tick(const Duration(seconds: 5), canFallback: true),
          StartupBudgetAction.hardCeilingStop);
      expect(b.terminated, isTrue);
    });

    test('застой fallback на 6 с (9с + 6с = 15с) останавливает немедленно', () {
      final b = VideoStartupBudget();
      b.tick(const Duration(seconds: 9), canFallback: true);
      expect(b.fallbackActive, isTrue);
      expect(b.tick(const Duration(seconds: 6), canFallback: true),
          StartupBudgetAction.fallbackStallStop);
      expect(b.terminated, isTrue);
      expect(b.slaBreached, isFalse);
    });

    test('застой fallback на границе 20 с фиксирует нарушение SLA', () {
      final b = VideoStartupBudget();
      b.tick(const Duration(seconds: 14), canFallback: true);
      b.reportProgress(units: 1, stage: FallbackStage.download);
      expect(
        b.tick(const Duration(seconds: 6), canFallback: true),
        StartupBudgetAction.fallbackStallStop,
      );
      expect(b.terminated, isTrue);
      expect(b.slaBreached, isTrue);
    });
  });

  group('AC-13, AC-18, AC-25, AC-33, AC-34 — устойчивый UTF-8 MediaQoeOutbox', () {
    test('кириллические строки ОС считаются в UTF-8 байтах ≤ 32 КБ', () async {
      final store = MemoryMediaQoeStore();
      final outbox = MediaQoeOutbox(store: store);
      await outbox.load();
      for (var i = 0; i < 40; i++) {
        outbox.finished({
          ..._ev('$i'),
          'error_kind': 'ошибка_кириллица_' * 15,
        });
      }
      await outbox.drainDetailed(_cyrillicClient, (c, events) async {
        final rawBytes = utf8.encode(
          jsonEncode({'schema': 1, 'client': c, 'events': events}),
        );
        expect(rawBytes.length, lessThanOrEqualTo(32 * 1024));
        return const MediaQoeSendResult(200);
      });
      expect(outbox.pending, 0);
    });

    test('scope=envelope сохраняет все 50 событий и ставит backoff (AC-25)', () async {
      final outbox = MediaQoeOutbox(store: MemoryMediaQoeStore());
      await outbox.load();
      for (var i = 0; i < 50; i++) {
        outbox.finished(_ev('$i'));
      }
      var calls = 0;
      await outbox.drainDetailed(_cyrillicClient, (_, _) async {
        calls++;
        return const MediaQoeSendResult(400, scope: 'envelope');
      });
      expect(calls, 1);
      expect(outbox.pending, 50);
    });

    test('scope=event с валидными bad_indices удаляет только битые и доставляет остальные (AC-18)', () async {
      final outbox = MediaQoeOutbox(store: MemoryMediaQoeStore());
      await outbox.load();
      outbox
        ..finished(_ev('1'))
        ..finished(_ev('2'))
        ..finished(_ev('3'));
      final delivered = <String>[];
      await outbox.drainDetailed(_cyrillicClient, (_, events) async {
        if (events.any((e) => e['attempt_id'] == '2'.padLeft(32, '0'))) {
          return const MediaQoeSendResult(400, scope: 'event', badIndices: [1]);
        }
        delivered.addAll(events.map((e) => e['attempt_id'] as String));
        return const MediaQoeSendResult(200);
      });
      expect(delivered, ['1'.padLeft(32, '0'), '3'.padLeft(32, '0')]);
      expect(outbox.droppedEventsCount, 1);
      expect(outbox.pending, 0);
    });

    test('P1-2: битые/out-of-range/дублирующиеся bad_indices, 413+event/bad_indices или непарсибельный 400 сохраняют очередь (AC-34)', () async {
      for (final res in [
        const MediaQoeSendResult(400, scope: 'event', badIndices: [1, 99]),
        MediaQoeSendResult.fromHttp(400, '{"scope":"event","bad_indices":[0,0]}'),
        MediaQoeSendResult.fromHttp(400, '{"scope":"event","bad_indices":[]}'),
        MediaQoeSendResult.fromHttp(400, 'not-json'),
        MediaQoeSendResult.fromHttp(413, '{"scope":"envelope"}'),
        MediaQoeSendResult.fromHttp(413, '{"scope":"event","bad_indices":[0]}'),
        MediaQoeSendResult.fromHttp(413, '{"scope":"payload_size","bad_indices":[99]}'),
      ]) {
        final outbox = MediaQoeOutbox(store: MemoryMediaQoeStore());
        await outbox.load();
        outbox.finished(_ev('only'));
        await outbox.drainDetailed(_cyrillicClient, (_, _) async => res);
        expect(outbox.pending, 1, reason: 'очередь обязана сохраниться для $res');
        expect(outbox.droppedEventsCount, 0);
      }
    });

    test('P2-4: drainDetailed не отправляет одиночное событие > 30 КБ после деградации', () async {
      final outbox = MediaQoeOutbox(store: MemoryMediaQoeStore());
      await outbox.load();
      outbox.finished({..._ev('huge'), 'pad': 'x' * 40000});
      var calls = 0;
      await outbox.drainDetailed(_cyrillicClient, (_, _) async {
        calls++;
        return const MediaQoeSendResult(200);
      });
      expect(calls, 0);
      expect(outbox.droppedEventsCount, 1);
      expect(outbox.pending, 0);
    });

    test('P1-2: реальный HTTP 413 scope=payload_size делит батч и ограничен <= 8 запросами', () async {
      final outbox = MediaQoeOutbox(store: MemoryMediaQoeStore());
      await outbox.load();
      for (var i = 0; i < 4; i++) {
        outbox.finished(_ev('$i'));
      }
      var calls = 0;
      final delivered = <String>[];
      await outbox.drainDetailed(_cyrillicClient, (_, events) async {
        calls++;
        if (events.length > 2) {
          return MediaQoeSendResult.fromHttp(
            413,
            '{"error":"too_large","scope":"payload_size"}',
          );
        }
        delivered.addAll(events.map((e) => e['attempt_id'] as String));
        return const MediaQoeSendResult(200);
      });
      expect(calls, lessThanOrEqualTo(MediaQoeOutbox.maxRequestsPerDrain));
      expect(delivered, hasLength(4));
      expect(outbox.pending, 0);
    });

    test('P1-5 / P2-5 / AC-33: консолидация abandoned_unknown и финала в обоих порядках (включая два finished)', () async {
      // Порядок 1: finished(abandoned_unknown) → finished(startup_timeout)
      final o1 = MediaQoeOutbox(store: MemoryMediaQoeStore());
      await o1.load();
      o1
        ..finished(_ev('a', outcome: 'abandoned_unknown'))
        ..finished(_ev('a', outcome: 'startup_timeout'));
      await o1.load();
      expect(o1.records, hasLength(1));
      expect((o1.records.single['e'] as Map)['outcome'], 'startup_timeout');

      // Порядок 2: finished(startup_timeout) → finished(abandoned_unknown)
      final o2 = MediaQoeOutbox(store: MemoryMediaQoeStore());
      await o2.load();
      o2
        ..finished(_ev('b', outcome: 'startup_timeout'))
        ..finished(_ev('b', outcome: 'abandoned_unknown'))
        ..opened(_ev('b', outcome: 'abandoned_unknown'));
      await o2.load();
      expect(o2.records, hasLength(1));
      expect((o2.records.single['e'] as Map)['outcome'], 'startup_timeout');
    });

    test('P1-4: запись нарушения SLA не ждёт активный сетевой drain()', () async {
      final store = MemoryMediaQoeStore();
      final outbox = MediaQoeOutbox(store: store);
      await outbox.load();
      outbox.finished(_ev('old'));
      await outbox.load();

      final gate = Completer<void>();
      final drainFuture = outbox.drainDetailed(_cyrillicClient, (_, _) async {
        await gate.future;
        return const MediaQoeSendResult(200);
      });
      await Future<void>.delayed(const Duration(milliseconds: 10));
      outbox.opened({
        ..._ev('sla', outcome: 'abandoned_unknown'),
        'startup_sla_breached': true,
      });
      await outbox.load();
      expect(store.value, contains('startup_sla_breached'));
      gate.complete();
      await drainFuture;
    });

    test('P1-3: VideoFlightRecorder.toBeaconContext строго соблюдает лимиты сервера 30/60/24 и 4096 Б', () {
      final rec = VideoFlightRecorder();
      for (var i = 0; i < 100; i++) {
        rec.sample(cacheSec: 1.0, pausedForCache: true, speedKBs: 100, proxyKb: i);
      }
      for (var i = 0; i < 30; i++) {
        rec.recordUpstream(
          rangeStart: i * 1024 * 1024,
          status: 206,
          ttfbMs: 50,
          bytes: 65536,
          durationMs: 100,
          end: UpstreamEnd.complete,
        );
      }
      final beacon = rec.toBeaconContext();
      expect((beacon['samples'] as List).length, lessThanOrEqualTo(60));
      expect((beacon['upstream'] as List).length, lessThanOrEqualTo(24));
      expect((beacon['events'] as List).length, lessThanOrEqualTo(30));
      expect(utf8.encode(jsonEncode(beacon)).length, lessThanOrEqualTo(4096));
    });

    test('деградация одиночной жирной записи Tier 3 → Tier 1', () async {
      final outbox = MediaQoeOutbox(store: MemoryMediaQoeStore());
      await outbox.load();
      final fatFlight = <String, Object>{
        'events': List.generate(30, (i) => [i, 'stalled']),
        'samples': List.generate(60, (i) => [i, 1, 1, 100, 100]),
        'pad': 'x' * 35000,
      };
      outbox.finished({..._ev('big'), 'flight': fatFlight});
      Map? sentEvent;
      await outbox.drainDetailed(_cyrillicClient, (_, events) async {
        sentEvent = events.single;
        return const MediaQoeSendResult(200);
      });
      expect(sentEvent, isNotNull);
      expect(sentEvent!['payload_trimmed'], isTrue);
      expect(sentEvent!.containsKey('flight'), isFalse);
    });
  });

  group('AC-10, AC-12, iOS model, Mp4SendPrep', () {
    test('PlaybackCorrelation (P1-6) проверяет scheme+host+port для Authorization и X-Liza-Playback', () {
      final aid = 'a' * 32;
      final trusted = Uri.parse('https://synapse.liza.laba.prodamus.tech/_matrix/client/v1/media/download/a/b');
      final hdrs = PlaybackCorrelation.buildHeaders(
        targetUri: trusted,
        accessToken: 'secret',
        attemptId: aid,
        sourceGeneration: 2,
        requestSeq: 5,
      );
      expect(hdrs['Authorization'], 'Bearer secret');
      expect(hdrs[PlaybackCorrelation.headerName], '$aid;g=2;r=5');

      final wrongPort = Uri.parse('https://synapse.liza.laba.prodamus.tech:8443/media');
      expect(
        PlaybackCorrelation.buildHeaders(
          targetUri: wrongPort,
          accessToken: 'secret',
          attemptId: aid,
        ),
        isEmpty,
      );

      expect(
        PlaybackCorrelation.buildHeaders(
          targetUri: Uri.parse('https://evil.example.com/video.mp4'),
          accessToken: 'secret',
          attemptId: aid,
        ),
        isEmpty,
      );
    });

    test('mediaQoeModel извлекает iOS utsname.machine (iPhone16,2)', () {
      expect(
        mediaQoeModel({
          'model': 'iPhone',
          'utsname': {'machine': 'iPhone16,2'},
        }),
        'iPhone16,2',
      );
    });

    test('Mp4SendPrep отличает совместимый H.264 faststart, moov-в-хвосте, HEVC/HDR и файл', () {
      Uint8List box(String type, List<int> payload) {
        final len = 8 + payload.length;
        final b = BytesBuilder();
        final hdr = ByteData(8)..setUint32(0, len);
        b.add(hdr.buffer.asUint8List(0, 4));
        b.add(type.codeUnits);
        b.add(payload);
        return b.toBytes();
      }

      final ftyp = box('ftyp', 'isom0000'.codeUnits);
      final moovAvc = box('moov', 'trakavc1'.codeUnits);
      final moovHevcHdr = box('moov', 'trakhvc1dvcC'.codeUnits);
      final mdat = box('mdat', List.filled(32, 0));

      final good = Uint8List.fromList([...ftyp, ...moovAvc, ...mdat]);
      expect(
        Mp4SendPrep.decide(Mp4SendPrep.inspect(good), sendAsFile: false),
        Mp4PrepAction.passThrough,
      );
      expect(
        Mp4SendPrep.decide(Mp4SendPrep.inspect(good), sendAsFile: true),
        Mp4PrepAction.preserveOriginal,
      );

      final tailMoov = Uint8List.fromList([...ftyp, ...mdat, ...moovAvc]);
      expect(
        Mp4SendPrep.decide(Mp4SendPrep.inspect(tailMoov), sendAsFile: false),
        Mp4PrepAction.remuxFaststartOnly,
      );

      final hdr = Uint8List.fromList([...ftyp, ...moovHevcHdr, ...mdat]);
      final hdrInfo = Mp4SendPrep.inspect(hdr);
      expect(hdrInfo.isHighBitDepthOrHdr, isTrue);
      expect(
        Mp4SendPrep.decide(hdrInfo, sendAsFile: false, enableTranscodePilot: true),
        Mp4PrepAction.transcodeCompatible,
      );
    });
  });
}

// ledger:RL-upload-stall-guard
//
// Сторож простоя заливки (LABA-3012, Пакет C): повисший сокет заливки рвётся
// по простою, живая медленная — нет; после последнего байта заголовки ждём по
// формуле; отмена пользователем остаётся терминальной MatrixException; txid
// заливки виден из zone.
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:matrix/matrix.dart';

import 'package:liza/utils/upload_progress_http_client.dart';
import 'package:liza/utils/upload_progress_tracker.dart';
import 'package:liza/utils/upload_stall_guard.dart';

/// Транспорт, тянущий тело с заданным темпом, как сокет с backpressure.
/// Уважает `http.Abortable`, как `IOClient`.
class _PacedTransport extends http.BaseClient {
  _PacedTransport({
    this.chunkDelay = const Duration(milliseconds: 10),
    this.stopAfterBytes,
    this.headersDelay = Duration.zero,
  });

  final Duration chunkDelay;
  final int? stopAfterBytes;
  final Duration headersDelay;
  int received = 0;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final trigger = request is http.Abortable ? request.abortTrigger : null;
    var aborted = false;
    final never = Completer<void>().future;
    unawaited(trigger?.whenComplete(() => aborted = true));
    final it = StreamIterator(request.finalize());
    while (true) {
      if (aborted) throw http.RequestAbortedException(request.url);
      final stop = stopAfterBytes;
      if (stop != null && received >= stop) {
        await Future.any([trigger ?? never]);
        throw http.RequestAbortedException(request.url);
      }
      if (!await it.moveNext()) break;
      received += it.current.length;
      await Future<void>.delayed(chunkDelay);
    }
    await Future.any([Future<void>.delayed(headersDelay), trigger ?? never]);
    if (aborted) throw http.RequestAbortedException(request.url);
    return http.StreamedResponse(
      Stream.value(utf8.encode('{"content_uri":"mxc://x/y"}')),
      200,
    );
  }
}

http.Request _upload(int bytes) => http.Request(
  'POST',
  Uri.parse('https://hs.example/_matrix/media/v3/upload'),
)..bodyBytes = Uint8List(bytes);

void main() {
  setUp(UploadStallGuard.resetForTest);
  tearDown(() {
    UploadStallGuard.resetForTest();
    UploadProgressTracker.instance.markActive(null);
  });

  void withClock(FakeAsync fa) =>
      UploadStallGuard.clock = () => fa.elapsed.inMilliseconds;

  test('AC:RL-upload-stall-guard/1 — простой тела 30 с → ClientException '
      '(и для голосового < 1 МБ), stall_abort, err_class=aborted', () {
    fakeAsync((fa) {
      withClock(fa);
      final transport = _PacedTransport(stopAfterBytes: 128 * 1024);
      final client = UploadProgressHttpClient(transport);
      final aborts = <StallAbort>[];
      final sub = UploadStallGuard.onStallAbort.listen(aborts.add);
      Object? error;
      UploadStallGuard.runWithTxid(
        'v1',
        () => client.send(_upload(300 * 1024)),
      ).then<void>((_) {}, onError: (Object e) => error = e);
      fa.elapse(const Duration(seconds: 29));
      expect(error, isNull, reason: 'до 30 с простоя заливку не трогаем');
      expect(
        UploadStallGuard.isStalled('v1'),
        isTrue,
        reason: '> 10 с без прогресса — «Ждёт сети»',
      );
      fa.elapse(const Duration(seconds: 3));
      expect(error, isA<http.ClientException>());
      final stats = UploadStallGuard.statsFor('v1')!;
      expect(stats.stallAbort, isTrue);
      expect(stats.errClass, 'aborted');
      expect(stats.sentBytesMax, 128 * 1024);
      expect(stats.sizeBytes, 300 * 1024);
      expect(stats.uploadAttempts, 1);
      expect(stats.phase, 'upload_body');
      expect(UploadStallGuard.isStalled('v1'), isFalse);
      expect(aborts.map((a) => (a.txid, a.manual)), [('v1', false)]);
      sub.cancel();
    });
  });

  test(
    'AC:RL-upload-stall-guard/2 — медленная живая отдача 2 мин не режется',
    () {
      fakeAsync((fa) {
        withClock(fa);
        // 64 КБ раз в 3 с ≈ 21 КБ/с, 40 чанков = 120 с.
        final transport = _PacedTransport(
          chunkDelay: const Duration(seconds: 3),
        );
        final client = UploadProgressHttpClient(transport);
        http.StreamedResponse? response;
        Object? error;
        UploadStallGuard.runWithTxid(
          's1',
          () => client.send(_upload(40 * 64 * 1024)),
        ).then<void>((r) => response = r, onError: (Object e) => error = e);
        fa.elapse(const Duration(minutes: 3));
        expect(error, isNull);
        expect(response?.statusCode, 200);
        final stats = UploadStallGuard.statsFor('s1')!;
        expect(stats.stallAbort, isFalse);
        expect(stats.uploadDone, isTrue);
        expect(stats.phase, 'send_event');
        expect(stats.uploadMs, greaterThanOrEqualTo(117000));
        expect(stats.uploadStallMs, lessThanOrEqualTo(3000));
        expect(UploadStallGuard.isStalled('s1'), isFalse);
      });
    },
  );

  group('AC:RL-upload-stall-guard/3 — заголовки после последнего байта: '
      '30 с + min(size, 4 МБ) / 16 КБ/с', () {
    // 256 КБ → 30 + 16 = 46 с.
    void run(Duration headersDelay, {required bool aborted}) {
      fakeAsync((fa) {
        withClock(fa);
        final client = UploadProgressHttpClient(
          _PacedTransport(headersDelay: headersDelay),
        );
        Object? error;
        http.StreamedResponse? response;
        UploadStallGuard.runWithTxid(
          'h1',
          () => client.send(_upload(256 * 1024)),
        ).then<void>((r) => response = r, onError: (Object e) => error = e);
        fa.elapse(const Duration(seconds: 60));
        final stats = UploadStallGuard.statsFor('h1')!;
        if (aborted) {
          expect(error, isA<http.ClientException>());
          expect(stats.stallAbort, isTrue);
          expect(stats.phase, 'upload_wait');
        } else {
          expect(response?.statusCode, 200);
          expect(stats.stallAbort, isFalse);
          expect(stats.serverWaitMs, greaterThanOrEqualTo(44000));
        }
      });
    }

    test('ответ через 45 с — дождались', () {
      run(const Duration(seconds: 45), aborted: false);
    });
    test('ответа нет 47 с — обрыв', () {
      run(const Duration(seconds: 47), aborted: true);
    });
  });

  test('AC:RL-upload-stall-guard/4 — отмена пользователем по-прежнему '
      'MatrixException (терминальная для SDK)', () async {
    UploadProgressTracker.instance
      ..markActive('c1')
      ..requestCancel('c1');
    final client = UploadProgressHttpClient(_PacedTransport());
    await expectLater(
      UploadStallGuard.runWithTxid(
        'c1',
        () async => client.send(_upload(1024)),
      ),
      throwsA(isA<MatrixException>()),
    );
  });

  test('AC:RL-upload-stall-guard/5 — txid из zone виден внутри send; '
      'заливка вне отправки статистику не копит', () async {
    final client = UploadProgressHttpClient(_PacedTransport());
    await UploadStallGuard.runWithTxid('z1', () async {
      expect(UploadStallGuard.currentTxid, 'z1');
      await client.send(_upload(1024));
    });
    expect(UploadStallGuard.statsFor('z1')?.requests, 1);
    expect(UploadStallGuard.currentTxid, isNull);
    await client.send(_upload(1024));
    expect(UploadStallGuard.statsFor('z1')?.requests, 1);
  });

  test('AC:RL-upload-stall-guard/6 — тап «начать заново» рвёт заход '
      '(manual=true)', () {
    fakeAsync((fa) {
      withClock(fa);
      final client = UploadProgressHttpClient(
        _PacedTransport(stopAfterBytes: 64 * 1024),
      );
      final aborts = <StallAbort>[];
      final sub = UploadStallGuard.onStallAbort.listen(aborts.add);
      Object? error;
      UploadStallGuard.runWithTxid(
        'm1',
        () => client.send(_upload(200 * 1024)),
      ).then<void>((_) {}, onError: (Object e) => error = e);
      fa.elapse(const Duration(seconds: 12));
      expect(UploadStallGuard.abortNow('m1'), isTrue);
      fa.elapse(const Duration(seconds: 2));
      expect(error, isA<http.ClientException>());
      expect(UploadStallGuard.statsFor('m1')!.stallAbort, isFalse);
      expect(aborts.single.manual, isTrue);
      expect(UploadStallGuard.abortNow('m1'), isFalse);
      sub.cancel();
    });
  });

  test('AC:RL-upload-stall-guard/7 — ошибка PUT /send/…/<txid> пишет '
      'err_class и фазу send_event (текст тоже)', () async {
    final client = UploadProgressHttpClient(_FailingTransport());
    await expectLater(
      client.send(
        http.Request(
          'PUT',
          Uri.parse(
            'https://hs.example/_matrix/client/v3/rooms/!r:hs/send/m.room.message/tx9',
          ),
        ),
      ),
      throwsA(isA<http.ClientException>()),
    );
    final stats = UploadStallGuard.statsFor('tx9')!;
    expect(stats.phase, 'send_event');
    expect(stats.errClass, 'closed');
    expect(stats.journeyFields(), {'err_class': 'closed'});
  });
}

class _FailingTransport extends http.BaseClient {
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) =>
      Future.error(http.ClientException('Connection reset by peer'));
}

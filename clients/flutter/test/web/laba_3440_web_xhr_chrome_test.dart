// Реальный браузерный тест Web XHR транспорта в Google Chrome
// (LABA-3440 AC-13, AC-21, AC-34, AC-44):
// - CORS preflight (OPTIONS + Authorization + Content-Type);
// - реальный `xhr.upload.onprogress` и `UploadPhase.waitingServer`;
// - передача 49 МБ и 146 МБ через `sealOwnedMediaBytes` + `web_upload_transport_web.dart`
//   с замером времени и проверкой числа фактических POST;
// - немедленная активная отмена `xhr.abort()` без ожидания `bodyIdle`;
// - отказ подтверждения `uploadDone` на HTTP 200 с битым HTML-телом.
@TestOn('browser')
library;

import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:matrix/matrix.dart';

import 'package:liza/utils/staged_media_sender.dart';
import 'package:liza/utils/upload_progress_http_client.dart';
import 'package:liza/utils/upload_progress_tracker.dart';
import 'package:liza/utils/upload_stall_guard.dart';
import 'package:liza/utils/web_upload_transport.dart';

const _testPort = int.fromEnvironment('LABA_3440_TEST_PORT', defaultValue: 0);

void main() {
  setUp(() {
    UploadStallGuard.resetForTest();
    UploadProgressTracker.instance.markActive(null);
  });

  tearDown(() {
    UploadStallGuard.resetForTest();
    UploadProgressTracker.instance.markActive(null);
  });

  test('defaultWebMediaUpload активен на Web-платформе', () {
    expect(defaultWebMediaUpload, isNotNull);
  });

  group(
    'Real Chrome XHR upload (требует --dart-define=LABA_3440_TEST_PORT=...)',
    () {
      Uri url(String query) =>
          Uri.parse('http://127.0.0.1:$_testPort/_matrix/media/v3/upload?$query');

      test('49 МБ: реальный XHR прогресс, CORS + Authorization, waitingServer и 1 POST', () async {
        const size49Mb = 49 * 1024 * 1024;
        const txid = 'chrome-49mb';
        final tracker = UploadProgressTracker.instance;
        final progress = tracker.register(txid);
        final phase = tracker.phaseFor(txid)!;
        final attempt = tracker.beginAttempt(txid);
        tracker.reportPhase(txid, UploadPhase.uploading, attemptId: attempt);

        final seenProgress = <double>[];
        final seenPhases = <UploadPhase>[];
        progress.addListener(() => seenProgress.add(progress.value));
        phase.addListener(() => seenPhases.add(phase.value));

        final payload = sealOwnedMediaBytes(Uint8List(size49Mb));
        final client = UploadProgressHttpClient(
          http.Client(),
          trackBodyProgress: false,
        );
        final sw = Stopwatch()..start();
        try {
          final req = http.Request('POST', url('mode=ok&tag=49mb'))
            ..headers['Authorization'] = 'Bearer test-token-49mb'
            ..headers['Content-Type'] = 'video/mp4'
            ..bodyBytes = payload;

          final resp = await UploadStallGuard.runWithContext(
            txid: txid,
            attemptId: attempt,
            role: UploadMediaRole.main,
            body: () => client.send(req),
          );
          sw.stop();

          expect(resp.statusCode, 200);
          expect(tracker.hasRealProgress(txid), isTrue);
          expect(seenProgress, isNotEmpty);
          expect(seenPhases, contains(UploadPhase.waitingServer));
          final stats = UploadStallGuard.statsFor(txid)!;
          expect(stats.uploadDone, isTrue);
          expect(stats.phase, 'send_event');
          expect(stats.requests, 1);
          expect(stats.sentBytesMax, size49Mb);
          // ignore: avoid_print
          print(
            '[CHROME-49MB] elapsed=${sw.elapsedMilliseconds}ms, '
            'progressEvents=${seenProgress.length}, sent=${stats.sentBytesMax}',
          );
        } finally {
          client.close();
          tracker.unregister(txid);
        }
      });

      test('146 МБ: реальный XHR upload с sealOwnedMediaBytes (0 копий) и 1 POST', () async {
        const size146Mb = 146 * 1024 * 1024;
        const txid = 'chrome-146mb';
        final tracker = UploadProgressTracker.instance;
        final progress = tracker.register(txid);
        final attempt = tracker.beginAttempt(txid);
        tracker.reportPhase(txid, UploadPhase.uploading, attemptId: attempt);

        var progressCount = 0;
        progress.addListener(() => progressCount++);

        final payload = sealOwnedMediaBytes(Uint8List(size146Mb));
        final client = UploadProgressHttpClient(
          http.Client(),
          trackBodyProgress: false,
        );
        final sw = Stopwatch()..start();
        try {
          final req = http.Request('POST', url('mode=ok&tag=146mb'))
            ..headers['Authorization'] = 'Bearer test-token-146mb'
            ..headers['Content-Type'] = 'video/quicktime'
            ..bodyBytes = payload;

          final resp = await UploadStallGuard.runWithContext(
            txid: txid,
            attemptId: attempt,
            role: UploadMediaRole.main,
            body: () => client.send(req),
          );
          sw.stop();

          expect(resp.statusCode, 200);
          expect(tracker.hasRealProgress(txid), isTrue);
          expect(progressCount, greaterThan(0));
          final stats = UploadStallGuard.statsFor(txid)!;
          expect(stats.uploadDone, isTrue);
          expect(stats.requests, 1);
          expect(stats.sentBytesMax, size146Mb);
          // ignore: avoid_print
          print(
            '[CHROME-146MB] elapsed=${sw.elapsedMilliseconds}ms, '
            'progressEvents=$progressCount, sent=${stats.sentBytesMax}',
          );
        } finally {
          client.close();
          tracker.unregister(txid);
        }
      });

      test('активная отмена в реальном Chrome мгновенно вызывает xhr.abort()', () async {
        const txid = 'chrome-cancel';
        final tracker = UploadProgressTracker.instance;
        tracker.register(txid);
        final attempt = tracker.beginAttempt(txid);
        tracker.reportPhase(txid, UploadPhase.uploading, attemptId: attempt);

        final client = UploadProgressHttpClient(
          http.Client(),
          trackBodyProgress: false,
        );
        final sw = Stopwatch()..start();
        try {
          final req = http.Request('POST', url('mode=slow_cancel'))
            ..headers['Authorization'] = 'Bearer test-token-cancel'
            ..headers['Content-Type'] = 'video/mp4'
            ..bodyBytes = Uint8List(2 * 1024 * 1024);

          final sendFuture = UploadStallGuard.runWithContext(
            txid: txid,
            attemptId: attempt,
            role: UploadMediaRole.main,
            body: () => client.send(req),
          );

          await Future<void>.delayed(const Duration(milliseconds: 200));
          tracker.requestCancel(txid);

          await expectLater(sendFuture, throwsA(isA<MatrixException>()));
          sw.stop();
          expect(
            sw.elapsedMilliseconds,
            lessThan(3000),
            reason: 'xhr.abort() обязан завершить запрос мгновенно, без ожидания 30s bodyIdle',
          );
          // ignore: avoid_print
          print('[CHROME-CANCEL] aborted in ${sw.elapsedMilliseconds}ms');
        } finally {
          client.close();
          tracker.unregister(txid);
        }
      });

      test('HTTP 200 с битым HTML-телом в Chrome не подтверждает uploadDone', () async {
        const txid = 'chrome-bad200';
        final tracker = UploadProgressTracker.instance;
        tracker.register(txid);
        final attempt = tracker.beginAttempt(txid);

        final client = UploadProgressHttpClient(
          http.Client(),
          trackBodyProgress: false,
        );
        try {
          final req = http.Request('POST', url('mode=bad200'))
            ..headers['Authorization'] = 'Bearer test-token-bad'
            ..headers['Content-Type'] = 'video/mp4'
            ..bodyBytes = Uint8List(64 * 1024);

          await expectLater(
            UploadStallGuard.runWithContext(
              txid: txid,
              attemptId: attempt,
              role: UploadMediaRole.main,
              body: () => client.send(req),
            ),
            throwsA(isA<FormatException>()),
          );
          expect(UploadStallGuard.statsFor(txid)!.uploadDone, isFalse);
        } finally {
          client.close();
          tracker.unregister(txid);
        }
      });
    },
    skip: _testPort == 0
        ? 'Запускается с локальным CORS upload сервером (--dart-define=LABA_3440_TEST_PORT=...)'
        : false,
  );
}

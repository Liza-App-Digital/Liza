// Регрессионные тесты для LABA-3374:
// Вложения: Web-режим UploadProgressHttpClient (SendNetStats + 403/413 guard +
// per-txid отмена), классификация стадий read/prepare/upload + accessLost,
// ограничение параллелизма compressImagesForSending и onUploadFinalFailed.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:cross_file/cross_file.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:matrix/matrix.dart';

import 'package:liza/utils/album_send_series.dart';
import 'package:liza/utils/compress_image.dart';
import 'package:liza/utils/upload_error_classifier.dart';
import 'package:liza/utils/upload_progress_http_client.dart';
import 'package:liza/utils/upload_progress_tracker.dart';
import 'package:liza/utils/upload_stall_guard.dart';

class _RecordingUploadClient extends http.BaseClient {
  _RecordingUploadClient(this.handler);
  final Future<http.StreamedResponse> Function(http.BaseRequest) handler;
  int calls = 0;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    calls++;
    return handler(request);
  }
}

void main() {
  group('LABA-3374: Web-режим UploadProgressHttpClient (trackBodyProgress=false)', () {
    setUp(() {
      UploadStallGuard.resetForTest();
      UploadProgressTracker.instance.markActive(null);
    });

    tearDown(() {
      UploadStallGuard.resetForTest();
      UploadProgressTracker.instance.markActive(null);
    });

    test('пишет SendNetStats для POST /upload и PUT /send, не включая hasRealProgress', () async {
      final inner = _RecordingUploadClient((req) async {
        if (req.url.path.contains('/media/') && req.url.path.contains('/upload')) {
          return http.StreamedResponse(
            Stream.value('{"content_uri":"mxc://s/doc1"}'.codeUnits),
            200,
          );
        }
        return http.StreamedResponse(
          Stream.value('{"event_id":"\$ev1"}'.codeUnits),
          200,
        );
      });
      final client = UploadProgressHttpClient(inner, trackBodyProgress: false);
      const txid = 'tx_web_doc_1';
      UploadProgressTracker.instance.markActive(txid);

      await UploadStallGuard.runWithTxid(txid, () async {
        final uploadReq = http.Request(
          'POST',
          Uri.parse('https://example.org/_matrix/media/v3/upload?filename=a.pdf'),
        )..bodyBytes = Uint8List(2 * 1024 * 1024);
        final uploadResp = await client.send(uploadReq);
        expect(uploadResp.statusCode, 200);
        // На Web псевдопрогресс не перебивается фейковым hasRealProgress.
        expect(UploadProgressTracker.instance.hasRealProgress(txid), isFalse);

        final sendReq = http.Request(
          'PUT',
          Uri.parse(
            'https://example.org/_matrix/client/v3/rooms/!r:e/send/m.room.message/$txid',
          ),
        )..body = '{"msgtype":"m.file"}';
        final sendResp = await client.send(sendReq);
        expect(sendResp.statusCode, 200);
      });

      final stats = UploadStallGuard.statsFor(txid);
      expect(stats, isNotNull);
      expect(stats!.sizeBytes, 2 * 1024 * 1024);
      expect(stats.uploadDone, isTrue);
      expect(stats.phase, 'send_event');
    });

    test('терминальный guard 413 работает в Web-режиме и НЕ удваивает ошибки в SendNetStats (P1-9)', () async {
      final inner = _RecordingUploadClient((_) async {
        return http.StreamedResponse(
          Stream.value('{"errcode":"M_TOO_LARGE"}'.codeUnits),
          413,
        );
      });
      final client = UploadProgressHttpClient(inner, trackBodyProgress: false);
      const txid = 'tx_web_413';
      await UploadStallGuard.runWithTxid(txid, () async {
        final req = http.Request(
          'POST',
          Uri.parse('https://example.org/_matrix/media/v3/upload?filename=big.pdf'),
        )..bodyBytes = Uint8List(1024);

        await expectLater(
          client.send(req),
          throwsA(
            isA<MatrixException>().having(
              (e) => e.errcode,
              'errcode',
              'M_TOO_LARGE',
            ),
          ),
        );
      });
      final stats = UploadStallGuard.statsFor(txid);
      expect(stats, isNotNull);
      expect(stats!.errors, 1);
      expect(stats.httpStatus, 413);
      expect(stats.phase, 'upload_wait');
    });

    test('отмена одного txid в Web-режиме не роняет параллельный upload другого txid', () async {
      final inner = _RecordingUploadClient((_) async {
        return http.StreamedResponse(
          Stream.value('{"content_uri":"mxc://s/ok"}'.codeUnits),
          200,
        );
      });
      final client = UploadProgressHttpClient(inner, trackBodyProgress: false);
      UploadProgressTracker.instance.requestCancel('tx_a');

      await UploadStallGuard.runWithTxid('tx_a', () async {
        final reqA = http.Request(
          'POST',
          Uri.parse('https://example.org/_matrix/media/v3/upload?filename=a.pdf'),
        )..bodyBytes = Uint8List(100);
        expect(() => client.send(reqA), throwsA(isA<MatrixException>()));
      });

      await UploadStallGuard.runWithTxid('tx_b', () async {
        final reqB = http.Request(
          'POST',
          Uri.parse('https://example.org/_matrix/media/v3/upload?filename=b.pdf'),
        )..bodyBytes = Uint8List(100);
        final resp = await client.send(reqB);
        expect(resp.statusCode, 200);
      });
      expect(inner.calls, 1);
      UploadProgressTracker.instance.unregister('tx_a');
    });
  });

  group('LABA-3374: AttachmentStageException, accessLost, bounded compress и AlbumSendSeries', () {
    test('isFileAccessLostError распознаёт потерю файла на iOS/Web/FS', () {
      expect(
        isFileAccessLostError(
          const PathNotFoundException('/tmp/photo.jpg', OSError()),
        ),
        isTrue,
      );
      expect(
        isFileAccessLostError(const EmptyMediaBytesException(1024)),
        isTrue,
      );
      expect(
        isFileAccessLostError(
          Exception('NotReadableError: The requested file could not be read'),
        ),
        isTrue,
      );
      expect(
        isFileAccessLostError(const SocketException('Connection reset')),
        isFalse,
      );

      final wrapped = AttachmentStageException(
        stage: AttachmentSendStage.read,
        cause: const PathNotFoundException('/tmp/a', OSError()),
        accessLost: true,
      );
      expect(wrapped.stage, AttachmentSendStage.read);
      expect(wrapped.accessLost, isTrue);
      expect(isFileAccessLostError(wrapped), isTrue);
    });

    test('compressImagesForSending ограничивает параллелизм пулом maxConcurrency=2', () async {
      final files = List.generate(
        6,
        (i) => XFile.fromData(
          Uint8List.fromList([i, 1, 2, 3]),
          path: 'img_$i.jpg',
          name: 'img_$i.jpg',
        ),
      );
      var active = 0;
      var peak = 0;

      final out = await compressImagesForSending(
        files,
        maxConcurrency: 2,
        compress: (f) async {
          active++;
          if (active > peak) peak = active;
          await Future<void>.delayed(const Duration(milliseconds: 15));
          active--;
          return f;
        },
      );

      expect(out.length, 6);
      expect(peak, lessThanOrEqualTo(2));
      expect(peak, 2);
      for (var i = 0; i < 6; i++) {
        expect(out[i].name, 'img_$i.jpg');
      }
    });

    test('AlbumSendSeries вызывает onUploadFinalFailed только при окончательном отказе, а не до реконнекта', () async {
      var attempt = 0;
      final interimFails = <int>[];
      final finalFails = <int>[];
      final sent = <int>[];

      final series = AlbumSendSeries<String>(
        count: 1,
        prepare: (_) async => 'prepared',
        upload: (_, _, _) async {
          attempt++;
          if (attempt <= 2) {
            throw const SocketException('network down');
          }
        },
        sizeOf: (_) => 1024,
        isCancelled: (_) => false,
        waitForReconnect: () async => true,
        retryDelays: const [Duration.zero],
        delay: (_) async {},
        onUploadFailed: (i, _, _) => interimFails.add(i),
        onUploadFinalFailed: (i, _, _) => finalFails.add(i),
        onSent: sent.add,
      );

      final result = await series.run();
      expect(result.notSent, 0);
      expect(sent, [0]);
      // На промежуточном сбое до реконнекта финальный колбэк НЕ звался.
      expect(interimFails, isNotEmpty);
      expect(finalFails, isEmpty);

      // Теперь сценарий окончательного отказа (waitForReconnect возвращает false).
      final finalFailsExhausted = <int>[];
      final seriesFail = AlbumSendSeries<String>(
        count: 1,
        prepare: (_) async => 'prepared',
        upload: (_, _, _) async => throw const SocketException('still offline'),
        sizeOf: (_) => 1024,
        isCancelled: (_) => false,
        waitForReconnect: () async => false,
        retryDelays: const [Duration.zero],
        delay: (_) async {},
        onUploadFinalFailed: (i, _, _) => finalFailsExhausted.add(i),
      );
      final failResult = await seriesFail.run();
      expect(failResult.notSent, 1);
      expect(finalFailsExhausted, [0]);
    });
  });
}

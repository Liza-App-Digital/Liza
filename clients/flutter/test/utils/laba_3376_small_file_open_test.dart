// Регрессионные тесты для LABA-3376:
// iPhone. Восстановление открытия небольших файлов после обрыва до заголовков,
// обрыва невозобновляемого ответа, смены ETag, отмены/повтора в диалоге и
// сохранение целостности LABA-3234 (размер + SHA-256).

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:matrix/matrix.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/utils/matrix_sdk_extensions/event_extension.dart';
import 'package:liza/utils/native_http_transport.dart';
import 'package:liza/widgets/future_loading_dialog.dart';

final _url = Uri.parse(
  'https://example.org/_matrix/client/v1/media/download/s/small',
);

Uint8List _bytes(int len, {int seed = 17}) =>
    Uint8List.fromList(List<int>.generate(len, (i) => (i * 29 + seed) & 0xff));

class _ScriptedClient extends http.BaseClient {
  _ScriptedClient(this.handler);
  final Future<http.StreamedResponse> Function(int attempt, http.BaseRequest req)
  handler;
  int attempts = 0;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    attempts++;
    return handler(attempts, request);
  }
}

class _CloseTrackClient extends http.BaseClient {
  _CloseTrackClient(this._inner, this.onClose);
  final http.Client _inner;
  final void Function() onClose;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) =>
      _inner.send(request);

  @override
  void close() {
    onClose();
    _inner.close();
  }
}

void main() {
  group('LABA-3376: downloadWithRangeResume — small files, headers, integrity', () {
    test('повторяет сетевой обрыв ДО первых заголовков и скачивает небольшой файл целиком', () async {
      final data = _bytes(4096);
      final client = _ScriptedClient((attempt, req) async {
        if (attempt <= 2) {
          throw const SocketException('Network interface lost on iPhone');
        }
        return http.StreamedResponse(
          Stream.value(data),
          200,
          contentLength: data.length,
          headers: {'content-type': 'application/pdf'},
        );
      });

      final got = await downloadWithRangeResume(
        client: client,
        url: _url,
        backoff: (_) => Duration.zero,
      );
      expect(client.attempts, 3);
      expect(got, data);
      expect(
        crypto.sha256.convert(got).toString(),
        crypto.sha256.convert(data).toString(),
      );
    });

    test('невозобновляемый ответ (chunked без Content-Length) при обрыве повторяется с нуля без частичного тела', () async {
      final data = _bytes(2048);
      final client = _ScriptedClient((attempt, req) async {
        if (attempt == 1) {
          final c = StreamController<List<int>>();
          c.add(data.sublist(0, 500));
          c.addError(http.ClientException('Connection reset', _url));
          unawaited(c.close());
          return http.StreamedResponse(
            c.stream,
            200,
            // contentLength: null → chunked / non-resumable
            headers: {'content-type': 'application/octet-stream'},
          );
        }
        return http.StreamedResponse(
          Stream.value(data),
          200,
          headers: {'content-type': 'application/octet-stream'},
        );
      });

      final got = await downloadWithRangeResume(
        client: client,
        url: _url,
        backoff: (_) => Duration.zero,
      );
      expect(client.attempts, 2);
      expect(got, data);
    });

    test('headerTimeout физически отменяет AbortableRequest и бросает TimeoutException', () async {
      var abortedRequests = 0;
      final client = _ScriptedClient((attempt, req) {
        final c = Completer<http.StreamedResponse>();
        if (req is http.AbortableRequest && req.abortTrigger != null) {
          unawaited(
            req.abortTrigger!.then((_) {
              abortedRequests++;
              if (!c.isCompleted) {
                c.completeError(http.RequestAbortedException(req.url));
              }
            }),
          );
        }
        return c.future;
      });

      await expectLater(
        downloadWithRangeResume(
          client: client,
          url: _url,
          headerTimeout: const Duration(milliseconds: 30),
          maxInitialRetries: 1,
          backoff: (_) => Duration.zero,
        ),
        throwsA(isA<TimeoutException>()),
      );
      await Future<void>.delayed(Duration.zero);
      expect(abortedRequests, 2);
    });

    test('отклоняет невалидный Content-Range и переполнение тела', () async {
      expect(parseContentRangeFull('bytes 10-5/20'), isNull);
      expect(parseContentRangeFull('bytes 0-10/10'), isNull);
      expect(parseContentRangeFull('bytes 0-9/10'), (start: 0, end: 9, total: 10));

      // Переполнение: сервер заявил contentLength=10, но прислал 20 байт.
      final overflowClient = _ScriptedClient((_, _) async {
        return http.StreamedResponse(
          Stream.value(_bytes(20)),
          200,
          contentLength: 10,
          headers: {'content-type': 'application/octet-stream'},
        );
      });
      await expectLater(
        downloadWithRangeResume(
          client: overflowClient,
          url: _url,
          maxRetriesWithoutProgress: 0,
          backoff: (_) => Duration.zero,
        ),
        throwsA(isA<http.ClientException>()),
      );
    });

    test('при смене ETag на 206 перезапускает загрузку с нуля и возвращает целостный новый файл', () async {
      final v1 = _bytes(1000, seed: 1);
      final v2 = _bytes(1000, seed: 99);
      final client = _ScriptedClient((attempt, req) async {
        if (attempt == 1) {
          final c = StreamController<List<int>>();
          c.add(v1.sublist(0, 400));
          c.addError(http.ClientException('drop', _url));
          unawaited(c.close());
          return http.StreamedResponse(
            c.stream,
            200,
            contentLength: v1.length,
            headers: {'etag': '"v1"'},
          );
        }
        if (attempt == 2) {
          // 206 пришёл с другим ETag → нельзя склеивать v1 и v2!
          final start = int.parse(
            RegExp(r'bytes=(\d+)-').firstMatch(req.headers['range']!)!.group(1)!,
          );
          return http.StreamedResponse(
            Stream.value(v2.sublist(start)),
            206,
            contentLength: v2.length - start,
            headers: {
              'etag': '"v2"',
              'content-range': 'bytes $start-${v2.length - 1}/${v2.length}',
            },
          );
        }
        // 3-я попытка — свежий полный GET без Range.
        expect(req.headers['range'], isNull);
        return http.StreamedResponse(
          Stream.value(v2),
          200,
          contentLength: v2.length,
          headers: {'etag': '"v2"'},
        );
      });

      final got = await downloadWithRangeResume(
        client: client,
        url: _url,
        resumeRewindBytes: 16,
        backoff: (_) => Duration.zero,
      );
      expect(client.attempts, 3);
      expect(got, v2);
      expect(
        crypto.sha256.convert(got).toString(),
        crypto.sha256.convert(v2).toString(),
      );
    });

    test('P0-6: первый ответ 206 с частью файла докачивается до полного total, а не возвращается обрезком', () async {
      final full = _bytes(1024, seed: 7);
      final client = _ScriptedClient((attempt, req) async {
        if (attempt == 1) {
          return http.StreamedResponse(
            Stream.value(full.sublist(0, 256)),
            206,
            contentLength: 256,
            headers: {
              'content-type': 'application/pdf',
              'content-range': 'bytes 0-255/${full.length}',
            },
          );
        }
        final start = int.parse(
          RegExp(r'bytes=(\d+)-').firstMatch(req.headers['range']!)!.group(1)!,
        );
        return http.StreamedResponse(
          Stream.value(full.sublist(start)),
          206,
          contentLength: full.length - start,
          headers: {
            'content-type': 'application/pdf',
            'content-range': 'bytes $start-${full.length - 1}/${full.length}',
          },
        );
      });

      final got = await downloadWithRangeResume(
        client: client,
        url: _url,
        backoff: (_) => Duration.zero,
      );
      expect(client.attempts, 2);
      expect(got, full);
    });

    test('P0-6: усечённый 206-сегмент откатывается и докачивается без потерь', () async {
      final full = _bytes(1000, seed: 42);
      final client = _ScriptedClient((attempt, req) async {
        if (attempt == 1) {
          return http.StreamedResponse(
            Stream.value(full.sublist(0, 200)),
            206,
            contentLength: 200,
            headers: {'content-range': 'bytes 0-199/${full.length}'},
          );
        }
        final start = int.parse(
          RegExp(r'bytes=(\d+)-').firstMatch(req.headers['range']!)!.group(1)!,
        );
        if (attempt == 2) {
          // Заявляет 300 байт (start..start+299), но реально отдаёт только 100.
          return http.StreamedResponse(
            Stream.value(full.sublist(start, start + 100)),
            206,
            contentLength: 300,
            headers: {
              'content-range': 'bytes $start-${start + 299}/${full.length}',
            },
          );
        }
        return http.StreamedResponse(
          Stream.value(full.sublist(start)),
          206,
          contentLength: full.length - start,
          headers: {
            'content-range': 'bytes $start-${full.length - 1}/${full.length}',
          },
        );
      });

      final got = await downloadWithRangeResume(
        client: client,
        url: _url,
        resumeRewindBytes: 16,
        backoff: (_) => Duration.zero,
      );
      expect(got, full);
    });

    test('P1-11: поздний ответ транспорта, игнорирующего abortTrigger, дренируется и освобождает GracefulCloseClient', () async {
      final lateGate = Completer<http.StreamedResponse>();
      var innerClosed = false;
      final ignoring = _CloseTrackClient(
        _ScriptedClient((_, _) => lateGate.future),
        () => innerClosed = true,
      );
      final graceful = GracefulCloseClient(ignoring);

      await expectLater(
        downloadWithRangeResume(
          client: graceful,
          url: _url,
          headerTimeout: const Duration(milliseconds: 25),
          maxInitialRetries: 0,
          backoff: (_) => Duration.zero,
        ),
        throwsA(isA<TimeoutException>()),
      );

      graceful.close();
      expect(innerClosed, isFalse);
      // Транспорт прислал запоздалый ответ с БЕСКОНЕЧНЫМ зависшим телом —
      // отмена подписки должна мгновенно освободить GracefulCloseClient.
      final neverEndingBody = StreamController<List<int>>();
      lateGate.complete(
        http.StreamedResponse(neverEndingBody.stream, 200),
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(innerClosed, isTrue);
      unawaited(neverEndingBody.close());
    });

    test('P1-10: openDownloadedFile не зовёт системный opener, если приложение свернули во время записи', () async {
      final tmp = await Directory.systemTemp.createTemp('laba3376_open');
      try {
        var active = true;
        var openerCalls = 0;
        var errorCalls = 0;
        final result = await openDownloadedFile(
          MatrixFile(bytes: _bytes(64), name: 'doc.pdf'),
          'tmp_k',
          tmpRoot: tmp,
          onStage: (stage) {
            // Свернуть приложение во время фазы write (до handoff).
            if (stage == 'write') active = false;
          },
          isStillActive: () => active,
          opener: (_) async {
            openerCalls++;
            return null;
          },
          onError: () => errorCalls++,
        );
        expect(result.outcome, 'canceled');
        expect(openerCalls, 0);
        expect(errorCalls, 0);
      } finally {
        await tmp.delete(recursive: true);
      }
    });
  });

  group('LABA-3376: showFutureLoadingDialog — onCancel и allowRetry', () {
    testWidgets('кнопка Отмена вызывает onCancel и закрывает диалог', (tester) async {
      late BuildContext ctx;
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: L10n.localizationsDelegates,
          supportedLocales: L10n.supportedLocales,
          locale: const Locale('en'),
          home: Scaffold(
            body: Builder(
              builder: (context) {
                ctx = context;
                return const SizedBox.shrink();
              },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      var canceled = 0;
      final stuck = Completer<String>();
      final future = showFutureLoadingDialog<String>(
        context: ctx,
        delay: false,
        onCancel: () => canceled++,
        future: () => stuck.future,
      );
      await tester.pump();
      await tester.pump();

      await tester.tap(find.text(L10n.of(ctx).cancel));
      await tester.pumpAndSettle();

      final result = await future;
      expect(canceled, 1);
      expect(result.isError, isTrue);
    });

    testWidgets('allowRetry позволяет повторить после ошибки и вернуть успешный результат', (tester) async {
      late BuildContext ctx;
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: L10n.localizationsDelegates,
          supportedLocales: L10n.supportedLocales,
          locale: const Locale('en'),
          home: Scaffold(
            body: Builder(
              builder: (context) {
                ctx = context;
                return const SizedBox.shrink();
              },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      var calls = 0;
      final future = showFutureLoadingDialog<String>(
        context: ctx,
        delay: false,
        allowRetry: true,
        future: () async {
          calls++;
          if (calls == 1) {
            throw const SocketException('offline');
          }
          return 'recovered-file';
        },
      );
      await tester.pump();
      await tester.pump();

      // Первая попытка упала — видна кнопка Retry.
      expect(find.text(L10n.of(ctx).retry), findsOneWidget);
      await tester.tap(find.text(L10n.of(ctx).retry));
      await tester.pumpAndSettle();

      final result = await future;
      expect(calls, 2);
      expect(result.asValue?.value, 'recovered-file');
    });
  });
}

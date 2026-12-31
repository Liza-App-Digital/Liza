// Регрессионные и поведенческие тесты для LABA-3440:
// - строгая валидация MXC (AC-30)
// - Web XHR путь в UploadProgressHttpClient: реальный прогресс, waitingServer,
//   lengthComputable=false, stall guard, немедленная отмена при 0 событиях,
//   отсутствие гонки «Ждёт сети» vs «Ожидание сервера» (AC-1..AC-20, AC-28..AC-33)
// - сквозная изоляция попыток (txid, attemptId) и явная роль main/thumbnail (AC-23, AC-24)
// - StagedMediaSender + PendingUploadDraftStore: переиспользование MXC и E2EE,
//   защита от мутации Uint8List, отмена, бюджет POST, getConfig без лимита 100 МБ,
//   паритет content (AC-25, AC-26, AC-37..AC-43, AC-46)
// - CanceledPutReconciler: оба порядка /sync vs Cancel, дедупликация, отказ redact,
//   фильтрация fake-sync error в LizaClient.handleSync (AC-37, AC-38, AC-45)
// - PendingOutboxStore: сериализация и поколенческая защита асинхронного удаления (AC-47)

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:fake_async/fake_async.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:matrix/matrix.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat/events/upload_overlays.dart';
import 'package:liza/utils/album_send_series.dart';
import 'package:liza/utils/mxc_uri_validator.dart';
import 'package:liza/utils/pending_media_ledger.dart';
import 'package:liza/utils/pending_outbox_store.dart';
import 'package:liza/utils/staged_media_sender.dart';
import 'package:liza/utils/upload_progress_http_client.dart';
import 'package:liza/utils/upload_progress_tracker.dart';
import 'package:liza/utils/upload_stall_guard.dart';

import 'test_client.dart';

http.Request _mediaPost(int size, {String name = 'video.mp4'}) =>
    http.Request(
      'POST',
      Uri.parse(
        'https://synapse.example/_matrix/media/v3/upload?filename=$name',
      ),
    )..bodyBytes = Uint8List(size);

class _DummyInnerClient extends http.BaseClient {
  int sendCalls = 0;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    sendCalls++;
    return http.StreamedResponse(
      Stream.value(utf8.encode('{"content_uri":"mxc://hs.example/fallback"}')),
      200,
      request: request,
    );
  }
}

class _RedactingRoom extends Room {
  _RedactingRoom({required super.client, super.id = '!r:example.invalid'});

  final List<String> redactCalls = [];
  int failRedacts = 0;
  int? failStatus;

  @override
  Future<String?> redactEvent(
    String eventId, {
    String? reason,
    bool redactAllEdits = false,
    String? txid,
  }) async {
    redactCalls.add(eventId);
    if (failRedacts > 0) {
      failRedacts--;
      if (failStatus != null) {
        final ex = MatrixException.fromJson({
          'errcode': 'M_FORBIDDEN',
          'error': 'Denied',
        });
        ex.response = http.Response('{}', failStatus!);
        throw ex;
      }
      throw http.ClientException('network error during redact');
    }
    return '\$redacted_$eventId';
  }
}

void main() {
  setUp(() {
    UploadStallGuard.resetForTest();
    PendingMediaLedger.instance.resetForTest();
    PendingUploadDraftStore.instance.resetForTest();
    UploadPostBudget.resetForTest();
    CanceledPutReconciler.instance.resetForTest();
    UploadProgressTracker.instance.markActive(null);
  });

  tearDown(() {
    UploadStallGuard.resetForTest();
    PendingMediaLedger.instance.resetForTest();
    PendingUploadDraftStore.instance.resetForTest();
    UploadPostBudget.resetForTest();
    CanceledPutReconciler.instance.resetForTest();
    UploadProgressTracker.instance.markActive(null);
  });

  group('AC-30: строгая валидация MXC URI', () {
    test('принимает корректные mxc:// URI и отклоняет поддельные/битые', () {
      expect(isValidMxcString('mxc://synapse.liza.ru/abcDEF0123_-=.'), isTrue);
      expect(isValidMxcString('mxc://example.com:8448/media123'), isTrue);
      expect(isValidMxcString(''), isFalse);
      expect(isValidMxcString('https://example.com/abc'), isFalse);
      expect(isValidMxcString('mxc://example.com/'), isFalse);
      expect(isValidMxcString('mxc://example.com/.'), isFalse);
      expect(isValidMxcString('mxc://example.com/..'), isFalse);
      expect(isValidMxcString('mxc://example.com/a/b'), isFalse);
      expect(isValidMxcString('mxc://example.com/a%2Fb'), isFalse);
      expect(isValidMxcString('mxc://example.com/a%5cb'), isFalse);
      expect(isValidMxcString('mxc://user@example.com/abc'), isFalse);
      expect(isValidMxcString('mxc://example.com/abc?foo=1'), isFalse);
      expect(isValidMxcString('mxc://example.com/abc#frag'), isFalse);
      expect(isValidMxcString('mxc://bad host/abc'), isFalse);

      expect(
        parseValidatedUploadMxc(
          utf8.encode('{"content_uri":"mxc://hs.example/ok123"}'),
        )?.toString(),
        'mxc://hs.example/ok123',
      );
      expect(parseValidatedUploadMxc(utf8.encode('{}')), isNull);
      expect(parseValidatedUploadMxc(utf8.encode('<html>200</html>')), isNull);
      expect(
        parseValidatedUploadMxc(
          utf8.encode('{"content_uri":"mxc://hs.example/a?x=1"}'),
        ),
        isNull,
      );
    });
  });

  group('Web XHR транспорт в UploadProgressHttpClient (Этап 1)', () {
    test(
      'реальный прогресс (включая файл < 1 МБ), переход в waitingServer и подтверждение MXC (AC-20, AC-29)',
      () async {
        final tracker = UploadProgressTracker.instance;
        const txid = 'tx-web-small-video';
        final progressNotifier = tracker.register(txid);
        final phaseNotifier = tracker.phaseFor(txid)!;
        final attemptId = tracker.beginAttempt(txid);
        tracker.reportPhase(txid, UploadPhase.uploading, attemptId: attemptId);

        final phases = <UploadPhase>[];
        final values = <double>[];
        phaseNotifier.addListener(() => phases.add(phaseNotifier.value));
        progressNotifier.addListener(() => values.add(progressNotifier.value));

        final client = UploadProgressHttpClient(
          _DummyInnerClient(),
          trackBodyProgress: false,
          webMediaUploader:
              (
                req, {
                required onProgress,
                required onBodyDone,
                required abortTrigger,
                required isCanceled,
                onRegisterAbort,
              }) async {
                // Файл 400 КБ (< 1 МБ) — с ролью main обязан давать прогресс!
                onProgress(100 * 1024, 400 * 1024, true);
                onProgress(300 * 1024, 400 * 1024, true);
                onProgress(400 * 1024, 400 * 1024, true);
                onBodyDone();
                return http.StreamedResponse(
                  Stream.value(
                    utf8.encode('{"content_uri":"mxc://hs.example/vid400k"}'),
                  ),
                  200,
                  request: req,
                );
              },
        );

        final resp = await UploadStallGuard.runWithContext(
          txid: txid,
          attemptId: attemptId,
          role: UploadMediaRole.main,
          body: () => client.send(_mediaPost(400 * 1024)),
        );

        expect(resp.statusCode, 200);
        expect(tracker.hasRealProgress(txid), isTrue);
        expect(values, containsAllInOrder([0.25, 0.75, 0.99]));
        expect(phases, contains(UploadPhase.waitingServer));
        final stats = UploadStallGuard.statsFor(txid)!;
        expect(stats.uploadDone, isTrue);
        expect(stats.phase, 'send_event');
        expect(stats.bodyUploadedMs, isNotNull);
        expect(stats.mxcConfirmedMs, isNotNull);
        expect(stats.sentBytesMax, 400 * 1024);

        tracker.unregister(txid);
      },
    );

    test(
      'AC-19 / AC-29: onBodyDone отменяет таймер «Ждёт сети», исключая гонку с waitingServer',
      () {
        fakeAsync((fa) {
          UploadStallGuard.clock = () => fa.elapsed.inMilliseconds;
          const txid = 'tx-wait-race';
          final tracker = UploadProgressTracker.instance;
          tracker.register(txid);
          final attemptId = tracker.beginAttempt(txid);
          tracker.reportPhase(txid, UploadPhase.uploading, attemptId: attemptId);

          final responseCompleter = Completer<http.StreamedResponse>();
          final client = UploadProgressHttpClient(
            _DummyInnerClient(),
            trackBodyProgress: false,
            webMediaUploader:
                (
                  req, {
                  required onProgress,
                  required onBodyDone,
                  required abortTrigger,
                  required isCanceled,
                  onRegisterAbort,
                }) {
                  onProgress(1024, 1024, true);
                  onBodyDone();
                  return responseCompleter.future;
                },
          );

          unawaited(
            UploadStallGuard.runWithContext(
              txid: txid,
              attemptId: attemptId,
              role: UploadMediaRole.main,
              body: () => client.send(_mediaPost(1024)),
            ),
          );

          fa.elapse(const Duration(seconds: 15));
          expect(
            tracker.phaseFor(txid)!.value,
            UploadPhase.waitingServer,
            reason: 'фаза должна оставаться waitingServer',
          );
          expect(
            UploadStallGuard.isStalled(txid),
            isFalse,
            reason: '«Ждёт сети» не должен включаться после onBodyDone',
          );

          responseCompleter.complete(
            http.StreamedResponse(
              Stream.value(utf8.encode('{"content_uri":"mxc://hs.example/m1"}')),
              200,
            ),
          );
          fa.flushMicrotasks();
          tracker.unregister(txid);
        });
      },
    );

    test(
      'AC-28: cancel при 0 сетевых событий мгновенно вызывает abort() без ожидания bodyIdle',
      () {
        fakeAsync((fa) {
          UploadStallGuard.clock = () => fa.elapsed.inMilliseconds;
          const txid = 'tx-zero-net-cancel';
          final tracker = UploadProgressTracker.instance;
          tracker.register(txid);
          final attemptId = tracker.beginAttempt(txid);

          var abortCalls = 0;
          final c = Completer<http.StreamedResponse>();
          final client = UploadProgressHttpClient(
            _DummyInnerClient(),
            trackBodyProgress: false,
            webMediaUploader:
                (
                  req, {
                  required onProgress,
                  required onBodyDone,
                  required abortTrigger,
                  required isCanceled,
                  onRegisterAbort,
                }) {
                  onRegisterAbort?.call(() {
                    abortCalls++;
                    if (!c.isCompleted) {
                      c.completeError(
                        MatrixException.fromJson({
                          'errcode': 'M_UNKNOWN',
                          'error': 'Upload canceled by user',
                        }),
                      );
                    }
                  });
                  return c.future;
                },
          );

          Object? err;
          UploadStallGuard.runWithContext(
            txid: txid,
            attemptId: attemptId,
            role: UploadMediaRole.main,
            body: () => client.send(_mediaPost(10 * 1024 * 1024)),
          ).then<void>((_) {}, onError: (Object e) => err = e);

          fa.elapse(const Duration(seconds: 2));
          expect(abortCalls, 0);

          // Нажимаем отмену при 0 сетевых событий!
          tracker.requestCancel(txid);
          fa.flushMicrotasks();

          expect(abortCalls, 1);
          expect(err, isA<MatrixException>());
          expect(UploadStallGuard.statsFor(txid)!.stallAbort, isFalse);
          tracker.unregister(txid);
        });
      },
    );

    test(
      'AC-31: lengthComputable=false продлевает watchdog без фейковых процентов; полная остановка рвётся по bodyIdle',
      () {
        fakeAsync((fa) {
          UploadStallGuard.clock = () => fa.elapsed.inMilliseconds;
          const txid = 'tx-uncomputable';
          final tracker = UploadProgressTracker.instance;
          final notifier = tracker.register(txid);
          final attemptId = tracker.beginAttempt(txid);

          late void Function(int, int?, bool) emitProgress;
          final c = Completer<http.StreamedResponse>();
          final client = UploadProgressHttpClient(
            _DummyInnerClient(),
            trackBodyProgress: false,
            webMediaUploader:
                (
                  req, {
                  required onProgress,
                  required onBodyDone,
                  required abortTrigger,
                  required isCanceled,
                  onRegisterAbort,
                }) {
                  emitProgress = onProgress;
                  abortTrigger.then((_) {
                    if (!c.isCompleted) {
                      c.completeError(http.RequestAbortedException(req.url));
                    }
                  });
                  return c.future;
                },
          );

          Object? err;
          UploadStallGuard.runWithContext(
            txid: txid,
            attemptId: attemptId,
            role: UploadMediaRole.main,
            body: () => client.send(_mediaPost(5 * 1024 * 1024)),
          ).then<void>((_) {}, onError: (Object e) => err = e);

          // Медленно капает с lengthComputable=false каждые 15 с — не рвётся!
          for (var i = 1; i <= 4; i++) {
            fa.elapse(const Duration(seconds: 15));
            emitProgress(i * 64 * 1024, null, false);
          }
          expect(err, isNull);
          expect(notifier.value, 0, reason: 'без total проценты не выдумываем');

          // Теперь канал встал полностью на 31 с → watchdog рвёт!
          fa.elapse(const Duration(seconds: 31));
          expect(err, isA<http.RequestAbortedException>());
          expect(UploadStallGuard.statsFor(txid)!.stallAbort, isTrue);
          tracker.unregister(txid);
        });
      },
    );

    test(
      'AC-17 / AC-30 / AC-43: битый 200 не подтверждает uploadDone; 413 без JSON — терминальный MatrixException',
      () async {
        const txBad = 'tx-bad-200';
        final badClient = UploadProgressHttpClient(
          _DummyInnerClient(),
          trackBodyProgress: false,
          webMediaUploader:
              (
                req, {
                required onProgress,
                required onBodyDone,
                required abortTrigger,
                required isCanceled,
                onRegisterAbort,
              }) async {
                onBodyDone();
                return http.StreamedResponse(
                  Stream.value(utf8.encode('<html>200 OK proxy</html>')),
                  200,
                  request: req,
                );
              },
        );
        await expectLater(
          UploadStallGuard.runWithContext(
            txid: txBad,
            role: UploadMediaRole.main,
            body: () => badClient.send(_mediaPost(1024)),
          ),
          throwsA(isA<FormatException>()),
        );
        expect(UploadStallGuard.statsFor(txBad)!.uploadDone, isFalse);

        // 413 с HTML-телом прокси и пустым телом — всегда терминальный M_TOO_LARGE.
        for (final body in ['', '<html>413 Request Entity Too Large</html>']) {
          final client413 = UploadProgressHttpClient(
            _DummyInnerClient(),
            trackBodyProgress: false,
            webMediaUploader:
                (
                  req, {
                  required onProgress,
                  required onBodyDone,
                  required abortTrigger,
                  required isCanceled,
                  onRegisterAbort,
                }) async => http.StreamedResponse(
                  Stream.value(utf8.encode(body)),
                  413,
                  request: req,
                ),
          );
          await expectLater(
            UploadStallGuard.runWithContext(
              txid: 'tx-413-${body.length}',
              role: UploadMediaRole.main,
              body: () => client413.send(_mediaPost(1024)),
            ),
            throwsA(
              isA<MatrixException>().having(
                (e) => e.errcode,
                'errcode',
                'M_TOO_LARGE',
              ),
            ),
          );
        }
      },
    );

    test(
      'AC-23 / AC-24: поздние колбэки попытки A не портят B; thumbnail больше оригинала не трогает прогресс',
      () {
        fakeAsync((fa) {
          UploadStallGuard.clock = () => fa.elapsed.inMilliseconds;
          const txid = 'tx-gen-iso';
          final tracker = UploadProgressTracker.instance;
          final notifier = tracker.register(txid);

          final attemptA = tracker.beginAttempt(txid);
          final watchA = UploadStallGuard.watch(
            txid: txid,
            size: 1000,
            attemptId: attemptA,
            role: UploadMediaRole.main,
          );
          final attemptB = tracker.beginAttempt(txid);
          final watchB = UploadStallGuard.watch(
            txid: txid,
            size: 1000,
            attemptId: attemptB,
            role: UploadMediaRole.main,
          );

          // B ждёт 11 с → переходит в waiting=true.
          fa.elapse(const Duration(seconds: 11));
          expect(UploadStallGuard.isStalled(txid), isTrue);

          // Поздние колбэки A (прогресс, фаза, error/_end) НЕ сбрасывают B!
          tracker.reportProgressFor(txid, 900, 1000, attemptId: attemptA);
          tracker.reportPhase(
            txid,
            UploadPhase.waitingServer,
            attemptId: attemptA,
          );
          watchA.onError(http.ClientException('late error A'));

          expect(notifier.value, 0);
          expect(UploadStallGuard.isStalled(txid), isTrue);
          expect(UploadStallGuard.statsFor(txid)!.errors, 0);

          // Теперь B двигает прогресс.
          tracker.reportProgressFor(txid, 400, 1000, attemptId: attemptB);
          expect(notifier.value, closeTo(0.4, 1e-9));

          // Thumbnail больше оригинала (2 МБ > 1 КБ) не перетирает прогресс и sizeBytes!
          final watchThumb = UploadStallGuard.watch(
            txid: txid,
            size: 2 * 1024 * 1024,
            attemptId: attemptB,
            role: UploadMediaRole.thumbnail,
          );
          watchThumb.onChunk(2 * 1024 * 1024);
          expect(UploadStallGuard.statsFor(txid)!.sizeBytes, 1000);
          expect(UploadStallGuard.statsFor(txid)!.sentBytesMax, 0);

          watchB.onMxcConfirmed();
          watchThumb.onMxcConfirmed();
          tracker.unregister(txid);
        });
      },
    );
  });

  group('UI: UploadPhaseLabel в waitingServer (AC-29)', () {
    testWidgets('показывает «Ожидание сервера» без процентов', (tester) async {
      const txid = 'tx-ui-wait-server';
      final tracker = UploadProgressTracker.instance;
      final notifier = tracker.register(txid);
      final attemptId = tracker.beginAttempt(txid);
      tracker.reportPhase(txid, UploadPhase.uploading, attemptId: attemptId);
      tracker.reportProgressFor(txid, 50, 100, attemptId: attemptId);
      tracker.reportPhase(
        txid,
        UploadPhase.waitingServer,
        attemptId: attemptId,
      );

      late Client client;
      await tester.runAsync(() async {
        client = await prepareTestClient(loggedIn: true);
      });
      addTearDown(() async {
        tracker.unregister(txid);
        await tester.runAsync(() => client.dispose(closeDatabase: true));
      });
      final room = Room(id: '!ui:example.invalid', client: client);
      final event = Event(
        type: EventTypes.Message,
        eventId: txid,
        senderId: client.userID!,
        originServerTs: DateTime.now(),
        room: room,
        status: EventStatus.sending,
        content: const {'msgtype': 'm.video', 'body': 'a.mp4'},
      );

      await tester.pumpWidget(
        MaterialApp(
          locale: const Locale('ru'),
          localizationsDelegates: L10n.localizationsDelegates,
          supportedLocales: L10n.supportedLocales,
          home: Scaffold(
            body: UploadProgressOverlay(notifier: notifier, event: event),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump(const Duration(milliseconds: 500));

      expect(find.text('Ожидание сервера'), findsOneWidget);
      expect(find.textContaining('%'), findsNothing);
      final indicator = tester.widget<CircularProgressIndicator>(
        find.byType(CircularProgressIndicator),
      );
      expect(indicator.value, isNull);
    });
  });

  group('Stage 2: PendingUploadDraftStore, AC-40, AC-41, AC-42, AC-46', () {
    test(
      'AC-40: мутация байтов того же Uint8List инвалидирует draft; sealOwnedMediaBytes неизменяем',
      () {
        final raw = Uint8List.fromList([1, 2, 3, 4, 5]);
        final sealed = sealOwnedMediaBytes(Uint8List.fromList([9, 8, 7]));
        expect(() => sealed[0] = 42, throwsUnsupportedError);

        final tracker = UploadProgressTracker.instance;
        const txid = 'tx-mut-40';
        final attemptId = tracker.beginAttempt(txid);

        final file1 = MatrixVideoFile(
          bytes: raw,
          name: 'clip.mp4',
          mimeType: 'video/mp4',
        );
        final thumbRaw = Uint8List.fromList([10, 20, 30]);
        final thumb1 = MatrixImageFile(
          bytes: thumbRaw,
          name: 'clip.jpg',
          mimeType: 'image/jpeg',
        );

        final draft1 = PendingUploadDraftStore.instance.acquireOrCreate(
          clientName: 'c1',
          roomId: '!r1',
          txid: txid,
          file: file1,
          encrypted: false,
          thumbnail: thumb1,
        );
        expect(
          PendingUploadDraftStore.instance.recordMainMxc(
            draft1,
            mxcUri: Uri.parse('mxc://hs.example/orig1'),
            attemptId: attemptId,
            expectedToken: draft1.instanceToken,
          ),
          isTrue,
        );
        expect(
          PendingUploadDraftStore.instance.recordThumbnailMxc(
            draft1,
            mxcUri: Uri.parse('mxc://hs.example/thumb1'),
            attemptId: attemptId,
            expectedToken: draft1.instanceToken,
          ),
          isTrue,
        );

        // Мутируем 1 байт превью в том же буфере → mainMxc сохранён, thumbnailMxc сброшен!
        thumbRaw[1] = 99;
        final draftAfterThumbMut = PendingUploadDraftStore.instance
            .acquireOrCreate(
              clientName: 'c1',
              roomId: '!r1',
              txid: txid,
              file: file1,
              encrypted: false,
              thumbnail: thumb1,
            );
        expect(
          draftAfterThumbMut.mainMxc?.toString(),
          'mxc://hs.example/orig1',
        );
        expect(draftAfterThumbMut.thumbnailMxc, isNull);

        // Мутируем 1 байт основного файла в том же буфере → весь draft инвалидирован!
        raw[2] = 77;
        final draftAfterMainMut = PendingUploadDraftStore.instance
            .acquireOrCreate(
              clientName: 'c1',
              roomId: '!r1',
              txid: txid,
              file: file1,
              encrypted: false,
              thumbnail: thumb1,
            );
        expect(draftAfterMainMut.mainMxc, isNull);
        expect(identical(draftAfterMainMut, draft1), isFalse);
      },
    );

    test(
      'AC-41 / AC-42: устаревшая попытка и поздний callback после отмены не меняют/не восстанавливают draft',
      () {
        final tracker = UploadProgressTracker.instance;
        const txid = 'tx-draft-iso';
        final attemptA = tracker.beginAttempt(txid);
        final file = MatrixVideoFile(
          bytes: sealOwnedMediaBytes(Uint8List.fromList([1, 2, 3])),
          name: 'v.mp4',
          mimeType: 'video/mp4',
        );

        final draft = PendingUploadDraftStore.instance.acquireOrCreate(
          clientName: 'c1',
          roomId: '!r1',
          txid: txid,
          file: file,
          encrypted: false,
        );
        final token = draft.instanceToken;

        // Стартовала попытка B — поздняя запись от A отклоняется!
        final attemptB = tracker.beginAttempt(txid);
        expect(
          PendingUploadDraftStore.instance.recordMainMxc(
            draft,
            mxcUri: Uri.parse('mxc://hs.example/fromA'),
            attemptId: attemptA,
            expectedToken: token,
          ),
          isFalse,
        );
        expect(draft.mainMxc, isNull);

        // Отмена атомарно отсоединяет draft; поздняя запись от B его не восстанавливает!
        tracker.requestCancel(txid);
        expect(
          PendingUploadDraftStore.instance.peek('c1', '!r1', txid),
          isNull,
        );
        expect(
          PendingUploadDraftStore.instance.recordMainMxc(
            draft,
            mxcUri: Uri.parse('mxc://hs.example/fromB'),
            attemptId: attemptB,
            expectedToken: token,
          ),
          isFalse,
        );
        expect(
          PendingUploadDraftStore.instance.peek('c1', '!r1', txid),
          isNull,
        );
      },
    );

    test(
      'AC-46 / AC-32: бюджет POST (5 main / 3 thumbnail) и ограничение раундов при здоровом sync',
      () async {
        for (var i = 0; i < UploadPostBudget.maxMainPosts; i++) {
          expect(
            UploadPostBudget.tryReserve('c', '!r', 'tx1', UploadMediaRole.main),
            isTrue,
          );
        }
        expect(
          UploadPostBudget.tryReserve('c', '!r', 'tx1', UploadMediaRole.main),
          isFalse,
        );

        for (var i = 0; i < UploadPostBudget.maxThumbnailPosts; i++) {
          expect(
            UploadPostBudget.tryReserve(
              'c',
              '!r',
              'tx1',
              UploadMediaRole.thumbnail,
            ),
            isTrue,
          );
        }
        expect(
          UploadPostBudget.tryReserve(
            'c',
            '!r',
            'tx1',
            UploadMediaRole.thumbnail,
          ),
          isFalse,
        );

        // AlbumSendSeries при здоровом /sync делает максимум 1 дополнительный раунд.
        var uploadCalls = 0;
        var waitCalls = 0;
        final series = AlbumSendSeries<int>(
          count: 1,
          prepare: (_) async => 1024,
          upload: (_, _, _) async {
            uploadCalls++;
            throw http.ClientException('mmr timeout');
          },
          sizeOf: (s) => s,
          isCancelled: (_) => false,
          isSyncHealthy: () => true,
          waitForReconnect: () async {
            waitCalls++;
            return true;
          },
          retryDelays: const [Duration.zero],
          delay: (_) async {},
        );
        final res = await series.run();
        expect(res.notSent, 1);
        expect(waitCalls, 1, reason: 'при здоровом sync не более 1 доп. раунда');
        expect(uploadCalls, 4, reason: '2 попытки первично + 2 в 1 доп. раунде');
      },
    );

    test(
      'паритет StagedMediaSender.buildMessageContent для plain, E2EE, thumbnail и extraContent',
      () async {
        final file = MatrixVideoFile(
          bytes: Uint8List.fromList([1, 2, 3, 4]),
          name: 'demo.mp4',
          mimeType: 'video/mp4',
          width: 1280,
          height: 720,
          duration: 5000,
        );
        final thumb = MatrixImageFile(
          bytes: Uint8List.fromList([9, 8, 7]),
          name: 'demo.jpg',
          mimeType: 'image/jpeg',
          width: 320,
          height: 180,
        );
        final plain = StagedMediaSender.buildMessageContent(
          file: file,
          mainMxc: Uri.parse('mxc://hs.example/vid1'),
          thumbnail: thumb,
          thumbnailMxc: Uri.parse('mxc://hs.example/th1'),
          extraContent: const {'liza.album_id': 'alb1'},
        );
        expect(plain['msgtype'], 'm.video');
        expect(plain['url'], 'mxc://hs.example/vid1');
        expect(plain['liza.album_id'], 'alb1');
        expect((plain['info'] as Map)['thumbnail_url'], 'mxc://hs.example/th1');

        final encFile = EncryptedFile(
          data: Uint8List.fromList([9, 8, 7, 6]),
          k: 'test-key-main',
          iv: 'test-iv-main',
          sha256: 'test-sha-main',
        );
        final encThumb = EncryptedFile(
          data: Uint8List.fromList([5, 4, 3]),
          k: 'test-key-thumb',
          iv: 'test-iv-thumb',
          sha256: 'test-sha-thumb',
        );
        final e2ee = StagedMediaSender.buildMessageContent(
          file: file,
          mainMxc: Uri.parse('mxc://hs.example/enc1'),
          encryptedFile: encFile,
          thumbnail: thumb,
          thumbnailMxc: Uri.parse('mxc://hs.example/encth1'),
          encryptedThumbnail: encThumb,
        );
        expect(e2ee.containsKey('url'), isFalse);
        expect((e2ee['file'] as Map)['url'], 'mxc://hs.example/enc1');
        expect((e2ee['file'] as Map)['iv'], encFile.iv);
        expect(
          ((e2ee['info'] as Map)['thumbnail_file'] as Map)['url'],
          'mxc://hs.example/encth1',
        );
      },
    );
  });

  group('Stage 2: CanceledPutReconciler и LizaClient.handleSync (AC-37, AC-38, AC-45)', () {
    test(
      'AC-45: двусторонняя сверка PUT при обоих порядках /sync vs Cancel, дедупликация и отказ redact',
      () async {
        CanceledPutReconciler.instance.retryDelays = const [
          Duration.zero,
          Duration.zero,
        ];
        final client = await prepareTestClient(loggedIn: true);
        final room = _RedactingRoom(client: client, id: '!rec:example.invalid');

        // Порядок A: реальное событие пришло по /sync ДО отмены, затем Cancel!
        const txA = 'tx-sync-before-cancel';
        CanceledPutReconciler.instance.onServerSyncEvent(
          client: client,
          roomId: room.id,
          txid: txA,
          eventId: '\$evA',
        );
        PendingMediaLedger.instance.markCanceled(txA);
        CanceledPutReconciler.instance.registerCancelScope(room, txA);
        final outcomeA = await CanceledPutReconciler.instance.onCanceled(
          room,
          txA,
        );
        expect(outcomeA, CancelReconcileOutcome.redacted);
        expect(room.redactCalls, ['\$evA']);

        // Порядок B: PUT ушёл, пользователь отменил (ответ потерян), затем
        // одновременно пришли реальный `/sync` и поздний ответ `PUT` → ровно 1 redact!
        const txB = 'tx-cancel-before-sync';
        client.rooms.add(room);
        CanceledPutReconciler.instance.markPutDispatched(txB);
        PendingMediaLedger.instance.markCanceled(txB);
        CanceledPutReconciler.instance.registerCancelScope(room, txB);
        final pendingB = await CanceledPutReconciler.instance.onCanceled(
          room,
          txB,
        );
        expect(pendingB, CancelReconcileOutcome.pending);
        expect(
          CanceledPutReconciler.instance.isPendingReconcile(txB, room: room),
          isTrue,
        );

        // Одновременный приход реального `/sync` и позднего ответа `PUT`:
        CanceledPutReconciler.instance.onServerSyncEvent(
          client: client,
          roomId: room.id,
          txid: txB,
          eventId: '\$evB',
        );
        final latePutOutcome = await CanceledPutReconciler.instance
            .compensateCanceledEvent(room, txB, '\$evB');
        await Future<void>.delayed(Duration.zero);
        expect(latePutOutcome, CancelReconcileOutcome.redacted);
        expect(
          room.redactCalls.where((id) => id == '\$evB').length,
          1,
          reason: 'реальные входы /sync и поздний PUT дедуплицируются в 1 redact',
        );

        // И обратный порядок (поздний PUT пришёл первым, затем /sync) → тоже 1 redact!
        const txB2 = 'tx-put-then-sync';
        CanceledPutReconciler.instance.markPutDispatched(txB2);
        PendingMediaLedger.instance.markCanceled(txB2);
        CanceledPutReconciler.instance.registerCancelScope(room, txB2);
        expect(
          await CanceledPutReconciler.instance.onCanceled(room, txB2),
          CancelReconcileOutcome.pending,
        );
        expect(
          await CanceledPutReconciler.instance.compensateCanceledEvent(
            room,
            txB2,
            '\$evB2',
          ),
          CancelReconcileOutcome.redacted,
        );
        CanceledPutReconciler.instance.onServerSyncEvent(
          client: client,
          roomId: room.id,
          txid: txB2,
          eventId: '\$evB2',
        );
        await Future<void>.delayed(Duration.zero);
        expect(
          room.redactCalls.where((id) => id == '\$evB2').length,
          1,
          reason: 'обратный порядок PUT → /sync тоже даёт ровно 1 redact',
        );

        // Сбой redact после всех попыток → явная диагностика failed!
        // Повторный вход (поздний PUT → повторный /sync и обратно /sync →
        // поздний PUT) НЕ запускает второй цикл ретраев — суммарно ровно 3 вызова!
        const txFail = 'tx-redact-fail';
        UploadStallGuard.statsOrCreate(txFail);
        CanceledPutReconciler.instance.registerCancelScope(room, txFail);
        room.failRedacts = 10;
        final failOutcome = await CanceledPutReconciler.instance
            .compensateCanceledEvent(room, txFail, '\$evFail');
        expect(failOutcome, CancelReconcileOutcome.failed);
        expect(room.redactCalls.where((id) => id == '\$evFail').length, 3);
        expect(
          UploadStallGuard.statsFor(txFail)!.cancelReconcileOutcome,
          'failed',
        );
        // Порядок 1: PUT упал (3 попытки) → затем пришёл /sync с тем же eventId → всё ещё 3!
        CanceledPutReconciler.instance.onServerSyncEvent(
          client: client,
          roomId: room.id,
          txid: txFail,
          eventId: '\$evFail',
        );
        await Future<void>.delayed(Duration.zero);
        expect(room.redactCalls.where((id) => id == '\$evFail').length, 3);
        expect(
          await CanceledPutReconciler.instance.compensateCanceledEvent(
            room,
            txFail,
            '\$evFail',
          ),
          CancelReconcileOutcome.failed,
        );
        expect(room.redactCalls.where((id) => id == '\$evFail').length, 3);

        // Порядок 2: /sync упал (3 попытки) → затем пришёл поздний PUT → всё ещё 3!
        const txFailSyncFirst = 'tx-redact-fail-sync-first';
        CanceledPutReconciler.instance.registerCancelScope(
          room,
          txFailSyncFirst,
        );
        room.failRedacts = 10;
        CanceledPutReconciler.instance.onServerSyncEvent(
          client: client,
          roomId: room.id,
          txid: txFailSyncFirst,
          eventId: '\$evFailSyncFirst',
        );
        await Future<void>.delayed(Duration.zero);
        expect(
          CanceledPutReconciler.instance.outcomeFor(
            txFailSyncFirst,
            room: room,
          ),
          CancelReconcileOutcome.failed,
        );
        expect(
          room.redactCalls.where((id) => id == '\$evFailSyncFirst').length,
          3,
        );
        expect(
          await CanceledPutReconciler.instance.compensateCanceledEvent(
            room,
            txFailSyncFirst,
            '\$evFailSyncFirst',
          ),
          CancelReconcileOutcome.failed,
        );
        expect(
          room.redactCalls.where((id) => id == '\$evFailSyncFirst').length,
          3,
        );
        room.failRedacts = 0;

        // Истечение TTL неподтверждённого PUT → expiredUnconfirmed.
        const txExp = 'tx-expired';
        CanceledPutReconciler.instance.markPutDispatched(txExp);
        CanceledPutReconciler.instance.registerCancelScope(room, txExp);
        await CanceledPutReconciler.instance.onCanceled(
          room,
          txExp,
          now: DateTime(2026, 1, 1),
        );
        CanceledPutReconciler.instance.pruneExpired(now: DateTime(2026, 1, 3));
        expect(
          CanceledPutReconciler.instance.outcomeFor(txExp),
          CancelReconcileOutcome.expiredUnconfirmed,
        );

        // P1-2: гонка /sync во время ожидания БД в onCanceled — конечный
        // статус redacted НЕ откатывается обратно в pending!
        const txRace = 'tx-cancel-db-race';
        CanceledPutReconciler.instance.markPutDispatched(txRace);
        PendingMediaLedger.instance.markCanceled(txRace);
        CanceledPutReconciler.instance.registerCancelScope(room, txRace);
        final dbEntered = Completer<void>();
        final allowDbContinue = Completer<void>();
        CanceledPutReconciler.instance.beforeLocalDbLookupHookForTest =
            (id) async {
              if (id == txRace) {
                dbEntered.complete();
                await allowDbContinue.future;
              }
            };
        final cancelFuture = CanceledPutReconciler.instance.onCanceled(
          room,
          txRace,
        );
        await dbEntered.future;
        // Пока onCanceled ждёт БД, /sync уже принёс событие и компенсировал его!
        expect(
          await CanceledPutReconciler.instance.compensateCanceledEvent(
            room,
            txRace,
            '\$evRace',
          ),
          CancelReconcileOutcome.redacted,
        );
        allowDbContinue.complete();
        expect(await cancelFuture, CancelReconcileOutcome.redacted);
        expect(
          CanceledPutReconciler.instance.outcomeFor(txRace),
          CancelReconcileOutcome.redacted,
        );
        expect(
          CanceledPutReconciler.instance.isPendingReconcile(txRace),
          isFalse,
        );

        // P1-2: чужая комната или чужой аккаунт с таким же txid:
        // 1) не вызывают redactEvent при прямом compensateCanceledEvent и /sync;
        // 2) не стирают pending/outcome исходной комнаты;
        // 3) не перехватывают txid даже в окне ожидания БД внутри onCanceled!
        final otherRoom = _RedactingRoom(
          client: client,
          id: '!completely-different-room:example.invalid',
        );
        client.rooms.addAll([room, otherRoom]);

        // 1+2) В состоянии pendingReconcile:
        const txOtherRoom = 'tx-other-room';
        CanceledPutReconciler.instance.markPutDispatched(txOtherRoom);
        PendingMediaLedger.instance.markCanceled(txOtherRoom);
        CanceledPutReconciler.instance.registerCancelScope(room, txOtherRoom);
        await CanceledPutReconciler.instance.onCanceled(room, txOtherRoom);
        expect(
          CanceledPutReconciler.instance.isPendingReconcile(txOtherRoom),
          isTrue,
        );
        final redactsBefore = room.redactCalls.length;
        CanceledPutReconciler.instance.onServerSyncEvent(
          client: client,
          roomId: otherRoom.id,
          txid: txOtherRoom,
          eventId: '\$evWrongRoomSync',
        );
        expect(
          await CanceledPutReconciler.instance.compensateCanceledEvent(
            otherRoom,
            txOtherRoom,
            '\$evWrongRoomDirect',
          ),
          CancelReconcileOutcome.ignoredForeignScope,
        );
        expect(
          otherRoom.redactCalls,
          isEmpty,
          reason: 'чужая комната никогда не должна вызывать redactEvent',
        );
        expect(
          CanceledPutReconciler.instance.isPendingReconcile(txOtherRoom),
          isTrue,
          reason: 'чужая комната не должна стирать pending исходной комнаты',
        );
        expect(
          CanceledPutReconciler.instance.outcomeFor(txOtherRoom),
          CancelReconcileOutcome.pending,
        );
        expect(room.redactCalls.length, redactsBefore);

        // Чужой аккаунт (другой clientName) с тем же roomId и txid:
        final otherClient = await prepareTestClient(
          loggedIn: true,
          clientName: 'foreign-account-client',
        );
        final sameRoomOtherClient = _RedactingRoom(
          client: otherClient,
          id: room.id,
        );
        otherClient.rooms.add(sameRoomOtherClient);
        CanceledPutReconciler.instance.onServerSyncEvent(
          client: otherClient,
          roomId: room.id,
          txid: txOtherRoom,
          eventId: '\$evWrongClientSync',
        );
        expect(
          await CanceledPutReconciler.instance.compensateCanceledEvent(
            sameRoomOtherClient,
            txOtherRoom,
            '\$evWrongClientDirect',
          ),
          CancelReconcileOutcome.ignoredForeignScope,
        );
        expect(sameRoomOtherClient.redactCalls, isEmpty);
        expect(
          CanceledPutReconciler.instance.outcomeFor(txOtherRoom),
          CancelReconcileOutcome.pending,
        );

        // А исходная комната по-прежнему успешно компенсирует своё событие!
        expect(
          await CanceledPutReconciler.instance.compensateCanceledEvent(
            room,
            txOtherRoom,
            '\$evOriginalRoom',
          ),
          CancelReconcileOutcome.redacted,
        );
        expect(room.redactCalls, contains('\$evOriginalRoom'));
        expect(otherRoom.redactCalls, isEmpty);

        // 3) Гонка в окне ожидания БД (до появления _pendingReconcile):
        const txDbWindow = 'tx-other-room-db-window';
        CanceledPutReconciler.instance.markPutDispatched(txDbWindow);
        PendingMediaLedger.instance.markCanceled(txDbWindow);
        CanceledPutReconciler.instance.registerCancelScope(room, txDbWindow);
        final foreignDbEntered = Completer<void>();
        final foreignDbRelease = Completer<void>();
        CanceledPutReconciler.instance.beforeLocalDbLookupHookForTest = (id) async {
          if (id == txDbWindow) {
            foreignDbEntered.complete();
            await foreignDbRelease.future;
          }
        };
        final cancelDbFuture = CanceledPutReconciler.instance.onCanceled(
          room,
          txDbWindow,
        );
        await foreignDbEntered.future;
        // Пока onCanceled ждёт БД, /sync и прямой вызов из чужой комнаты
        // обязаны быть отклонены благодаря синхронному registerCancelScope!
        CanceledPutReconciler.instance.onServerSyncEvent(
          client: client,
          roomId: otherRoom.id,
          txid: txDbWindow,
          eventId: '\$evForeignDuringDb',
        );
        expect(
          await CanceledPutReconciler.instance.compensateCanceledEvent(
            otherRoom,
            txDbWindow,
            '\$evForeignDuringDbDirect',
          ),
          CancelReconcileOutcome.ignoredForeignScope,
        );
        expect(otherRoom.redactCalls, isEmpty);
        // Исходная комната получает свой /sync в том же окне БД → успешно redact!
        CanceledPutReconciler.instance.onServerSyncEvent(
          client: client,
          roomId: room.id,
          txid: txDbWindow,
          eventId: '\$evRealDuringDb',
        );
        foreignDbRelease.complete();
        expect(await cancelDbFuture, CancelReconcileOutcome.redacted);
        expect(room.redactCalls, contains('\$evRealDuringDb'));
        expect(otherRoom.redactCalls, isEmpty);
        CanceledPutReconciler.instance.beforeLocalDbLookupHookForTest = null;

        // 4) Fail-closed при утрате записей принадлежности (вытеснение LRU или
        // перезапуск с сохранившимся tombstone отмены по txid): ни /sync, ни
        // прямой compensateCanceledEvent, ни onCanceled, ни revokeIfCancelledAfterSend
        // не имеют права вызывать redactEvent!
        const txEvicted = 'tx-scope-evicted';
        PendingMediaLedger.instance.markCanceled(txEvicted);
        CanceledPutReconciler.instance.onServerSyncEvent(
          client: client,
          roomId: otherRoom.id,
          txid: txEvicted,
          eventId: '\$evEvictedSync',
        );
        expect(
          await CanceledPutReconciler.instance.compensateCanceledEvent(
            otherRoom,
            txEvicted,
            '\$evEvictedDirect',
          ),
          CancelReconcileOutcome.ignoredForeignScope,
        );
        expect(
          await CanceledPutReconciler.instance.onCanceled(
            otherRoom,
            txEvicted,
          ),
          CancelReconcileOutcome.ignoredForeignScope,
        );
        expect(
          revokeIfCancelledAfterSend(otherRoom, txEvicted, '\$evEvictedRevoke'),
          isFalse,
        );
        expect(
          otherRoom.redactCalls,
          isEmpty,
          reason:
              'без подтверждённой принадлежности (clientName, roomId) один txid '
              'недостаточен для redactEvent (fail-closed)',
        );
        expect(
          CanceledPutReconciler.instance.outcomeFor(txEvicted),
          isNull,
        );

        // 5) Активная отмена в памяти трекера без room/scope (чужая комната и
        // чужой аккаунт): revokeIfCancelledAfterSend НЕ фабрикует scope и даёт 0 redact!
        const txActiveNoScope = 'tx-active-cancel-no-scope';
        UploadProgressTracker.instance.register(txActiveNoScope);
        UploadProgressTracker.instance.requestCancel(txActiveNoScope);
        expect(
          revokeIfCancelledAfterSend(
            otherRoom,
            txActiveNoScope,
            '\$evActiveForeignRoom',
          ),
          isFalse,
        );
        expect(
          revokeIfCancelledAfterSend(
            sameRoomOtherClient,
            txActiveNoScope,
            '\$evActiveForeignClient',
          ),
          isFalse,
        );
        expect(otherRoom.redactCalls, isEmpty);
        expect(sameRoomOtherClient.redactCalls, isEmpty);
        UploadProgressTracker.instance.unregister(txActiveNoScope);

        // 6) Единственный владелец остался только в `_pendingReconcile` (после
        // LRU-вытеснения `_canceledKeys`): `/sync` успешно компенсирует своё событие!
        const txPendingOnly = 'tx-pending-only-owner';
        CanceledPutReconciler.instance.markPutDispatched(txPendingOnly);
        PendingMediaLedger.instance.markCanceled(txPendingOnly);
        CanceledPutReconciler.instance.registerCancelScope(room, txPendingOnly);
        expect(
          await CanceledPutReconciler.instance.onCanceled(room, txPendingOnly),
          CancelReconcileOutcome.pending,
        );
        CanceledPutReconciler.instance.clearAuxiliaryScopesForTest(
          txPendingOnly,
          room: room,
        );
        CanceledPutReconciler.instance.onServerSyncEvent(
          client: client,
          roomId: room.id,
          txid: txPendingOnly,
          eventId: '\$evPendingOnly',
        );
        await Future<void>.delayed(Duration.zero);
        expect(room.redactCalls, contains('\$evPendingOnly'));
        expect(
          CanceledPutReconciler.instance.outcomeFor(txPendingOnly, room: room),
          CancelReconcileOutcome.redacted,
        );
        expect(
          CanceledPutReconciler.instance.isPendingReconcile(
            txPendingOnly,
            room: room,
          ),
          isFalse,
        );

        // 7) Обратная коллизия: аккаунт A отправляет `txCrossAcc`, а аккаунт B
        // отменяет СВОЮ отправку с тем же `txCrossAcc` (через requestCancel +
        // markCanceled) → `/sync` и revoke для A НЕ удаляют событие A (0 redact)!
        const txCrossAcc = 'tx-cross-account-collision';
        final roomARedactsBefore = room.redactCalls.length;
        UploadProgressTracker.instance.register(txCrossAcc);
        PendingMediaLedger.instance.markCanceled(txCrossAcc);
        UploadProgressTracker.instance.requestCancel(
          txCrossAcc,
          room: sameRoomOtherClient,
        );
        // `/sync` приходит в аккаунт A (он НЕ отменял!):
        CanceledPutReconciler.instance.onServerSyncEvent(
          client: client,
          roomId: room.id,
          txid: txCrossAcc,
          eventId: '\$evAccountAShouldSurvive',
        );
        await Future<void>.delayed(Duration.zero);
        expect(
          revokeIfCancelledAfterSend(
            room,
            txCrossAcc,
            '\$evAccountAShouldSurvive',
          ),
          isFalse,
        );
        expect(
          await CanceledPutReconciler.instance.compensateCanceledEvent(
            room,
            txCrossAcc,
            '\$evAccountAShouldSurvive',
          ),
          CancelReconcileOutcome.ignoredForeignScope,
        );
        expect(
          room.redactCalls.length,
          roomARedactsBefore,
          reason: 'отмена в аккаунте B никогда не удаляет событие аккаунта A',
        );
        // При этом сам аккаунт B свою отменённую отправку успешно компенсирует:
        CanceledPutReconciler.instance.onServerSyncEvent(
          client: otherClient,
          roomId: sameRoomOtherClient.id,
          txid: txCrossAcc,
          eventId: '\$evAccountBShouldRedact',
        );
        await Future<void>.delayed(Duration.zero);
        expect(
          sameRoomOtherClient.redactCalls,
          contains('\$evAccountBShouldRedact'),
        );
        UploadProgressTracker.instance.unregister(txCrossAcc);

        // 8) Аналогичная обратная коллизия между двумя комнатами одного аккаунта:
        // комната `room` отправляет `txCrossRoom`, комната `otherRoom` отменяет
        // `txCrossRoom` → событие `room` не трогается, `otherRoom` компенсируется!
        const txCrossRoom = 'tx-cross-room-collision';
        final roomRedactsBeforeCross = room.redactCalls.length;
        UploadProgressTracker.instance.register(txCrossRoom);
        PendingMediaLedger.instance.markCanceled(txCrossRoom);
        UploadProgressTracker.instance.requestCancel(
          txCrossRoom,
          room: otherRoom,
        );
        CanceledPutReconciler.instance.onServerSyncEvent(
          client: client,
          roomId: room.id,
          txid: txCrossRoom,
          eventId: '\$evRoom1ShouldSurvive',
        );
        await Future<void>.delayed(Duration.zero);
        expect(
          revokeIfCancelledAfterSend(
            room,
            txCrossRoom,
            '\$evRoom1ShouldSurvive',
          ),
          isFalse,
        );
        expect(room.redactCalls.length, roomRedactsBeforeCross);
        CanceledPutReconciler.instance.onServerSyncEvent(
          client: client,
          roomId: otherRoom.id,
          txid: txCrossRoom,
          eventId: '\$evRoom2ShouldRedact',
        );
        await Future<void>.delayed(Duration.zero);
        expect(otherRoom.redactCalls, contains('\$evRoom2ShouldRedact'));
        UploadProgressTracker.instance.unregister(txCrossRoom);

        await otherClient.dispose(closeDatabase: true);
        await client.dispose(closeDatabase: true);
      },
    );

    test(
      'AC-37 / AC-38: LizaClient.handleSync отфильтровывает fake sync EventStatus.error для отменённого txid',
      () async {
        final client = await prepareTestClient(loggedIn: true);
        const roomId = '!fake:example.invalid';
        const txid = 'tx-no-resurrect';
        PendingMediaLedger.instance.markCanceled(txid);

        final fakeErrorSync = SyncUpdate(
          nextBatch: '',
          rooms: RoomsUpdate(
            join: {
              roomId: JoinedRoomUpdate(
                timeline: TimelineUpdate(
                  events: [
                    MatrixEvent(
                      content: const {'msgtype': 'm.video', 'body': 'a.mp4'},
                      type: EventTypes.Message,
                      eventId: txid,
                      senderId: client.userID!,
                      originServerTs: DateTime.now(),
                      unsigned: {
                        messageSendingStatusKey: EventStatus.error.intValue,
                        'transaction_id': txid,
                      },
                    ),
                  ],
                ),
              ),
            },
          ),
        );

        await client.handleSync(fakeErrorSync);
        final room = client.getRoomById(roomId);
        final stored = room == null
            ? null
            : await client.database.getEventById(txid, room);
        expect(
          stored,
          isNull,
          reason: 'отменённый placeholder не должен воскресать как error',
        );
        await client.dispose(closeDatabase: true);
      },
    );
  });

  group('Stage 2: AC-47 — атомарная сериализация и поколение в PendingOutboxStore', () {
    test(
      'отложенный delete(попытка A) не уничтожает байты, сохранённые попыткой B',
      () async {
        final dir = await Directory.systemTemp.createTemp('liza-ac47-');
        final store = PendingOutboxStore.instance;
        store.resetForTest();
        store.directoryOverride = () async => dir;

        try {
          const txid = 'tx-ac47';
          final bytesA = Uint8List.fromList([1, 1, 1, 1]);
          final bytesB = Uint8List.fromList([2, 2, 2, 2, 2]);

          // Попытка A сохраняет данные (generation=1).
          expect(
            await store.saveWithStatus(txid, bytesA, generation: 1),
            PendingOutboxSaveStatus.saved,
          );

          // Детерминированно задерживаем delete(A) до завершения save(B)!
          final deleteReachedHook = Completer<void>();
          final allowDeleteToProceed = Completer<void>();
          store.beforeDeleteHookForTest = (id, gen) async {
            if (id == txid && gen == 1) {
              deleteReachedHook.complete();
              await allowDeleteToProceed.future;
            }
          };

          final deleteFutureA = store.delete(txid, expectedGeneration: 1);
          await deleteReachedHook.future;

          // Пока delete(A) задержан, стартует и сохраняется попытка B (generation=2)!
          expect(
            await store.saveWithStatus(txid, bytesB, generation: 2),
            PendingOutboxSaveStatus.saved,
          );

          // Отпускаем задержанный delete(A) и ждём его завершения.
          allowDeleteToProceed.complete();
          await deleteFutureA;

          // Данные попытки B обязаны остаться на диске в целости!
          final readBack = await store.read(txid);
          expect(readBack.status, PendingOutboxReadStatus.found);
          expect(readBack.bytes, bytesB);
        } finally {
          store.resetForTest();
          await dir.delete(recursive: true);
        }
      },
    );
  });

  group('Инвариант кода: нет синтетического 95% _UploadProgressReporter', () {
    test('send_file_dialog.dart не содержит _UploadProgressReporter и _maxRatio = 0.95', () {
      final source = File(
        'lib/pages/chat/send_file_dialog.dart',
      ).readAsStringSync();
      expect(source.contains('_UploadProgressReporter'), isFalse);
      expect(source.contains('_maxRatio = 0.95'), isFalse);
    });
  });
}

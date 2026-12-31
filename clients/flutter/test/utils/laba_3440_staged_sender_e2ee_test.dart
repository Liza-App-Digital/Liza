// Сквозные интеграционные тесты `StagedMediaSender` (AC-25, AC-26, AC-37, AC-38, AC-43):
// - переиспользование подтверждённого MXC основного файла при падении превью (AC-25);
// - E2EE: переиспользование ключей и MXC при падении PUT /send, освобождение
//   pendingEncryptedFileBytes после mainMxc и фактическая расшифровка байтов (AC-26);
// - таймаут getConfig() без кеша не блокирует отправку крупного файла (AC-43);
// - отмена перед PUT блокирует физический PUT через UploadProgressHttpClient (AC-37/AC-38).

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:matrix/matrix.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:liza/utils/liza_client.dart';
import 'package:liza/utils/pending_media_ledger.dart';
import 'package:liza/utils/staged_media_sender.dart';
import 'package:liza/utils/upload_progress_http_client.dart';
import 'package:liza/utils/upload_progress_tracker.dart';
import 'package:liza/utils/upload_stall_guard.dart';

class _MockMatrixServerClient extends http.BaseClient {
  _MockMatrixServerClient({
    required this.onUpload,
    required this.onSendEvent,
    this.onGetConfig,
  });

  final Future<http.StreamedResponse> Function(
    http.BaseRequest req,
    Uint8List body,
    int callIndex,
  )
  onUpload;
  final Future<http.StreamedResponse> Function(
    http.BaseRequest req,
    Map<String, dynamic> body,
    int callIndex,
  )
  onSendEvent;
  final Future<http.StreamedResponse> Function(http.BaseRequest req)?
  onGetConfig;

  int uploadCalls = 0;
  int sendEventCalls = 0;
  final List<Uint8List> uploadedBodies = [];
  final List<Map<String, dynamic>> sentContents = [];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final path = request.url.path;
    if (request.method == 'GET' && path.endsWith('/versions')) {
      return _json(request, 200, {
        'versions': ['v1.11'],
      });
    }
    if (request.method == 'GET' && path.endsWith('/config')) {
      if (onGetConfig != null) return onGetConfig!(request);
      return _json(request, 200, {'m.upload.size': 200 * 1024 * 1024});
    }
    if (request.method == 'POST' &&
        path.contains('/_matrix/media/') &&
        path.contains('/upload')) {
      final bytes = await request.finalize().toBytes();
      uploadCalls++;
      uploadedBodies.add(bytes);
      return onUpload(request, bytes, uploadCalls);
    }
    if (request.method == 'PUT' && path.contains('/send/')) {
      final bytes = await request.finalize().toBytes();
      final decoded = jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
      sendEventCalls++;
      sentContents.add(decoded);
      return onSendEvent(request, decoded, sendEventCalls);
    }
    if (request.method == 'POST' && path.contains('/filter')) {
      return _json(request, 200, {'filter_id': 'f1'});
    }
    if (request.method == 'GET' && path.endsWith('/sync')) {
      return _json(request, 200, {'next_batch': 'b1'});
    }
    return _json(request, 200, {});
  }

  static http.StreamedResponse _json(
    http.BaseRequest req,
    int status,
    Map<String, dynamic> body,
  ) {
    final bytes = utf8.encode(jsonEncode(body));
    return http.StreamedResponse(
      Stream.value(bytes),
      status,
      contentLength: bytes.length,
      headers: const {'content-type': 'application/json'},
      request: req,
    );
  }
}

Future<(LizaClient, Room)> _createClientWithRoom(
  http.Client httpClient, {
  required bool encrypted,
}) async {
  sqfliteFfiInit();
  final db = await MatrixSdkDatabase.init(
    'staged-test',
    database: await databaseFactoryFfi.openDatabase(
      ':memory:',
      options: OpenDatabaseOptions(singleInstance: false),
    ),
    sqfliteFactory: databaseFactoryFfi,
  );
  final client = LizaClient(
    'staged-test-${DateTime.now().microsecondsSinceEpoch}',
    database: db,
    httpClient: UploadProgressHttpClient(httpClient),
    logLevel: Level.error,
  );
  await client.init(
    newToken: 'tok',
    newUserID: '@tester:hs.example',
    newHomeserver: Uri.parse('https://hs.example'),
    newDeviceName: 'Liza Test',
    newDeviceID: 'DEV1',
    newOlmAccount: '',
    waitForFirstSync: false,
    waitUntilLoadCompletedLoaded: false,
  );
  const roomId = '!room1:hs.example';
  await client.handleSync(
    SyncUpdate(
      nextBatch: 's1',
      rooms: RoomsUpdate(
        join: {
          roomId: JoinedRoomUpdate(
            state: [
              if (encrypted)
                MatrixEvent(
                  type: EventTypes.Encryption,
                  stateKey: '',
                  eventId: '\$enc_state',
                  originServerTs: DateTime.now(),
                  senderId: '@tester:hs.example',
                  content: const {'algorithm': 'm.megolm.v1.aes-sha2'},
                ),
            ],
          ),
        },
      ),
    ),
  );
  final room = client.getRoomById(roomId)!;
  return (client, room);
}

void main() {
  setUp(() {
    UploadStallGuard.resetForTest();
    PendingMediaLedger.instance.resetForTest();
    PendingUploadDraftStore.instance.resetForTest();
    UploadPostBudget.resetForTest();
    CanceledPutReconciler.instance.resetForTest();
  });

  tearDown(() {
    UploadStallGuard.resetForTest();
    PendingMediaLedger.instance.resetForTest();
    PendingUploadDraftStore.instance.resetForTest();
    UploadPostBudget.resetForTest();
    CanceledPutReconciler.instance.resetForTest();
  });

  test(
    'AC-25: при сбое превью после успеха оригинала повтор НЕ перезаливает основной файл',
    () async {
      final server = _MockMatrixServerClient(
        onUpload: (req, body, call) async {
          if (call == 1) {
            return _MockMatrixServerClient._json(req, 200, {
              'content_uri': 'mxc://hs.example/main_video_1',
            });
          }
          if (call == 2) {
            // 1-я попытка превью падает 500!
            return _MockMatrixServerClient._json(req, 500, {
              'errcode': 'M_UNKNOWN',
              'error': 'thumb failed',
            });
          }
          // 2-я попытка превью успешна!
          return _MockMatrixServerClient._json(req, 200, {
            'content_uri': 'mxc://hs.example/thumb_1',
          });
        },
        onSendEvent: (req, body, call) async =>
            _MockMatrixServerClient._json(req, 200, {'event_id': '\$ev_ac25'}),
      );

      final (client, room) = await _createClientWithRoom(
        server,
        encrypted: false,
      );
      try {
        const txid = 'tx-ac25';
        final video = MatrixVideoFile(
          bytes: sealOwnedMediaBytes(Uint8List.fromList([10, 20, 30, 40])),
          name: 'demo.mp4',
          mimeType: 'video/mp4',
        );
        final thumb = MatrixImageFile(
          bytes: sealOwnedMediaBytes(Uint8List.fromList([1, 2, 3])),
          name: 'demo.jpg',
          mimeType: 'image/jpeg',
        );

        // Попытка 1: основной файл успешен, превью падает 500.
        final attempt1 = UploadProgressTracker.instance.beginAttempt(txid);
        await expectLater(
          StagedMediaSender.send(
            room: room,
            file: video,
            txid: txid,
            attemptId: attempt1,
            thumbnail: thumb,
          ),
          throwsA(anything),
        );
        expect(server.uploadCalls, 2);
        expect(
          PendingUploadDraftStore.instance
              .peek(client.clientName, room.id, txid)
              ?.mainMxc
              ?.toString(),
          'mxc://hs.example/main_video_1',
        );

        // Попытка 2: основной файл берётся из draft, идёт ТОЛЬКО POST превью + PUT!
        final attempt2 = UploadProgressTracker.instance.beginAttempt(txid);
        final evId = await StagedMediaSender.send(
          room: room,
          file: video,
          txid: txid,
          attemptId: attempt2,
          thumbnail: thumb,
        );
        expect(evId, '\$ev_ac25');
        expect(
          server.uploadCalls,
          3,
          reason: '1 main + 1 failed thumb + 1 ok thumb = 3 POST (main НЕ повторялся)',
        );
        expect(server.sendEventCalls, 1);
        expect(server.sentContents.single['url'], 'mxc://hs.example/main_video_1');
        expect(
          (server.sentContents.single['info'] as Map)['thumbnail_url'],
          'mxc://hs.example/thumb_1',
        );
      } finally {
        await client.dispose(closeDatabase: true);
      }
    },
  );

  test(
    'AC-26: E2EE — при сбое PUT /send повтор делает 0 новых POST, шифротекст освобождается и расшифровывается получателем',
    () async {
      final server = _MockMatrixServerClient(
        onUpload: (req, body, call) async {
          if (call == 1) {
            return _MockMatrixServerClient._json(req, 200, {
              'content_uri': 'mxc://hs.example/e2ee_main',
            });
          }
          return _MockMatrixServerClient._json(req, 200, {
            'content_uri': 'mxc://hs.example/e2ee_thumb',
          });
        },
        onSendEvent: (req, body, call) async {
          if (call == 1) {
            // 1-й PUT падает 403 (терминально завершаем первый sendEvent для теста повтора).
            return _MockMatrixServerClient._json(req, 403, {
              'errcode': 'M_FORBIDDEN',
              'error': 'temp block',
            });
          }
          return _MockMatrixServerClient._json(req, 200, {'event_id': '\$ev_e2ee'});
        },
      );

      final (client, room) = await _createClientWithRoom(
        server,
        encrypted: true,
      );
      try {
        const txid = 'tx-ac26-e2ee';
        final plainVideoBytes = Uint8List.fromList(
          List<int>.generate(4096, (i) => (i * 17) & 0xff),
        );
        final plainThumbBytes = Uint8List.fromList([5, 6, 7, 8, 9, 10]);
        final video = MatrixVideoFile(
          bytes: sealOwnedMediaBytes(plainVideoBytes),
          name: 'secret.mp4',
          mimeType: 'video/mp4',
        );
        final thumb = MatrixImageFile(
          bytes: sealOwnedMediaBytes(plainThumbBytes),
          name: 'secret.jpg',
          mimeType: 'image/jpeg',
        );

        // Простой обратимый детерминированный XOR-шифр для host-теста без
        // нативной libvodozemac (точно как в e2ee_streaming_fallback_test.dart).
        Future<EncryptedFile> fakeEncrypt(MatrixFile src) async {
          const xorKey = 0x5A;
          final cipher = Uint8List.fromList([
            for (final b in src.bytes) b ^ xorKey,
          ]);
          return EncryptedFile(
            data: cipher,
            k: 'xor-key-5A',
            iv: 'iv-${src.name}',
            sha256: 'sha-${cipher.length}',
          );
        }

        final attempt1 = UploadProgressTracker.instance.beginAttempt(txid);
        await expectLater(
          StagedMediaSender.send(
            room: room,
            file: video,
            txid: txid,
            attemptId: attempt1,
            thumbnail: thumb,
            forceEncryptedForTest: true,
            encryptFileOverride: fakeEncrypt,
          ),
          throwsA(isA<MatrixException>()),
        );
        expect(server.uploadCalls, 2);
        // После подтверждения mainMxc & thumbnailMxc тяжёлые буферы шифротекста освобождены!
        final draft = PendingUploadDraftStore.instance.peek(
          client.clientName,
          room.id,
          txid,
        )!;
        expect(draft.mainMxc?.toString(), 'mxc://hs.example/e2ee_main');
        expect(draft.thumbnailMxc?.toString(), 'mxc://hs.example/e2ee_thumb');
        expect(draft.pendingEncryptedFileBytes, isNull);
        expect(draft.pendingEncryptedThumbnailBytes, isNull);
        expect(draft.encryptedFile!.data, isEmpty);
        expect(draft.encryptedThumbnail!.data, isEmpty);

        // Попытка 2: 0 новых POST /upload, идёт только PUT /send!
        final attempt2 = UploadProgressTracker.instance.beginAttempt(txid);
        final evId = await StagedMediaSender.send(
          room: room,
          file: video,
          txid: txid,
          attemptId: attempt2,
          thumbnail: thumb,
          forceEncryptedForTest: true,
          encryptFileOverride: fakeEncrypt,
        );
        expect(evId, '\$ev_e2ee');
        expect(server.uploadCalls, 2, reason: '0 новых POST при повторе PUT');
        expect(server.sendEventCalls, 2);

        // Проверяем, что опубликованный E2EE content содержит те же ключи и
        // загруженный в call=1 шифротекст расшифровывается обратно в plainVideoBytes!
        final published = server.sentContents.last;
        final fileJson = published['file'] as Map<String, dynamic>;
        final keyMap = fileJson['key'] as Map<String, dynamic>;
        expect(fileJson['url'], 'mxc://hs.example/e2ee_main');
        expect(keyMap['k'], 'xor-key-5A');
        expect(fileJson['iv'], 'iv-secret.mp4');
        final decrypted = Uint8List.fromList([
          for (final b in server.uploadedBodies[0]) b ^ 0x5A,
        ]);
        expect(decrypted, plainVideoBytes);
      } finally {
        await client.dispose(closeDatabase: true);
      }
    },
  );

  test(
    'AC-43: таймаут getConfig() без кеша не отсекает файл локально — отправка продолжается',
    () async {
      var failConfig = false;
      final server = _MockMatrixServerClient(
        onGetConfig: (req) async {
          if (failConfig) {
            throw TimeoutException('config timed out');
          }
          return _MockMatrixServerClient._json(req, 200, {});
        },
        onUpload: (req, body, call) async => _MockMatrixServerClient._json(
          req,
          200,
          {'content_uri': 'mxc://hs.example/after_timeout'},
        ),
        onSendEvent: (req, body, call) async =>
            _MockMatrixServerClient._json(req, 200, {'event_id': '\$ev_ac43'}),
      );

      final (client, room) = await _createClientWithRoom(
        server,
        encrypted: false,
      );
      failConfig = true;
      try {
        const txid = 'tx-ac43';
        final attempt = UploadProgressTracker.instance.beginAttempt(txid);
        final video = MatrixVideoFile(
          bytes: sealOwnedMediaBytes(Uint8List(1024)),
          name: 'big146.mp4',
          mimeType: 'video/mp4',
        );
        final evId = await StagedMediaSender.send(
          room: room,
          file: video,
          txid: txid,
          attemptId: attempt,
        );
        expect(evId, '\$ev_ac43');
        expect(server.uploadCalls, 1);
      } finally {
        await client.dispose(closeDatabase: true);
      }
    },
  );

  test(
    'AC-37 / AC-38: отмена после POST до PUT блокирует физический PUT /send',
    () async {
      final server = _MockMatrixServerClient(
        onUpload: (req, body, call) async {
          // Пользователь нажимает отмену ровно в момент завершения POST!
          PendingMediaLedger.instance.markCanceled('tx-ac37');
          return _MockMatrixServerClient._json(req, 200, {
            'content_uri': 'mxc://hs.example/canceled_before_put',
          });
        },
        onSendEvent: (req, body, call) async =>
            _MockMatrixServerClient._json(req, 200, {'event_id': '\$never'}),
      );

      final (client, room) = await _createClientWithRoom(
        server,
        encrypted: false,
      );
      try {
        const txid = 'tx-ac37';
        final attempt = UploadProgressTracker.instance.beginAttempt(txid);
        final video = MatrixVideoFile(
          bytes: sealOwnedMediaBytes(Uint8List(512)),
          name: 'cancel.mp4',
          mimeType: 'video/mp4',
        );
        await expectLater(
          StagedMediaSender.send(
            room: room,
            file: video,
            txid: txid,
            attemptId: attempt,
          ),
          throwsA(isA<MatrixException>()),
        );
        expect(server.sendEventCalls, 0, reason: 'ни одного PUT после отмены');
      } finally {
        await client.dispose(closeDatabase: true);
      }
    },
  );

  test(
    'P0-1 (E2EE): при смене попытки или вытеснении draft во время шифрования POST с открытыми байтами НЕвозможен',
    () async {
      final server = _MockMatrixServerClient(
        onUpload: (req, body, call) async => _MockMatrixServerClient._json(
          req,
          200,
          {'content_uri': 'mxc://hs.example/must_never_happen'},
        ),
        onSendEvent: (req, body, call) async =>
            _MockMatrixServerClient._json(req, 200, {'event_id': '\$never'}),
      );

      final (client, room) = await _createClientWithRoom(
        server,
        encrypted: true,
      );
      try {
        const txid = 'tx-p0-e2ee-no-plaintext';
        final attemptA = UploadProgressTracker.instance.beginAttempt(txid);
        final video = MatrixVideoFile(
          bytes: sealOwnedMediaBytes(Uint8List.fromList([7, 7, 7, 7])),
          name: 'secret.mp4',
          mimeType: 'video/mp4',
        );

        final res = await StagedMediaSender.send(
          room: room,
          file: video,
          txid: txid,
          attemptId: attemptA,
          forceEncryptedForTest: true,
          encryptFileOverride: (src) async {
            // Пока шло асинхронное шифрование, попытка сменилась и draft вытеснен!
            UploadProgressTracker.instance.beginAttempt(txid);
            PendingUploadDraftStore.instance.detachForCancel(txid);
            return EncryptedFile(
              data: Uint8List.fromList([9, 9, 9, 9]),
              k: 'k',
              iv: 'iv',
              sha256: 'sha',
            );
          },
        );
        expect(res, isNull);
        expect(
          server.uploadCalls,
          0,
          reason: 'ни одного POST с незашифрованными байтами при неактуальном draft',
        );
        expect(server.sendEventCalls, 0);
      } finally {
        await client.dispose(closeDatabase: true);
      }
    },
  );

  test(
    'P1-1: устаревшая попытка A, получившая 200 MXC после старта B, не меняет ledger и не шлёт PUT',
    () async {
      const txid = 'tx-p1-stale-mxc';
      late int attemptA;
      final server = _MockMatrixServerClient(
        onUpload: (req, body, call) async {
          // Пока шёл POST A, стартовала новая попытка B!
          UploadProgressTracker.instance.beginAttempt(txid);
          return _MockMatrixServerClient._json(req, 200, {
            'content_uri': 'mxc://hs.example/stale_from_A',
          });
        },
        onSendEvent: (req, body, call) async =>
            _MockMatrixServerClient._json(req, 200, {'event_id': '\$never'}),
      );

      final (client, room) = await _createClientWithRoom(
        server,
        encrypted: false,
      );
      try {
        PendingMediaLedger.instance.track(room.id, txid);
        attemptA = UploadProgressTracker.instance.beginAttempt(txid);
        final video = MatrixVideoFile(
          bytes: sealOwnedMediaBytes(Uint8List.fromList([1, 2, 3])),
          name: 'stale.mp4',
          mimeType: 'video/mp4',
        );
        final res = await StagedMediaSender.send(
          room: room,
          file: video,
          txid: txid,
          attemptId: attemptA,
        );
        expect(res, isNull);
        expect(server.sendEventCalls, 0, reason: 'устаревшая A не шлёт PUT');
        expect(
          PendingMediaLedger.instance.uploadedMxc(txid),
          isNull,
          reason: 'устаревшая A не пишет MXC в ledger',
        );
      } finally {
        await client.dispose(closeDatabase: true);
      }
    },
  );

  test(
    'P1-1 (getConfig) и P1-4 (E2EE thumbnail): поздний getConfig A не трогает B; потеря актуальности при шифровании превью не шлёт plaintext',
    () async {
      const txCfg = 'tx-stale-getconfig';
      var failWith403 = false;
      final server = _MockMatrixServerClient(
        onGetConfig: (req) async {
          if (failWith403) {
            // Пока шёл getConfig попытки A, стартовала B!
            UploadProgressTracker.instance.beginAttempt(txCfg);
            return _MockMatrixServerClient._json(req, 403, {
              'errcode': 'M_FORBIDDEN',
              'error': 'denied',
            });
          }
          return _MockMatrixServerClient._json(req, 200, {
            'm.upload.size': 200 * 1024 * 1024,
          });
        },
        onUpload: (req, body, call) async => _MockMatrixServerClient._json(
          req,
          200,
          {'content_uri': 'mxc://hs.example/main_for_thumb_test'},
        ),
        onSendEvent: (req, body, call) async =>
            _MockMatrixServerClient._json(req, 200, {'event_id': '\$never'}),
      );

      final (client, room) = await _createClientWithRoom(
        server,
        encrypted: true,
      );
      try {
        failWith403 = true;
        final attemptCfgA = UploadProgressTracker.instance.beginAttempt(txCfg);
        final resCfg = await StagedMediaSender.send(
          room: room,
          file: MatrixVideoFile(
            bytes: sealOwnedMediaBytes(Uint8List.fromList([1, 2, 3])),
            name: 'cfg.mp4',
            mimeType: 'video/mp4',
          ),
          txid: txCfg,
          attemptId: attemptCfgA,
        );
        expect(resCfg, isNull, reason: 'устаревшая A после getConfig выходит молча');
        expect(
          PendingUploadDraftStore.instance.peek(client.clientName, room.id, txCfg),
          isNull,
          reason: 'устаревшая A не создаёт и не портит draft B',
        );

        // Теперь отдельный E2EE-тест на отмену во время шифрования ПРЕВЬЮ!
        failWith403 = false;
        const txThumb = 'tx-e2ee-thumb-cancel';
        final attemptThumb = UploadProgressTracker.instance.beginAttempt(txThumb);
        var encryptCalls = 0;
        final resThumb = await StagedMediaSender.send(
          room: room,
          file: MatrixVideoFile(
            bytes: sealOwnedMediaBytes(Uint8List.fromList([10, 20, 30])),
            name: 'vid.mp4',
            mimeType: 'video/mp4',
          ),
          thumbnail: MatrixImageFile(
            bytes: sealOwnedMediaBytes(Uint8List.fromList([99, 88, 77])),
            name: 'vid.jpg',
            mimeType: 'image/jpeg',
          ),
          txid: txThumb,
          attemptId: attemptThumb,
          forceEncryptedForTest: true,
          encryptFileOverride: (src) async {
            encryptCalls++;
            if (encryptCalls == 2) {
              // Потеря актуальности именно на шифровании превью!
              UploadProgressTracker.instance.beginAttempt(txThumb);
            }
            return EncryptedFile(
              data: Uint8List.fromList([for (final b in src.bytes) b ^ 0x33]),
              k: 'k',
              iv: 'iv',
              sha256: 'sha',
            );
          },
        );
        expect(resThumb, isNull);
        expect(
          server.uploadCalls,
          1,
          reason: 'только зашифрованный main POST; POST превью не ушёл',
        );
        expect(server.sendEventCalls, 0);
      } finally {
        await client.dispose(closeDatabase: true);
      }
    },
  );

  test(
    'B3: LizaClient.getConfig() при HTTP 503 возвращает MediaConfig() без '
    'блокировки uploadContent(), сохраняя проброс 401/403',
    () async {
      var configStatus = 503;
      final server = _MockMatrixServerClient(
        onGetConfig: (_) async {
          final body = utf8.encode(
            jsonEncode({'errcode': 'M_UNKNOWN', 'error': 'unavailable'}),
          );
          return http.StreamedResponse(
            Stream.value(body),
            configStatus,
            headers: {'content-type': 'application/json'},
          );
        },
        onUpload: (req, body, callIndex) async {
          final resp = utf8.encode(
            jsonEncode({'content_uri': 'mxc://hs.example/ok503'}),
          );
          return http.StreamedResponse(
            Stream.value(resp),
            200,
            headers: {'content-type': 'application/json'},
          );
        },
        onSendEvent: (req, body, callIndex) async {
          final resp = utf8.encode(jsonEncode({'event_id': r'$ev503'}));
          return http.StreamedResponse(
            Stream.value(resp),
            200,
            headers: {'content-type': 'application/json'},
          );
        },
      );
      final (client, room) = await _createClientWithRoom(
        server,
        encrypted: false,
      );
      try {
        // 503 от /config не блокирует StagedMediaSender + SDK uploadContent()
        final eventId = await StagedMediaSender.send(
          room: room,
          file: MatrixVideoFile(
            bytes: sealOwnedMediaBytes(Uint8List.fromList([1, 2, 3, 4])),
            name: 'video.mp4',
            mimeType: 'video/mp4',
          ),
          txid: 'tx-b3-503',
          attemptId: UploadProgressTracker.instance.beginAttempt('tx-b3-503'),
        );
        expect(eventId, r'$ev503');
        expect(server.uploadCalls, 1);

        // 401 по-прежнему пробрасывается как MatrixException!
        configStatus = 401;
        await expectLater(
          () => client.getConfig(),
          throwsA(isA<MatrixException>()),
        );
      } finally {
        await client.dispose(closeDatabase: true);
      }
    },
  );
}

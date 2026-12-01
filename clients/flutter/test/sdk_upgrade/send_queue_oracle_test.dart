// ledger:RL-matrix-sdk-upgrade
// AC:RL-matrix-sdk-upgrade/8
//
// Оракул очереди отправки медиа (AC-8). Снят на matrix 4.1.0 (25.11.2026).
// В С1 SDK убирает `sendingFilePlaceholders` (байты — в файловом кэше по
// txid), и все решения Liza «есть ли что досылать / показывать / отменять»
// меняют источник. Здесь — сквозные сценарии на настоящем `Room.sendFileEvent`
// + FakeMatrixApi, через адаптер; ожидания — то, что видит пользователь.
// Узкие стражи (RL-pending-send-cancel, RL-media-autoresend-on-reconnect,
// RL-media-send-instant-bubble, RL-album-send-partial-failure,
// RL-resend-missing-media-guard, RL-send-error-cause-classifier) держат
// отдельные функции — здесь их не повторяем, а сшиваем с SDK.

// ignore_for_file: depend_on_referenced_packages

import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:matrix/matrix.dart';

import 'package:liza/utils/failed_send_retry_service.dart';
import 'package:liza/utils/file_description.dart';
import 'package:liza/utils/matrix_sdk_extensions/event_extension.dart';
import 'package:liza/utils/resend_failed_media.dart';
import 'package:liza/utils/upload_error_classifier.dart';
import 'package:liza/utils/upload_progress_tracker.dart';

import '../utils/test_client.dart';
import 'sdk_adapter.dart';

// FakeMatrixApi отвечает на PUT /send только для этой комнаты.
const _roomId = '!1234:fakeServer.notExisting';

String _uploadKey(String name) => '/media/v3/upload?filename=$name';

MatrixFile _file(String name, [int seed = 1]) =>
    MatrixFile(bytes: Uint8List.fromList([seed, 2, 3, 4]), name: name);

void main() {
  late FakeMatrixApi api;
  late Client client;
  late Room room;

  void uploadOk(String name) => api.api['POST']![_uploadKey(name)] = (_) => {
    'content_uri': 'mxc://example.com/$name',
  };

  void uploadForbidden(String name) => api.api['POST']![_uploadKey(name)] =
      (_) => {'errcode': 'M_FORBIDDEN', 'error': 'denied'};

  /// Событие отправки по txid из локальной БД (без сети).
  Future<Event?> local(String txid) => client.database.getEventById(txid, room);

  setUp(() async {
    api = FakeMatrixApi();
    client = await prepareTestClient(loggedIn: true, httpClient: api);
    client.backgroundSync = false;
    room = await seedRoom(client, _roomId);
    FailedMediaResender.resetForTest();
  });

  tearDown(() => client.dispose(closeDatabase: true));

  test(
    'нет сети → пузырь с байтами сразу, SDK сам досылает после возврата сети '
    'AC:RL-matrix-sdk-upgrade/8',
    () async {
      var offline = 2;
      api.api['POST']![_uploadKey('offline.bin')] = (_) {
        if (offline-- > 0) throw http.ClientException('offline');
        return {'content_uri': 'mxc://example.com/offline.bin'};
      };
      Future<bool>? bytesAtBubble;
      bool? previewlessAtBubble;
      Uint8List? shownBytes;
      final sub = client.onTimelineEvent.stream.listen((e) {
        if (e.eventId != 'tx-offline' || bytesAtBubble != null) return;
        expect(e.status, EventStatus.sending);
        bytesAtBubble = hasPendingBytes(room, 'tx-offline');
        previewlessAtBubble = e.isPendingMediaWithoutBytes;
        unawaited(
          e.downloadAndDecryptAttachmentHealed().then(
            (f) => shownBytes = f.bytes,
          ),
        );
      });
      final sent = await sendFile(
        room,
        _file('offline.bin', 7),
        txid: 'tx-offline',
      );
      await sub.cancel();

      expect(await bytesAtBubble, isTrue, reason: 'пузырь появился до заливки');
      expect(previewlessAtBubble, isFalse, reason: 'превью есть сразу');
      expect(shownBytes, [7, 2, 3, 4]);
      expect(offline, -1, reason: 'две неудачи сети и успех');
      expect(sent, isNotNull);
      expect(await hasPendingBytes(room, 'tx-offline'), isFalse);
    },
  );

  test(
    'ошибка сервера → статус error, причина «сервер», байты целы, ↻ досылает '
    'AC:RL-matrix-sdk-upgrade/8',
    () async {
      uploadForbidden('fail.bin');
      Object? error;
      try {
        await sendFile(room, _file('fail.bin'), txid: 'tx-fail');
      } catch (e) {
        error = e;
      }
      expect(error, isA<MatrixException>());
      expect(classifySendErrorCause(error!), SendErrorCause.server);
      expect(classifyUploadError(error), UploadErrorKind.terminal);

      final failed = (await local('tx-fail'))!;
      expect(failed.status, EventStatus.error);
      expect(await hasPendingBytes(room, 'tx-fail'), isTrue);
      expect(failed.isUnresendableMissingMedia, isFalse);
      expect(
        (await failed.downloadAndDecryptAttachmentHealed()).bytes,
        [1, 2, 3, 4],
        reason: 'упавший пузырь показывает свой файл',
      );
      expect(
        (await FailedSendRetryService.collectFailedMediaEvents(
          () => [room],
        )).map((e) => e.eventId),
        ['tx-fail'],
      );
      expect(canAutoResend(failed), isTrue, reason: 'класс ошибки не записан');

      uploadOk('fail.bin');
      expect(
        await FailedMediaResender.resendAndWait(failed),
        ResendOutcome.started,
      );
      expect(await hasPendingBytes(room, 'tx-fail'), isFalse);
      expect(await local('tx-fail'), isNull, reason: 'txid заменён event_id');
      expect(
        await FailedSendRetryService.collectFailedMediaEvents(() => [room]),
        isEmpty,
      );
    },
  );

  test('отмена упавшего из очереди → пузырь и байты исчезают '
      'AC:RL-matrix-sdk-upgrade/8', () async {
    uploadForbidden('cancel.bin');
    await sendFile(
      room,
      _file('cancel.bin'),
      txid: 'tx-cancel',
    ).then<void>((_) {}, onError: (_) {});
    final failed = (await local('tx-cancel'))!;
    expect(failed.status, EventStatus.error);

    await cancelPendingSend(failed);

    expect(await local('tx-cancel'), isNull);
    expect(await hasPendingBytes(room, 'tx-cancel'), isFalse);
    expect(
      await FailedSendRetryService.collectFailedMediaEvents(() => [room]),
      isEmpty,
    );
  });

  test('альбом: второй файл отказан → первый ушёл, второй один в очереди '
      'AC:RL-matrix-sdk-upgrade/8', () async {
    uploadOk('a1.bin');
    uploadForbidden('a2.bin');
    uploadOk('a3.bin');
    final results = <String, String>{};
    for (final (name, txid) in [
      ('a1.bin', 'tx-a1'),
      ('a2.bin', 'tx-a2'),
      ('a3.bin', 'tx-a3'),
    ]) {
      try {
        final id = await sendFile(room, _file(name), txid: txid);
        results[txid] = id == null ? 'null' : 'sent';
      } on MatrixException {
        results[txid] = 'error';
      }
    }
    expect(results, {'tx-a1': 'sent', 'tx-a2': 'error', 'tx-a3': 'sent'});
    expect(
      (await FailedSendRetryService.collectFailedMediaEvents(
        () => [room],
      )).map((e) => e.eventId),
      ['tx-a2'],
    );
    expect((await local('tx-a2'))!.status, EventStatus.error);
    expect(await hasPendingBytes(room, 'tx-a1'), isFalse);
    expect(await hasPendingBytes(room, 'tx-a3'), isFalse);
  });

  test(
    'после перезапуска байтов нет → повтор заблокирован, сообщение не удалено '
    'AC:RL-matrix-sdk-upgrade/8',
    () async {
      uploadForbidden('lost.bin');
      await sendFile(
        room,
        _file('lost.bin'),
        txid: 'tx-lost',
      ).then<void>((_) {}, onError: (_) {});
      await dropPendingBytes(room, 'tx-lost');

      final failed = (await local('tx-lost'))!;
      expect(failed.isUnresendableMissingMedia, isTrue);
      expect(failed.isPendingMediaWithoutBytes, isTrue);
      expect(canAutoResend(failed), isFalse);
      expect(
        await FailedMediaResender.resendAndWait(failed),
        ResendOutcome.missingMedia,
      );
      expect(
        (await local('tx-lost'))?.status,
        EventStatus.error,
        reason: 'LABA-2239: sendAgain без байтов удалил бы сообщение',
      );
    },
  );
}

// ignore_for_file: depend_on_referenced_packages

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/pages/chat/events/send_waiting_status.dart';
import 'package:liza/utils/failed_send_retry_service.dart';
import 'package:liza/utils/file_description.dart';
import 'package:liza/utils/pending_media_ledger.dart';
import 'package:liza/utils/pending_send_echo.dart';
import 'package:liza/utils/upload_error_classifier.dart';
import 'package:liza/utils/upload_progress_tracker.dart';
import 'package:liza/utils/upload_stall_guard.dart';

import 'pending_send_bytes_test.dart' show emitPendingAttachmentForTest;
import 'test_client.dart';

/// ledger:RL-failed-media-resume-after-restart
/// ledger:RL-send-waiting-network-status
///
/// 17.12 голосовое Новокшонова (42 с) упало на обрыве до сервера, в 22:13
/// приложение перезапустили — и сообщение пропало для досыла: байты лежали в
/// кэше SDK (`cache://file/<txid>`), а решения «есть ли что досылать» читали
/// только память. Журнал [PendingMediaLedger] переживает перезапуск.
void main() {
  late Client client;
  late Room room;
  late Directory files;

  const roomId = '!resume:example.invalid';
  const txid = 'txn-resume-1';

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    PendingMediaLedger.instance.resetForTest();
    UploadStallGuard.resetForTest();
    files = await Directory.systemTemp.createTemp('liza-resume-');
    client = await prepareTestClient(
      loggedIn: true,
      fileStorageLocation: files.uri,
    );
    await emitPendingAttachmentForTest(client, roomId, txid);
    room = client.getRoomById(roomId)!;
    await PendingMediaLedger.instance.load();
  });

  tearDown(() async {
    await client.dispose(closeDatabase: true);
    UploadStallGuard.resetForTest();
    UploadProgressTracker.instance.clearErrorKind(txid);
    await files.delete(recursive: true);
  });

  Future<Event> failed() async {
    final stored = (await room.getEventById(txid))!;
    return Event(
      status: EventStatus.error,
      content: stored.content,
      type: stored.type,
      eventId: stored.eventId,
      senderId: stored.senderId,
      originServerTs: stored.originServerTs,
      unsigned: stored.unsigned,
      room: room,
    );
  }

  Future<void> restartLedger() async {
    PendingMediaLedger.instance.resetForTest();
    await PendingMediaLedger.instance.load();
  }

  test(
    'AC:RL-failed-media-resume-after-restart/1 — после перезапуска байты из '
    'кэша SDK возвращаются, событие досылаемо и в списке авто-досыла',
    () async {
      PendingMediaLedger.instance.track(roomId, txid);
      final bytes = Uint8List.fromList([4, 2, 4, 2]);
      await client.database.storeFile(
        Uri(scheme: 'cache', host: 'file', path: txid),
        bytes,
        DateTime.now().millisecondsSinceEpoch,
      );
      await restartLedger();
      final event = await failed();
      expect(room.pendingSendFiles[txid], isNull, reason: 'память пуста');
      expect(event.isUnresendableMissingMedia, isFalse);
      expect(PendingMediaLedger.instance.hadEntriesAtLoad, isTrue);

      final collected = await FailedSendRetryService.collectFailedMediaEvents(
        () => [room],
      );
      expect(collected.map((e) => e.eventId), [txid]);

      expect(await restorePendingBytes(event), isTrue);
      expect(room.pendingSendFiles[txid]!.bytes, bytes);
    },
  );

  test('AC:RL-failed-media-resume-after-restart/2 — байтов нет: честный «файл '
      'недоступен», запись журнала снята, «Ждёт сети» не горит', () async {
    PendingMediaLedger.instance.track(roomId, txid);
    await restartLedger();
    UploadStallGuard.setSyncDown('c', true);
    final event = await failed();
    expect(event.isUnresendableMissingMedia, isFalse);
    expect(await restorePendingBytes(event), isFalse);
    expect(PendingMediaLedger.instance.isRestorable(txid), isFalse);
    expect(event.isUnresendableMissingMedia, isTrue);
    expect(isSendWaitingForNetwork(event), isFalse);
  });

  test('AC:RL-failed-media-resume-after-restart/3 — счётчик авто-попыток '
      'переживает перезапуск; доставка снимает запись', () async {
    PendingMediaLedger.instance.track(roomId, txid);
    PendingMediaLedger.instance.countAutoAttempt(txid);
    PendingMediaLedger.instance.countAutoAttempt(txid);
    await Future<void>.delayed(Duration.zero);
    await restartLedger();
    expect(PendingMediaLedger.instance.autoAttempts(txid), 2);
    PendingMediaLedger.instance.forget(txid);
    await Future<void>.delayed(Duration.zero);
    await restartLedger();
    expect(PendingMediaLedger.instance.isRestorable(txid), isFalse);
    expect(PendingMediaLedger.instance.hadEntriesAtLoad, isFalse);
  });

  group('«Ждёт сети» у упавшего медиа', () {
    test('AC:RL-send-waiting-network-status/1 — sync лежит, байты есть, '
        'ошибка сетевая, кап не исчерпан → «Ждёт сети», не «!»', () async {
      room.pendingSendFiles[txid] = MatrixFile(
        bytes: Uint8List.fromList([1]),
        name: 'clip.mp4',
      );
      final event = await failed();
      expect(isSendWaitingForNetwork(event), isFalse, reason: 'sync жив');
      UploadStallGuard.setSyncDown('c', true);
      expect(isSendWaitingForNetwork(event), isTrue);
    });

    test(
      'AC:RL-send-waiting-network-status/2 — терминальная ошибка → «!»',
      () async {
        room.pendingSendFiles[txid] = MatrixFile(
          bytes: Uint8List.fromList([1]),
          name: 'clip.mp4',
        );
        UploadStallGuard.setSyncDown('c', true);
        UploadProgressTracker.instance.reportErrorKind(
          txid,
          UploadErrorKind.terminal,
        );
        expect(isSendWaitingForNetwork(await failed()), isFalse);
      },
    );

    test('AC:RL-send-waiting-network-status/3 — кап исчерпан → «!»', () async {
      room.pendingSendFiles[txid] = MatrixFile(
        bytes: Uint8List.fromList([1]),
        name: 'clip.mp4',
      );
      UploadStallGuard.setSyncDown('c', true);
      for (var i = 0; i < PendingMediaLedger.maxAutoAttempts; i++) {
        PendingMediaLedger.instance.countAutoAttempt(txid);
      }
      expect(isSendWaitingForNetwork(await failed()), isFalse);
    });
  });
}

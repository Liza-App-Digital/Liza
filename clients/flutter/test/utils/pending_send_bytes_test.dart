// ignore_for_file: depend_on_referenced_packages

import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';

import 'package:liza/utils/matrix_sdk_extensions/event_extension.dart';
import 'package:liza/utils/pending_send_echo.dart';

import 'test_client.dart';

/// ledger:RL-resend-missing-media-guard
///
/// matrix 8.1 (С1): `Event.downloadAndDecryptAttachment` у неотправленного
/// события сначала читает файловый кэш SDK (`cache://file/<txid>`), а при
/// промахе зовёт `cancelSend()` — событие исчезает из ленты и БД. На Web
/// файлового кэша нет вовсе, на native он пуст после сбоя записи. Значит,
/// любой рендер pending-пузыря через SDK удалял бы сообщение — та же потеря,
/// что LABA-2239, только без тапа по ↻. Поэтому
/// `downloadAndDecryptAttachmentHealed` неотправленное в SDK не пускает:
/// байты — из реестра `pendingSendFiles`, иначе честная ошибка.
void main() {
  late Client client;
  late Room room;

  const roomId = '!bytes:example.invalid';
  const txid = 'txn-pending-bytes-1';

  setUp(() async {
    client = await prepareTestClient(loggedIn: true);
    await emitPendingAttachmentForTest(client, roomId, txid);
    room = client.getRoomById(roomId)!;
  });

  tearDown(() => client.dispose(closeDatabase: true));

  Future<Event> pending() async => (await room.getEventById(txid))!;

  test(
    'байтов нет ни в памяти, ни в кэше → ошибка, сообщение НЕ удалено',
    () async {
      final cancelled = <String>[];
      final sub = client.onCancelSendEvent.stream.listen(cancelled.add);

      final event = await pending();
      expect(event.status.isSent, isFalse);
      await expectLater(
        event.downloadAndDecryptAttachmentHealed(),
        throwsA(isA<PendingMediaBytesMissingException>()),
      );
      await expectLater(
        event.downloadAndDecryptAttachmentHealed(getThumbnail: true),
        throwsA(isA<PendingMediaBytesMissingException>()),
      );
      await Future<void>.delayed(Duration.zero);
      await sub.cancel();

      expect(cancelled, isEmpty, reason: 'cancelSend SDK не вызван');
      expect(
        await client.database.getEventById(txid, room),
        isNotNull,
        reason: 'пузырь остался в БД',
      );
    },
  );

  test('red-proof: голый SDK-путь для того же события удаляет его', () async {
    final cancelled = <String>[];
    final sub = client.onCancelSendEvent.stream.listen(cancelled.add);
    final event = await pending();
    await expectLater(event.downloadAndDecryptAttachment(), throwsA(anything));
    await Future<void>.delayed(Duration.zero);
    await sub.cancel();
    expect(cancelled, contains(txid));
  });

  test('байты и превью в реестре → пузырь показывает их без сети', () async {
    room.pendingSendFiles[txid] = MatrixFile(
      bytes: Uint8List.fromList([9, 8, 7]),
      name: 'clip.mp4',
    );
    room.pendingSendThumbnails[txid] = MatrixImageFile(
      bytes: Uint8List.fromList([1, 1]),
      name: 'poster.jpg',
    );
    final event = await pending();
    expect((await event.downloadAndDecryptAttachmentHealed()).bytes, [9, 8, 7]);
    expect(
      (await event.downloadAndDecryptAttachmentHealed(
        getThumbnail: true,
      )).bytes,
      [1, 1],
    );
  });

  test('dropPendingSendBytes освобождает файл и превью по txid', () async {
    room.pendingSendFiles[txid] = MatrixFile(
      bytes: Uint8List(4),
      name: 'a.bin',
    );
    room.pendingSendThumbnails[txid] = MatrixImageFile(
      bytes: Uint8List(2),
      name: 't.jpg',
    );
    await dropPendingSendBytes(room, txid);
    expect(room.pendingSendFiles, isEmpty);
    expect(room.pendingSendThumbnails, isEmpty);
    expect(await pendingSendFile(await pending()), isNull);
  });
}

/// Pending-пузырь вложения в ленте и БД — та же форма, что у `sendFileEvent`.
Future<void> emitPendingAttachmentForTest(
  Client client,
  String roomId,
  String txid,
) => client.database.transaction(
  () => client.handleSync(
    buildPendingAttachmentSync(
      roomId: roomId,
      senderId: client.userID!,
      txid: txid,
      msgtype: MessageTypes.Video,
      name: 'clip.mp4',
      info: {'mimetype': 'video/mp4', 'size': 3},
    ),
  ),
);

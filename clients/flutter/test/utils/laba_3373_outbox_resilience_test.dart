// Регрессионные тесты для LABA-3373:
// Досыл текстовых сообщений и голосовых после потери связи, фона и перезапуска,
// персистентная отмена и идемпотентность по deviceId / 24h окну.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:matrix/matrix.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/utils/failed_send_retry_service.dart';
import 'package:liza/utils/pending_media_ledger.dart';
import 'package:liza/utils/pending_outbox_store.dart';
import 'package:liza/utils/upload_progress_http_client.dart';
import 'package:liza/utils/upload_stall_guard.dart';
import 'test_client.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('LABA-3373: PendingOutboxStore — долговечные байты вне кэша SDK', () {
    late Directory tmp;

    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('laba3373_outbox');
      PendingOutboxStore.instance.resetForTest();
      PendingOutboxStore.instance.directoryOverride = () async => tmp;
    });

    tearDown(() async {
      PendingOutboxStore.instance.resetForTest();
      await tmp.delete(recursive: true);
    });

    test('сохраняет и читает байты и миниатюру, а после delete чисто удаляет', () async {
      final voice = Uint8List.fromList([0x4f, 0x67, 0x67, 0x53, 1, 2, 3, 4]);
      final thumb = Uint8List.fromList([0xff, 0xd8, 0xff, 0xe0]);

      final saved = await PendingOutboxStore.instance.save(
        'm12345.voice',
        voice,
        thumbnailBytes: thumb,
      );
      expect(saved, isTrue);

      final readVoice = await PendingOutboxStore.instance.read('m12345.voice');
      expect(readVoice.transientError, isFalse);
      expect(readVoice.bytes, voice);

      final readThumb = await PendingOutboxStore.instance.readThumbnail(
        'm12345.voice',
      );
      expect(readThumb.transientError, isFalse);
      expect(readThumb.bytes, thumb);

      await PendingOutboxStore.instance.delete('m12345.voice');
      final afterDelete = await PendingOutboxStore.instance.read(
        'm12345.voice',
      );
      expect(afterDelete.bytes, isNull);
      expect(afterDelete.transientError, isFalse);
    });

    test('отличает отсутствие файла от временной IO-ошибки хранилища', () async {
      PendingOutboxStore.instance.directoryOverride = () async =>
          throw const FileSystemException('disk temporarily busy');

      final res = await PendingOutboxStore.instance.read('tx_busy');
      expect(res.bytes, isNull);
      expect(res.transientError, isTrue);
    });
  });

  group('LABA-3373: PendingMediaLedger — tombstones отмены, deviceId, 24h и clientName', () {
    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      PendingMediaLedger.instance.resetForTest();
      await PendingMediaLedger.instance.load();
    });

    tearDown(() {
      PendingMediaLedger.instance.resetForTest();
    });

    test('tombstone отмены переживает перезапуск и блокирует autoBudgetLeft', () async {
      final now = DateTime.now();
      PendingMediaLedger.instance.track(
        '!r:e',
        'tx_voice_1',
        clientName: 'acc1',
        deviceId: 'DEV1',
        kind: 'voice',
        threadRootEventId: '\$root',
        now: now,
      );
      expect(
        PendingMediaLedger.instance.autoBudgetLeft(
          'tx_voice_1',
          now,
          deviceId: 'DEV1',
          now: now,
        ),
        isTrue,
      );

      await PendingMediaLedger.instance.markCanceledAsync(
        'tx_voice_1',
        now: now,
      );
      expect(PendingMediaLedger.instance.isCanceled('tx_voice_1'), isTrue);
      expect(
        PendingMediaLedger.instance.autoBudgetLeft(
          'tx_voice_1',
          now,
          deviceId: 'DEV1',
          now: now,
        ),
        isFalse,
      );
      // Попытка снова track отменённый txid игнорируется.
      PendingMediaLedger.instance.track('!r:e', 'tx_voice_1', now: now);
      expect(PendingMediaLedger.instance.txidsForRoom('!r:e'), isEmpty);

      // Имитируем холодный перезапуск: сбрасываем RAM и читаем из SharedPreferences.
      final prefs = await SharedPreferences.getInstance();
      PendingMediaLedger.instance.resetForTest();
      await PendingMediaLedger.instance.load(prefs: prefs, now: now);
      expect(PendingMediaLedger.instance.isCanceled('tx_voice_1'), isTrue);
      expect(PendingMediaLedger.instance.isRestorable('tx_voice_1'), isFalse);
    });

    test('autoBudgetLeft блокирует чужой deviceId и >24ч окно, а txidsForRoom изолирует аккаунты', () async {
      final now = DateTime.utc(2026, 12, 29, 12);
      final old = now.subtract(const Duration(hours: 25));

      PendingMediaLedger.instance.track(
        '!r:e',
        'tx_old',
        clientName: 'acc1',
        deviceId: 'DEV1',
        now: old,
      );
      PendingMediaLedger.instance.track(
        '!r:e',
        'tx_acc2',
        clientName: 'acc2',
        deviceId: 'DEV2',
        now: now,
      );

      // Старше 24 часов — авто-досыл запрещён (защита от дублей Synapse).
      expect(
        PendingMediaLedger.instance.autoBudgetLeft(
          'tx_old',
          old,
          deviceId: 'DEV1',
          now: now,
        ),
        isFalse,
      );
      // Другой deviceId — авто-досыл запрещён.
      expect(
        PendingMediaLedger.instance.autoBudgetLeft(
          'tx_acc2',
          now,
          deviceId: 'DEV1',
          now: now,
        ),
        isFalse,
      );
      expect(
        PendingMediaLedger.instance.autoBudgetLeft(
          'tx_acc2',
          now,
          deviceId: 'DEV2',
          now: now,
        ),
        isTrue,
      );
      // P1-3: отсутствующий deviceId при записанном DEV2 запрещает авто-досыл.
      expect(
        PendingMediaLedger.instance.autoBudgetLeft(
          'tx_acc2',
          now,
          deviceId: null,
          now: now,
        ),
        isFalse,
      );
      // P1-3: даже если SDK обновил sentAt на «сейчас», неизменяемый startedMs >24ч блокирует досыл.
      expect(
        PendingMediaLedger.instance.autoBudgetLeft(
          'tx_old',
          now,
          deviceId: 'DEV1',
          now: now,
        ),
        isFalse,
      );
      // Изоляция аккаунтов.
      expect(
        PendingMediaLedger.instance.txidsForRoom('!r:e', clientName: 'acc1'),
        ['tx_old'],
      );
      expect(
        PendingMediaLedger.instance.txidsForRoom('!r:e', clientName: 'acc2'),
        ['tx_acc2'],
      );
    });
  });

  group('LABA-3373: FailedSendRetryService — текст, фон и продолжение очереди > maxPerPass', () {
    late Client client;
    late Room room;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      PendingMediaLedger.instance.resetForTest();
      await PendingMediaLedger.instance.load();
      client = await prepareTestClient(loggedIn: true);
      await client.abortSync();
      room = Room(id: '!retry:example.com', client: client);
    });

    tearDown(() async {
      PendingMediaLedger.instance.resetForTest();
      await client.dispose(closeDatabase: true);
    });

    Event makeFailedTextEvent(String id) => Event(
      type: EventTypes.Message,
      content: {'msgtype': MessageTypes.Text, 'body': 'hello $id'},
      eventId: id,
      senderId: client.userID ?? '@u:e',
      originServerTs: DateTime.now(),
      room: room,
      status: EventStatus.error,
    );

    test('onForegroundResumed и continuation досылают все 7 текстовых событий (сверх maxPerPass=5)', () async {
      final syncStatus = StreamController<SyncStatusUpdate>.broadcast();
      final remaining = List.generate(7, (i) => makeFailedTextEvent('m.text.$i'));
      final retried = <String>[];

      final service = FailedSendRetryService(
        syncStatus: syncStatus.stream,
        failedMediaEvents: () async => List<Event>.from(remaining),
        resend: (event) async {
          retried.add(event.eventId);
          remaining.removeWhere((e) => e.eventId == event.eventId);
        },
        isForeground: () => true,
        debounce: const Duration(milliseconds: 10),
        continuationDelay: const Duration(milliseconds: 25),
      );

      service.start();
      // Сначала симулируем живой sync, затем возврат из фона.
      syncStatus.add(const SyncStatusUpdate(SyncStatus.finished));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      service.onForegroundResumed();
      await Future<void>.delayed(const Duration(milliseconds: 180));

      expect(retried.length, 7);
      expect(remaining, isEmpty);
      service.dispose();
      await syncStatus.close();
    });

    test('отменённое событие (tombstone) НЕ досылается через canAutoResend', () {
      final ev = makeFailedTextEvent('m.canceled.1');
      expect(canAutoResend(ev), isTrue);
      PendingMediaLedger.instance.markCanceled('m.canceled.1');
      expect(canAutoResend(ev), isFalse);
    });

    test('P1-2: холодный старт с неотправленным текстом в журнале досылает текст по первому SyncStatus.finished', () async {
      // Имитируем незавершённое текстовое сообщение, записанное до перезапуска.
      PendingMediaLedger.instance.track(
        room.id,
        'm.cold.text.1',
        clientName: client.clientName,
        deviceId: client.deviceID,
        kind: 'text',
      );
      final prefs = await SharedPreferences.getInstance();
      PendingMediaLedger.instance.resetForTest();
      await PendingMediaLedger.instance.load(prefs: prefs);
      expect(PendingMediaLedger.instance.hadEntriesAtLoad, isTrue);

      final syncStatus = StreamController<SyncStatusUpdate>.broadcast();
      final textEvent = makeFailedTextEvent('m.cold.text.1');
      final retried = <String>[];

      final service = FailedSendRetryService(
        syncStatus: syncStatus.stream,
        failedMediaEvents: () async => [textEvent],
        resend: (e) async => retried.add(e.eventId),
        isForeground: () => true,
        debounce: const Duration(milliseconds: 10),
      )..start();

      // Только первый серверный sync finished — без onForegroundResumed и без error!
      syncStatus.add(const SyncStatusUpdate(SyncStatus.finished));
      await Future<void>.delayed(const Duration(milliseconds: 60));

      expect(retried, ['m.cold.text.1']);
      service.dispose();
      await syncStatus.close();
    });

    test('P0-4: отмена после POST /upload блокирует PUT /send по tombstone на уровне HTTP-клиента', () async {
      var putSendCalls = 0;
      final inner = _SimpleClient((req) async {
        if (req.method == 'PUT') putSendCalls++;
        return http.StreamedResponse(Stream.value('{"event_id":"\$1"}'.codeUnits), 200);
      });
      final httpClient = UploadProgressHttpClient(inner);
      const txid = 'tx_cancel_before_put';

      await PendingMediaLedger.instance.markCanceledAsync(txid);
      await UploadStallGuard.runWithTxid(txid, () async {
        final putReq = http.Request(
          'PUT',
          Uri.parse('https://example.org/_matrix/client/v3/rooms/!r:e/send/m.room.message/$txid'),
        )..body = '{"msgtype":"m.audio"}';
        await expectLater(
          httpClient.send(putReq),
          throwsA(isA<MatrixException>()),
        );
      });
      expect(putSendCalls, 0);
    });

    test('NEW-P1-1: текстовая запись в PendingMediaLedger НЕ считается файлом (isRestorable == false)', () {
      PendingMediaLedger.instance.track(
        room.id,
        'm.text.nonfile',
        clientName: client.clientName,
        deviceId: client.deviceID,
        kind: 'text',
      );
      expect(PendingMediaLedger.instance.isRestorable('m.text.nonfile'), isFalse);
    });

    test('NEW-P0-1: ошибка чтения/парсинга журнала НЕ запускает очистку outbox и НЕ удаляет файлы', () async {
      final tmp = await Directory.systemTemp.createTemp('laba3373_corrupt');
      try {
        PendingOutboxStore.instance.resetForTest();
        PendingOutboxStore.instance.directoryOverride = () async => tmp;
        final saved = await PendingOutboxStore.instance.save(
          'tx_keep_me',
          Uint8List.fromList([1, 2, 3, 4]),
        );
        expect(saved, isTrue);

        // Битый JSON в SharedPreferences → load не должен чистить outbox!
        SharedPreferences.setMockInitialValues({
          PendingMediaLedger.prefsKey: '{not valid json',
        });
        PendingMediaLedger.instance.resetForTest();
        await PendingMediaLedger.instance.load();
        expect(PendingMediaLedger.instance.loaded, isFalse);
        await Future<void>.delayed(const Duration(milliseconds: 20));

        final readBack = await PendingOutboxStore.instance.read('tx_keep_me');
        expect(readBack.bytes, Uint8List.fromList([1, 2, 3, 4]));
      } finally {
        PendingOutboxStore.instance.resetForTest();
        await tmp.delete(recursive: true);
      }
    });
  });
}

class _SimpleClient extends http.BaseClient {
  _SimpleClient(this.handler);
  final Future<http.StreamedResponse> Function(http.BaseRequest) handler;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) => handler(request);
}

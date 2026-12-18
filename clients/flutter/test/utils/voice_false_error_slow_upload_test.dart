// ledger:RL-voice-false-error-slow-upload
//
// Жалоба 26.11 (сборка 3818): «перестали отправляться голосовые» — голосовое
// 12:12 с «!», хотя сервер доставил его в 12:14:55. Конструктор `Event` SDK
// переводит sending-событие старше `sendTimelineEventTimeout` в error, если
// txid нет в `room.sendingQueueEventsByTxId`, а `sendFileEvent` кладёт txid
// туда только после заливки. Ложный error → параллельный повтор → поздняя
// ошибка первой попытки оставляет пузырь-зомби с «!». Здесь — настоящий
// `Room.sendFileEvent` + FakeMatrixApi с таймаутом 1 с вместо 30 с.

// ignore_for_file: depend_on_referenced_packages

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:matrix/matrix.dart';

import 'package:liza/utils/failed_send_retry_service.dart';
import 'package:liza/utils/pending_send_echo.dart';
import 'package:liza/utils/resend_failed_media.dart';

import '../sdk_upgrade/sdk_adapter.dart';
import 'test_client.dart';

const _roomId = '!1234:fakeServer.notExisting';
const _timeout = Duration(seconds: 1);
const _pastTimeout = Duration(milliseconds: 1500);

/// Первая заливка ждёт [gate]; при [failFirstAfterGate] она падает сетевой
/// ошибкой (как «context canceled» MMR через ~80 с у пользователя).
class _SlowUploadApi extends FakeMatrixApi {
  Completer<void>? gate;
  bool failFirstAfterGate = false;
  int uploads = 0;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (request.url.path.contains('/upload')) {
      uploads++;
      final g = gate;
      if (g != null && uploads == 1) {
        await g.future;
        if (failFirstAfterGate) {
          throw http.ClientException('context canceled');
        }
      }
    }
    return super.send(request);
  }
}

MatrixAudioFile _voice() => MatrixAudioFile(
  bytes: Uint8List.fromList([1, 2, 3]),
  name: 'voice.m4a',
  mimeType: 'audio/mp4',
);

MatrixFile _doc() =>
    MatrixFile(bytes: Uint8List.fromList([4, 5, 6]), name: 'doc.pdf');

void main() {
  late _SlowUploadApi api;
  late Client client;
  late Room room;

  Future<Event?> local(String txid) => client.database.getEventById(txid, room);

  /// Прочитать событие так, как его читает рендер пузыря, и дать
  /// fire-and-forget записи конструктора `Event` дойти до БД.
  Future<EventStatus?> renderedStatus(String txid) async {
    await room.getEventById(txid);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    return (await local(txid))?.status;
  }

  void uploadOk(String name) =>
      api.api['POST']!['/media/v3/upload?filename=$name'] = (_) => {
        'content_uri': 'mxc://example.com/$name',
      };

  setUp(() async {
    api = _SlowUploadApi();
    client = await prepareTestClient(
      loggedIn: true,
      httpClient: api,
      sendTimelineEventTimeout: _timeout,
    );
    client.backgroundSync = false;
    room = await seedRoom(
      client,
      _roomId,
      timeline: [
        rawEvent(
          type: EventTypes.Message,
          sender: '@bob:example.invalid',
          content: {'msgtype': 'm.text', 'body': 'привет'},
        ),
      ],
    );
    FailedMediaResender.resetForTest();
  });

  tearDown(() => client.dispose(closeDatabase: true));

  for (final (label, file) in [('голосовое', _voice()), ('файл', _doc())]) {
    test('$label: заливка дольше таймаута не даёт ложный «!», txid в очереди '
        'только пока отправка жива AC:RL-voice-false-error-slow-upload/1 '
        'AC:RL-voice-false-error-slow-upload/2', () async {
      uploadOk(file.name);
      api.gate = Completer<void>();
      const txid = 'tx-slow';
      final send = sendFileEventWithPendingBytes(room, file, txid: txid);
      await Future<void>.delayed(_pastTimeout);

      expect(room.sendingQueueEventsByTxId, contains(txid));
      expect(await renderedStatus(txid), EventStatus.sending);

      api.gate!.complete();
      final eventId = await send;
      expect(eventId, isNotNull);
      expect((await local(eventId!))?.status, EventStatus.sent);
      expect(await local(txid), isNull);
      expect(room.sendingQueueEventsByTxId, isNot(contains(txid)));
      expect(room.isSendingTxidHeld(txid), isFalse);
    });
  }

  test('вложенное удержание: попытка внутри серии не снимает txid серии '
      'AC:RL-voice-false-error-slow-upload/2', () async {
    uploadOk('doc.pdf');
    const txid = 'tx-series';
    expect(holdSendingTxid(room, txid), isNotNull);
    expect(holdSendingTxid(room, txid), isNull);
    await sendFileEventWithPendingBytes(room, _doc(), txid: txid);
    expect(room.isSendingTxidHeld(txid), isTrue);
    expect(room.sendingQueueEventsByTxId, contains(txid));
    releaseSendingTxid(room, txid);
    expect(room.isSendingTxidHeld(txid), isFalse);
    expect(room.sendingQueueEventsByTxId, isNot(contains(txid)));
  });

  test('предохранитель снимает удержание через 30 мин '
      'AC:RL-voice-false-error-slow-upload/2', () {
    var now = DateTime(2026, 11, 26, 12);
    sendingTxidHoldClock = () => now;
    addTearDown(() => sendingTxidHoldClock = DateTime.now);
    holdSendingTxid(room, 'tx-stuck');
    now = now.add(sendingTxidHoldLimit - const Duration(seconds: 1));
    expect(room.isSendingTxidHeld('tx-stuck'), isTrue);
    expect(room.sendingQueueEventsByTxId, contains('tx-stuck'));
    now = now.add(const Duration(seconds: 2));
    expect(room.isSendingTxidHeld('tx-stuck'), isFalse);
    expect(room.sendingQueueEventsByTxId, isNot(contains('tx-stuck')));
  });

  test('серия дольше 30 мин: обновлённое удержание ждущего файла живо '
      'AC:RL-voice-false-error-slow-upload/2', () {
    var now = DateTime(2026, 11, 26, 12);
    sendingTxidHoldClock = () => now;
    addTearDown(() => sendingTxidHoldClock = DateTime.now);
    final token = holdSendingTxid(room, 'tx-album-last');
    for (var i = 0; i < 3; i++) {
      now = now.add(sendingTxidHoldLimit - const Duration(minutes: 1));
      refreshSendingTxidHolds(room, ['tx-album-last', 'tx-unknown']);
    }
    expect(room.isSendingTxidHeld('tx-album-last'), isTrue);
    expect(room.isSendingTxidHeld('tx-unknown'), isFalse);
    releaseSendingTxid(room, 'tx-album-last', token);
    expect(room.isSendingTxidHeld('tx-album-last'), isFalse);
  });

  test('поздний finally первой попытки не снимает удержание повтора '
      'AC:RL-voice-false-error-slow-upload/2', () {
    var now = DateTime(2026, 11, 26, 12);
    sendingTxidHoldClock = () => now;
    addTearDown(() => sendingTxidHoldClock = DateTime.now);
    final first = holdSendingTxid(room, 'tx-long');
    now = now.add(sendingTxidHoldLimit + const Duration(seconds: 1));
    final retry = holdSendingTxid(room, 'tx-long');
    expect(retry, isNotNull);
    releaseSendingTxid(room, 'tx-long', first);
    expect(room.isSendingTxidHeld('tx-long'), isTrue);
    releaseSendingTxid(room, 'tx-long', retry);
    expect(room.isSendingTxidHeld('tx-long'), isFalse);
    expect(room.sendingQueueEventsByTxId, isNot(contains('tx-long')));
  });

  test('single-flight: ↻ и авто-досыл не стартуют, пока первая попытка жива '
      'AC:RL-voice-false-error-slow-upload/3', () async {
    uploadOk('voice.m4a');
    api.gate = Completer<void>();
    const txid = 'tx-flight';
    final send = sendFileEventWithPendingBytes(room, _voice(), txid: txid);
    await Future<void>.delayed(_pastTimeout);

    // Пузырь, успевший стать error (или устаревший Event в виджете): повтор
    // по нему не должен начинать вторую заливку.
    final shown = (await room.getEventById(txid))!;
    final stale = Event.fromMatrixEvent(
      MatrixEvent.fromJson(shown.toJson()),
      room,
      status: EventStatus.error,
    );
    expect(stale.status, EventStatus.error);
    expect(FailedMediaResender.resend(stale), ResendOutcome.alreadyInFlight);
    expect(canAutoResend(stale), isFalse);

    api.gate!.complete();
    expect(await send, isNotNull);
    expect(api.uploads, 1);
  });

  test('пре-эмит пузыря: подготовка дольше таймаута и провал — пузырь снят, '
      'не зомби с «!» AC:RL-voice-false-error-slow-upload/4', () async {
    Future<void> preEmit(String txid) => emitPendingAttachment(
      room,
      buildPendingAttachmentSync(
        roomId: room.id,
        senderId: client.userID!,
        txid: txid,
        msgtype: MessageTypes.Video,
        name: 'clip.mp4',
        info: {'mimetype': 'video/mp4', 'size': 3},
      ),
    );

    const held = 'tx-prep-held';
    holdSendingTxid(room, held);
    await preEmit(held);
    await Future<void>.delayed(_pastTimeout);
    expect(await renderedStatus(held), EventStatus.sending);
    await withdrawPendingAttachment(room, held);
    releaseSendingTxid(room, held);
    expect(await local(held), isNull);

    // Без удержания — ровно дефект: пузырь становится error, и withdraw его
    // уже не снимает.
    const bare = 'tx-prep-bare';
    await preEmit(bare);
    await Future<void>.delayed(_pastTimeout);
    expect(await renderedStatus(bare), EventStatus.error);
    await withdrawPendingAttachment(room, bare);
    expect((await local(bare))?.status, EventStatus.error);
  });

  test('настоящая ошибка заливки по-прежнему даёт «!», байты для ↻ на месте '
      'AC:RL-voice-false-error-slow-upload/5', () async {
    api.api['POST']!['/media/v3/upload?filename=voice.m4a'] = (_) => {
      'errcode': 'M_FORBIDDEN',
      'error': 'denied',
    };
    const txid = 'tx-real-error';
    await expectLater(
      sendFileEventWithPendingBytes(room, _voice(), txid: txid),
      throwsA(isA<MatrixException>()),
    );
    expect((await local(txid))?.status, EventStatus.error);
    expect(room.pendingSendFiles, contains(txid));
    expect(room.isSendingTxidHeld(txid), isFalse);
    expect(room.sendingQueueEventsByTxId, isNot(contains(txid)));
  });

  test(
    'оракул SDK: sending старше таймаута — error без txid в очереди, '
    'sending с txid в очереди AC:RL-voice-false-error-slow-upload/6',
    () async {
      Future<void> pending(String txid) => emitPendingAttachment(
        room,
        buildPendingAttachmentSync(
          roomId: room.id,
          senderId: client.userID!,
          txid: txid,
          msgtype: MessageTypes.Audio,
          name: 'voice.m4a',
          info: {'mimetype': 'audio/mp4', 'size': 3},
        ),
      );
      await pending('tx-oracle-bare');
      room.sendingQueueEventsByTxId.add('tx-oracle-queued');
      await pending('tx-oracle-queued');
      await Future<void>.delayed(_pastTimeout);
      expect(await renderedStatus('tx-oracle-bare'), EventStatus.error);
      expect(await renderedStatus('tx-oracle-queued'), EventStatus.sending);
      room.sendingQueueEventsByTxId.remove('tx-oracle-queued');
    },
  );

  test('сценарий жалобы: первая заливка рвётся после таймаута — честный «!», '
      '↻ доставляет, в ленте одно сообщение без зомби '
      'AC:RL-voice-false-error-slow-upload/7', () async {
    uploadOk('voice.m4a');
    api
      ..gate = Completer<void>()
      ..failFirstAfterGate = true;
    const txid = 'tx-complaint';
    final first = sendFileEventWithPendingBytes(room, _voice(), txid: txid);
    Object? firstError;
    unawaited(first.then((_) {}, onError: (Object e) => firstError = e));
    await Future<void>.delayed(_pastTimeout);
    expect(await renderedStatus(txid), EventStatus.sending);

    api.gate!.complete();
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(firstError, isA<http.ClientException>());
    final failed = (await room.getEventById(txid))!;
    expect(failed.status, EventStatus.error);
    expect(canAutoResend(failed), isTrue);

    expect(
      await FailedMediaResender.resendAndWait(failed),
      ResendOutcome.started,
    );
    expect(await local(txid), isNull);
    final timeline = await room.getTimeline();
    final mine = timeline.events
        .where((e) => e.senderId == client.userID)
        .toList();
    expect(mine, hasLength(1));
    expect(mine.single.status, EventStatus.sent);
  });

  test('каждый sendFileEvent в lib/ идёт через удержание txid '
      'AC:RL-voice-false-error-slow-upload/1', () {
    final call = RegExp(r'\.sendFileEvent\(');
    final hold = RegExp(r'withSendingTxidHeld\(');
    final offenders = <String>[];
    for (final entity in Directory('lib').listSync(recursive: true)) {
      if (entity is! File || !entity.path.endsWith('.dart')) continue;
      if (entity.path.endsWith('pending_send_echo.dart')) continue;
      final code = entity
          .readAsLinesSync()
          .where((l) => !l.trimLeft().startsWith('//'))
          .join('\n');
      final calls = call.allMatches(code).length;
      if (calls == 0) continue;
      if (hold.allMatches(code).length < calls) offenders.add(entity.path);
    }
    expect(offenders, isEmpty);
  });
}

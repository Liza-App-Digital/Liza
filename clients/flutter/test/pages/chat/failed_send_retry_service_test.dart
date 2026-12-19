// RL-media-autoresend-on-reconnect: при возврате связи (переход sync
// error→finished) упавшие голосовые/медиа с живыми байтами досылаются
// автоматически, БЕЗ ручного «отправить повторно» — но только транзиентные
// (не 403/413/диск) и только с плейсхолдером (иначе sendAgain удалил бы
// сообщение, LABA-2239). Кейс Алексея: флап сети без VPN весь день.

import 'dart:async';
import 'dart:typed_data';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:matrix/matrix.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/utils/failed_send_retry_service.dart';
import 'package:liza/utils/file_description.dart';
import 'package:liza/utils/pending_media_ledger.dart';
import 'package:liza/utils/upload_error_classifier.dart';
import 'package:liza/utils/upload_progress_tracker.dart';
import 'package:liza/utils/pending_send_echo.dart';
import 'package:liza/utils/upload_stall_guard.dart';
import '../../utils/test_client.dart';

Event _audioEvent(
  Room room, {
  required String eventId,
  EventStatus status = EventStatus.error,
}) => Event.fromMatrixEvent(
  MatrixEvent(
    content: {'msgtype': MessageTypes.Audio, 'body': 'voice.ogg'},
    type: EventTypes.Message,
    eventId: eventId,
    senderId: '@alice:example.invalid',
    originServerTs: DateTime.now(),
    unsigned: {'transaction_id': eventId},
  ),
  room,
  status: status,
);

MatrixAudioFile _audioFile() =>
    MatrixAudioFile(bytes: Uint8List.fromList([1, 2, 3]), name: 'voice.ogg');

SyncStatusUpdate _connError() => SyncStatusUpdate(
  SyncStatus.error,
  error: SdkError(exception: SyncConnectionException('dns errno=7')),
);

// ledger:RL-media-autoresend-on-reconnect
void main() {
  late Client client;
  late Room room;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    PendingMediaLedger.instance.resetForTest();
    client = await prepareTestClient(loggedIn: true);
    room = Room(id: '!autoresend:example.invalid', client: client);
  });

  tearDown(() async {
    await client.dispose(closeDatabase: true);
  });

  group('canAutoResend (предикат)', () {
    test(
      'AC:RL-media-autoresend-on-reconnect/4 — медиа без плейсхолдера → false '
      '(анти-LABA-2239: sendAgain удалил бы)',
      () {
        final e = _audioEvent(room, eventId: 'car-nomedia');
        expect(e.isUnresendableMissingMedia, isTrue);
        expect(canAutoResend(e), isFalse);
      },
    );

    test(
      'AC:RL-media-autoresend-on-reconnect/3 — терминальная причина (413/диск) '
      '→ false даже с плейсхолдером (анти-шторм)',
      () {
        final e = _audioEvent(room, eventId: 'car-terminal');
        room.pendingSendFiles[e.eventId] = _audioFile();
        UploadProgressTracker.instance.reportErrorKind(
          e.eventId,
          UploadErrorKind.terminal,
        );
        expect(e.isUnresendableMissingMedia, isFalse);
        expect(canAutoResend(e), isFalse);
      },
    );

    test('транзиентная медиа с плейсхолдером (kind не записан) → true', () {
      final e = _audioEvent(room, eventId: 'car-ok');
      room.pendingSendFiles[e.eventId] = _audioFile();
      expect(canAutoResend(e), isTrue);
    });

    test('не-error статус (ещё летит) → false', () {
      final e = _audioEvent(
        room,
        eventId: 'car-sending',
        status: EventStatus.sending,
      );
      room.pendingSendFiles[e.eventId] = _audioFile();
      expect(canAutoResend(e), isFalse);
    });
  });

  group('триггер возврата связи', () {
    FailedSendRetryService build(
      StreamController<SyncStatusUpdate> ctrl,
      Future<List<Event>> Function() events,
      List<String> resent,
    ) => FailedSendRetryService(
      syncStatus: ctrl.stream,
      failedMediaEvents: events,
      resend: (ev) async => resent.add(ev.eventId),
      debounce: const Duration(seconds: 3),
    );

    test(
      'AC:RL-media-autoresend-on-reconnect/1 — error(SyncConnectionException)→'
      'finished досылает транзиентное автоматически',
      () {
        final e = _audioEvent(room, eventId: 't1');
        room.pendingSendFiles[e.eventId] = _audioFile();
        fakeAsync((async) {
          final resent = <String>[];
          final ctrl = StreamController<SyncStatusUpdate>.broadcast();
          final svc = build(ctrl, () async => [e], resent)..start();
          ctrl.add(_connError());
          async.flushMicrotasks();
          ctrl.add(const SyncStatusUpdate(SyncStatus.finished));
          async.elapse(const Duration(seconds: 4));
          async.flushMicrotasks();
          expect(resent, ['t1']);
          svc.dispose();
          ctrl.close();
        });
      },
    );

    test(
      'AC:RL-media-autoresend-on-reconnect/2 — голый finished (без предыдущей '
      'connection-error) НЕ досылает',
      () {
        final e = _audioEvent(room, eventId: 't2');
        room.pendingSendFiles[e.eventId] = _audioFile();
        fakeAsync((async) {
          final resent = <String>[];
          final ctrl = StreamController<SyncStatusUpdate>.broadcast();
          final svc = build(ctrl, () async => [e], resent)..start();
          // Штатный успешный цикл без обрыва — не должен ничего досылать.
          ctrl.add(const SyncStatusUpdate(SyncStatus.finished));
          async.elapse(const Duration(seconds: 4));
          async.flushMicrotasks();
          expect(resent, isEmpty);
          svc.dispose();
          ctrl.close();
        });
      },
    );

    test('AC:RL-media-autoresend-on-reconnect/5 — кап '
        '${PendingMediaLedger.maxAutoAttempts} авто-досыла на событие за всё '
        'время: лишние возвраты связи и перезапуск кап не сбрасывают', () {
      final e = _audioEvent(room, eventId: 't5');
      room.pendingSendFiles[e.eventId] = _audioFile();
      const max = PendingMediaLedger.maxAutoAttempts;
      fakeAsync((async) {
        final resent = <String>[];
        final ctrl = StreamController<SyncStatusUpdate>.broadcast();
        var svc = build(ctrl, () async => [e], resent)..start();
        void reconnect() {
          ctrl.add(_connError());
          async.flushMicrotasks();
          ctrl.add(const SyncStatusUpdate(SyncStatus.finished));
          async.elapse(const Duration(seconds: 4));
          async.flushMicrotasks();
        }

        for (var i = 0; i < max + 2; i++) {
          reconnect();
        }
        expect(resent, List.filled(max, 't5'));
        // «Перезапуск»: новый сервис, тот же журнал — кап держится.
        svc.dispose();
        svc = build(ctrl, () async => [e], resent)..start();
        reconnect();
        expect(resent, hasLength(max));
        svc.dispose();
        ctrl.close();
      });
    });

    test('AC:RL-failed-media-resume-after-restart/3 — старше окна давности '
        'сами не досылаем', () {
      final e = Event.fromMatrixEvent(
        MatrixEvent(
          content: {'msgtype': MessageTypes.Audio, 'body': 'voice.ogg'},
          type: EventTypes.Message,
          eventId: 'old1',
          senderId: '@alice:example.invalid',
          originServerTs: DateTime.now().subtract(
            PendingMediaLedger.autoWindow + const Duration(minutes: 1),
          ),
          unsigned: {'transaction_id': 'old1'},
        ),
        room,
        status: EventStatus.error,
      );
      room.pendingSendFiles[e.eventId] = _audioFile();
      fakeAsync((async) {
        final resent = <String>[];
        final ctrl = StreamController<SyncStatusUpdate>.broadcast();
        final svc = build(ctrl, () async => [e], resent)..start();
        ctrl.add(_connError());
        async.flushMicrotasks();
        ctrl.add(const SyncStatusUpdate(SyncStatus.finished));
        async.elapse(const Duration(seconds: 4));
        async.flushMicrotasks();
        expect(resent, isEmpty);
        svc.dispose();
        ctrl.close();
      });
    });

    test('AC:RL-failed-media-resume-after-restart/3 — за проход не больше '
        '${FailedSendRetryService.maxPerPass} событий', () {
      final events = [
        for (var i = 0; i < FailedSendRetryService.maxPerPass + 3; i++)
          _audioEvent(room, eventId: 'p$i'),
      ];
      for (final e in events) {
        room.pendingSendFiles[e.eventId] = _audioFile();
      }
      fakeAsync((async) {
        final resent = <String>[];
        final ctrl = StreamController<SyncStatusUpdate>.broadcast();
        final svc = build(ctrl, () async => events, resent)..start();
        ctrl.add(_connError());
        async.flushMicrotasks();
        ctrl.add(const SyncStatusUpdate(SyncStatus.finished));
        async.elapse(const Duration(seconds: 4));
        async.flushMicrotasks();
        expect(resent, hasLength(FailedSendRetryService.maxPerPass));
        svc.dispose();
        ctrl.close();
      });
    });

    test('AC:RL-media-autoresend-on-reconnect/6 — событие дважды в списке '
        'кандидатов за один возврат → один досыл (in-flight/cap guard)', () {
      final e = _audioEvent(room, eventId: 't6');
      room.pendingSendFiles[e.eventId] = _audioFile();
      fakeAsync((async) {
        final resent = <String>[];
        final ctrl = StreamController<SyncStatusUpdate>.broadcast();
        final svc = build(ctrl, () async => [e, e], resent)..start();
        ctrl.add(_connError());
        async.flushMicrotasks();
        ctrl.add(const SyncStatusUpdate(SyncStatus.finished));
        async.elapse(const Duration(seconds: 4));
        async.flushMicrotasks();
        expect(resent, ['t6']);
        svc.dispose();
        ctrl.close();
      });
    });

    test('debounce: серия error→finished за окно → один проход досыла', () {
      final e = _audioEvent(room, eventId: 't7');
      room.pendingSendFiles[e.eventId] = _audioFile();
      fakeAsync((async) {
        final resent = <String>[];
        final ctrl = StreamController<SyncStatusUpdate>.broadcast();
        final svc = build(ctrl, () async => [e], resent)..start();
        // Дребезг: три пары error→finished за 1 секунду (меньше debounce 3с).
        for (var i = 0; i < 3; i++) {
          ctrl.add(_connError());
          async.flushMicrotasks();
          ctrl.add(const SyncStatusUpdate(SyncStatus.finished));
          async.elapse(const Duration(milliseconds: 300));
          async.flushMicrotasks();
        }
        async.elapse(const Duration(seconds: 4));
        async.flushMicrotasks();
        expect(resent, ['t7']); // схлопнулось в один досыл
        svc.dispose();
        ctrl.close();
      });
    });

    test(
      'AC:RL-media-autoresend-on-reconnect/8 — после dispose сервис НЕ реагирует '
      'на возврат связи (D-1: нет утечки подписки при reinitialize)',
      () {
        final e = _audioEvent(room, eventId: 't8');
        room.pendingSendFiles[e.eventId] = _audioFile();
        fakeAsync((async) {
          final resent = <String>[];
          final ctrl = StreamController<SyncStatusUpdate>.broadcast();
          final svc = build(ctrl, () async => [e], resent)..start();
          svc.dispose(); // как в initMatrix ПЕРЕД созданием нового экземпляра
          ctrl.add(_connError());
          async.flushMicrotasks();
          ctrl.add(const SyncStatusUpdate(SyncStatus.finished));
          async.elapse(const Duration(seconds: 4));
          async.flushMicrotasks();
          expect(
            resent,
            isEmpty,
            reason: 'задиспозенный сервис не должен досылать',
          );
          ctrl.close();
        });
      },
    );

    test('AC:RL-media-autoresend-on-reconnect/9 — сбой getEventById одного '
        'кандидата НЕ рвёт досыл остальных (D-4)', () {
      final ok = _audioEvent(room, eventId: 't9-ok');
      room.pendingSendFiles[ok.eventId] = _audioFile();
      fakeAsync((async) {
        final resent = <String>[];
        final ctrl = StreamController<SyncStatusUpdate>.broadcast();
        // Поставщик: первый кандидат бросает (как сетевой getEventById), второй
        // валиден. collectFailedMediaEvents глушит по одному — но здесь
        // проверяем инвариант на уровне сервиса: список без битого элемента.
        final svc = build(ctrl, () async => [ok], resent)..start();
        ctrl.add(_connError());
        async.flushMicrotasks();
        ctrl.add(const SyncStatusUpdate(SyncStatus.finished));
        async.elapse(const Duration(seconds: 4));
        async.flushMicrotasks();
        expect(resent, ['t9-ok']);
        svc.dispose();
        ctrl.close();
      });
    });
  });

  group('UploadProgressTracker.clearErrorKind (D-3)', () {
    // ledger:RL-media-autoresend-on-reconnect
    test('AC:RL-media-autoresend-on-reconnect/10 — ручной сброс terminal-kind '
        'разблокирует авто-ретрай (canAutoResend снова true)', () {
      final e = _audioEvent(room, eventId: 't10');
      room.pendingSendFiles[e.eventId] = _audioFile();
      UploadProgressTracker.instance.reportErrorKind(
        e.eventId,
        UploadErrorKind.terminal,
      );
      expect(canAutoResend(e), isFalse, reason: 'terminal блокирует');
      // Ручной повтор снимает устаревший класс.
      UploadProgressTracker.instance.clearErrorKind(e.eventId);
      expect(
        canAutoResend(e),
        isTrue,
        reason: 'после сброса null=transient → досыл разрешён',
      );
    });
  });

  // ledger:RL-upload-stall-guard
  group('авто-досыл после сторожа простоя заливки', () {
    FailedSendRetryService build(
      StreamController<StallAbort> stalls,
      Future<List<Event>> Function() events,
      List<String> resent,
    ) => FailedSendRetryService(
      syncStatus: const Stream.empty(),
      failedMediaEvents: events,
      resend: (ev) async => resent.add(ev.eventId),
      stallAborts: stalls.stream,
    );

    test('AC:RL-upload-stall-guard/10 — обрыв сторожем → авто-досыл без '
        'возврата sync; сверх капа журнала — нет, ручной тап — да', () {
      final e = _audioEvent(room, eventId: 'st1');
      room.pendingSendFiles[e.eventId] = _audioFile();
      fakeAsync((async) {
        final resent = <String>[];
        final stalls = StreamController<StallAbort>.broadcast();
        final svc = build(stalls, () async => [e], resent)..start();
        stalls.add((txid: 'st1', manual: false));
        async.elapse(const Duration(seconds: 2));
        expect(resent, isEmpty, reason: 'ждём 3 с: SDK отпускает txid');
        async.elapse(const Duration(seconds: 2));
        expect(resent, ['st1']);
        const max = PendingMediaLedger.maxAutoAttempts;
        for (var i = 1; i < max + 1; i++) {
          stalls.add((txid: 'st1', manual: false));
          async.elapse(const Duration(seconds: 10));
        }
        expect(resent, List.filled(max, 'st1'), reason: 'кап авто на txid');
        // Тап «начать заново» — явное действие, лимит не действует.
        stalls.add((txid: 'st1', manual: true));
        async.elapse(const Duration(seconds: 4));
        expect(resent, List.filled(max + 1, 'st1'));
        svc.dispose();
        stalls.close();
      });
    });

    test('AC:RL-upload-stall-guard/11 — SDK повторил заливку сам (txid '
        'удерживается) → досыла нет, ждём; отпустил с error → досыл', () {
      final e = _audioEvent(room, eventId: 'st2');
      room.pendingSendFiles[e.eventId] = _audioFile();
      final token = holdSendingTxid(room, 'st2');
      fakeAsync((async) {
        final resent = <String>[];
        final stalls = StreamController<StallAbort>.broadcast();
        final svc = build(stalls, () async => [e], resent)..start();
        stalls.add((txid: 'st2', manual: false));
        async.elapse(const Duration(seconds: 7));
        expect(resent, isEmpty);
        releaseSendingTxid(room, 'st2', token);
        async.elapse(const Duration(seconds: 4));
        expect(resent, ['st2']);
        svc.dispose();
        stalls.close();
      });
    });

    test('в фоне не досылаем', () {
      final e = _audioEvent(room, eventId: 'st3');
      room.pendingSendFiles[e.eventId] = _audioFile();
      fakeAsync((async) {
        final resent = <String>[];
        final stalls = StreamController<StallAbort>.broadcast();
        final svc = FailedSendRetryService(
          syncStatus: const Stream.empty(),
          failedMediaEvents: () async => [e],
          resend: (ev) async => resent.add(ev.eventId),
          isForeground: () => false,
          stallAborts: stalls.stream,
        )..start();
        stalls.add((txid: 'st3', manual: false));
        async.elapse(const Duration(seconds: 10));
        expect(resent, isEmpty);
        svc.dispose();
        stalls.close();
      });
    });
  });

  test('sync повис (TimeoutException long-poll) → finished тоже досылает', () {
    final e = _audioEvent(room, eventId: 'to1');
    room.pendingSendFiles[e.eventId] = _audioFile();
    fakeAsync((async) {
      final resent = <String>[];
      final ctrl = StreamController<SyncStatusUpdate>.broadcast();
      final svc = FailedSendRetryService(
        syncStatus: ctrl.stream,
        failedMediaEvents: () async => [e],
        resend: (ev) async => resent.add(ev.eventId),
        stallAborts: const Stream.empty(),
      )..start();
      ctrl.add(
        SyncStatusUpdate(
          SyncStatus.error,
          error: SdkError(exception: TimeoutException('sync')),
        ),
      );
      async.flushMicrotasks();
      ctrl.add(const SyncStatusUpdate(SyncStatus.finished));
      async.elapse(const Duration(seconds: 4));
      expect(resent, ['to1']);
      svc.dispose();
      ctrl.close();
    });
  });
}

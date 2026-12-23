// ledger:RL-failed-media-resume-after-restart
// Живой пузырь `Message` после ПЕРЕЗАПУСКА: память пуста, остались журнал на
// диске и байты в кэше SDK. Человек видит «Ждёт сети» (а не «!»), тап досылает
// те же байты.
//
// ignore_for_file: depend_on_referenced_packages

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';
import 'package:matrix/src/models/timeline_chunk.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/config/setting_keys.dart';
import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat/events/message.dart';
import 'package:liza/utils/pending_media_ledger.dart';
import 'package:liza/utils/pending_send_echo.dart';
import 'package:liza/utils/resend_failed_media.dart';
import 'package:liza/utils/upload_stall_guard.dart';
import 'package:liza/widgets/matrix.dart' as liza_matrix;

import '../../utils/test_client.dart';

class _TestMatrixState extends liza_matrix.MatrixState {
  _TestMatrixState(this._client);
  final Client _client;
  @override
  Client get client => _client;
}

class _Room extends Room {
  _Room({required super.client}) : super(id: '!resume:example.invalid');
  final sent = <(String?, List<int>)>[];

  @override
  Future<String?> sendFileEvent(
    MatrixFile file, {
    String? txid,
    Event? inReplyTo,
    String? editEventId,
    int? shrinkImageMaxDimension,
    MatrixImageFile? thumbnail,
    Map<String, dynamic>? extraContent,
    String? threadRootEventId,
    String? threadLastEventId,
    bool displayPendingEvent = true,
  }) async {
    sent.add((txid, file.bytes));
    return '\$done';
  }
}

const _txid = 'txn-restart';

const _kinds = <String, Map<String, Object?>>{
  'голосовое': {
    'msgtype': 'm.audio',
    'body': 'voice.ogg',
    'filename': 'voice.ogg',
    'org.matrix.msc3245.voice': <String, Object?>{},
    'info': {'mimetype': 'audio/ogg', 'duration': 42000},
  },
  'файл': {
    'msgtype': 'm.file',
    'body': 'a.pdf',
    'filename': 'a.pdf',
    'info': {'mimetype': 'application/pdf', 'size': 4},
  },
  'фото': {
    'msgtype': 'm.image',
    'body': 'a.png',
    'filename': 'a.png',
    'info': {'mimetype': 'image/png', 'size': 4, 'w': 200, 'h': 150},
  },
  'видео': {
    'msgtype': 'm.video',
    'body': 'a.mp4',
    'filename': 'a.mp4',
    'info': {'mimetype': 'video/mp4', 'size': 4, 'w': 200, 'h': 150},
  },
};

void main() {
  late Client client;
  late _Room room;
  late Directory files;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await AppSettings.init(loadWebConfigFile: false);
    PendingMediaLedger.instance.resetForTest();
    FailedMediaResender.resetForTest();
    UploadStallGuard.resetForTest();
    files = await Directory.systemTemp.createTemp('liza-resume-render-');
    client = await prepareTestClient(
      loggedIn: true,
      fileStorageLocation: files.uri,
    );
    room = _Room(client: client);
    await PendingMediaLedger.instance.load();
    UploadStallGuard.setSyncDown('c', true);
    // Постер видео ищет временный каталог — нативного плагина на host нет.
    TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (_) async => files.path,
        );
  });

  tearDown(() async {
    UploadStallGuard.resetForTest();
    await Future<void>.delayed(const Duration(milliseconds: 100));
    await client.dispose(closeDatabase: true);
    await files.delete(recursive: true);
  });

  /// Отправка упала, приложение закрыли и открыли: в памяти ничего.
  Future<Event> restarted(
    WidgetTester tester,
    String kind, {
    required bool bytesOnDisk,
    int attempts = 0,
  }) async {
    await tester.runAsync(() async {
      PendingMediaLedger.instance.track(room.id, _txid);
      for (var i = 0; i < attempts; i++) {
        PendingMediaLedger.instance.countAutoAttempt(_txid);
      }
      if (bytesOnDisk) {
        await client.database.storeFile(
          Uri(scheme: 'cache', host: 'file', path: _txid),
          Uint8List.fromList([4, 2, 4, 2]),
          DateTime.now().millisecondsSinceEpoch,
        );
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
      PendingMediaLedger.instance.resetForTest();
      await PendingMediaLedger.instance.load();
    });
    expect(room.pendingSendFiles, isEmpty);
    return Event(
      type: EventTypes.Message,
      eventId: _txid,
      senderId: client.userID!,
      originServerTs: DateTime.now(),
      room: room,
      status: EventStatus.error,
      unsigned: {'transaction_id': _txid},
      content: _kinds[kind]!,
    );
  }

  Future<void> pumpMessage(WidgetTester tester, Event event) async {
    final timeline = Timeline(
      room: room,
      chunk: TimelineChunk(events: [event]),
    );
    final scrollController = ScrollController();
    addTearDown(scrollController.dispose);
    await tester.runAsync(() async {
      await tester.pumpWidget(
        MaterialApp(
          locale: const Locale('ru'),
          localizationsDelegates: L10n.localizationsDelegates,
          supportedLocales: L10n.supportedLocales,
          home: Provider<liza_matrix.MatrixState>.value(
            value: _TestMatrixState(client),
            child: Scaffold(
              body: ListView(
                controller: scrollController,
                children: [
                  Message(
                    event,
                    timeline: timeline,
                    scrollController: scrollController,
                    colors: const [Colors.grey, Colors.blue],
                    onSelect: (_) {},
                    onInfoTab: (_) {},
                    scrollToEventId: (_) {},
                    onSwipe: () {},
                    onMention: () {},
                    onEdit: () {},
                    enterThread: null,
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump(const Duration(milliseconds: 500));
    });
  }

  final waiting = find.text('Ждёт сети');
  final failMark = find.byIcon(Icons.error);

  Future<void> unmount(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(minutes: 2));
  }

  for (final kind in _kinds.keys) {
    testWidgets('AC:RL-failed-media-resume-after-restart/1 — $kind после '
        'перезапуска: «Ждёт сети» без «!», тап досылает те же байты', (
      tester,
    ) async {
      final event = await restarted(tester, kind, bytesOnDisk: true);
      await pumpMessage(tester, event);
      expect(waiting, findsOneWidget);
      expect(failMark, findsNothing);

      await tester.tap(find.byKey(const ValueKey('send-waiting-for-network')));
      for (var i = 0; i < 10 && room.sent.isEmpty; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(room.sent.map((s) => s.$1), [_txid]);
      expect(room.sent.single.$2, [4, 2, 4, 2]);
      await unmount(tester);
    });

    testWidgets('AC:RL-failed-media-resume-after-restart/2 — $kind: байтов нет '
        '→ после тапа «!», вечного «Ждёт сети» нет', (tester) async {
      final event = await restarted(tester, kind, bytesOnDisk: false);
      await pumpMessage(tester, event);
      await tester.tap(find.byKey(const ValueKey('send-waiting-for-network')));
      for (var i = 0; i < 10; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await tester.pump(const Duration(milliseconds: 100));
      }
      // Та же перерисовка, что прилетает от следующего sync.
      await unmount(tester);
      await pumpMessage(tester, event);
      expect(waiting, findsNothing);
      expect(failMark, findsOneWidget);
      expect(room.sent, isEmpty);
      await unmount(tester);
    });
  }

  testWidgets('AC:RL-failed-media-resume-after-restart/3 — три авто-попытки до '
      'перезапуска помнятся: «!», а не «Ждёт сети»', (tester) async {
    final event = await restarted(
      tester,
      'голосовое',
      bytesOnDisk: true,
      attempts: PendingMediaLedger.maxAutoAttempts,
    );
    await pumpMessage(tester, event);
    expect(waiting, findsNothing);
    expect(failMark, findsOneWidget);
    await unmount(tester);
  });
}

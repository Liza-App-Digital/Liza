// ledger:RL-send-waiting-network-status
// Живой пузырь `Message` у УПАВШЕГО медиа: что написано человеку — «Ждёт сети»
// (досыл подхватит сам) или «!» (нужны руки).
//
// ignore_for_file: depend_on_referenced_packages

import 'dart:typed_data';

import 'package:flutter/material.dart';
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
import 'package:liza/utils/upload_error_classifier.dart';
import 'package:liza/utils/upload_progress_tracker.dart';
import 'package:liza/utils/upload_stall_guard.dart';
import 'package:liza/widgets/matrix.dart' as liza_matrix;

import '../../utils/test_client.dart';

class _TestMatrixState extends liza_matrix.MatrixState {
  _TestMatrixState(this._client);
  final Client _client;
  @override
  Client get client => _client;
}

const _txid = 'txn-wait';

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
};

void main() {
  late Client client;
  late Room room;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await AppSettings.init(loadWebConfigFile: false);
    PendingMediaLedger.instance.resetForTest();
    UploadStallGuard.resetForTest();
    client = await prepareTestClient(loggedIn: true);
    room = Room(id: '!wait:example.invalid', client: client);
    await PendingMediaLedger.instance.load();
    room.pendingSendFiles[_txid] = MatrixFile(
      bytes: Uint8List.fromList([1]),
      name: 'x',
    );
  });

  tearDown(() async {
    UploadStallGuard.resetForTest();
    UploadProgressTracker.instance.clearErrorKind(_txid);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    await client.dispose(closeDatabase: true);
  });

  Event failed(String kind, {DateTime? ts}) => Event(
    type: EventTypes.Message,
    eventId: _txid,
    senderId: client.userID!,
    originServerTs: ts ?? DateTime.now(),
    room: room,
    status: EventStatus.error,
    unsigned: {'transaction_id': _txid},
    content: _kinds[kind]!,
  );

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

  Future<void> expectFailMark(WidgetTester tester) async {
    expect(waiting, findsNothing);
    expect(failMark, findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(minutes: 2));
  }

  for (final kind in _kinds.keys) {
    testWidgets('AC:RL-send-waiting-network-status/1 — $kind: sync жив → «!», '
        'лёг → «Ждёт сети», вернулся → «!»', (tester) async {
      await pumpMessage(tester, failed(kind));
      expect(waiting, findsNothing);
      expect(failMark, findsOneWidget);

      UploadStallGuard.setSyncDown('c', true);
      await tester.pump();
      expect(waiting, findsOneWidget);
      expect(failMark, findsNothing);

      UploadStallGuard.setSyncDown('c', false);
      // Гистерезис подписи сторожа — несколько секунд.
      await tester.pump(const Duration(seconds: 5));
      await expectFailMark(tester);
    });

    testWidgets('AC:RL-send-waiting-network-status/2 — $kind: терминальная '
        'ошибка → «!» и при лежащем sync', (tester) async {
      UploadStallGuard.setSyncDown('c', true);
      UploadProgressTracker.instance.reportErrorKind(
        _txid,
        UploadErrorKind.terminal,
      );
      await pumpMessage(tester, failed(kind));
      await expectFailMark(tester);
    });

    testWidgets('AC:RL-send-waiting-network-status/3 — $kind: кап попыток '
        'исчерпан → «!»', (tester) async {
      UploadStallGuard.setSyncDown('c', true);
      for (var i = 0; i < PendingMediaLedger.maxAutoAttempts; i++) {
        PendingMediaLedger.instance.countAutoAttempt(_txid);
      }
      await pumpMessage(tester, failed(kind));
      await expectFailMark(tester);
    });
  }

  testWidgets('AC:RL-send-waiting-network-status/3 — старше 24 ч → «!»', (
    tester,
  ) async {
    UploadStallGuard.setSyncDown('c', true);
    await pumpMessage(
      tester,
      failed(
        'голосовое',
        ts: DateTime.now().subtract(const Duration(hours: 25)),
      ),
    );
    await expectFailMark(tester);
  });
}

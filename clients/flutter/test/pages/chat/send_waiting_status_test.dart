// ledger:RL-laba3012-voice-send
// Страж РЕАЛЬНОГО виджета Message: своё сообщение в `sending`, заливка которого
// стоит без прогресса > 10 с (или sync в сетевой ошибке), пишет «Ждёт сети»
// вместо голого спиннера; тап — оборвать текущий заход («начать заново»).
//
// ignore_for_file: depend_on_referenced_packages

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';
import 'package:matrix/src/models/timeline_chunk.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/config/setting_keys.dart';
import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat/events/message.dart';
import 'package:liza/pages/chat/events/send_waiting_status.dart';
import 'package:liza/utils/upload_stall_guard.dart';
import 'package:liza/widgets/matrix.dart' as liza_matrix;

import '../../utils/test_client.dart';

class _TestMatrixState extends liza_matrix.MatrixState {
  _TestMatrixState(this._client);
  final Client _client;
  @override
  Client get client => _client;
}

void main() {
  late Client client;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await AppSettings.init(loadWebConfigFile: false);
    client = await prepareTestClient(loggedIn: true);
    UploadStallGuard.resetForTest();
  });

  tearDown(() async {
    UploadStallGuard.resetForTest();
    await Future<void>.delayed(const Duration(milliseconds: 100));
    await client.dispose(closeDatabase: true);
  });

  Event sending(Room room, String txid, {DateTime? ts}) => Event(
    type: EventTypes.Message,
    eventId: txid,
    senderId: client.userID!,
    originServerTs: ts ?? DateTime.now(),
    room: room,
    status: EventStatus.sending,
    unsigned: {'transaction_id': txid},
    content: {'msgtype': 'm.text', 'body': 'привет'},
  );

  Future<void> pumpMessage(WidgetTester tester, Event event) async {
    final timeline = Timeline(
      room: event.room,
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
              body: ListView.builder(
                reverse: true,
                controller: scrollController,
                itemCount: 1,
                itemBuilder: (context, i) => Message(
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
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await tester.pump();
    });
  }

  final waiting = find.text('Ждёт сети');

  testWidgets(
    'AC:RL-laba3012-voice-send/34 — заливка без прогресса 10 с → «Ждёт сети», '
    'прогресс → подпись снимается не раньше 3 с; тап рвёт заход',
    (tester) async {
      final room = Room(id: '!w:example.invalid', client: client);
      await pumpMessage(tester, sending(room, 'w1'));
      expect(waiting, findsNothing);

      final watch = UploadStallGuard.watch(txid: 'w1', size: 100000);
      await tester.pump(const Duration(seconds: 9));
      expect(waiting, findsNothing, reason: 'короткая пауза — не мигаем');
      await tester.pump(const Duration(seconds: 2));
      expect(waiting, findsOneWidget);

      final aborts = <StallAbort>[];
      final sub = UploadStallGuard.onStallAbort.listen(aborts.add);
      await tester.tap(find.byKey(const ValueKey('send-waiting-for-network')));
      await tester.pump(const Duration(seconds: 1));
      expect(aborts.single, (txid: 'w1', manual: true));
      expect(watch.aborted, isTrue);
      // Не await: future отмены broadcast-подписки завершается вне фейковой
      // зоны testWidgets, и следующий pump повисает навсегда.
      unawaited(sub.cancel());

      watch.onError(Exception('aborted'));
      await tester.pump();
      expect(waiting, findsNothing);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'гистерезис: прогресс пошёл через 1 с после показа — подпись держится до 3 с',
    (tester) async {
      final room = Room(id: '!w2:example.invalid', client: client);
      await pumpMessage(tester, sending(room, 'w2'));
      final watch = UploadStallGuard.watch(txid: 'w2', size: 100000);
      await tester.pump(const Duration(seconds: 11));
      expect(waiting, findsOneWidget);
      watch.onChunk(65536);
      await tester.pump(const Duration(seconds: 1));
      expect(waiting, findsOneWidget);
      await tester.pump(const Duration(seconds: 2));
      expect(waiting, findsNothing);
      watch.onResponse(200);
      await tester.pumpWidget(const SizedBox());
    },
  );

  test(
    'sync в сетевой ошибке: sending старше 10 с — «Ждёт сети», моложе — нет',
    () {
      final room = Room(id: '!w3:example.invalid', client: client);
      final now = DateTime.now();
      final old = sending(
        room,
        'w3',
        ts: now.subtract(const Duration(seconds: 11)),
      );
      final fresh = sending(room, 'w4', ts: now);
      expect(isSendWaitingForNetwork(old, now: now), isFalse);
      UploadStallGuard.setSyncDown('c', true);
      expect(isSendWaitingForNetwork(old, now: now), isTrue);
      expect(isSendWaitingForNetwork(fresh, now: now), isFalse);
    },
  );
}

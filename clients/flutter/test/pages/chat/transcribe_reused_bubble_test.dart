// Страж «ошибка расшифровки не всплывает тостом в чужом пузыре»
// (RL-laba3012-voice-send, AC-24, П15 прокурора LABA-3012).
//
// Опрос задачи расшифровки длится до минут. За это время элемент списка с тем
// же ключом может переехать на другое голосовое (локальное эхо → серверный id,
// переиспользование при прокрутке). Раньше `catch` в `_onTranscribe` показывал
// тост без сверки события: человек читал «ошибку сервера» про пузырь, который
// он не трогал. Рендерится РЕАЛЬНЫЙ `AudioPlayerWidget`, сеть сервиса подменена
// `debugFetch`.
//
// Red-proof (2026-12-11): без сверки `widget.event.eventId == event.eventId` в
// `catch` тест «чужой пузырь» краснеет (SnackBar найден).

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:matrix/matrix.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat/events/audio_player.dart';
import 'package:liza/utils/journey.dart';
import 'package:liza/utils/transcription_service.dart';
import 'package:liza/widgets/app_toast.dart';
import 'package:liza/widgets/matrix.dart';

import '../../utils/test_client.dart';

// Страж реестра регрессии: ledger:RL-laba3012-voice-send
void main() {
  late Client client;
  late Room room;
  late SharedPreferences store;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    client = await prepareTestClient(loggedIn: true);
    client.backgroundSync = false;
    client.rooms.clear();
    room = Room(id: '!group:example.invalid', client: client);
    store = await SharedPreferences.getInstance();
  });

  tearDown(() async {
    await client.dispose(closeDatabase: true);
  });

  Event audio(String id) => Event(
    eventId: id,
    senderId: '@me:example.invalid',
    originServerTs: DateTime.now().subtract(const Duration(minutes: 1)),
    type: EventTypes.Message,
    content: {
      'msgtype': MessageTypes.Audio,
      'body': 'voice.ogg',
      'url': 'mxc://x/$id',
      'org.matrix.msc3245.voice': <String, dynamic>{},
      'info': {'duration': 8000, 'size': 4200, 'mimetype': 'audio/ogg'},
    },
    room: room,
  );

  Future<void> drain(WidgetTester tester) async {
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  /// Один «слот» списка с постоянным ключом — состояние пузыря переживает
  /// смену события, как при переиспользовании элемента.
  Future<ValueNotifier<Event>> pumpSlot(
    WidgetTester tester,
    Event first,
    Future<String> Function(Event e) fetch,
  ) async {
    late MatrixState matrix;
    final shown = ValueNotifier<Event>(first);
    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('ru'),
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        home: Matrix(
          clients: [client],
          store: store,
          child: Builder(
            builder: (context) {
              matrix = Matrix.of(context);
              return Scaffold(
                body: ValueListenableBuilder<Event>(
                  valueListenable: shown,
                  builder: (context, e, _) => SizedBox(
                    width: 320,
                    child: AudioPlayerWidget(
                      e,
                      key: const ValueKey('slot'),
                      color: Colors.black,
                      linkColor: Colors.blue,
                      fontSize: 14,
                    ),
                  ),
                ),
              );
            },
          ),
        ),
      ),
    );
    await drain(tester);
    Journey.sink = null;
    matrix.transcriptionService.debugFetch = fetch;
    return shown;
  }

  const busy = TranscriptionException(
    TranscriptionErrorKind.server,
    'Сервер вернул ошибку (500)',
    statusCode: 500,
  );

  testWidgets(
    'AC-24: пузырь переехал на другое голосовое — ошибка прежнего не даёт '
    'ни тоста, ни спиннера новому — AC:RL-laba3012-voice-send/24',
    (tester) async {
      final gate = Completer<String>();
      final shown = await pumpSlot(tester, audio('\$a'), (_) => gate.future);

      await tester.tap(find.byIcon(Icons.text_fields_outlined));
      await tester.pump();
      expect(find.byIcon(Icons.text_fields_outlined), findsNothing);

      shown.value = audio('\$b');
      await tester.pump();
      gate.completeError(busy);
      await drain(tester);

      expect(find.byType(AppToastPill), findsNothing);
      expect(find.byType(SnackBar), findsNothing);
      expect(find.byIcon(Icons.text_fields_outlined), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 10));
    },
  );

  testWidgets('AC-24 (контроль): тот же пузырь — тост об ошибке показывается — '
      'AC:RL-laba3012-voice-send/24', (tester) async {
    final gate = Completer<String>();
    await pumpSlot(tester, audio('\$a'), (_) => gate.future);

    await tester.tap(find.byIcon(Icons.text_fields_outlined));
    await tester.pump();
    gate.completeError(busy);
    await drain(tester);

    expect(find.byType(AppToastPill), findsOneWidget);
    expect(find.text('Ошибка сервера. Попробуйте позже.'), findsOneWidget);
    expect(find.byIcon(Icons.text_fields_outlined), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 10));
  });
}

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/config/setting_keys.dart';
import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat/events/message.dart';
import 'package:liza/pages/chat/events/message_bubble_row.dart';
import 'package:liza/pages/chat/events/reply_content.dart';
import 'package:liza/utils/channel_peek.dart';
import 'package:liza/utils/matrix_sdk_extensions/history_import_event.dart';
import 'package:liza/widgets/matrix.dart';
import '../../utils/test_client.dart';

class _MatrixWithClient extends MatrixState {
  @override
  final Client client;

  _MatrixWithClient(this.client);
}

void main() {
  testWidgets('Импорт сохраняет видимое авторство и показывает членство', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    await AppSettings.init(loadWebConfigFile: false);
    final client = (await tester.runAsync(
      () => prepareTestClient(loggedIn: true),
    ))!;
    addTearDown(client.dispose);
    final room = Room(
      id: '!history-target:example.invalid',
      client: client,
      membership: Membership.join,
    );
    const anna = '@anna:example.invalid';
    final self = client.userID!;
    Event copy({
      required String author,
      required String name,
      required bool joined,
      String sender = '@history:example.invalid',
    }) => Event(
      eventId: r'$copy',
      senderId: sender,
      room: room,
      originServerTs: DateTime(2026, 12, 3),
      type: EventTypes.Message,
      unsigned: {
        'ru.liza.history_import.author': {'user_id': author, 'joined': joined},
      },
      content: {
        'msgtype': MessageTypes.Text,
        'body': 'Перенесённое сообщение',
        historyImportEventKey: {
          'operation_id': 'test-import',
          'mode': 'archive',
          'kind': 'event',
          'author_name': name,
        },
      },
    );
    final scroll = ScrollController();
    addTearDown(scroll.dispose);
    tester.view.physicalSize = const Size(320, 700);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    Future<void> render(Event event, {required bool highlight}) async {
      final timeline = buildPeekTimeline(room, [event])..cancelSubscriptions();
      const legacyKey = 'ru.liza.history_import.highlight';
      room.roomAccountData[legacyKey] = BasicEvent(
        type: legacyKey,
        content: {'enabled': highlight},
      );
      await tester.pumpWidget(
        MaterialApp(
          locale: const Locale('ru'),
          localizationsDelegates: L10n.localizationsDelegates,
          supportedLocales: L10n.supportedLocales,
          builder: (context, child) => Provider<MatrixState>.value(
            value: _MatrixWithClient(client),
            child: child!,
          ),
          home: Scaffold(
            body: ListView(
              controller: scroll,
              children: [
                Message(
                  event,
                  onSelect: (_) {},
                  onInfoTab: (_) {},
                  scrollToEventId: (_) {},
                  onSwipe: () {},
                  onMention: () {},
                  onEdit: () {},
                  enterThread: null,
                  timeline: timeline,
                  scrollController: scroll,
                  colors: const [Colors.white, Colors.white],
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    final absent = copy(author: anna, name: 'Анна Котова', joined: false);
    await render(absent, highlight: true);
    expect(find.text('Анна Котова · из истории'), findsOneWidget);
    expect(find.text('Не в этой группе'), findsOneWidget);
    expect(find.byIcon(Icons.person_off_outlined), findsOneWidget);
    // AC:RL-private-history-import/25
    expect(find.text('Архив'), findsNothing);
    expect(find.byIcon(Icons.check_rounded), findsNothing);

    await render(absent, highlight: false);
    expect(find.text('Анна Котова · из истории'), findsOneWidget);
    expect(find.text('Не в этой группе'), findsOneWidget);
    expect(
      find.text('Перенесённое сообщение', findRichText: true),
      findsOneWidget,
    );
    // AC:RL-private-history-import/33
    expect(find.text('Архив'), findsNothing);

    await render(
      copy(author: self, name: 'Павел', joined: true),
      highlight: false,
    );
    final ownRow = tester.widget<MessageBubbleRow>(
      find.byType(MessageBubbleRow),
    );
    expect(ownRow.mainAxisAlignment, MainAxisAlignment.end);
    expect(find.textContaining('из истории'), findsNothing);
    expect(find.text('Не в этой группе'), findsNothing);

    room.setState(
      User(anna, room: room, membership: 'join', displayName: 'Анна'),
    );
    await render(absent, highlight: true);
    expect(find.text('Анна'), findsOneWidget);
    expect(find.text('Анна Котова · из истории'), findsNothing);
    expect(find.text('Не в этой группе'), findsNothing);

    await render(
      copy(author: anna, name: 'Анна', joined: true, sender: self),
      highlight: false,
    );
    final incomingRow = tester.widget<MessageBubbleRow>(
      find.byType(MessageBubbleRow),
    );
    expect(incomingRow.mainAxisAlignment, MainAxisAlignment.start);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'AC:RL-private-history-import/70 Импортированные аудио целевого чата рендерятся как голосовые и без liza_history_import в цитате',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      await AppSettings.init(loadWebConfigFile: false);
      final client = (await tester.runAsync(
        () => prepareTestClient(loggedIn: true),
      ))!;
      addTearDown(client.dispose);
      final room = Room(
        id: '!kOtmRlJufxfxAMFvoZ:synapse.liza.laba.prodamus.tech',
        client: client,
        membership: Membership.join,
      );
      const daniel = '@daniel:example.invalid';
      room.setState(
        User(
          daniel,
          room: room,
          membership: 'join',
          displayName: 'Даниэль Фурман',
        ),
      );
      final voiceEvent = Event(
        eventId: r'$imported-voice',
        senderId: '@liza_history_import:example.invalid',
        room: room,
        originServerTs: DateTime(2026, 12, 24),
        type: EventTypes.Message,
        unsigned: const {
          'ru.liza.history_import.author': {
            'user_id': daniel,
            'joined': true,
          },
        },
        content: const {
          'msgtype': MessageTypes.Audio,
          'body': 'voice.ogg',
          'url': 'mxc://example.invalid/voice-liza-history',
          'info': {'mimetype': 'audio/ogg', 'duration': 28000},
          historyImportEventKey: {
            'operation_id': 'op-legacy',
            'mode': 'timeline',
            'kind': 'event',
          },
        },
      );
      final timeline = buildPeekTimeline(room, [voiceEvent])
        ..cancelSubscriptions();
      final scroll = ScrollController();
      addTearDown(scroll.dispose);
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        MaterialApp(
          locale: const Locale('ru'),
          localizationsDelegates: L10n.localizationsDelegates,
          supportedLocales: L10n.supportedLocales,
          builder: (context, child) => Provider<MatrixState>.value(
            value: _MatrixWithClient(client),
            child: child!,
          ),
          home: Scaffold(
            body: ListView(
              controller: scroll,
              children: [
                Message(
                  voiceEvent,
                  onSelect: (_) {},
                  onInfoTab: (_) {},
                  scrollToEventId: (_) {},
                  onSwipe: () {},
                  onMention: () {},
                  onEdit: () {},
                  enterThread: null,
                  timeline: timeline,
                  scrollController: scroll,
                  colors: const [Colors.white, Colors.white],
                ),
                ReplyContent(voiceEvent, timeline: timeline),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(voiceEvent.isVoiceAudioEvent, isTrue);
      // Кнопка расшифровки голосового показывается только для voice messages.
      expect(find.byIcon(Icons.mic_none_outlined), findsOneWidget);
      expect(
        find.textContaining('00:28 - Голосовое сообщение от Даниэль Фурман'),
        findsOneWidget,
      );
      expect(find.textContaining('liza_history_import'), findsNothing);
      expect(tester.takeException(), isNull);
    },
    variant: const TargetPlatformVariant({
      TargetPlatform.iOS,
      TargetPlatform.android,
      TargetPlatform.macOS,
      TargetPlatform.windows,
    }),
  );
}

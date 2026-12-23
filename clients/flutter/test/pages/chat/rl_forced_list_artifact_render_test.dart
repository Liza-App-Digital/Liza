// ledger:RL-forced-list-artifact
// Настоящие пузырь (MessageContent → HtmlMessage) и строка списка чатов
// (ChatListItem): одиночный маркер виден литералом, а не буллетом.

// ignore_for_file: depend_on_referenced_packages

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';
import 'package:matrix/src/models/timeline_chunk.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/config/setting_keys.dart';
import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat/events/html_message.dart';
import 'package:liza/pages/chat/events/message_content.dart';
import 'package:liza/pages/chat_list/chat_list_item.dart';
import 'package:liza/widgets/matrix.dart';

import '../../utils/test_client.dart';

const _partner = '@partner:example.invalid';

// formatted_body — то, что отдаёт markdown отправителя на строку-маркер.
const _cases = {
  '+': '<ul>\n<li></li>\n</ul>\n',
  '-': '<ul>\n<li></li>\n</ul>\n',
  '*': '<ul>\n<li></li>\n</ul>\n',
  '1.': '<ol>\n<li></li>\n</ol>\n',
  '+ да': '<ul>\n<li>да</li>\n</ul>\n',
  '1) раз': '<ol>\n<li>раз</li>\n</ol>\n',
};

void main() {
  late Client client;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await AppSettings.init(loadWebConfigFile: false);
    client = await prepareTestClient(loggedIn: true);
    client.backgroundSync = false;
  });
  tearDown(() => client.dispose(closeDatabase: true));

  Event message(String body, String html) {
    final room = Room(id: '!dm:example.invalid', client: client);
    client.rooms.add(room);
    client.accountData['m.direct'] = BasicEvent(
      type: 'm.direct',
      content: {
        _partner: [room.id],
      },
    );
    room.setState(
      Event(
        eventId: r'$m',
        senderId: _partner,
        originServerTs: DateTime(2026),
        type: EventTypes.RoomMember,
        stateKey: _partner,
        content: const {'membership': 'join', 'displayname': 'Партнёр'},
        room: room,
      ),
    );
    return room.lastEvent = Event(
      eventId: r'$msg',
      senderId: _partner,
      originServerTs: DateTime(2026, 1, 2),
      type: EventTypes.Message,
      content: {
        'msgtype': 'm.text',
        'body': body,
        'format': 'org.matrix.custom.html',
        'formatted_body': html,
      },
      room: room,
    );
  }

  Future<void> pump(WidgetTester tester, Widget child) async {
    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('ru'),
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        home: Matrix(
          clients: [client],
          store: AppSettings.store,
          child: Scaffold(body: child),
        ),
      ),
    );
    for (var i = 0; i < 3; i++) {
      await tester.pump(const Duration(seconds: 1));
    }
  }

  Future<void> unmount(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(minutes: 1));
  }

  for (final MapEntry(key: body, value: html) in _cases.entries) {
    testWidgets('пузырь: «$body» виден как набран', (tester) async {
      final event = message(body, html);
      await pump(
        tester,
        Center(
          child: MessageContent(
            event,
            timeline: Timeline(
              room: event.room,
              chunk: TimelineChunk(events: [event]),
            ),
            textColor: Colors.black,
            linkColor: Colors.blue,
            borderRadius: BorderRadius.circular(12),
            selected: false,
          ),
        ),
      );
      final shown = tester
          .widgetList<RichText>(
            find.descendant(
              of: find.byType(HtmlMessage),
              matching: find.byType(RichText),
            ),
          )
          .map((w) => w.text.toPlainText())
          .join('\n')
          .trim();
      expect(shown, body);
      await unmount(tester);
    });

    testWidgets('список чатов: превью «$body» без буллета', (tester) async {
      final event = message(body, html);
      await pump(tester, ChatListItem(event.room, onTap: () {}));
      expect(find.text(body), findsOneWidget);
      expect(find.textContaining('•'), findsNothing);
      await unmount(tester);
    });
  }
}

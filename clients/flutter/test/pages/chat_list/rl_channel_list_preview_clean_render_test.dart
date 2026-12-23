// ledger:RL-channel-list-preview-clean
// Настоящий ChatListItem: в превью канала нет служебных событий.

// ignore_for_file: depend_on_referenced_packages

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/config/setting_keys.dart';
import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat_list/chat_list_item.dart';
import 'package:liza/widgets/matrix.dart';

import '../../utils/test_client.dart';

const _author = '@author:example.invalid';

void main() {
  late Client client;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await AppSettings.init(loadWebConfigFile: false);
    client = await prepareTestClient(loggedIn: true);
    client.backgroundSync = false;
  });
  tearDown(() => client.dispose(closeDatabase: true));

  Event event(
    Room room,
    String type,
    Map<String, Object?> content, {
    String? stateKey,
    bool redacted = false,
  }) => Event(
    eventId: '\$${type.hashCode}-$redacted',
    senderId: _author,
    originServerTs: DateTime(2026, 1, 2),
    type: type,
    content: content,
    stateKey: stateKey,
    unsigned: redacted
        ? {
            'redacted_because': {
              'type': EventTypes.Redaction,
              'event_id': r'$redaction',
              'sender': _author,
              'origin_server_ts': 3000,
              'content': const <String, Object?>{},
            },
          }
        : null,
    room: room,
  );

  Room room({required bool channel}) {
    final room = Room(id: '!room:example.invalid', client: client);
    client.rooms.add(room);
    room.setState(
      event(room, EventTypes.RoomCreate, {
        if (channel) 'com.liza.chat.type': 'channel',
      }, stateKey: ''),
    );
    room.setState(
      event(room, EventTypes.RoomName, {'name': 'Новости'}, stateKey: ''),
    );
    room.setState(
      event(room, EventTypes.RoomMember, {
        'membership': 'join',
        'displayname': 'Мерчант Розенталь',
      }, stateKey: _author),
    );
    return room;
  }

  /// Все тексты строки, кроме названия чата и времени.
  Future<String> preview(WidgetTester tester, Room room) async {
    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('ru'),
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        home: Matrix(
          clients: [client],
          store: AppSettings.store,
          child: Scaffold(body: ChatListItem(room, onTap: () {})),
        ),
      ),
    );
    for (var i = 0; i < 3; i++) {
      await tester.pump(const Duration(seconds: 1));
    }
    expect(find.text('Новости'), findsOneWidget);
    final texts = tester
        .widgetList<RichText>(
          find.descendant(
            of: find.byType(ChatListItem),
            matching: find.byType(RichText),
          ),
        )
        .map((w) => w.text.toPlainText())
        .join('\n');
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(minutes: 1));
    return texts;
  }

  final service = <String, Event Function(Room)>{
    'смена аватара': (r) => event(r, EventTypes.RoomAvatar, {
      'url': 'mxc://example.invalid/a',
    }, stateKey: ''),
    'смена имени': (r) =>
        event(r, EventTypes.RoomName, {'name': 'Новости'}, stateKey: ''),
    'вступление': (r) => event(r, EventTypes.RoomMember, {
      'membership': 'join',
      'displayname': 'Мерчант Розенталь',
    }, stateKey: _author),
    'удалённый пост': (r) =>
        event(r, EventTypes.Message, const {}, redacted: true),
  };

  for (final MapEntry(key: kind, value: build) in service.entries) {
    testWidgets('канал: $kind не попадает в превью '
        'AC:RL-channel-list-preview-clean/2', (tester) async {
      final r = room(channel: true);
      r.lastEvent = build(r);
      final texts = await preview(tester, r);
      expect(texts, contains('Пока нет сообщений'));
      expect(texts, isNot(contains('Мерчант')));
    });
  }

  testWidgets('канал: обычный пост виден в превью '
      'AC:RL-channel-list-preview-clean/2', (tester) async {
    final r = room(channel: true);
    r.lastEvent = event(r, EventTypes.Message, {
      'msgtype': 'm.text',
      'body': 'свежий пост',
    });
    expect(await preview(tester, r), contains('свежий пост'));
  });

  testWidgets('обычный чат: служебное событие по-прежнему в превью', (
    tester,
  ) async {
    final r = room(channel: false);
    r.lastEvent = service['смена аватара']!(r);
    final texts = await preview(tester, r);
    expect(texts, isNot(contains('Пока нет сообщений')));
    expect(texts, contains('Мерчант'));
  });
}

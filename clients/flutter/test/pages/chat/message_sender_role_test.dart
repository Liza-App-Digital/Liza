// ledger:RL-company-menu-and-members
// ignore_for_file: depend_on_referenced_packages

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';
import 'package:matrix/src/models/timeline_chunk.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/config/setting_keys.dart';
import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat/events/message.dart';
import 'package:liza/widgets/matrix.dart' as liza_matrix;
import 'package:liza/widgets/member_room_role.dart';

import '../../utils/test_client.dart';

class _MatrixState extends liza_matrix.MatrixState {
  _MatrixState(this.client);

  @override
  final Client client;
}

void main() {
  late Client client;
  setUp(() async {
    client = await prepareTestClient(loggedIn: true);
  });
  tearDown(() async {
    // Даём завершиться запросам профилей из FutureBuilder перед закрытием БД.
    await Future<void>.delayed(const Duration(milliseconds: 100));
    await client.dispose(closeDatabase: true);
  });

  testWidgets(
    'Обычная группа: имя без роли комнаты, «Р» только для разработчика '
    'AC:RL-company-menu-and-members/9 AC:RL-company-menu-and-members/10',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      await AppSettings.init(loadWebConfigFile: false);
      final matrix = _MatrixState(client);
      final roles = matrix.userRoleService;
      final viewer = client.userID!;
      roles.applyOwnAccountData(viewer, {'role': 'user'});
      final room = Room(id: '!team:example.invalid', client: client);
      const authors = {
        '@owner:example.invalid': (
          'Александр',
          100,
          'Обновление уже доступно?',
        ),
        '@admin:example.invalid': ('Анна', 99, 'Да, можно проверить'),
        '@moderator:example.invalid': ('Даниэль', 50, 'Спасибо, всё работает'),
      };
      final time = DateTime(2026, 12, 28, 16, 14);
      room.setState(
        Event(
          type: EventTypes.RoomPowerLevels,
          eventId: r'$levels',
          room: room,
          senderId: authors.keys.first,
          originServerTs: time,
          stateKey: '',
          content: {
            'users': {for (final a in authors.entries) a.key: a.value.$2},
          },
        ),
      );
      final events = <Event>[];
      for (final entry in authors.entries) {
        final sender = entry.key;
        final (name, level, body) = entry.value;
        roles.applyOwnAccountData(sender, {
          'role': level == 50 ? 'moderator' : 'admin',
          if (level != 99) 'extra_roles': ['developer'],
        });
        room.setState(
          Event(
            type: EventTypes.RoomMember,
            eventId: 'member-$sender',
            room: room,
            senderId: sender,
            stateKey: sender,
            originServerTs: time,
            content: {'membership': 'join', 'displayname': name},
          ),
        );
        expect(room.getPowerLevelByUserId(sender).level, level);
        events.add(
          Event(
            type: EventTypes.Message,
            eventId: 'message-$sender',
            room: room,
            senderId: sender,
            originServerTs: time.add(Duration(minutes: events.length)),
            content: {'msgtype': 'm.text', 'body': body},
          ),
        );
      }
      final timeline = Timeline(
        room: room,
        chunk: TimelineChunk(events: events.reversed.toList()),
      );
      final controller = ScrollController();
      addTearDown(controller.dispose);
      await tester.runAsync(() async {
        await tester.pumpWidget(
          MaterialApp(
            locale: const Locale('ru'),
            localizationsDelegates: L10n.localizationsDelegates,
            supportedLocales: L10n.supportedLocales,
            home: Provider<liza_matrix.MatrixState>.value(
              value: matrix,
              child: Scaffold(
                body: ListView(
                  controller: controller,
                  children: [
                    for (final event in events)
                      Message(
                        event,
                        timeline: timeline,
                        scrollController: controller,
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
        await tester.idle();
        await tester.pump();
      });
      await tester.pump();

      void checkHeaders({required bool developer}) {
        for (final a in authors.values) {
          expect(find.text(a.$1), findsOneWidget);
        }
        expect(find.byType(MemberRoomRole), findsNothing);
        for (final label in ['Владелец', 'Администратор', 'Модератор']) {
          expect(find.text(label), findsNothing);
        }
        expect(find.text('Р'), findsNWidgets(developer ? 2 : 0));
      }

      checkHeaders(developer: false);
      roles.applyOwnAccountData(viewer, {
        'role': 'user',
        'extra_roles': ['developer'],
      });
      await tester.pump();
      checkHeaders(developer: true);
      roles.applyOwnAccountData(viewer, {'role': 'user'});
      await tester.pump();
      checkHeaders(developer: false);
    },
    variant: TargetPlatformVariant(const {
      TargetPlatform.android,
      TargetPlatform.iOS,
      TargetPlatform.macOS,
      TargetPlatform.windows,
    }),
  );
}

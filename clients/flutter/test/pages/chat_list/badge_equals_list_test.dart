// Число на иконке приложения равно числу ярких строк во «Все» списка чатов
// (LABA-3009). Раньше иконка считала комнаты своим предикатом, список — своим:
// компании (вступленные пространства) и каналы у не-разработчика шли в иконку,
// но строк в списке не имели («в доке 2, в списке пусто»), а строка с серверным
// счётчиком после квитанции на последнем событии держала «1», которой не было
// на иконке.
//
// Страж рендерит НАСТОЯЩИЙ UnreadBubble каждой строки и считает яркие пилюли по
// цвету декорации — не реплику предиката.
//
// ledger:RL-badge-equals-list
// ledger:RL-etalon-unread-badge
// guard.render:real-widget

// ignore_for_file: depend_on_referenced_packages

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';

import 'package:liza/pages/chat_list/chat_list.dart';
import 'package:liza/pages/chat_list/unread_bubble.dart';
import 'package:liza/utils/app_badge.dart';
import 'package:liza/utils/chat_topology.dart';
import 'package:liza/utils/personal_archive.dart';
import 'package:liza/utils/unread_dot.dart';

import '../../utils/test_client.dart';

void main() {
  late Client client;

  setUp(() async {
    client = await prepareTestClient(loggedIn: true);
    client.backgroundSync = false;
    await client.abortSync();
  });

  tearDown(() async {
    await client.dispose(closeDatabase: true);
  });

  Future<void> join(
    String roomId, {
    Map<String, dynamic> createContent = const {},
    int notif = 0,
    int highlight = 0,
  }) => client.handleSync(
    SyncUpdate(
      nextBatch: 'b-$roomId',
      rooms: RoomsUpdate(
        join: {
          roomId: JoinedRoomUpdate(
            unreadNotifications: UnreadNotificationCounts(
              notificationCount: notif,
              highlightCount: highlight,
            ),
            state: [
              MatrixEvent(
                type: EventTypes.RoomCreate,
                eventId: '\$create-$roomId',
                senderId: '@alice:example.invalid',
                originServerTs: DateTime.fromMillisecondsSinceEpoch(1000),
                content: createContent,
                stateKey: '',
              ),
            ],
            timeline: TimelineUpdate(
              events: [
                MatrixEvent(
                  type: EventTypes.Message,
                  eventId: '\$msg-$roomId',
                  senderId: '@alice:example.invalid',
                  originServerTs: DateTime.fromMillisecondsSinceEpoch(2000),
                  content: const {'msgtype': 'm.text', 'body': 'привет'},
                ),
              ],
            ),
          ),
        },
      ),
    ),
  );

  Future<void> invite(String roomId) => client.handleSync(
    SyncUpdate(
      nextBatch: 'b-inv-$roomId',
      rooms: RoomsUpdate(
        invite: {
          roomId: InvitedRoomUpdate(
            inviteState: [
              StrippedStateEvent(
                type: EventTypes.RoomCreate,
                senderId: '@alice:example.invalid',
                content: const {},
                stateKey: '',
              ),
            ],
          ),
        },
      ),
    ),
  );

  Future<void> setRole(String role) => client.handleSync(
    SyncUpdate(
      nextBatch: 'b-role-$role',
      accountData: [
        BasicEvent(type: ownRoleAccountDataType, content: {'role': role}),
      ],
    ),
  );

  /// Набор из жалоб и прод-замера 11.12: обычный непрочитанный, упоминание,
  /// компания с непрочитанным (+2 у Саши), канал и обсуждение (у не-разработчика
  /// скрыты), прочитанный на другом устройстве (квитанция на последнем, сервер
  /// держит 1), Stories, приглашение.
  Future<void> seed() async {
    await join('!group:example.invalid', notif: 2);
    await join('!mention:example.invalid', notif: 1, highlight: 1);
    await join(
      '!company:example.invalid',
      createContent: {'type': 'm.space'},
      notif: 3,
    );
    await join(
      '!channel:example.invalid',
      createContent: {'com.liza.chat.type': 'channel'},
      notif: 1,
    );
    await join(
      '!discussion:example.invalid',
      createContent: {'com.liza.chat.type': 'channel_discussion'},
      notif: 1,
    );
    await join('!readelsewhere:example.invalid', notif: 1);
    client
        .getRoomById('!readelsewhere:example.invalid')!
        .receiptState = LatestReceiptState.fromJson({
      'global': {
        'latest': {'e': '\$msg-!readelsewhere:example.invalid', 'ts': 3000},
        'others': <String, dynamic>{},
      },
    });
    await join(
      '!stories:example.invalid',
      createContent: {'com.liza.chat.type': 'stories'},
      notif: 2,
    );
    await invite('!invite:example.invalid');
  }

  /// Строки вкладки «Все» тем же конвейером, что `ChatListController`.
  List<Room> allChatsRows() => client.rooms
      .where((r) => !r.isHiddenChat)
      .where((r) => roomVisibleForRole(r, isDeveloper: ownIsDeveloper(client)))
      .where(
        (r) => roomMatchesFilter(
          r,
          ActiveFilter.allChats,
          isBotOrAi: (_) => false,
        ),
      )
      .toList();

  /// Сколько строк рисуют ЯРКУЮ пилюлю/точку (цвет primary или error).
  Future<int> brightRendered(WidgetTester tester, List<Room> rows) async {
    final theme = ThemeData();
    await tester.pumpWidget(
      MaterialApp(
        theme: theme,
        home: Scaffold(
          body: SingleChildScrollView(
            child: Column(
              children: [
                for (final r in rows)
                  KeyedSubtree(
                    key: ValueKey(r.id),
                    child: UnreadBubble(room: r),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    var bright = 0;
    for (final r in rows) {
      final box = tester.widget<AnimatedContainer>(
        find.descendant(
          of: find.byKey(ValueKey(r.id)),
          matching: find.byType(AnimatedContainer),
        ),
      );
      final color = (box.decoration! as BoxDecoration).color;
      final visible = box.constraints?.maxHeight != 0;
      if (visible &&
          (color == theme.colorScheme.primary ||
              color == theme.colorScheme.error)) {
        bright++;
      }
    }
    await tester.pumpWidget(const SizedBox.shrink());
    return bright;
  }

  for (final role in ['user', 'developer']) {
    // AC:RL-badge-equals-list/1
    testWidgets('AC-1 [$role]: число на иконке = ярких строк во «Все»', (
      tester,
    ) async {
      await tester.runAsync(() async {
        await setRole(role);
        await seed();
      });
      final rows = allChatsRows();
      final bright = await brightRendered(tester, rows);
      expect(AppBadge.visibleUnreadCount(client), bright);
      // Та же сумма, что у иконки, — и через единый предикат строки.
      expect(rows.where((r) => UnreadDotState.of(r).unread).length, bright);
    });
  }

  // AC:RL-badge-equals-list/2
  testWidgets('AC-2: компания и канал (у user) не дают числа на иконке', (
    tester,
  ) async {
    await tester.runAsync(() async {
      await setRole('user');
      await seed();
    });
    for (final id in [
      '!company:example.invalid',
      '!channel:example.invalid',
      '!discussion:example.invalid',
      '!stories:example.invalid',
    ]) {
      final room = client.getRoomById(id)!;
      expect(room.countsTowardAppBadge, isFalse, reason: id);
      expect(room.visibleInChatList, isFalse, reason: id);
    }
    // У разработчика канал виден в списке — и потому считается.
    await tester.runAsync(() => setRole('developer'));
    expect(
      client.getRoomById('!channel:example.invalid')!.countsTowardAppBadge,
      isTrue,
    );
  });

  // AC:RL-badge-equals-list/3
  testWidgets(
    'AC-3: прочитанный на другом устройстве — ни «1» в строке, ни в иконке',
    (tester) async {
      await tester.runAsync(seed);
      final room = client.getRoomById('!readelsewhere:example.invalid')!;
      expect(room.notificationCount, 1);
      final dot = UnreadDotState.of(room);
      expect(dot.unread, isFalse);
      expect(dot.count, isNull);
      expect(room.countsTowardAppBadge, isFalse);
      expect(await brightRendered(tester, [room]), 0);
      expect(find.text('1'), findsNothing);
    },
  );

  // AC:RL-badge-equals-list/4
  testWidgets('AC-4: в App Group уходит множество комнат, равное числу', (
    tester,
  ) async {
    await tester.runAsync(seed);
    final ids = AppBadge.badgeRoomIds(client);
    expect(ids.length, AppBadge.visibleUnreadCount(client));
    expect(ids, contains('!group:example.invalid'));
    expect(ids, contains('!invite:example.invalid'));
    expect(ids, isNot(contains('!company:example.invalid')));
    expect(ids, isNot(contains('!readelsewhere:example.invalid')));
  });

  // AC:RL-badge-equals-list/5
  test(
    'AC-5: роль читается из account_data (виден фоновому изоляту)',
    () async {
      expect(ownIsDeveloper(client), isFalse);
      await setRole('developer');
      expect(ownIsDeveloper(client), isTrue);
      await client.handleSync(
        SyncUpdate(
          nextBatch: 'b-extra',
          accountData: [
            BasicEvent(
              type: ownRoleAccountDataType,
              content: {
                'role': 'user',
                'extra_roles': ['developer'],
              },
            ),
          ],
        ),
      );
      expect(ownIsDeveloper(client), isTrue);
      await setRole('user');
      expect(ownIsDeveloper(client), isFalse);
    },
  );

  // AC:RL-etalon-unread-badge/6
  test('AC-6: разбивка «лишнего» у сервера — по причинам, без id', () async {
    await setRole('user');
    final base = AppBadge.excludedBreakdown(client);
    await seed();
    final b = AppBadge.excludedBreakdown(client);
    expect(b['x_space']! - base['x_space']!, 1);
    // Канал и обсуждение: у user их строк нет.
    expect(b['x_role']! - base['x_role']!, 2);
    expect(b['x_hidden']! - base['x_hidden']!, 1);
    expect(b['x_read']! - base['x_read']!, 1);
  });

  // ledger:RL-personal-archive
  testWidgets('AC:RL-personal-archive/14 чат в архиве не даёт числа на иконке и '
      'компании, а строка в «Архиве» индикатор сохраняет', (tester) async {
    const loud = '!group:example.invalid';
    const muted = '!mention:example.invalid';
    await tester.runAsync(() async {
      await seed();
      await client.handleSync(
        SyncUpdate(
          nextBatch: 'b-archive',
          accountData: [
            BasicEvent(
              type: 'm.push_rules',
              content: {
                'global': {
                  'room': [
                    {
                      'rule_id': muted,
                      'default': false,
                      'enabled': true,
                      'actions': <Object?>[],
                    },
                  ],
                },
              },
            ),
          ],
          rooms: RoomsUpdate(
            join: {
              for (final id in [loud, muted])
                id: JoinedRoomUpdate(
                  accountData: [
                    BasicEvent(
                      type: 'm.tag',
                      content: {
                        'tags': {
                          personalArchiveTag: {'ts': 2000},
                        },
                      },
                    ),
                  ],
                ),
            },
          ),
        ),
      );
    });
    final rooms = [for (final id in [loud, muted]) client.getRoomById(id)!];
    expect(rooms.first.pushRuleState, PushRuleState.notify); // sanity
    expect(rooms.last.pushRuleState, PushRuleState.mentionsOnly); // sanity
    for (final room in rooms) {
      expect(isPersonallyArchived(room), isTrue, reason: room.id);
      expect(room.countsTowardAppBadge, isFalse, reason: room.id);
    }
    final rows = allChatsRows().where((r) => !isPersonallyArchived(r)).toList();
    expect(
      AppBadge.visibleUnreadCount(client),
      await brightRendered(tester, rows),
    );
    // Экран «Архив» и поиск рисуют те же строки.
    expect(await brightRendered(tester, rooms), 2);

    final snapshot = AppBadge.badgeSnapshot(client);
    expect(snapshot['rooms'], isNot(contains(loud)));
    // Новое сообщение вернёт чат в список → NSE прибавит единицу.
    expect(snapshot['excluded'], isNot(contains(loud)));
    // Заглушённый останется в архиве → пуш число не меняет.
    expect(snapshot['excluded'], contains(muted));
    // Stories из набора и два архивных.
    expect(AppBadge.excludedBreakdown(client)['x_hidden'], 3);
  });
}

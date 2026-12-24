// ignore_for_file: depend_on_referenced_packages

import 'package:fake_async/fake_async.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat_list/chat_list.dart';
import 'package:liza/pages/chat_list/unread_bubble.dart';
import 'package:matrix/matrix.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:liza/config/setting_keys.dart';

import 'package:liza/utils/journey.dart';
import 'package:liza/utils/news_audience.dart';
import 'package:liza/utils/news_poll.dart';
import 'package:liza/utils/read_marker_logic.dart';
import 'package:liza/utils/read_receipt_outbox.dart';
import 'package:liza/utils/unread_dot.dart';

import 'media_qoe_test_support.dart';
import 'test_client.dart';

/// ledger:RL-etalon-unread-dot
///
/// Попытка — чат, открытый с точкой и долистанный до новейших. До 04.12 датчик
/// сканировал все комнаты и выдавал 135 из 147 ложных `stale`: скрытые Stories и
/// правдивые точки заглушённых/m.notice-чатов, которые человек не открывал.
void _markUnread(Room room) => room.roomAccountData['m.marked_unread'] =
    BasicEvent(type: 'm.marked_unread', content: {'unread': true});

void _readUpTo(Room room, String eventId) =>
    room.roomAccountData['m.fully_read'] = BasicEvent(
      type: 'm.fully_read',
      content: {'event_id': eventId},
    );

void _ownReceipt(Room room, String eventId) =>
    room.receiptState.global.latestOwnReceipt = LatestReceiptStateData(
      eventId,
      1,
    );

Event _message(Room room, String id, {String type = EventTypes.Message}) =>
    Event(
      eventId: id,
      senderId: '@other:example.invalid',
      originServerTs: DateTime.fromMillisecondsSinceEpoch(5000),
      type: type,
      content: {'msgtype': 'm.text', 'body': 'hi'},
      room: room,
    );

class _ReadRoom extends Room {
  _ReadRoom({required super.id, required super.client});
  final markers = <String>[];
  @override
  Future<void> markUnread(bool unread) async {
    if (unread) {
      _markUnread(this);
    } else {
      roomAccountData.remove('m.marked_unread');
    }
  }

  @override
  Future<void> setReadMarker(
    String? eventId, {
    String? mRead,
    bool? public,
  }) async {
    expect(mRead, eventId);
    markers.add(eventId!);
    _ownReceipt(this, eventId);
  }
}

void main() {
  late Client client;
  late RecordingSink sink;
  late Room room;

  setUp(() async {
    client = await prepareTestClient(loggedIn: true);
    sink = RecordingSink();
    Journey.sink = sink;
    Journey.resetForTest();
    JourneyUnreadDot.resetForTest();
    JourneyUnreadDot.reportsFor = (c) => identical(c, client);
    JourneyUnreadDot.inForeground = () => true;
    JourneyUnreadDot.online = (_) => true;
    room = Room(id: '!dot:example.invalid', client: client);
    room.lastEvent = _message(room, r'$m1');
    client.rooms.add(room);
  });

  tearDown(() async {
    JourneyUnreadDot.resetForTest();
    Journey.sink = null;
    Journey.clock = () => DateTime.now().millisecondsSinceEpoch;
    await client.dispose(closeDatabase: true);
  });

  /// Зашёл с точкой, пробыл [stayMs], вышел ([sawNewest]), [after] — что
  /// случилось после выхода, затем прошло [waitMs].
  List<Map<String, Object?>> visit(
    Room room, {
    int stayMs = 5000,
    bool sawNewest = true,
    bool latched = false,
    String phase = 'exit',
    void Function()? before,
    void Function()? after,
    int waitMs = JourneyUnreadDot.holdMs + 1000,
  }) {
    fakeAsync((fa) {
      Journey.clock = () => 1000000 + fa.elapsed.inMilliseconds;
      before?.call();
      final v = JourneyUnreadDot.enter(room);
      if (latched) v.sawNewest();
      fa.elapse(Duration(milliseconds: stayMs));
      v.leave(sawNewest: sawNewest, phase: phase);
      after?.call();
      fa.elapse(Duration(milliseconds: waitMs));
    });
    return sink.finishes.cast<Map<String, Object?>>();
  }

  // AC:RL-chat-audit-december/14
  testWidgets('Пузырь, фильтр и действие чтения меняются вместе', (
    tester,
  ) async {
    Future<void> check({required bool shown, int? count}) async {
      await tester.pumpWidget(
        MaterialApp(
          locale: const Locale('ru'),
          localizationsDelegates: L10n.localizationsDelegates,
          supportedLocales: L10n.supportedLocales,
          home: Scaffold(
            body: Column(
              children: [
                UnreadBubble(room: room),
                Builder(
                  builder: (context) =>
                      ChatReadAction(room).label(L10n.of(context)),
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final bubble = find.descendant(
        of: find.byType(UnreadBubble),
        matching: find.byType(AnimatedContainer),
      );
      expect(
        tester.getSize(bubble).height,
        shown ? (count == null ? 14 : 20) : 0,
      );
      if (count != null) {
        expect(find.text('$count'), findsOneWidget);
      }
      expect(
        find.text(
          shown ? 'Отметить как прочитанное' : 'Отметить как непрочитанное',
        ),
        findsOneWidget,
      );
      expect(
        roomMatchesFilter(room, ActiveFilter.unread, isBotOrAi: (_) => false),
        shown,
      );
    }

    SharedPreferences.setMockInitialValues({});
    await AppSettings.init(loadWebConfigFile: false);
    final target = _ReadRoom(id: '!read:example.invalid', client: client);
    client.rooms.add(target);
    room = target;
    room.lastEvent = _message(room, r'$second');
    room.notificationCount = 2;
    await check(shown: true, count: 2);
    await ChatReadAction(room).apply();
    await check(shown: false);
    // Счётчик sync может запоздать относительно квитанции.
    await ChatReadAction(room).apply();
    await check(shown: true);
    room.notificationCount = 1;
    room.lastEvent = _message(room, r'$third');
    await check(shown: true, count: 1);
    expect(room.markedUnread, isTrue);
    await ChatReadAction(room).apply();
    await check(shown: false);
    expect(room.markedUnread, isFalse);
    expect(target.markers, [r'$second', r'$third']);
    room.notificationCount = 0;
    room.lastEvent = _message(room, r'$quiet');
    // AC:RL-chat-list-unread-count-exact/9 — точного числа нет: точка без «1+».
    await check(shown: true);
    expect(find.text('1+'), findsNothing);
    final read = ChatReadAction(room);
    room.lastEvent = _message(room, r'$arrived');
    await read.apply();
    await tester.pumpAndSettle();
    expect(target.markers.last, r'$quiet');
    expect(UnreadDotState.of(room).shown, isTrue);
  });

  group('AC:RL-etalon-unread-dot/1 — предикат один и тот же', () {
    test('точка без квитанций: shown, ветка own_empty', () {
      final s = UnreadDotState.of(room);
      expect(s.shown, isTrue);
      expect(s.branch, 'own_empty');
    });

    test('прочитано по m.fully_read — точки нет', () {
      _readUpTo(room, r'$m1');
      expect(UnreadDotState.of(room).shown, isFalse);
    });
  });

  group(
    'AC:RL-etalon-unread-dot/16 — точка после прочтения держится → read_stuck',
    () {
      test('через 30 с после выхода точка есть, нового нет', () {
        final e = visit(room).single;
        expect(e['kind'], 'unread_dot');
        expect(e['outcome'], 'read_stuck');
        expect(e['cause'], 'own_empty');
        expect(e['wait_ms'], greaterThanOrEqualTo(JourneyUnreadDot.holdMs));
        expect(
          e.toString(),
          isNot(contains('!dot')),
          reason: 'AC-9: без roomId',
        );
      });

      test('до 30 с — записи нет', () {
        expect(visit(room, waitMs: JourneyUnreadDot.holdMs - 1000), isEmpty);
      });
    },
  );

  test(
    'AC:RL-etalon-unread-dot/17 — точка погасла после выхода → read_cleared',
    () {
      final e = visit(room, after: () => _readUpTo(room, r'$m1')).single;
      expect(e['outcome'], 'read_cleared');
    },
  );

  group('AC:RL-etalon-unread-dot/15 AC:RL-etalon-unread-dot/19 — не попытка', () {
    test(
      '∀ не открывал: заглушённый, m.notice, Stories — фоновый скан ничего не пишет',
      () {
        final notice = Room(id: '!alerts:example.invalid', client: client)
          ..lastEvent = Event(
            eventId: r'$n1',
            senderId: '@monitoring:example.invalid',
            originServerTs: DateTime.fromMillisecondsSinceEpoch(5000),
            type: EventTypes.Message,
            content: {'msgtype': 'm.notice', 'body': 'alert'},
            room: room,
          );
        client.rooms.add(notice);
        fakeAsync((fa) {
          Journey.clock = () => 1000000 + fa.elapsed.inMilliseconds;
          JourneyUnreadDot.attach(client);
          for (var i = 0; i < 5; i++) {
            client.onSync.add(SyncUpdate(nextBatch: 's$i'));
            fa.elapse(const Duration(seconds: 30));
          }
        });
        expect(
          UnreadDotState.of(notice).shown,
          isTrue,
          reason: 'точка правдива',
        );
        expect(sink.finishes, isEmpty);
      },
    );

    test('точки на входе не было', () {
      expect(visit(room, before: () => _readUpTo(room, r'$m1')), isEmpty);
    });

    test('не долистал до новейших', () {
      expect(visit(room, sawNewest: false), isEmpty);
    });

    test('пролистнул мимо быстрее 1,5 с', () {
      expect(visit(room, stayMs: 1000), isEmpty);
    });

    test('скрытая из списка Stories-комната', () {
      room.setState(
        Event(
          type: EventTypes.RoomCreate,
          eventId: r'$create',
          senderId: '@other:example.invalid',
          originServerTs: DateTime.fromMillisecondsSinceEpoch(1),
          content: {'com.liza.chat.type': 'stories'},
          stateKey: '',
          room: room,
        ),
      );
      expect(visit(room), isEmpty);
    });

    test('вернулся в тот же чат до проверки — отсчёт снят', () {
      fakeAsync((fa) {
        Journey.clock = () => 1000000 + fa.elapsed.inMilliseconds;
        final v = JourneyUnreadDot.enter(room);
        fa.elapse(const Duration(seconds: 5));
        v.leave(sawNewest: true);
        fa.elapse(const Duration(seconds: 10));
        JourneyUnreadDot.enter(room);
        fa.elapse(const Duration(seconds: 60));
      });
      expect(sink.finishes, isEmpty);
    });
  });

  group('AC:RL-etalon-unread-dot/18 — нейтральные исходы видны', () {
    test('новое сообщение после выхода → read_superseded', () {
      final e = visit(
        room,
        after: () => room.lastEvent = _message(room, r'$m2'),
      );
      expect(e.single['outcome'], 'read_superseded');
    });

    test('помечен непрочитанным → read_superseded', () {
      expect(
        visit(room, after: () => _markUnread(room)).single['outcome'],
        'read_superseded',
      );
    });

    test('серверный счётчик > 0 → read_server_unread', () {
      final e = visit(room, after: () => room.notificationCount = 1);
      expect(e.single['outcome'], 'read_server_unread');
    });

    test('нет связи → read_offline', () {
      final e = visit(
        room,
        after: () => JourneyUnreadDot.online = (_) => false,
      );
      expect(e.single['outcome'], 'read_offline');
    });

    test('последнее не расшифровано → ambiguous', () {
      room.lastEvent = _message(room, r'$enc', type: EventTypes.Encrypted);
      expect(visit(room).single['outcome'], 'ambiguous');
    });
  });

  group(
    'AC:RL-etalon-unread-dot/24 — счётчик > 0: сбой только при известной квитанции',
    () {
      // LABA-3009: квитанция на последнем событии гасит строку и иконку сразу
      // (countsTowardAppBadge по квитанции), серверная «2» больше не
      // рисуется — человек видит прочитанное. Сигнал «сервер не сбросил»
      // остаётся в полях notif/receipt события read_cleared.
      test(
        'квитанция на последнем, сервер счётчик не сбросил → строка погасла, '
        'notif/receipt сохраняют сигнал сервера',
        () {
          final e = visit(
            room,
            after: () {
              room.notificationCount = 2;
              _ownReceipt(room, r'$m1');
            },
          ).single;
          expect(e['outcome'], 'read_cleared');
          expect(e['receipt'], 'last');
          expect(e['notif'], 2);
        },
      );

      test('квитанция осталась на раннем событии → read_receipt_missing', () {
        final e = visit(
          room,
          after: () {
            room.notificationCount = 1;
            _ownReceipt(room, r'$m0');
          },
        ).single;
        expect(e['outcome'], 'read_receipt_missing');
        expect(e['receipt'], 'older');
      });

      test('своей квитанции в памяти нет → read_server_unread (не знаем)', () {
        final e = visit(room, after: () => room.highlightCount = 1).single;
        expect(e['outcome'], 'read_server_unread');
        expect(e['receipt'], 'unknown');
      });
    },
  );

  test(
    'AC:RL-etalon-unread-dot/25 — точку не видно (хвост Liza News) при счётчике > 0 → read_cleared',
    () {
      debugNewsPlatformOverride = 'ios';
      addTearDown(() => debugNewsPlatformOverride = null);
      room.lastEvent = Event(
        eventId: r'$m1',
        senderId: newsBotMxids.first,
        originServerTs: DateTime.fromMillisecondsSinceEpoch(5000),
        type: EventTypes.Message,
        content: {
          'msgtype': 'm.text',
          'body': 'news',
          newsAudienceKey: {
            'platforms': ['ios'],
          },
        },
        room: room,
      );
      final e = visit(
        room,
        after: () {
          // Пост стал адресован не этому устройству: точку UnreadBubble не рисует,
          // хотя серверный счётчик (один на пользователя) вырос.
          debugNewsPlatformOverride = '';
          room.notificationCount = 1;
        },
      ).single;
      expect(e['outcome'], 'read_cleared');
    },
  );

  test(
    'AC:RL-etalon-unread-dot/23 — диагностика из закрытых списков, без roomId',
    () {
      room.lastEvent = Event(
        eventId: r'$n1',
        senderId: '@bot:example.invalid',
        originServerTs: DateTime.fromMillisecondsSinceEpoch(5000),
        type: EventTypes.Message,
        content: {'msgtype': 'm.notice', 'body': 'alert'},
        room: room,
      );
      final e = visit(room, after: () => room.notificationCount = 250).single;
      expect(e['phase'], 'exit');
      expect(e['notif'], 99);
      expect(e['hl'], 0);
      expect(e['last_type'], 'notice');
      expect(e['receipt'], isIn(['last', 'older', 'unknown']));
      expect(e.toString(), isNot(contains('!dot')));
      expect(e.toString(), isNot(contains(r'$n1')));
    },
  );

  test('AC:RL-etalon-unread-dot/29 — last_rel различает правку и импорт', () {
    Event last(Map<String, Object?> extra) => Event(
      eventId: '\$l-${extra.keys.join()}',
      senderId: '@bob:example.invalid',
      originServerTs: DateTime.fromMillisecondsSinceEpoch(5000),
      type: EventTypes.Message,
      content: {'msgtype': 'm.text', 'body': 'x', ...extra},
      room: room,
    );
    final cases = {
      'edit': last({
        'm.new_content': {'msgtype': 'm.text', 'body': 'x'},
        'm.relates_to': {'rel_type': 'm.replace', 'event_id': r'$o'},
      }),
      'import': last({
        'ru.liza.history_import': {
          'operation_id': 'op-1',
          'kind': 'event',
          'mode': 'timeline',
        },
      }),
      'none': last({}),
    };
    for (final entry in cases.entries) {
      room.lastEvent = entry.value;
      final e = visit(room, after: () => room.notificationCount = 1).last;
      expect(e['last_rel'], entry.key);
      expect(e['last_type'], 'text');
    }
  });

  group(
    'AC:RL-etalon-unread-dot/26 — «видел новейшие» за весь заход, только при развёрнутом окне',
    () {
      test('видел, отлистал вверх и вышел — попытка есть', () {
        expect(
          visit(room, latched: true, sawNewest: false).single['outcome'],
          'read_stuck',
        );
      });

      test(
        '∀ {окно без фокуса, свёрнуто, тред, баннер, позиционирование} — не засчитывается',
        () {
          bool r({
            bool positioning = false,
            bool inThread = false,
            bool banner = false,
            ReadableForeground readable = ReadableForeground.full,
          }) => JourneyUnreadDot.readableForDot(
            positioning: positioning,
            inThread: inThread,
            banner: banner,
            readable: readable,
          );
          expect(r(), isTrue);
          expect(r(readable: ReadableForeground.partialOnly), isFalse);
          expect(r(readable: ReadableForeground.none), isFalse);
          expect(r(inThread: true), isFalse);
          expect(r(banner: true), isFalse);
          expect(r(positioning: true), isFalse);
        },
      );
    },
  );

  test(
    'AC:RL-etalon-unread-dot/27 — свернул из чата: одна запись phase=bg',
    () {
      fakeAsync((fa) {
        Journey.clock = () => 1000000 + fa.elapsed.inMilliseconds;
        final v = JourneyUnreadDot.enter(room)..sawNewest();
        fa.elapse(const Duration(seconds: 5));
        v.leave(sawNewest: false, phase: 'bg');
        fa.elapse(const Duration(seconds: 10));
        v.leave(sawNewest: true);
        fa.elapse(const Duration(seconds: 40));
      });
      expect(sink.finishes, hasLength(1));
      expect(sink.finishes.single['phase'], 'bg');
    },
  );

  test(
    'AC:RL-etalon-unread-dot/28 — не вернулся из фона → одна запись read_expired',
    () {
      JourneyUnreadDot.inForeground = () => false;
      fakeAsync((fa) {
        Journey.clock = () => 1000000 + fa.elapsed.inMilliseconds;
        final v = JourneyUnreadDot.enter(room)..sawNewest();
        fa.elapse(const Duration(seconds: 5));
        v.leave(sawNewest: false, phase: 'bg');
        fa.elapse(const Duration(hours: 1));
      });
      expect(sink.finishes.single['outcome'], 'read_expired');
      expect(JourneyUnreadDot.pendingCount, 0);
    },
  );

  group(
    'AC:RL-etalon-unread-dot/30 — дошёл до низа, а квитанцию запретили',
    () {
      List<Map<String, Object?>> blocked({
        String? gate = 'banner',
        bool latched = false,
        bool sawNewest = false,
        int stayMs = 5000,
        void Function()? before,
        void Function()? during,
      }) {
        fakeAsync((fa) {
          Journey.clock = () => 1000000 + fa.elapsed.inMilliseconds;
          before?.call();
          final v = JourneyUnreadDot.enter(room);
          if (gate != null) v.sawBottom(gate);
          if (latched) v.sawNewest();
          during?.call();
          fa.elapse(Duration(milliseconds: stayMs));
          v.leave(sawNewest: sawNewest);
          int count() =>
              sink.finishes.where((e) => e['outcome'] == 'read_blocked').length;
          final onLeave = count();
          fa.elapse(const Duration(minutes: 2));
          expect(
            count(),
            onLeave,
            reason: 'пишется сразу на выходе, без отложенной проверки',
          );
        });
        return sink.finishes.cast<Map<String, Object?>>();
      }

      test('∀ gate: одна запись read_blocked, отложенной проверки нет', () {
        for (final gate in ['positioning', 'thread', 'banner', 'lifecycle']) {
          sink.finishes.clear();
          JourneyUnreadDot.resetForTest();
          final e = blocked(gate: gate).single;
          expect(e['outcome'], 'read_blocked');
          expect(e['gate'], gate);
          expect(JourneyUnreadDot.pendingCount, 0);
          expect(e.values, isNot(contains(room.id)));
        }
      });

      test(
        'квитанция всё же могла уйти → обычная проверка, не read_blocked',
        () {
          expect(blocked(latched: true).single['outcome'], 'read_stuck');
          expect(blocked(latched: true).single.containsKey('gate'), isFalse);
        },
      );

      // AC:RL-etalon-unread-dot/32
      test('∀ gate: своя квитанция дошла до последнего → погасла, а не '
          'read_blocked', () {
        for (final gate in ['positioning', 'thread', 'banner', 'lifecycle']) {
          sink.finishes.clear();
          JourneyUnreadDot.resetForTest();
          _ownReceipt(room, r'$m0');
          final e = blocked(
            gate: gate,
            during: () => _ownReceipt(room, room.lastEvent!.eventId),
          ).single;
          expect(e['outcome'], 'read_cleared', reason: gate);
          expect(e['receipt'], 'last');
          expect(e.containsKey('gate'), isFalse);

          sink.finishes.clear();
          JourneyUnreadDot.resetForTest();
          _ownReceipt(room, r'$m0');
          final older = blocked(gate: gate).single;
          expect(older['outcome'], 'read_blocked', reason: gate);
          expect(older['receipt'], 'older');
        }
      });

      test('видел новейшие на выходе → обычная проверка', () {
        expect(blocked(sawNewest: true).single['outcome'], 'read_stuck');
      });

      test('до низа не дошёл или пролистнул мимо → записи нет', () {
        expect(blocked(gate: null), isEmpty);
        expect(blocked(stayMs: 1000), isEmpty);
      });

      test('точки на входе не было → записи нет', () {
        expect(blocked(before: () => _readUpTo(room, r'$m1')), isEmpty);
      });

      test('последняя причина побеждает: позиционирование кончилось, полоса '
          'осталась', () {
        fakeAsync((fa) {
          Journey.clock = () => 1000000 + fa.elapsed.inMilliseconds;
          final v = JourneyUnreadDot.enter(room)..sawBottom('positioning');
          fa.elapse(const Duration(seconds: 5));
          v
            ..sawBottom('banner')
            ..leave(sawNewest: false);
        });
        expect(sink.finishes.single['gate'], 'banner');
      });

      test(
        'blockedGate: порядок positioning → thread → banner → lifecycle',
        () {
          String? g({
            bool positioning = false,
            bool inThread = false,
            bool banner = false,
            ReadableForeground readable = ReadableForeground.full,
          }) => JourneyUnreadDot.blockedGate(
            positioning: positioning,
            inThread: inThread,
            banner: banner,
            readable: readable,
          );
          expect(g(), isNull);
          expect(
            g(
              positioning: true,
              inThread: true,
              banner: true,
              readable: ReadableForeground.none,
            ),
            'positioning',
          );
          expect(g(inThread: true, banner: true), 'thread');
          expect(g(banner: true, readable: ReadableForeground.none), 'banner');
          expect(g(readable: ReadableForeground.partialOnly), 'lifecycle');
          expect(g(readable: ReadableForeground.none), 'lifecycle');
        },
      );
    },
  );

  test('AC:RL-etalon-unread-dot/7 — в фоне проверка ждёт возврата', () {
    var foreground = false;
    JourneyUnreadDot.inForeground = () => foreground;
    fakeAsync((fa) {
      Journey.clock = () => 1000000 + fa.elapsed.inMilliseconds;
      final v = JourneyUnreadDot.enter(room);
      fa.elapse(const Duration(seconds: 5));
      v.leave(sawNewest: true);
      fa.elapse(const Duration(seconds: 90));
      expect(sink.finishes, isEmpty);
      foreground = true;
      fa.elapse(const Duration(seconds: 31));
    });
    expect(sink.finishes.single['outcome'], 'read_stuck');
  });

  test(
    'AC:RL-etalon-unread-dot/20 — повторный выход по тому же событию — одна запись',
    () {
      visit(room);
      visit(room);
      expect(sink.finishes, hasLength(1));
    },
  );

  test('detach снимает ожидающие проверки', () {
    fakeAsync((fa) {
      Journey.clock = () => 1000000 + fa.elapsed.inMilliseconds;
      JourneyUnreadDot.attach(client);
      final v = JourneyUnreadDot.enter(room);
      fa.elapse(const Duration(seconds: 5));
      v.leave(sawNewest: true);
      expect(JourneyUnreadDot.pendingCount, 1);
      JourneyUnreadDot.detach(client.clientName);
      fa.elapse(const Duration(seconds: 60));
    });
    expect(sink.finishes, isEmpty);
  });

  test('AC:RL-etalon-unread-dot/11 — исключение sink не роняет датчик', () {
    Journey.sink = ThrowingSink();
    expect(() => visit(room), returnsNormally);
  });

  group(
    'AC:RL-read-receipt-outbox/8 — квитанция в пути не даёт ложного сбоя',
    () {
      tearDown(ReadReceiptOutbox.instance.reset);

      test('несошедшаяся запись outbox → перевзвод, квитанция дошла → '
          'read_cleared с outbox=true', () {
        fakeAsync((fa) {
          Journey.clock = () => 1000000 + fa.elapsed.inMilliseconds;
          final v = JourneyUnreadDot.enter(room);
          fa.elapse(const Duration(seconds: 5));
          v.leave(sawNewest: true, phase: 'bg');
          ReadReceiptOutbox.instance.intend(
            room,
            r'$m1',
            public: false,
            owned: true,
          );
          fa.elapse(
            const Duration(milliseconds: JourneyUnreadDot.holdMs + 500),
          );
          // AC:RL-read-receipt-outbox/8
          expect(sink.finishes, isEmpty, reason: 'квитанция ещё в пути');
          _readUpTo(room, r'$m1');
          fa.elapse(
            const Duration(milliseconds: JourneyUnreadDot.outboxHoldMs + 500),
          );
        });
        final e = sink.finishes.cast<Map<String, Object?>>().single;
        expect(e['outcome'], 'read_cleared');
        expect(e['outbox'], isTrue);
      });

      test('без записи outbox поведение прежнее: read_stuck сразу', () {
        final e = visit(room).single;
        expect(e['outcome'], 'read_stuck');
        expect(e['outbox'], isFalse);
      });
    },
  );
}

// ledger:RL-etalon-client-points
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:scroll_to_index/scroll_to_index.dart';

import 'package:liza/utils/chat_scroll_geometry.dart';
import 'package:liza/utils/journey.dart';
import 'package:liza/utils/journey_screens.dart';
import 'package:liza/utils/read_marker_logic.dart';

import 'media_qoe_test_support.dart';

/// Поля типа из серверной схемы: целые + bool + перечисления (и общие поля).
Set<String> _serverFields(String kind) {
  final source = File(
    '../../servers/liza-bot-api/adapter/etalon_protocol.py',
  ).readAsStringSync();
  final start = source.indexOf('"$kind": (');
  final end = source.indexOf('}),', start);
  final body = source.substring(start + kind.length + 4, end);
  final afterOutcomes = body.substring(body.indexOf('}') + 1);
  final tags = RegExp(r'TAG_FIELDS = \(([^)]*)\)').firstMatch(source)!;
  return {
    for (final m in RegExp(r'"([a-z_]+)"').allMatches(afterOutcomes))
      m.group(1)!,
    for (final m in RegExp(r'"([a-z_]+)"').allMatches(tags.group(1)!))
      m.group(1)!,
    'attempt_id',
    'kind',
    'outcome',
    'ts_ms',
    'net',
    'last_stage',
    'error_kind', //
    'duration_ms', 'bg_ms', 'bg_during', 'net_start',
  };
}

void main() {
  late RecordingSink sink;
  var now = 1000000;

  setUp(() {
    sink = RecordingSink();
    Journey.sink = sink;
    Journey.resetForTest();
    now = 1000000;
    Journey.clock = () => now;
  });

  tearDown(() {
    Journey.sink = null;
    Journey.clock = () => DateTime.now().millisecondsSinceEpoch;
  });

  group('unread_jump', () {
    test('исход по маркеру и положению отсечки', () {
      expect(unreadJumpOutcome(markerFound: false, alignment: null), 'missing');
      expect(
        unreadJumpOutcome(markerFound: true, alignment: null),
        'off_screen',
      );
      expect(
        unreadJumpOutcome(
          markerFound: true,
          alignment: (dividerBottom: 176, viewportHeight: 800),
        ),
        'on_screen',
      );
      for (final bottom in [-1.0, 801.0]) {
        expect(
          unreadJumpOutcome(
            markerFound: true,
            alignment: (dividerBottom: bottom, viewportHeight: 800),
          ),
          'off_screen',
        );
      }
    });

    test('offset_px — модуль отклонения от целевой доли экрана', () {
      expect(
        unreadJumpOffsetPx((
          dividerBottom: 800 * unreadDividerViewportFraction,
          viewportHeight: 800,
        )),
        0,
      );
      expect(unreadJumpOffsetPx((dividerBottom: 100, viewportHeight: 800)), 76);
      expect(unreadJumpOffsetPx(null), isNull);
    });

    test(
      'AC:RL-etalon-sensor-coverage/3 — чат без непрочитанного: no_unread',
      () {
        for (final unread in [0, -1]) {
          for (final found in [true, false]) {
            expect(
              unreadJumpOutcome(
                markerFound: found,
                alignment: (dividerBottom: 900, viewportHeight: 800),
                unread: unread,
              ),
              'no_unread',
            );
          }
        }
        recordUnreadJump(markerFound: false, alignment: null, unread: 0);
        expect(sink.finishes.last['outcome'], 'no_unread');
        expect(
          unreadJumpOutcome(markerFound: false, alignment: null, unread: 1),
          'missing',
        );
      },
    );

    test(
      'AC:RL-etalon-client-points/1 — только record, без открытой записи',
      () {
        recordUnreadJump(
          markerFound: true,
          alignment: (dividerBottom: 900, viewportHeight: 800),
          unread: 7,
        );
        recordUnreadJump(markerFound: false, alignment: null, unread: 3);
        expect(sink.opens, isEmpty);
        expect(sink.finishes.map((e) => e['outcome']), [
          'off_screen',
          'missing',
        ]);
        expect(sink.finishes.first['unread'], 7);
        expect(sink.finishes.first['offset_px'], 724);
        expect(sink.finishes.last.containsKey('offset_px'), isFalse);
        expect(sink.finishes.first['reason'], 'out_of_viewport');
        expect(sink.finishes.last.containsKey('reason'), isFalse);
        for (final e in sink.finishes) {
          // AC:RL-etalon-client-points/2
          expect(_serverFields('unread_jump'), containsAll(e.keys));
        }
      },
    );

    testWidgets('alignRowBottomToDivider сообщает, где встала отсечка', (
      tester,
    ) async {
      final controller = AutoScrollController();
      addTearDown(controller.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: SizedBox(
            height: 600,
            child: ListView.builder(
              controller: controller,
              reverse: true,
              itemCount: 60,
              itemBuilder: (_, i) => AutoScrollTag(
                key: ValueKey('e$i'),
                index: i,
                controller: controller,
                child: const SizedBox(height: 50),
              ),
            ),
          ),
        ),
      );
      Future<DividerAlignment?> align(String rowId) async {
        final pending = alignRowBottomToDivider(
          controller,
          rowId,
          isAlive: () => true,
        );
        for (var i = 0; i < 8; i++) {
          await tester.pump();
        }
        return pending;
      }

      // Строка у самого низа: прокрутка упёрлась в край, отсечка осталась
      // ниже цели — функция сообщает фактическое место, а не цель.
      final clamped = await align('e5');
      expect(clamped!.dividerBottom, closeTo(350, 1));
      expect(unreadJumpOffsetPx(clamped), 218);

      final alignment = await align('e12');
      expect(alignment, isNotNull);
      expect(alignment!.viewportHeight, 600);
      expect(
        alignment.dividerBottom,
        closeTo(600 * unreadDividerViewportFraction, 1),
      );
      final geometry = collectTagGeometry(controller)!;
      final row = geometry.tags.firstWhere((t) => t.eventId == 'e12');
      expect(row.rect.bottom, closeTo(alignment.dividerBottom, 1));
      expect(
        unreadJumpOutcome(markerFound: true, alignment: alignment),
        'on_screen',
      );

      final missing = alignRowBottomToDivider(
        controller,
        'нет такой строки',
        isAlive: () => true,
      );
      for (var i = 0; i < 8; i++) {
        await tester.pump();
      }
      expect(await missing, isNull);
    });
  });

  test('AC:RL-etalon-unread-dot/31 — чем нашли место чтения: mode из '
      'закрытого списка сервера', () {
    final server = File(
      '../../servers/liza-bot-api/adapter/etalon_protocol.py',
    ).readAsStringSync();
    expect(_serverFields('unread_jump'), contains('mode'));
    for (final mode in UnreadJumpMode.values) {
      recordUnreadJump(
        markerFound: mode != UnreadJumpMode.fallback,
        alignment: null,
        unread: 3,
        mode: mode,
      );
      expect(sink.finishes.last['mode'], mode.name);
      expect(server, contains('"${mode.name}"'));
    }
  });

  test('AC:RL-unread-divider-hidden-marker/6 — причина промаха и счётчик '
      'сервера; поля в серверной схеме', () {
    recordUnreadJump(
      markerFound: true,
      alignment: null,
      unread: 2,
      unreadNc: 0,
    );
    final e = sink.finishes.last;
    expect(e['outcome'], 'off_screen');
    expect(e['reason'], 'row_absent');
    expect(e['unread'], 2, reason: 'знаменатель — по ленте, не счётчик');
    expect(e['unread_nc'], 0);
    expect(_serverFields('unread_jump'), containsAll(e.keys));
  });

  group('room_open', () {
    test('shown с полями; ровно один исход', () {
      final j = RoomOpenJourney(fromPush: true);
      expect(sink.opens.single['outcome'], 'abandoned_unknown');
      expect(sink.opens.single['last_stage'], 'rooms_loading');
      j.stage('timeline');
      now += 420;
      j.shown(eventsShown: 12, jumpToUnread: true);
      j.failed();
      final e = sink.finishes.single;
      expect(e['outcome'], 'shown');
      expect(e['open_ms'], 420);
      expect(e['events_shown'], 12);
      expect(e['jump_to_unread'], isTrue);
      expect(e['from_push'], isTrue);
      expect(e['last_stage'], 'timeline');
      // AC:RL-etalon-client-points/2
      expect(_serverFields('room_open'), containsAll(e.keys));
    });

    test('ноль видимых событий → empty; ошибка → failed', () {
      RoomOpenJourney(
        fromPush: false,
      ).shown(eventsShown: 0, jumpToUnread: false);
      RoomOpenJourney(fromPush: false).failed();
      expect(sink.finishes.map((e) => e['outcome']), ['empty', 'failed']);
      for (final e in sink.finishes) {
        expect(_serverFields('room_open'), containsAll(e.keys));
      }
    });

    test('закрытый сразу чат — не попытка: запись снимается', () {
      final j = RoomOpenJourney(fromPush: false)..stage('backfill');
      now += 800;
      j.left();
      expect(sink.finishes, isEmpty);
      expect(sink.drops.toSet(), hasLength(1));
    });

    test('закрыт после долгого ожидания → failed/closed_waiting', () {
      final j = RoomOpenJourney(fromPush: false)..stage('backfill');
      now += RoomOpenJourney.leftAfterWaitMs + 1;
      j.left();
      j.left();
      final e = sink.finishes.single;
      expect(e['outcome'], 'failed');
      expect(e['error_kind'], 'closed_waiting');
      expect(_serverFields('room_open'), containsAll(e.keys));
    });

    test('после показа left() ничего не пишет', () {
      final j = RoomOpenJourney(fromPush: false)
        ..shown(eventsShown: 3, jumpToUnread: false);
      now += 10000;
      j.left();
      expect(sink.finishes.map((e) => e['outcome']), ['shown']);
    });

    test('метка пуша: только своя комната, одноразовая, со сроком', () {
      RoomOpenPushMark.mark('!a:x');
      expect(RoomOpenPushMark.take('!b:x'), isFalse);
      expect(RoomOpenPushMark.take('!a:x'), isTrue);
      expect(RoomOpenPushMark.take('!a:x'), isFalse);
      RoomOpenPushMark.mark('!a:x');
      now += RoomOpenPushMark.ttlMs + 1;
      expect(RoomOpenPushMark.take('!a:x'), isFalse);
    });
  });

  group('miniapp_open (inline)', () {
    test('ready → shown, поздние сигналы не перезаписывают итог', () {
      final j = MiniAppOpenJourney()..start();
      j.stage('load_start');
      j.loaded(350);
      j.failed(400);
      j.disposed(500);
      final e = sink.finishes.single;
      expect(e['outcome'], 'shown');
      expect(e['mode'], 'inline');
      expect(e['load_ms'], 350);
      expect(e.containsKey('http_status'), isFalse);
      expect(_serverFields('miniapp_open'), containsAll(e.keys));
    });

    test('таймаут → blank; «Повторить» — новая попытка', () {
      final j = MiniAppOpenJourney()..start();
      j.timedOut(30000);
      j.loaded(31000);
      j.start();
      j.loaded(800);
      expect(sink.finishes.map((e) => e['outcome']), ['blank', 'shown']);
      expect(
        sink.finishes.first['attempt_id'],
        isNot(sink.finishes.last['attempt_id']),
      );
    });

    test('ошибка главного документа → failed; HTTP ≥ 400 → failed', () {
      MiniAppOpenJourney()
        ..start()
        ..failed(120);
      MiniAppOpenJourney()
        ..start()
        ..httpStatus(404)
        ..loaded(200);
      MiniAppOpenJourney()
        ..start()
        ..httpStatus(200)
        ..loaded(200);
      expect(sink.finishes.map((e) => e['outcome']), [
        'failed',
        'failed',
        'shown',
      ]);
      expect(sink.finishes[1]['http_status'], 404);
      for (final e in sink.finishes) {
        expect(_serverFields('miniapp_open'), containsAll(e.keys));
      }
    });

    test(
      'закрытие до итога → canceled; незакрытая прежняя при start → canceled',
      () {
        MiniAppOpenJourney()
          ..start()
          ..disposed(900);
        final j = MiniAppOpenJourney()..start();
        j.start();
        j.loaded(10);
        expect(sink.finishes.map((e) => e['outcome']), [
          'canceled',
          'canceled',
          'shown',
        ]);
        // Без start ничего не пишется.
        MiniAppOpenJourney().disposed(1);
        expect(sink.finishes, hasLength(3));
      },
    );
  });

  test('AC:RL-etalon-client-points/10 — падающий sink не ломает точки', () {
    Journey.sink = ThrowingSink();
    expect(() {
      RoomOpenJourney(fromPush: false)
        ..stage('timeline')
        ..shown(eventsShown: 1, jumpToUnread: false);
      MiniAppOpenJourney()
        ..start()
        ..stage('load_stop')
        ..loaded(1)
        ..disposed(2);
      recordUnreadJump(markerFound: false, alignment: null, unread: 1);
    }, returnsNormally);
  });
}

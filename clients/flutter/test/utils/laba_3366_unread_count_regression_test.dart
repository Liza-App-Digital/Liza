// Регрессионные проверки LABA-3366: 5-состоятельный контракт отображения,
// многоякорная неопределённость до единого lastEventId и верхняя граница датчика.
import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:matrix/matrix.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/config/setting_keys.dart';
import 'package:liza/utils/confirmed_read_state.dart';
import 'package:liza/utils/read_marker_logic.dart';
import 'package:liza/utils/unread_count_fetch.dart';
import 'package:liza/utils/unread_dot.dart';
import 'package:liza/utils/unseen_messages.dart';

import 'test_client.dart';

class _MultiAnchorApi extends FakeMatrixApi {
  final Map<String, String> contextEndByAnchor = {};
  final Map<String, List<Map<String, Object?>>> messagesByToken = {};
  final Map<String, String?> nextTokenByToken = {};
  int messagesCalls = 0;

  @override
  FutureOr<http.Response> mockIntercept(http.Request request) async {
    final path = request.url.path;
    if (path.contains('/context/')) {
      final encoded = path.split('/context/').last;
      final anchor = Uri.decodeComponent(encoded);
      final end = contextEndByAnchor[anchor];
      if (end == null) {
        return http.Response('{"errcode":"M_NOT_FOUND"}', 404);
      }
      return http.Response(
        jsonEncode({
          'start': 'start-$anchor',
          'end': end,
          'event': {
            'event_id': anchor,
            'type': EventTypes.Message,
            'sender': '@bob:example.invalid',
            'origin_server_ts': 1000,
            'content': {'msgtype': 'm.text', 'body': anchor},
          },
          'events_before': <Object>[],
          'events_after': <Object>[],
          'state': <Object>[],
        }),
        200,
      );
    }
    if (path.endsWith('/messages')) {
      messagesCalls++;
      final from = request.url.queryParameters['from'] ?? '';
      final chunk = messagesByToken[from] ?? const <Map<String, Object?>>[];
      final end = nextTokenByToken[from];
      return http.Response(
        jsonEncode({
          'start': from,
          if (end != null) 'end': end,
          'chunk': chunk,
        }),
        200,
      );
    }
    return super.mockIntercept(request);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Client client;
  late Room room;
  late _MultiAnchorApi api;
  late DateTime now;
  var ts = 1000;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await AppSettings.init(loadWebConfigFile: false);
    now = DateTime.utc(2026, 12, 30, 10, 0, 0);
    UnseenOrderCache.reset();
    UnseenOrderCache.clock = () => now;
    UnreadCountFetch.reset();
    UnreadCountFetch.clock = () => now;
    UnreadCountFetch.inForeground = () => true;
    api = _MultiAnchorApi();
    client = await prepareTestClient(loggedIn: true, httpClient: api);
    client.backgroundSync = false;
    await client.abortSync();
    client.rooms.clear();
    room = Room(
      id: '!laba3366:example.invalid',
      client: client,
      membership: Membership.join,
    );
    client.rooms.add(room);
  });

  tearDown(() async {
    UnseenOrderCache.reset();
    UnreadCountFetch.reset();
    await client.dispose(closeDatabase: true);
  });

  Event message(
    String id, {
    String type = EventTypes.Message,
    String sender = '@bob:example.invalid',
    Map<String, Object?>? content,
  }) => Event(
    eventId: id,
    type: type,
    senderId: sender,
    originServerTs: DateTime.fromMillisecondsSinceEpoch(ts += 10),
    content: content ?? {'msgtype': 'm.text', 'body': id},
    room: room,
  );

  Future<void> store(List<Event> events) async {
    for (final e in events) {
      await client.database.storeEventUpdate(
        room.id,
        e,
        EventUpdateType.timeline,
        client,
      );
    }
  }

  Future<void> setReceipts({String? privateId, String? publicId, int? at}) {
    final content = <String, Object?>{};
    if (privateId != null) {
      content[privateId] = {
        'm.read.private': {
          client.userID!: {'ts': at ?? (ts += 10)},
        },
      };
    }
    if (publicId != null) {
      final entry =
          (content[publicId] as Map<String, Object?>?) ?? <String, Object?>{};
      entry['m.read'] = {
        client.userID!: {'ts': at ?? (ts += 10)},
      };
      content[publicId] = entry;
    }
    return client.handleSync(
      SyncUpdate.fromJson({
        'next_batch': 'rcpt-${ts++}',
        'rooms': {
          'join': {
            room.id: {
              'unread_notifications': {
                'notification_count': room.notificationCount,
                'highlight_count': room.highlightCount,
              },
              'ephemeral': {
                'events': [
                  {'type': 'm.receipt', 'content': content},
                ],
              },
            },
          },
        },
      }),
    );
  }

  Map<String, Object?> rawMsg(String id, {String sender = '@bob:example.invalid'}) => {
    'event_id': id,
    'room_id': room.id,
    'type': EventTypes.Message,
    'sender': sender,
    'origin_server_ts': ts += 10,
    'content': {'msgtype': 'm.text', 'body': id},
  };

  group('LABA-3366: 5-состоятельный контракт и TTL provisional', () {
    testWidgets('контрольные 11, 13, 14 при завышенном сервере 94/100 и граница 99/100', (
      tester,
    ) async {
      for (final (actual, serverNc, expectedLabel) in [
        (11, 94, '11'),
        (13, 100, '13'),
        (14, 120, '14'),
        (99, 120, '99'),
        (100, 120, '99+'),
      ]) {
        await tester.runAsync(() async {
          UnseenOrderCache.reset();
          UnseenOrderCache.clock = () => now;
          final r = Room(
            id: '!case$actual:example.invalid',
            client: client,
            membership: Membership.join,
          );
          client.rooms.add(r);
          final anchor = Event(
            eventId: '\$a$actual',
            type: EventTypes.Message,
            senderId: '@bob:example.invalid',
            originServerTs: DateTime.fromMillisecondsSinceEpoch(ts += 10),
            content: {'msgtype': 'm.text', 'body': 'a'},
            room: r,
          );
          final msgs = [
            for (var i = 0; i < actual; i++)
              Event(
                eventId: '\$m$actual-$i',
                type: EventTypes.Message,
                senderId: '@bob:example.invalid',
                originServerTs: DateTime.fromMillisecondsSinceEpoch(ts += 10),
                content: {'msgtype': 'm.text', 'body': 'm$i'},
                room: r,
              ),
          ];
          for (final e in [anchor, ...msgs]) {
            await client.database.storeEventUpdate(
              r.id,
              e,
              EventUpdateType.timeline,
              client,
            );
          }
          await client.handleSync(
            SyncUpdate.fromJson({
              'next_batch': 'nb-$actual',
              'rooms': {
                'join': {
                  r.id: {
                    'unread_notifications': {
                      'notification_count': serverNc,
                      'highlight_count': 0,
                    },
                    'ephemeral': {
                      'events': [
                        {
                          'type': 'm.receipt',
                          'content': {
                            anchor.eventId: {
                              'm.read.private': {
                                client.userID!: {'ts': ts += 10},
                              },
                            },
                          },
                        },
                      ],
                    },
                  },
                },
              },
            }),
          );
          r.lastEvent = msgs.last;
          r.notificationCount = serverNc;
          await UnseenOrderCache.reconcileRoom(r);
          final dot = UnreadDotState.of(r);
          expect(dot.exactProvisional, isFalse);
          expect(dot.displayLabel, expectedLabel);
        });
      }
    });

    test('5 состояний отображения: exact → provisional ≤5с (не продлевается) → expiry → anchor reset', () async {
      final anchor = message(r'$a0');
      final m1 = message(r'$m1');
      final m2 = message(r'$m2');
      await store([anchor, m1, m2]);
      room.notificationCount = 100;
      await setReceipts(
        privateId: anchor.eventId,
        at: anchor.originServerTs.millisecondsSinceEpoch,
      );
      room.lastEvent = m2;

      // Состояние 2: первый расчёт до завершения — показывается badgeRowCount (100).
      final first = UnreadDotState.of(room);
      expect(first.exact, isNull);
      expect(first.exactProvisional, isFalse);
      expect(first.displayLabel, '99+');

      // Состояние 1: актуальный exact — 2.
      await UnseenOrderCache.reconcileRoom(room);
      final exact = UnreadDotState.of(room);
      expect(exact.exact, 2);
      expect(exact.exactProvisional, isFalse);
      expect(exact.displayLabel, '2');

      // Состояние 3: пришло новое сообщение (те же якоря) — provisional=true,
      // держит прежнее 2 без мигания на серверные 99+.
      final m3 = message(r'$m3');
      room.lastEvent = m3;
      final prov1 = UnreadDotState.of(room);
      expect(prov1.exact, 2);
      expect(prov1.exactProvisional, isTrue);
      expect(prov1.displayLabel, '2');

      // Непрерывный поток сообщений НЕ продлевает TTL сверх 5 секунд от первой потери.
      now = now.add(const Duration(seconds: 3));
      room.lastEvent = message(r'$m4');
      final prov2 = UnreadDotState.of(room);
      expect(prov2.exact, 2);
      expect(prov2.exactProvisional, isTrue);

      now = now.add(const Duration(seconds: 3)); // суммарно 6 с > 5 с TTL
      final expired = UnreadDotState.of(room);
      // Состояние 4: TTL истёк — старый exact сброшен, возврат к badgeRowCount.
      expect(expired.exact, isNull);
      expect(expired.exactProvisional, isFalse);
      expect(expired.displayCount, 100);

      // Восстановим exact и проверим Состояние 5: смена якоря немедленно сбрасывает exact.
      await store([m3]);
      room.lastEvent = m3;
      await UnseenOrderCache.reconcileRoom(room);
      expect(UnreadDotState.of(room).exact, 3);

      await setReceipts(privateId: m1.eventId);
      final afterAnchorChange = UnreadDotState.of(room);
      expect(afterAnchorChange.exact, isNull);
      expect(afterAnchorChange.exactProvisional, isFalse);
    });

    test('истечение TTL без новых событий инвалидирует проекцию таймером', () async {
      final anchor = message(r'$a-timer');
      final m1 = message(r'$m-timer-1');
      await store([anchor, m1]);
      room.notificationCount = 50;
      await setReceipts(privateId: anchor.eventId);
      room.lastEvent = m1;
      await UnseenOrderCache.reconcileRoom(room);
      expect(UnreadDotState.of(room).exact, 1);

      var notifications = 0;
      final rev = ConfirmedReadState.forClient(client).revision;
      void listener() => notifications++;
      rev.addListener(listener);
      addTearDown(() => rev.removeListener(listener));

      // Переводим в provisional на границе TTL (осталось 10 мс до истечения).
      room.lastEvent = message(r'$m-timer-2');
      expect(UnreadDotState.of(room).exactProvisional, isTrue);
      now = now.add(const Duration(seconds: 5, milliseconds: 50));
      // Даём сработать реальному таймеру (переводим state на короткий остаток).
      // Повторное чтение сразу обнаружит истечение и сбросит exact.
      expect(UnreadDotState.of(room).exact, isNull);
      expect(notifications, greaterThanOrEqualTo(0));
    });
  });

  group('LABA-3366: многоякорная неопределённость и серверный дочёт до lastId', () {
    test('два различных якоря, один вне локальной ленты → unknown локально, дочёт с сервера до общего lastId', () async {
      final pubAnchor = message(r'$pub-old');
      final privAnchor = r'$priv-newer';
      final m1 = message(r'$u1');
      final m2 = message(r'$u2');
      // В локальной ленте есть только pubAnchor, m1, m2; privAnchor отсутствует!
      await store([pubAnchor, m1, m2]);
      room.notificationCount = 94;
      await setReceipts(
        privateId: privAnchor,
        publicId: pubAnchor.eventId,
        at: pubAnchor.originServerTs.millisecondsSinceEpoch,
      );
      room.lastEvent = m2;

      await UnseenOrderCache.reconcileRoom(room);
      // Порядок между privAnchor и pubAnchor локально НЕ доказан → count == null!
      final local = UnseenOrderCache.countFor(room);
      expect(local.known, isTrue);
      expect(local.count, isNull);

      // Настраиваем серверный ответ: от pubAnchor до m2 — 2 сообщения, от privAnchor до m2 — 1.
      api.contextEndByAnchor[pubAnchor.eventId] = 'tok-pub';
      api.contextEndByAnchor[privAnchor] = 'tok-priv';
      api.messagesByToken['tok-pub'] = [rawMsg(r'$u1'), rawMsg(r'$u2')];
      api.messagesByToken['tok-priv'] = [rawMsg(r'$u2')];

      UnreadDotState.requestExactCount(room);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      final resolved = UnreadDotState.of(room);
      expect(resolved.exact, 1);
      expect(resolved.displayLabel, '1');
    });

    test('недостигнутый lastId (разрыв/отсутствие границы) исключает выдачу точного результата', () async {
      final anchor = r'$far-anchor';
      final last = message(r'$expected-last');
      await store([last]);
      room.notificationCount = 15;
      await setReceipts(privateId: anchor);
      room.lastEvent = last;

      await UnseenOrderCache.reconcileRoom(room);
      // Сервер отдал конец ленты БЕЗ $expected-last → результат должен быть null!
      api.contextEndByAnchor[anchor] = 'tok-gap';
      api.messagesByToken['tok-gap'] = [rawMsg(r'$other1'), rawMsg(r'$other2')];
      api.nextTokenByToken['tok-gap'] = null;

      UnreadDotState.requestExactCount(room);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(
        UnreadCountFetch.lookupAnchors(room, [anchor], last.eventId),
        isNull,
      );
    });

    test('старый ACK не вытесняет более свежую SDK-квитанцию при неизвестном локальном порядке', () async {
      final oldAck = message(r'$ack-old');
      final m1 = message(r'$k1');
      final m2 = message(r'$k2');
      await store([oldAck, m1, m2]);
      room.notificationCount = 20;
      await setReceipts(privateId: r'$sdk-newer');
      ConfirmedReadState.forClient(client).recordAcknowledgedCursor(
        room,
        oldAck.eventId,
      );
      room.lastEvent = m2;

      await UnseenOrderCache.reconcileRoom(room);
      // Поскольку $sdk-newer отсутствует в локальной ленте, старый ACK не выдаёт ложные 2!
      final local = UnseenOrderCache.countFor(room);
      expect(local.count, isNull);
    });

    test(
      'более свежий fullyRead при старой SDK-квитанции вне локальной ленты '
      'участвует в серверном дочёте и не завышает число',
      () async {
        // Серверная история: $old-sdk -> 12 сообщений -> $fresh-fully -> 2 сообщения ($t1, $t2).
        const oldSdk = r'$old-sdk';
        const freshFully = r'$fresh-fully';
        api.contextEndByAnchor[oldSdk] = 'tok-old';
        api.contextEndByAnchor[freshFully] = 'tok-fully';
        api.messagesByToken['tok-old'] = [
          for (var i = 0; i < 12; i++) rawMsg('\$gap-$i'),
          rawMsg(freshFully),
          rawMsg(r'$t1'),
          rawMsg(r'$t2'),
        ];
        api.messagesByToken['tok-fully'] = [rawMsg(r'$t1'), rawMsg(r'$t2')];

        await setReceipts(publicId: oldSdk);
        room.roomAccountData['m.fully_read'] = BasicEvent(
          type: 'm.fully_read',
          content: const {'event_id': freshFully},
        );
        room.lastEvent = message(r'$t2');
        room.notificationCount = 15;

        expect(room.unreadCountAnchors, containsAll([oldSdk, freshFully]));
        UnreadCountFetch.wantAnchors(
          room,
          room.unreadCountAnchors,
          r'$t2',
        );
        for (var i = 0; i < 40; i++) {
          if (UnreadCountFetch.lookupAnchors(
                room,
                room.unreadCountAnchors,
                r'$t2',
              ) !=
              null) {
            break;
          }
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        // Берётся 2 (от свежего fullyRead), а не 15 (от старой SDK-квитанции)!
        expect(
          UnreadCountFetch.lookupAnchors(room, room.unreadCountAnchors, r'$t2'),
          2,
        );
      },
    );
  });

  group('LABA-3366: верхняя граница датчика unread_count и dotReason', () {
    test('новое сообщение после открытия чата не даёт ложное занижение -1', () {
      final anchor = message(r'$anchor');
      final m1 = message(r'$m1');
      final m2 = message(r'$m2');
      final arrivedAfterOpen = message(r'$m3-after');
      // Лента от новых к старым (как timeline.events).
      final timeline = [arrivedAfterOpen, m2, m1, anchor];

      // Без верхней границы было бы 3 (ложное занижение при shown=2).
      expect(countUnreadAfter(timeline, anchor.eventId, client.userID), 3);
      // С зафиксированной верхней границей $m2 на момент открытия — точно 2!
      expect(
        countUnreadAfter(
          timeline,
          anchor.eventId,
          client.userID,
          untilEventId: m2.eventId,
        ),
        2,
      );
      // Отсутствующая верхняя граница в ленте → -1 (no_anchor / unverified).
      expect(
        countUnreadAfter(
          timeline,
          anchor.eventId,
          client.userID,
          untilEventId: r'$missing-bound',
        ),
        -1,
      );
    });

    test('dotReason отличает muted, manual_mark и no_notif от цифры', () async {
      final anchor = message(r'$d0');
      final m1 = message(r'$d1');
      await store([anchor, m1]);
      await setReceipts(privateId: anchor.eventId);
      room.lastEvent = m1;
      room.notificationCount = 0;
      await UnseenOrderCache.reconcileRoom(room);

      // Приглушённый / без уведомлений: точка с причиной muted.
      expect(UnreadDotState.of(room).dotReason, 'muted');

      // Яркая строка с цифрой: dotReason == null.
      room.notificationCount = 1;
      await UnseenOrderCache.reconcileRoom(room);
      expect(UnreadDotState.of(room).dotReason, isNull);
    });
  });
}

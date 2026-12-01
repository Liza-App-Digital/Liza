// ledger:RL-dm-hero-hydration-after-cache-clear
//
// После clearCache() SDK (миграция схемы БД в сборке 3818, свежий логин)
// DM-комнаты приходят initial sync-ом как partial: member партнёра лежит
// только в БД, в памяти его нет → буква вместо фото, логин вместо ФИО.
// Стартовый прогрев видит ноль комнат. DmHeroHydrator добирает по sync.

// ignore_for_file: depend_on_referenced_packages

import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';

import 'package:liza/utils/dm_hero_hydrator.dart';
import 'package:liza/widgets/matrix.dart' show prefetchDmHeroes;

import 'test_client.dart';

const _partner = '@petr:example.invalid';
const _avatar = 'mxc://example.invalid/petr';

MatrixEvent _member(
  String userId, {
  String? displayname,
  String? avatarUrl,
  String eventId = '\$m',
}) => MatrixEvent(
  type: EventTypes.RoomMember,
  eventId: eventId,
  senderId: userId,
  originServerTs: DateTime.now(),
  stateKey: userId,
  content: {
    'membership': 'join',
    if (displayname != null) 'displayname': displayname,
    if (avatarUrl != null) 'avatar_url': avatarUrl,
  },
);

Future<Room> _syncDm(
  Client client,
  String roomId, {
  required String partnerId,
  List<MatrixEvent>? state,
  String batch = 'b1',
}) async {
  final direct = Map<String, dynamic>.from(
    client.accountData['m.direct']?.content ?? const {},
  );
  direct[partnerId] = [roomId];
  await client.handleSync(
    SyncUpdate(
      nextBatch: batch,
      accountData: [BasicEvent(type: 'm.direct', content: direct)],
      rooms: RoomsUpdate(
        join: {
          roomId: JoinedRoomUpdate(
            summary: RoomSummary.fromJson({
              'm.heroes': [partnerId],
              'm.joined_member_count': 2,
            }),
            state:
                state ??
                [
                  _member(
                    partnerId,
                    displayname: 'Петр Гречихо',
                    avatarUrl: _avatar,
                    eventId: '\$m-$roomId',
                  ),
                ],
          ),
        },
      ),
    ),
  );
  return client.getRoomById(roomId)!;
}

void main() {
  group('DmHeroHydrator на реальном Client + БД', () {
    late Client client;

    setUp(() async {
      client = await prepareTestClient(loggedIn: true);
      // Гасим фоновый sync-цикл FakeMatrixApi: тест сам подаёт sync.
      await client.abortSync();
    });
    tearDown(() async => client.dispose(closeDatabase: true));

    test('AC:RL-dm-hero-hydration-after-cache-clear/1 — member только в БД '
        '→ после прогона имя и фото партнёра в памяти', () async {
      final room = await _syncDm(
        client,
        '!dm1:example.invalid',
        partnerId: _partner,
      );
      // Воспроизведение бага: комната partial, state партнёра в памяти нет.
      expect(room.partial, isTrue);
      expect(room.getState(EventTypes.RoomMember, _partner), isNull);

      final hydrator = DmHeroHydrator(
        client,
        hydrateRoom: (r) => prefetchDmHeroes([r]),
      );
      await hydrator.run();

      final user = room.getState(EventTypes.RoomMember, _partner)?.asUser(room);
      expect(user?.displayName, 'Петр Гречихо');
      expect(user?.avatarUrl.toString(), _avatar);
      expect(room.getLocalizedDisplayname(), 'Петр Гречихо');
    });

    test(
      'AC:RL-dm-hero-hydration-after-cache-clear/1 red-proof — стартовый '
      'прогрев по списку комнат на момент регистрации (пустому) не лечит',
      () async {
        final startupSnapshot = client.rooms
            .where((r) => r.id == '!dm1:example.invalid')
            .toList();
        await prefetchDmHeroes(startupSnapshot);
        final room = await _syncDm(
          client,
          '!dm1:example.invalid',
          partnerId: _partner,
        );
        expect(room.getState(EventTypes.RoomMember, _partner), isNull);
      },
    );

    test('AC:RL-dm-hero-hydration-after-cache-clear/2 — DM, пришедшая после '
        'первого прогона, гидратируется следующим', () async {
      final hydrator = DmHeroHydrator(
        client,
        hydrateRoom: (r) => prefetchDmHeroes([r]),
      );
      await hydrator.run();
      final room = await _syncDm(
        client,
        '!dm2:example.invalid',
        partnerId: _partner,
        batch: 'b2',
      );
      expect(room.getState(EventTypes.RoomMember, _partner), isNull);
      await hydrator.run();
      expect(
        room
            .getState(EventTypes.RoomMember, _partner)
            ?.asUser(room)
            .avatarUrl
            .toString(),
        _avatar,
      );
    });

    test('AC:RL-dm-hero-hydration-after-cache-clear/3 — один заход на комнату; '
        'пустую повторяем только через 10 мин', () async {
      var now = DateTime(2026, 11, 26, 12);
      final calls = <String>[];
      await _syncDm(client, '!dm3:example.invalid', partnerId: _partner);
      final hydrator = DmHeroHydrator(
        client,
        clock: () => now,
        // Не поднимает state: имитирует недоступный профиль.
        hydrateRoom: (r) async => calls.add(r.id),
      );
      await hydrator.run();
      await hydrator.run();
      expect(calls.where((id) => id == '!dm3:example.invalid'), hasLength(1));

      now = now.add(const Duration(minutes: 9));
      await hydrator.run();
      expect(calls.where((id) => id == '!dm3:example.invalid'), hasLength(1));

      now = now.add(const Duration(minutes: 1));
      await hydrator.run();
      expect(calls.where((id) => id == '!dm3:example.invalid'), hasLength(2));
    });

    test('AC:RL-dm-hero-hydration-after-cache-clear/3 — неполный state '
        '(без аватара) — ровно один заход за сессию', () async {
      var now = DateTime(2026, 11, 26, 12);
      final calls = <String>[];
      final room = await _syncDm(
        client,
        '!dm4:example.invalid',
        partnerId: _partner,
      );
      room.setState(
        Event.fromMatrixEvent(
          _member(_partner, displayname: 'Петр', eventId: '\$partial'),
          room,
        ),
      );
      final hydrator = DmHeroHydrator(
        client,
        clock: () => now,
        hydrateRoom: (r) async => calls.add(r.id),
      );
      await hydrator.run();
      now = now.add(const Duration(hours: 1));
      await hydrator.run();
      expect(calls.where((id) => id == '!dm4:example.invalid'), hasLength(1));
    });

    test('AC:RL-dm-hero-hydration-after-cache-clear/6 — single-flight: '
        'второй вызов во время прогона не начинает новый', () async {
      await _syncDm(client, '!dm6:example.invalid', partnerId: _partner);
      final gate = Completer<void>();
      var started = 0;
      final hydrator = DmHeroHydrator(
        client,
        hydrateRoom: (r) async {
          if (r.id == '!dm6:example.invalid') started++;
          await gate.future;
        },
      );
      final first = hydrator.run();
      final second = hydrator.run();
      expect(identical(first, second), isTrue);
      gate.complete();
      await first;
      expect(started, 1);
    });

    test('зависшая комната не держит очередь дольше таймаута', () async {
      await _syncDm(client, '!dmA:example.invalid', partnerId: _partner);
      await _syncDm(
        client,
        '!dmB:example.invalid',
        partnerId: '@ivan:example.invalid',
        batch: 'b2',
      );
      final done = <String>[];
      final hydrator = DmHeroHydrator(
        client,
        perRoomTimeout: const Duration(milliseconds: 50),
        hydrateRoom: (r) async {
          if (r.id == '!dmA:example.invalid') {
            await Completer<void>().future;
          }
          done.add(r.id);
        },
      );
      await hydrator.run();
      expect(done, contains('!dmB:example.invalid'));
    });
  });

  group('roomsNeedingHeroHydration — выбор комнат', () {
    late Client client;

    setUp(() async {
      client = await prepareTestClient(loggedIn: true);
      await client.abortSync();
    });
    tearDown(() async => client.dispose(closeDatabase: true));

    test('AC:RL-dm-hero-hydration-after-cache-clear/4 — не-DM комнаты '
        'не выбираются', () async {
      await client.handleSync(
        SyncUpdate(
          nextBatch: 'g1',
          rooms: RoomsUpdate(
            join: {
              '!group:example.invalid': JoinedRoomUpdate(
                state: [_member(_partner, displayname: 'Петр')],
              ),
            },
          ),
        ),
      );
      final picked = roomsNeedingHeroHydration(
        [client.getRoomById('!group:example.invalid')!],
        {},
        DateTime.now(),
      );
      expect(picked, isEmpty);
    });

    test('AC:RL-dm-hero-hydration-after-cache-clear/5 — DM с полным state '
        'партнёра не выбирается', () async {
      final room = await _syncDm(
        client,
        '!full:example.invalid',
        partnerId: _partner,
      );
      await prefetchDmHeroes([room]);
      expect(
        room.getState(EventTypes.RoomMember, _partner),
        isNotNull,
        reason: 'предусловие: state поднят',
      );
      expect(roomsNeedingHeroHydration([room], {}, DateTime.now()), isEmpty);
    });
  });

  test('AC:RL-dm-hero-hydration-after-cache-clear/2 — matrix.dart подписывает '
      'гидратор на каждый sync, включая initial, и снимает подписку', () {
    final src = File('lib/widgets/matrix.dart').readAsStringSync();
    final sub = RegExp(
      r'onDmHydrateSub\[name\] \?\?= c\.onSync\.stream\s*\.rateLimit\(',
    );
    expect(
      sub.hasMatch(src),
      isTrue,
      reason:
          'без фильтра rooms != null: после clearCache комнаты приходят '
          'именно initial sync-ом',
    );
    expect(src, contains('onDmHydrateSub[name]?.cancel();'));
    expect(src, contains('_dmHeroHydrators.remove(name)?.dispose();'));
  });
}

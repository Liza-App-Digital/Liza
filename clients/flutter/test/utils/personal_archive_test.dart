// ignore_for_file: depend_on_referenced_packages

import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';
import 'package:vodozemac/vodozemac.dart' as vod;

import 'package:liza/utils/personal_archive.dart';

import 'test_client.dart';

const _cryptoLibrary = String.fromEnvironment('LIZA_VODOZEMAC_TEST_LIBRARY');

/// Личный архив (как в Telegram) — правило «чат в архиве / вернулся в список».
///
/// Запрос Романа Мамуткина 20.12: «чтобы владелец чата мог перемещать чат в
/// архив через меню, которое вылазит через длинный тап». Решение владельца
/// 21.12 — личный архив: чат пропадает из списка только у меня, я остаюсь
/// участником и владельцем.
///
/// ledger:RL-personal-archive
void main() {
  setUpAll(() async {
    if (_cryptoLibrary.isNotEmpty && !vod.isInitialized()) {
      await vod.init(libraryPath: _cryptoLibrary, wasmPath: _cryptoLibrary);
    }
  });

  late Client client;
  const roomId = '!archived:example.invalid';
  const archivedAt = 10000;

  setUp(() async {
    client = await prepareTestClient(loggedIn: true);
  });

  tearDown(() async {
    await client.dispose(closeDatabase: true);
  });

  Room newRoom({int? archivedTs = archivedAt}) {
    final room = Room(id: roomId, client: client, membership: Membership.join);
    if (archivedTs != null) {
      room.roomAccountData['m.tag'] = BasicEvent(
        type: 'm.tag',
        content: {
          'tags': {
            personalArchiveTag: {'ts': archivedTs},
          },
        },
      );
    }
    return room;
  }

  Event message(Room room, {required String sender, required int ts}) => Event(
    eventId: '\$m$ts',
    senderId: sender,
    originServerTs: DateTime.fromMillisecondsSinceEpoch(ts),
    type: EventTypes.Message,
    content: {'msgtype': 'm.text', 'body': 'x'},
    room: room,
  );

  void mute(Room room) {
    client.accountData['m.push_rules'] = BasicEvent(
      type: 'm.push_rules',
      content: {
        'global': {
          'override': [
            {
              'rule_id': room.id,
              'default': false,
              'enabled': true,
              'conditions': [
                {'kind': 'event_match', 'key': 'room_id', 'pattern': room.id},
              ],
              'actions': [],
            },
          ],
        },
      },
    );
  }

  test('AC:RL-personal-archive/1 без тега чат не в архиве', () {
    expect(isPersonallyArchived(newRoom(archivedTs: null)), isFalse);
  });

  test('AC:RL-personal-archive/2 с тегом, старые сообщения — в архиве', () {
    final room = newRoom();
    room.lastEvent = message(room, sender: '@other:x', ts: archivedAt - 1);
    expect(personalArchivedAt(room), archivedAt);
    expect(isPersonallyArchived(room), isTrue);
  });

  test('AC:RL-personal-archive/3 уведомления включены, после архивации написал '
      'другой — чат вернулся в список', () {
    final room = newRoom();
    room.lastEvent = message(room, sender: '@other:x', ts: archivedAt + 1);
    expect(room.pushRuleState, PushRuleState.notify); // sanity
    expect(isPersonallyArchived(room), isFalse);
  });

  test('AC:RL-personal-archive/4 своё сообщение чат из архива не достаёт', () {
    final room = newRoom();
    room.lastEvent = message(room, sender: client.userID!, ts: archivedAt + 1);
    expect(isPersonallyArchived(room), isTrue);
  });

  test('AC:RL-personal-archive/5 уведомления выключены — чат остаётся в архиве '
      'и при новых сообщениях', () {
    final room = newRoom();
    mute(room);
    room.lastEvent = message(room, sender: '@other:x', ts: archivedAt + 1);
    expect(room.pushRuleState, isNot(PushRuleState.notify)); // sanity
    expect(isPersonallyArchived(room), isTrue);
  });

  test('AC:RL-personal-archive/6 покинутый чат — не личный архив', () {
    final room = newRoom()..membership = Membership.leave;
    expect(isPersonallyArchived(room), isFalse);
  });

  Event relation(Room room, String relType) => Event(
    eventId: '\$edit',
    senderId: '@other:x',
    originServerTs: DateTime.fromMillisecondsSinceEpoch(archivedAt + 5),
    type: EventTypes.Message,
    content: {
      'msgtype': 'm.text',
      'body': '* x',
      'm.relates_to': {'rel_type': relType, 'event_id': r'$old'},
    },
    room: room,
  );

  test('AC:RL-personal-archive/11 чужая правка чат из архива не достаёт, '
      'ответ в ветке — достаёт', () {
    final room = newRoom();
    room.lastEvent = relation(room, RelationshipTypes.edit);
    expect(isPersonallyArchived(room), isTrue);
    room.lastEvent = relation(room, RelationshipTypes.thread);
    expect(isPersonallyArchived(room), isFalse);
  });

  group('возврат закрепляется', () {
    late String path;
    late ArchiveReturnWatcher watcher;
    late FakeMatrixApi api;
    int? serverTs;
    var deletes = 0;
    var failures = 0;

    setUp(() async {
      client.backgroundSync = false;
      await client.abortSync();
      api = FakeMatrixApi.currentApi!;
      path =
          '/client/v3/user/${Uri.encodeComponent(client.userID!)}'
          '/rooms/${Uri.encodeComponent(roomId)}/tags';
      serverTs = archivedAt;
      deletes = 0;
      failures = 0;
      api.api['GET']![path] = (_) {
        if (failures > 0) {
          failures--;
          throw Exception('offline');
        }
        return {
          'tags': {
            if (serverTs != null) personalArchiveTag: {'ts': serverTs},
          },
        };
      };
      api.api['DELETE']!['$path/$personalArchiveTag'] = (_) {
        deletes++;
        serverTs = null;
        return <String, Object?>{};
      };
      watcher = ArchiveReturnWatcher(client);
    });
    tearDown(() => watcher.dispose());

    var n = 0;
    MatrixEvent event(
      String sender,
      int ts, {
      String type = EventTypes.Message,
      Map<String, Object?> content = const {'msgtype': 'm.text', 'body': 'x'},
    }) => MatrixEvent(
      eventId: '\$e${n++}',
      senderId: sender,
      originServerTs: DateTime.fromMillisecondsSinceEpoch(ts),
      type: type,
      content: content,
    );

    /// Порция /sync; [tagTs] — тег в той же порции (null — без изменений).
    Future<void> sync(
      List<MatrixEvent> events, {
      int? tagTs,
      bool dropTag = false,
      bool muted = false,
    }) async {
      await client.handleSync(
        SyncUpdate(
          nextBatch: 'b${n++}',
          accountData: [
            if (muted)
              BasicEvent(
                type: 'm.push_rules',
                content: {
                  'global': {
                    'room': [
                      {
                        'rule_id': roomId,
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
              roomId: JoinedRoomUpdate(
                timeline: TimelineUpdate(events: events),
                accountData: [
                  if (tagTs != null || dropTag)
                    BasicEvent(
                      type: 'm.tag',
                      content: {
                        'tags': {
                          if (tagTs != null) personalArchiveTag: {'ts': tagTs},
                        },
                      },
                    ),
                ],
              ),
            },
          ),
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 60));
    }

    Room room() => client.getRoomById(roomId)!;

    test('AC:RL-personal-archive/10 написал другой → тег снят; мой ответ и '
        'отключение уведомлений чат обратно не прячут', () async {
      await sync([event('@other:x', archivedAt)], tagTs: archivedAt);
      expect(isPersonallyArchived(room()), isTrue);
      expect(deletes, 0);

      await sync([event('@other:x', archivedAt + 1)]);
      expect(deletes, 1);
      await sync([event(client.userID!, archivedAt + 2)], dropTag: true);
      expect(isPersonallyArchived(room()), isFalse);
      await sync([], muted: true);
      expect(room().pushRuleState, isNot(PushRuleState.notify)); // sanity
      expect(isPersonallyArchived(room()), isFalse);
      expect(deletes, 1);
    });

    test('AC:RL-personal-archive/10 чужое и мой ответ в одной порции, '
        'в том числе зашифрованные', () async {
      const cipher = {'algorithm': 'm.megolm.v1.aes-sha2', 'ciphertext': 'x'};
      await sync([event('@other:x', archivedAt)], tagTs: archivedAt);
      await sync([
        event(
          '@other:x',
          archivedAt + 1,
          type: EventTypes.Encrypted,
          content: cipher,
        ),
        event(
          client.userID!,
          archivedAt + 2,
          type: EventTypes.Encrypted,
          content: cipher,
        ),
      ]);
      expect(deletes, 1);
    });

    test('AC:RL-personal-archive/10 возврат до обновления Лизы (тег есть, '
        'последнее сообщение чужое) закрепляется любым sync', () async {
      watcher.dispose();
      await sync([event('@other:x', archivedAt + 1)], tagTs: archivedAt);
      expect(deletes, 0);
      watcher = ArchiveReturnWatcher(client);
      await client.handleSync(SyncUpdate(nextBatch: 'empty'));
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(deletes, 1);
    });

    test('AC:RL-personal-archive/11 не закрепляют: моё сообщение, правка, '
        'реакция, старое событие, отключённые уведомления', () async {
      await sync([event('@other:x', archivedAt)], tagTs: archivedAt);
      await sync([
        event(client.userID!, archivedAt + 1),
        event(
          '@other:x',
          archivedAt + 2,
          content: {
            'body': '* x',
            'm.relates_to': {
              'rel_type': RelationshipTypes.edit,
              'event_id': r'$e0',
            },
          },
        ),
        event(
          '@other:x',
          archivedAt + 3,
          type: EventTypes.Reaction,
          content: {
            'm.relates_to': {
              'rel_type': RelationshipTypes.reaction,
              'event_id': r'$e0',
              'key': '👍',
            },
          },
        ),
        event('@other:x', archivedAt - 5),
      ]);
      expect(deletes, 0);
      await sync([event('@other:x', archivedAt + 4)], muted: true);
      expect(deletes, 0);
      expect(isPersonallyArchived(room()), isTrue);
    });

    const pollVote = {
      'm.relates_to': {'rel_type': 'm.reference', 'event_id': r'$poll'},
      PollEventContent.responseType: {
        'answers': ['1'],
      },
    };

    // SDK оставляет в порции sync шифротекст, а расшифрованное отдаёт только в
    // onTimelineEvent — решение должно приниматься по нему.
    test('AC:RL-personal-archive/11 зашифрованные голос в опросе и завершение '
        'звонка не закрепляют, сообщение и новый опрос — закрепляют', () async {
      Future<void> encrypted(String type, Map<String, Object?> content) async {
        final raw = event(
          '@other:x',
          archivedAt + 1,
          type: EventTypes.Encrypted,
          content: const {'algorithm': AlgorithmTypes.megolmV1AesSha2},
        );
        client.onTimelineEvent.add(
          Event(
            eventId: raw.eventId,
            senderId: raw.senderId,
            originServerTs: raw.originServerTs,
            type: type,
            content: content,
            room: room(),
          ),
        );
        client.onSync.add(
          SyncUpdate(
            nextBatch: 'e',
            rooms: RoomsUpdate(
              join: {
                roomId: JoinedRoomUpdate(
                  timeline: TimelineUpdate(events: [raw]),
                ),
              },
            ),
          ),
        );
        await Future<void>.delayed(const Duration(milliseconds: 60));
      }

      await sync([event('@other:x', archivedAt)], tagTs: archivedAt);
      await encrypted(PollEventContent.responseType, pollVote);
      await encrypted(EventTypes.CallHangup, const {'call_id': 'c'});
      expect(deletes, 0);
      await encrypted(PollEventContent.startType, const {});
      expect(deletes, 1);
      serverTs = archivedAt;
      await encrypted(EventTypes.Message, const {'body': 'x'});
      expect(deletes, 2);
    });

    test(
      'AC:RL-personal-archive/11 то же на настоящем Megolm через handleSync',
      () async {
        expect(client.encryptionEnabled, isTrue);
        await sync([event('@other:x', archivedAt)], tagTs: archivedAt);
        room().setState(
          Event(
            eventId: r'$encryption',
            type: EventTypes.Encryption,
            stateKey: '',
            senderId: '@other:x',
            originServerTs: DateTime.fromMillisecondsSinceEpoch(1),
            content: const {'algorithm': AlgorithmTypes.megolmV1AesSha2},
            room: room(),
          ),
        );
        final seen = <String>[];
        final sub = client.onTimelineEvent.stream.listen(
          (event) => seen.add(event.type),
        );
        addTearDown(sub.cancel);
        Future<void> encrypted(
          String type,
          Map<String, Object?> content,
        ) async {
          final payload = await client.encryption!.encryptGroupMessagePayload(
            roomId,
            Map.of(content),
            type: type,
          );
          await sync([
            event(
              '@other:x',
              archivedAt + 1,
              type: EventTypes.Encrypted,
              content: payload,
            ),
          ]);
        }

        await encrypted(PollEventContent.responseType, pollVote);
        await encrypted(EventTypes.CallHangup, const {'call_id': 'c'});
        expect(deletes, 0);
        await encrypted(EventTypes.Message, const {
          'msgtype': 'm.text',
          'body': 'x',
        });
        expect(deletes, 1);
        expect(seen, [
          PollEventContent.responseType,
          EventTypes.CallHangup,
          EventTypes.Message,
        ]);
      },
      skip: _cryptoLibrary.isEmpty
          ? 'Укажите путь к Vodozemac в LIZA_VODOZEMAC_TEST_LIBRARY'
          : false,
    );

    test('AC:RL-personal-archive/12 сбой по одному чату не задерживает '
        'остальные', () async {
      const brokenId = '!broken:example.invalid';
      final base =
          '/client/v3/user/${Uri.encodeComponent(client.userID!)}'
          '/rooms/${Uri.encodeComponent(brokenId)}/tags';
      api.api['GET']![base] = (_) => throw Exception('403');
      await sync([event('@other:x', archivedAt)], tagTs: archivedAt);
      final broken = Room(
        id: brokenId,
        client: client,
        membership: Membership.join,
      );
      broken.roomAccountData['m.tag'] = BasicEvent(
        type: 'm.tag',
        content: {
          'tags': {
            personalArchiveTag: {'ts': archivedAt},
          },
        },
      );
      broken.lastEvent = message(
        broken,
        sender: '@other:x',
        ts: archivedAt + 1,
      );
      client.rooms.insert(0, broken);
      await sync([event('@other:x', archivedAt + 1)]);
      expect(deletes, 1);
    });

    test('AC:RL-personal-archive/12 заархивирован заново на другом устройстве '
        '→ тег не снимается', () async {
      await sync([event('@other:x', archivedAt)], tagTs: archivedAt);
      serverTs = archivedAt + 100;
      await sync([event('@other:x', archivedAt + 1)]);
      expect(deletes, 0);
      expect(serverTs, archivedAt + 100);
    });

    test('AC:RL-personal-archive/12 сбой сети → повтор на следующем sync, даже '
        'если там мой ответ', () async {
      await sync([event('@other:x', archivedAt)], tagTs: archivedAt);
      failures = 1;
      await sync([event('@other:x', archivedAt + 1)]);
      expect(deletes, 0);
      await sync([event(client.userID!, archivedAt + 2)]);
      expect(deletes, 1);
    });

    test('AC:RL-personal-archive/12 время архивации — серверное время '
        'последнего события; без него — часы', () async {
      final sent = <Object?>[];
      api.api['PUT']!['$path/$personalArchiveTag'] = (data) {
        sent.add(data);
        return <String, Object?>{};
      };
      await sync([event('@other:x', 777)]);
      await archivePersonally(room());
      // Часы устройства спешат на час, сообщение ещё не ушло.
      final wrong = DateTime.now().add(const Duration(hours: 1));
      room().lastEvent = Event(
        eventId: 'local',
        senderId: client.userID!,
        originServerTs: wrong,
        type: EventTypes.Message,
        content: const {'body': 'x'},
        room: room(),
        status: EventStatus.sending,
      );
      await archivePersonally(room());
      expect('${sent.first}', contains('777'));
      expect(
        '${sent.last}',
        isNot(contains('${wrong.millisecondsSinceEpoch}')),
      );
    });
  });
}

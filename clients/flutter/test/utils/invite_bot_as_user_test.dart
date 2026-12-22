// ledger:RL-bot-invite-as-user
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';

import 'package:liza/widgets/interactive_bot_permissions.dart';

import 'test_client.dart';

const _roomId = '!r:example.invalid';
const _bot = '@bot:example.invalid';
const _path = '/client/v3/rooms/!r%3Aexample.invalid/state/m.room.power_levels';

class _Room extends Room {
  _Room(Client client) : super(id: _roomId, client: client);

  final invited = <String>[];
  final operations = <String>[];
  Map<String, dynamic> power = {};
  bool forbidPut = false;
  bool ignorePut = false;
  int? failRead;
  int reads = 0;
  int? levelAfterInvite;

  @override
  Future<void> invite(
    String userID, {
    String? reason,
    bool? waitForSync,
  }) async {
    operations.add('invite');
    invited.add(userID);
    if (levelAfterInvite != null) {
      power['users'][userID] = levelAfterInvite;
    }
  }
}

Future<_Room> _setup({int own = 100, int? bot, int defaultLevel = 0}) async {
  final api = FakeMatrixApi();
  final client = await prepareTestClient(loggedIn: true, httpClient: api);
  addTearDown(() => client.dispose(closeDatabase: true));
  final room = _Room(client)
    ..power = {
      'users': {client.userID!: own, if (bot != null) _bot: bot},
      'users_default': defaultLevel,
      'invite': 50,
    };
  api.api['GET']![_path] = (req) {
    room.operations.add('get');
    if (++room.reads == room.failRead) {
      throw MatrixException.fromJson({'errcode': 'M_FORBIDDEN', 'error': 'no'});
    }
    return room.power;
  };
  api.api['PUT']![_path] = (req) {
    room.operations.add('put');
    if (room.forbidPut) {
      throw MatrixException.fromJson({'errcode': 'M_FORBIDDEN', 'error': 'no'});
    }
    if (!room.ignorePut) {
      room.power = jsonDecode(req) as Map<String, dynamic>;
    }
    return {'event_id': r'$e'};
  };
  return room;
}

void main() {
  Future<void> expectBlocked(_Room room) async {
    await expectLater(
      inviteBotAsUser(room, _bot),
      throwsA(
        isA<BotInviteLevelException>().having(
          (e) => e.invited,
          'invited',
          false,
        ),
      ),
    );
    expect(room.invited, isEmpty);
  }

  group('бот приглашается обычным участником [AC:RL-bot-invite-as-user/1]', () {
    test('новый бот — без записи уровней, приглашение уходит', () async {
      final room = await _setup();
      await inviteBotAsUser(room, _bot);
      expect(room.invited, [_bot]);
      expect(room.operations, ['get', 'invite', 'get']);
    });

    test(
      'вышел модератором — возвращается с 0 [AC:RL-bot-invite-as-user/2]',
      () async {
        final room = await _setup(bot: 50);
        await inviteBotAsUser(room, _bot);
        expect(room.invited, [_bot]);
        expect(room.operations, ['get', 'put', 'get', 'invite', 'get']);
        expect(room.power['users'], {room.client.userID: 100, _bot: 0});
        expect(room.power['invite'], 50);
      },
    );

    test(
      'явно устанавливает 0 при ненулевом users_default или отрицательном PL',
      () async {
        for (final room in [
          await _setup(defaultLevel: 20),
          await _setup(bot: -1),
        ]) {
          await inviteBotAsUser(room, _bot);
          expect(room.power['users'][_bot], 0);
          expect(room.operations, ['get', 'put', 'get', 'invite', 'get']);
        }
      },
    );

    test(
      'приглашающий не выше бота — отказ [AC:RL-bot-invite-as-user/3]',
      () async {
        final room = await _setup(bot: 100);
        await expectBlocked(room);
        expect(room.operations, ['get']);
      },
    );

    test(
      'нет права менять уровни — отказ [AC:RL-bot-invite-as-user/3]',
      () async {
        final room = await _setup(bot: 50)
          ..forbidPut = true;
        await expectBlocked(room);
        expect(room.operations, ['get', 'put']);
      },
    );

    test(
      'сбой чтения до или после понижения — отказ [AC:RL-bot-invite-as-user/3]',
      () async {
        for (final n in [1, 2]) {
          final room = await _setup(bot: 50)
            ..failRead = n;
          await expectBlocked(room);
        }
      },
    );

    test('успешный ответ PUT без фактического понижения — отказ', () async {
      final room = await _setup(bot: 50)
        ..ignorePut = true;
      await expectBlocked(room);
      expect(room.operations, ['get', 'put', 'get']);
    });

    test('некорректные данные о правах не считаются уровнем 0', () async {
      for (final invalid in [
        {'users': 'broken'},
        {'users_default': '50'},
        {
          'users': {_bot: '50'},
        },
      ]) {
        final room = await _setup()
          ..power = invalid;
        await expectBlocked(room);
      }
    });

    test(
      'если список кандидатов устарел, права и членство не меняются',
      () async {
        final room = await _setup(bot: 50);
        expect(
          await inviteBotAsUser(room, _bot, stillAllowed: () => false),
          isFalse,
        );
        expect(room.operations, ['get']);
        expect(room.invited, isEmpty);
      },
    );

    test(
      'повторно сбрасывает права, изменившиеся в момент приглашения',
      () async {
        final room = await _setup()
          ..levelAfterInvite = 50;
        await inviteBotAsUser(room, _bot);
        expect(room.power['users'][_bot], 0);
        expect(room.operations, ['get', 'invite', 'get', 'put', 'get']);
      },
    );

    test(
      'отличает сбой проверки после отправки [AC:RL-bot-invite-as-user/5]',
      () async {
        final room = await _setup()
          ..failRead = 2;
        await expectLater(
          inviteBotAsUser(room, _bot),
          throwsA(
            isA<BotInviteLevelException>().having(
              (e) => e.invited,
              'invited',
              true,
            ),
          ),
        );
        expect(room.invited, [_bot]);
      },
    );
  });
}

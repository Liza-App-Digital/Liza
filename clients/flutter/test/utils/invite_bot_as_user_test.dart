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

  @override
  Future<void> invite(
    String userID, {
    String? reason,
    bool? waitForSync,
  }) async => invited.add(userID);
}

/// Возвращает комнату и список записанных `users` (по одному элементу на PUT).
Future<(_Room, List<Map<String, dynamic>>)> _setup({
  required int own,
  int? bot,
  bool forbidPut = false,
}) async {
  final writes = <Map<String, dynamic>>[];
  var power = <String, dynamic>{};
  final api = FakeMatrixApi();
  api.api['GET']![_path] = (req) => power;
  api.api['PUT']![_path] = (req) {
    if (forbidPut) {
      throw MatrixException.fromJson({'errcode': 'M_FORBIDDEN', 'error': 'no'});
    }
    power = jsonDecode(req) as Map<String, dynamic>;
    writes.add(Map<String, dynamic>.from(power['users'] as Map));
    return {'event_id': r'$e'};
  };
  final client = await prepareTestClient(loggedIn: true, httpClient: api);
  power = {
    'users': {client.userID!: own, if (bot != null) _bot: bot},
    'users_default': 0,
  };
  return (_Room(client), writes);
}

void main() {
  group('бот приглашается обычным участником [AC:RL-bot-invite-as-user/1]', () {
    test('новый бот — без записи уровней, приглашение уходит', () async {
      final (room, writes) = await _setup(own: 100);
      await inviteBotAsUser(room, _bot);
      expect(room.invited, [_bot]);
      expect(writes, isEmpty);
    });

    test(
      'вышел модератором — возвращается с 0 [AC:RL-bot-invite-as-user/2]',
      () async {
        final (room, writes) = await _setup(own: 100, bot: 50);
        await inviteBotAsUser(room, _bot);
        expect(room.invited, [_bot]);
        expect(writes.first[_bot], 0);
      },
    );

    test('вышел админом, приглашающий не выше — приглашение проходит '
        '[AC:RL-bot-invite-as-user/3]', () async {
      final (room, writes) = await _setup(own: 100, bot: 100);
      await inviteBotAsUser(room, _bot);
      expect(room.invited, [_bot]);
      expect(writes, isEmpty);
    });

    test('нет права менять уровни — приглашение проходит '
        '[AC:RL-bot-invite-as-user/3]', () async {
      final (room, _) = await _setup(own: 100, bot: 50, forbidPut: true);
      await inviteBotAsUser(room, _bot);
      expect(room.invited, [_bot]);
    });
  });
}

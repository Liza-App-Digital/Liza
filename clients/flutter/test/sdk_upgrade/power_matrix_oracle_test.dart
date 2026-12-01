// ledger:RL-matrix-sdk-upgrade
// AC:RL-matrix-sdk-upgrade/9
//
// Оракул прав «роль × действие» (AC-9). Снят на matrix 4.1.0 (25.11.2026).
// В С1 power level становится extension type `PowerLevel`, в С2+ меняется
// разбор `power_levels`/создателя — гейты UI обязаны дать ТОТ ЖЕ ответ.
//
// Строки:  <тип комнаты>/<роль смотрящего>  (+ кейсы без power_levels).
// Роли:    member(0) / moderator(50) / admin(99, в Liza «админ») /
//          owner(100, в Liza «владелец») / creator (room v12, создатель без
//          записи в users — SDK даёт ему максимум) / bot_target — действия
//          над сервисным аккаунтом @liza.
// Действия (1 = разрешено/кнопка видна, 0 = запрещено/скрыто) — реальные
// гейты приложения:
//  kick, ban        — SDK user.canKick/canBan (меню участника);
//  role             — canChangeMemberPowerLevel(sdkAllows: …) (меню участника);
//  owner_transfer   — canTransferOwnershipTo (меню участника);
//  redact_other     — ChatController.canRedactEvent(чужое) — РЕАЛЬНЫЙ метод;
//  edit_other       — ChatController.canEditEvent(чужое);
//  pin              — ChatController.canPinEvent;
//  react, unreact   — room.canSendReaction / canRedactOwnReaction;
//  send, invite     — SDK canSendDefaultMessages / canInvite;
//  settings         — SDK canChangeStateEvent(m.room.name) + гейт экрана
//                     деталей канала (ownPowerLevel >= adminPowerLevel);
//  hide             — room.canHideMembers.
//
// Режим записи: ORACLE_RECORD=1 flutter test test/sdk_upgrade/power_matrix_oracle_test.dart

// ignore_for_file: depend_on_referenced_packages

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';

import 'package:liza/pages/chat/chat.dart';
import 'package:liza/utils/chat_topology.dart';
import 'package:liza/widgets/member_power_level_actions.dart';

import '../utils/test_client.dart';
import 'sdk_adapter.dart';

const _host = 'example.invalid';
const _target = '@vera:$_host';
const _bot = '@liza:$_host';
const _creatorOther = '@founder:$_host';

/// Ожидания 4.1. Ключ — `<комната>/<роль>`.
const Map<String, String> _expected4_1 = {
  // ORACLE-TABLE-BEGIN
  'group/member':
      'kick=0 ban=0 role=0 owner_transfer=0 redact_other=0 edit_other=0 pin=0 react=1 unreact=1 send=1 invite=0 settings=0/1 hide=0',
  'group/member/bot_target':
      'kick=0 ban=0 role=0 owner_transfer=0 redact_other=0 edit_other=0 pin=0 react=1 unreact=1 send=1 invite=0 settings=0/1 hide=0',
  'group/moderator':
      'kick=1 ban=1 role=0 owner_transfer=0 redact_other=1 edit_other=0 pin=1 react=1 unreact=1 send=1 invite=1 settings=1/1 hide=0',
  'group/moderator/bot_target':
      'kick=0 ban=0 role=0 owner_transfer=0 redact_other=1 edit_other=0 pin=1 react=1 unreact=1 send=1 invite=1 settings=1/1 hide=0',
  'group/admin':
      'kick=1 ban=1 role=0 owner_transfer=0 redact_other=1 edit_other=0 pin=1 react=1 unreact=1 send=1 invite=1 settings=1/1 hide=1',
  'group/admin/bot_target':
      'kick=1 ban=1 role=0 owner_transfer=0 redact_other=1 edit_other=0 pin=1 react=1 unreact=1 send=1 invite=1 settings=1/1 hide=1',
  'group/owner':
      'kick=1 ban=1 role=1 owner_transfer=1 redact_other=1 edit_other=0 pin=1 react=1 unreact=1 send=1 invite=1 settings=1/1 hide=1',
  'group/owner/bot_target':
      'kick=1 ban=1 role=1 owner_transfer=0 redact_other=1 edit_other=0 pin=1 react=1 unreact=1 send=1 invite=1 settings=1/1 hide=1',
  'group/creator':
      'kick=1 ban=1 role=1 owner_transfer=1 redact_other=1 edit_other=0 pin=1 react=1 unreact=1 send=1 invite=1 settings=1/1 hide=1',
  'group/creator/bot_target':
      'kick=1 ban=1 role=1 owner_transfer=0 redact_other=1 edit_other=0 pin=1 react=1 unreact=1 send=1 invite=1 settings=1/1 hide=1',
  'channel/member':
      'kick=0 ban=0 role=0 owner_transfer=0 redact_other=0 edit_other=0 pin=0 react=1 unreact=1 send=0 invite=0 settings=0/0 hide=0',
  'channel/member/bot_target':
      'kick=0 ban=0 role=0 owner_transfer=0 redact_other=0 edit_other=0 pin=0 react=1 unreact=1 send=0 invite=0 settings=0/0 hide=0',
  'channel/moderator':
      'kick=1 ban=1 role=0 owner_transfer=0 redact_other=1 edit_other=0 pin=1 react=1 unreact=1 send=0 invite=1 settings=1/0 hide=0',
  'channel/moderator/bot_target':
      'kick=0 ban=0 role=0 owner_transfer=0 redact_other=1 edit_other=0 pin=1 react=1 unreact=1 send=0 invite=1 settings=1/0 hide=0',
  'channel/admin':
      'kick=1 ban=1 role=0 owner_transfer=0 redact_other=1 edit_other=0 pin=1 react=1 unreact=1 send=0 invite=1 settings=1/1 hide=1',
  'channel/admin/bot_target':
      'kick=1 ban=1 role=0 owner_transfer=0 redact_other=1 edit_other=0 pin=1 react=1 unreact=1 send=0 invite=1 settings=1/1 hide=1',
  'channel/owner':
      'kick=1 ban=1 role=1 owner_transfer=1 redact_other=1 edit_other=0 pin=1 react=1 unreact=1 send=1 invite=1 settings=1/1 hide=1',
  'channel/owner/bot_target':
      'kick=1 ban=1 role=1 owner_transfer=0 redact_other=1 edit_other=0 pin=1 react=1 unreact=1 send=1 invite=1 settings=1/1 hide=1',
  'channel/creator':
      'kick=1 ban=1 role=1 owner_transfer=1 redact_other=1 edit_other=0 pin=1 react=1 unreact=1 send=1 invite=1 settings=1/1 hide=1',
  'channel/creator/bot_target':
      'kick=1 ban=1 role=1 owner_transfer=0 redact_other=1 edit_other=0 pin=1 react=1 unreact=1 send=1 invite=1 settings=1/1 hide=1',
  'no_power_levels_v10/member':
      'own=0 target=0 kick=0 ban=0 role=0 owner_transfer=0 redact_other=0 edit_other=0 pin=1 react=1 unreact=1 send=1 invite=1 settings=1/1 hide=0',
  'no_power_levels_v12/member':
      'own=0 target=0 kick=0 ban=0 role=0 owner_transfer=0 redact_other=0 edit_other=0 pin=1 react=1 unreact=1 send=1 invite=1 settings=1/1 hide=0',
  'no_power_levels_v10/creator':
      'own=100 target=0 kick=1 ban=1 role=1 owner_transfer=1 redact_other=1 edit_other=0 pin=1 react=1 unreact=1 send=1 invite=1 settings=1/1 hide=1',
  'no_power_levels_v12/creator':
      'own=9007199254740991 target=0 kick=1 ban=1 role=1 owner_transfer=1 redact_other=1 edit_other=0 pin=1 react=1 unreact=1 send=1 invite=1 settings=1/1 hide=1',
  // ORACLE-TABLE-END
};

final bool _record = Platform.environment['ORACLE_RECORD'] == '1';

class _FakeChatController extends ChatController {
  _FakeChatController(this._room);
  final Room _room;
  @override
  Room get room => _room;
  @override
  List<Client?> get currentRoomBundle => [_room.client];
}

enum _RoomKind { group, channel }

/// Роль смотрящего: уровень в `users` (null — записи нет) и создатель ли он.
typedef _Role = ({String name, int? level, bool creator});

const List<_Role> _roles = [
  (name: 'member', level: 0, creator: false),
  (name: 'moderator', level: moderatorPowerLevel, creator: false),
  (name: 'admin', level: adminPowerLevel, creator: false),
  (name: 'owner', level: ownerPowerLevel, creator: false),
  (name: 'creator', level: null, creator: true),
];

Future<Room> _room(
  Client client, {
  required String roomId,
  required _RoomKind kind,
  required _Role role,
  bool withPowerLevels = true,
  String roomVersion = '12',
}) {
  final me = client.userID!;
  final override = kind == _RoomKind.channel
      ? channelPowerLevelOverride()
      : groupPowerLevelOverride();
  final users = <String, int>{
    _creatorOther: ownerPowerLevel,
    _target: 0,
    _bot: moderatorPowerLevel,
    if (role.level != null) me: role.level!,
  };
  final creator = role.creator ? me : _creatorOther;
  return seedRoom(
    client,
    roomId,
    state: [
      rawEvent(
        type: EventTypes.RoomCreate,
        sender: creator,
        stateKey: '',
        content: {
          'room_version': roomVersion,
          if (kind == _RoomKind.channel) 'com.liza.chat.type': 'channel',
        },
      ),
      for (final (id, name) in [
        (me, 'Я'),
        (_target, 'Вера'),
        (_bot, 'Лиза'),
        (_creatorOther, 'Основатель'),
      ])
        rawEvent(
          type: EventTypes.RoomMember,
          sender: id,
          stateKey: id,
          content: {'membership': 'join', 'displayname': name},
        ),
      if (withPowerLevels)
        rawEvent(
          type: EventTypes.RoomPowerLevels,
          sender: creator,
          stateKey: '',
          content: {
            // Шаблон Synapse + override Liza (как при создании комнаты).
            'users_default': 0,
            'events_default': 0,
            'state_default': 50,
            'ban': 50,
            'kick': 50,
            'redact': 50,
            'invite': 0,
            'events': synapseDefaultEventPowerLevels,
            ...override,
            'users': users,
          },
        ),
    ],
  );
}

String _bit(bool v) => v ? '1' : '0';

/// Строка прав смотрящего в [room] по отношению к [targetId].
String _row(Room room, String targetId) {
  final me = room.client.userID!;
  final other = buildEvent(
    room,
    rawEvent(
      type: EventTypes.Message,
      sender: targetId,
      content: {'msgtype': MessageTypes.Text, 'body': 'чужое'},
    ),
  );
  final controller = _FakeChatController(room);
  final own = ownPowerLevelOf(room);
  return [
    'kick=${_bit(sdkCanKickMember(room, targetId))}',
    'ban=${_bit(sdkCanBanMember(room, targetId))}',
    'role=${_bit(canChangeMemberPowerLevel(callerId: me, targetId: targetId, sdkAllows: sdkAllowsChangeRoleOf(room, targetId)))}',
    'owner_transfer=${_bit(canTransferOwnershipTo(ownPowerLevel: own, callerId: me, targetId: targetId, targetPowerLevel: powerLevelOf(room, targetId), targetJoined: true, isDirectChat: false))}',
    'redact_other=${_bit(controller.canRedactEvent(other))}',
    'edit_other=${_bit(controller.canEditEvent(other))}',
    'pin=${_bit(controller.canPinEvent(other))}',
    'react=${_bit(room.canSendReaction)}',
    'unreact=${_bit(room.canRedactOwnReaction)}',
    'send=${_bit(sdkCanSendMessages(room))}',
    'invite=${_bit(sdkCanInvite(room))}',
    'settings=${_bit(sdkCanChangeState(room, EventTypes.RoomName))}'
        '/${_bit(!room.isChannel || own >= adminPowerLevel)}',
    'hide=${_bit(room.canHideMembers)}',
  ].join(' ');
}

void _oracle(String key, String actual) {
  if (_record) {
    // ignore: avoid_print
    print("ORACLE  '$key': '$actual',");
    return;
  }
  expect(
    _expected4_1.containsKey(key),
    isTrue,
    reason: 'нет ожидания 4.1 для $key',
  );
  expect(actual, _expected4_1[key], reason: 'роль×действия $key');
}

void main() {
  late Client client;

  setUp(() async {
    client = await prepareTestClient(loggedIn: true);
    client.backgroundSync = false;
  });

  tearDown(() => client.dispose(closeDatabase: true));

  for (final kind in _RoomKind.values) {
    for (final role in _roles) {
      test('${kind.name}/${role.name} AC:RL-matrix-sdk-upgrade/9', () async {
        final room = await _room(
          client,
          roomId: '!${kind.name}-${role.name}:$_host',
          kind: kind,
          role: role,
        );
        // Гейты живут в открытом чате/меню участника — там SDK уже догрузил
        // полное состояние (power_levels в partial-комнате на 4.1 нет).
        await openRoomState(room);
        _oracle('${kind.name}/${role.name}', _row(room, _target));
        _oracle('${kind.name}/${role.name}/bot_target', _row(room, _bot));
      });
    }
  }

  // Комнаты без события power_levels: SDK падает на дефолты спецификации
  // (создатель 100, остальные 0) — так живут старые/федеративные комнаты.
  for (final role in [_roles.first, _roles.last]) {
    for (final version in ['10', '12']) {
      test(
        'без power_levels v$version/${role.name} AC:RL-matrix-sdk-upgrade/9',
        () async {
          final room = await _room(
            client,
            roomId: '!nopl-$version-${role.name}:$_host',
            kind: _RoomKind.group,
            role: role,
            withPowerLevels: false,
            roomVersion: version,
          );
          await openRoomState(room);
          _oracle(
            'no_power_levels_v$version/${role.name}',
            'own=${ownPowerLevelOf(room)} target=${powerLevelOf(room, _target)} '
                '${_row(room, _target)}',
          );
        },
      );
    }
  }
}

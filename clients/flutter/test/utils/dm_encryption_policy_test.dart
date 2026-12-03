// ledger:RL-dm-encryption-by-peer-kind
// AC:RL-dm-encryption-by-peer-kind/1 AC:RL-dm-encryption-by-peer-kind/2
// AC:RL-dm-encryption-by-peer-kind/3 AC:RL-dm-encryption-by-peer-kind/4
// AC:RL-dm-encryption-by-peer-kind/5 AC:RL-dm-encryption-by-peer-kind/6
// AC:RL-dm-encryption-by-peer-kind/7 AC:RL-dm-encryption-by-peer-kind/9
// AC:RL-dm-encryption-by-peer-kind/10
//
// LABA-3049: личные чаты ЛЮДЕЙ шифруем, боты/ИИ/support/BotFather — нет.
// Страж на ЖИВОМ Client + FakeMatrixApi: читаем тело реального POST /createRoom
// (`m.room.encryption` в initial_state), а не вызовы обёртки.
//
// Red-proof:
//   RP-1: вернуть в воронке `enableEncryption: false` → AC-1 «человек» красный.
//   RP-6: считать роль «неизвестна» человеком (убрать `roleKnown`) → AC-6 красный.
//   RP-2: игнорировать `enabled` → AC-2 красный.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';

import 'package:liza/utils/backup_nudge.dart';
import 'package:liza/utils/direct_chat_ensure.dart';
import 'package:liza/utils/dm_encryption_policy.dart';
import 'package:liza/utils/update_policy.dart';
import 'package:liza/utils/user_role_service.dart';
import 'test_client.dart';

const _human = '@alice:example.invalid';
const _aiByRole = '@helper:example.invalid';
const _botHs = '@assistant:bots.liza.ru';
const _botFather = '@botfather:example.invalid';
const _support = '@support:example.invalid';

bool _encrypted(Map<String, Object?> body) =>
    (body['initial_state'] as List? ?? const []).any(
      (s) => (s as Map)['type'] == EventTypes.Encryption,
    );

void main() {
  group('AC-1/2: таблица dmEncryptionSkipReason (∀ вид собеседника)', () {
    String? verdict({
      bool enabled = true,
      bool available = true,
      bool self = false,
      bool bot = false,
      bool roleKnown = true,
      bool ai = false,
      bool keys = true,
    }) => dmEncryptionSkipReason(
      enabled: enabled,
      encryptionAvailable: available,
      isSelf: self,
      isBot: bot,
      roleKnown: roleKnown,
      isAi: ai,
      hasDeviceKeys: keys,
    );

    test('человек с известной ролью и ключами → шифруем', () {
      expect(verdict(), isNull);
    });

    test('каждое нарушенное условие → отказ', () {
      expect(verdict(enabled: false), isNotNull, reason: 'флаг выключен');
      expect(verdict(available: false), isNotNull);
      expect(verdict(self: true), isNotNull);
      expect(verdict(bot: true), isNotNull, reason: 'bot-like/BotFather');
      expect(verdict(ai: true), isNotNull, reason: 'роль ai');
      expect(verdict(roleKnown: false), isNotNull, reason: 'роль неизвестна');
      expect(verdict(keys: false), isNotNull, reason: 'нет ключей устройств');
    });
  });

  group('AC-1/3/4/5/7: воронка ensureDirectChat на живом createRoom', () {
    late Client client;
    late FakeMatrixApi api;
    late List<Map<String, Object?>> bodies;

    void hookCreateRoom() {
      var n = 0;
      api.api['POST']!['/client/v3/createRoom'] = (data) {
        final body = Map<String, Object?>.from(
          (data is String ? jsonDecode(data) : data) as Map,
        );
        bodies.add(body);
        final roomId = '!created${n++}:example.invalid';
        client.rooms = [...client.rooms, Room(id: roomId, client: client)];
        return {'room_id': roomId};
      };
    }

    // Решатель как в проде, но без сети: человек → да, остальное → нет.
    Future<bool> decider(Client c, String peer) async =>
        !{_aiByRole, _botHs, _botFather, _support}.contains(peer);

    setUp(() async {
      client = await prepareTestClient(loggedIn: true);
      FakeMatrixApi.client = client;
      api = (client.httpClient as dynamic).inner as FakeMatrixApi;
      client.rooms.clear();
      bodies = [];
      hookCreateRoom();
    });

    tearDown(() => client.dispose(closeDatabase: true));

    test('AC-1: ∀ peer — m.room.encryption ⇔ человек', () async {
      for (final peer in [_human, _aiByRole, _botHs, _botFather, _support]) {
        await client.ensureDirectChat(peer, decider: decider);
      }
      expect(bodies.length, 5);
      expect(_encrypted(bodies[0]), isTrue, reason: 'человек');
      for (var i = 1; i < 5; i++) {
        expect(_encrypted(bodies[i]), isFalse, reason: 'не человек #$i');
      }
    });

    test('AC-2: без решателя (флаг выключен) никто не шифруется', () async {
      for (final peer in [_human, _aiByRole]) {
        await client.ensureDirectChat(peer);
      }
      expect(bodies.every((b) => !_encrypted(b)), isTrue);
    });

    test(
      'AC-3: существующий DM — createRoom не вызывается, решатель тоже',
      () async {
        var asked = 0;
        Future<bool> counting(Client c, String p) async {
          asked++;
          return true;
        }

        final first = await client.ensureDirectChat(_human, decider: counting);
        final second = await client.ensureDirectChat(_human, decider: counting);
        expect(second, first);
        expect(bodies.length, 1);
        expect(
          asked,
          1,
          reason: 'для существующего DM решение не запрашивается',
        );
      },
    );

    test('AC-4: forceNew идёт по тем же правилам', () async {
      await client.ensureDirectChat(_human, decider: decider, forceNew: true);
      await client.ensureDirectChat(_botHs, decider: decider, forceNew: true);
      expect(_encrypted(bodies[0]), isTrue);
      expect(_encrypted(bodies[1]), isFalse);
    });

    test(
      'AC-5: initialState вызывающего сохраняется вместе с шифрованием',
      () async {
        await client.ensureDirectChat(
          _human,
          decider: decider,
          initialState: [
            StateEvent(type: 'com.liza.test', content: {'k': 'v'}),
          ],
        );
        final types = [
          for (final s in bodies.single['initial_state'] as List)
            (s as Map)['type'],
        ];
        expect(types, containsAll(['com.liza.test', EventTypes.Encryption]));
      },
    );

    test(
      'AC-7: N параллельных вызовов → один createRoom, решатель один раз',
      () async {
        var asked = 0;
        Future<bool> counting(Client c, String p) async {
          asked++;
          await Future<void>.delayed(const Duration(milliseconds: 10));
          return true;
        }

        final ids = await Future.wait([
          client.ensureDirectChat(_human, decider: counting),
          client.ensureDirectChat(_human, decider: counting),
          client.ensureDirectChat(_human, decider: counting),
        ]);
        expect(ids.toSet().length, 1);
        expect(bodies.length, 1);
        expect(asked, 1);
        expect(_encrypted(bodies.single), isTrue);
      },
    );
  });

  group('AC-6: shouldEncryptDm — неопределённость ⇒ не шифровать', () {
    late Client client;
    late UserRoleService roles;

    setUp(() async {
      client = await prepareTestClient(loggedIn: true);
      roles = UserRoleService(() => client);
    });

    tearDown(() async {
      roles.dispose();
      await client.dispose(closeDatabase: true);
    });

    test('роль не загрузилась (пустой кэш, сети нет) → false', () async {
      final r = await shouldEncryptDm(
        client: client,
        peer: _human,
        roles: roles,
        enabled: true,
        encryptionAvailable: true,
        timeout: const Duration(milliseconds: 200),
      );
      expect(r, isFalse);
    });

    test('роль известна, но ключей устройств нет → false', () async {
      roles.applyToDeviceEvent(_human, {
        'code': 'user',
        'label': 'Пользователь',
      });
      final r = await shouldEncryptDm(
        client: client,
        peer: _human,
        roles: roles,
        enabled: true,
        encryptionAvailable: true,
        timeout: const Duration(milliseconds: 200),
      );
      expect(r, isFalse);
    });

    test('роль ai → false, даже при включённом флаге', () async {
      roles.applyToDeviceEvent(_aiByRole, {'code': 'ai', 'label': 'ИИ'});
      final r = await shouldEncryptDm(
        client: client,
        peer: _aiByRole,
        roles: roles,
        enabled: true,
        encryptionAvailable: true,
        timeout: const Duration(milliseconds: 200),
      );
      expect(r, isFalse);
    });

    test('флаг dm_encryption по умолчанию выключен и берётся из политики', () {
      expect(UpdatePolicy.none.dmEncryption, isFalse);
      expect(UpdatePolicy.fromJson({'stage': 'none'}).dmEncryption, isFalse);
      expect(
        UpdatePolicy.fromJson({
          'stage': 'none',
          'dm_encryption': true,
        }).dmEncryption,
        isTrue,
      );
    });
  });

  group('AC-10: BackupNudge — не чаще раза в 14 дней', () {
    final now = DateTime.utc(2026, 12, 2);
    test('первый раз и по истечении интервала — пора', () {
      expect(BackupNudge.isDue(lastShownMs: null, now: now), isTrue);
      final old = now.subtract(const Duration(days: 14));
      expect(
        BackupNudge.isDue(lastShownMs: old.millisecondsSinceEpoch, now: now),
        isTrue,
      );
    });
    test('раньше интервала — не показываем', () {
      final recent = now.subtract(const Duration(days: 13));
      expect(
        BackupNudge.isDue(lastShownMs: recent.millisecondsSinceEpoch, now: now),
        isFalse,
      );
    });
  });

  group(
    'AC-9: резервная копия ключа доступна не только developer (source)',
    () {
      // Исходниковый страж: рендер экрана настроек требует всего MatrixState.
      // Живой клик-путь — в чек-листе приёмки RL (manual).
      test('/backup без гейта роли; пункт настроек без IfDeveloper', () {
        final routes = File('lib/config/routes.dart').readAsStringSync();
        final i = routes.indexOf("path: '/backup'");
        final block = routes.substring(i, routes.indexOf("path: '/i/:code'"));
        expect(block.contains("return '/rooms'"), isFalse);
        // wipe без подтверждения — только developer
        expect(block, contains('isCurrentUserDeveloper'));

        final view = File(
          'lib/pages/settings/settings_view.dart',
        ).readAsStringSync();
        final j = view.indexOf('Icons.backup_outlined');
        expect(j, greaterThan(0));
        final before = view.substring(view.lastIndexOf('Divider(', j) - 400, j);
        expect(before.contains('IfDeveloper('), isFalse);

        final settings = File(
          'lib/pages/settings/settings.dart',
        ).readAsStringSync();
        final k = settings.indexOf('void firstRunBootstrapAction');
        expect(
          settings.substring(k, k + 200).contains('isCurrentUserDeveloper'),
          isFalse,
        );
      });
    },
  );
}

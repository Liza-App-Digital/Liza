import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:matrix/matrix.dart';

import 'package:liza/utils/miniapp_room.dart';
import 'package:liza/utils/stories/frequent_contacts.dart';
import 'package:liza/utils/update_policy.dart';
import 'package:liza/utils/user_role_service.dart';

/// Решает, шифровать ли НОВЫЙ личный чат с [peer] (LABA-3049).
typedef DmEncryptionDecider = Future<bool> Function(Client client, String peer);

/// Глобальный слот: воронка `ensureDirectChat` (10 вызывающих без `context`)
/// берёт решение отсюда. Ставит `MatrixState` (там живёт `UserRoleService`).
/// Пусто ⇒ личные чаты не шифруются, как и до LABA-3049.
abstract final class DmEncryption {
  static DmEncryptionDecider? decider;
}

/// Потолок ожидания роли и ключей собеседника: решение принимается ВНУТРИ
/// воронки, а та выдаёт Future в `showFutureLoadingDialog` (30 с таймаут).
const dmEncryptionLookupTimeout = Duration(seconds: 3);

/// Локальные части служебных ботов, которым нужен текст на сервере.
const _serviceBotLocalparts = {'support'};

/// Чистый вердикт: `null` — шифровать, иначе причина отказа. Любая
/// неопределённость ⇒ отказ (необратимость: шифрование комнаты не отключить,
/// а бот в такой комнате слеп).
String? dmEncryptionSkipReason({
  required bool enabled,
  required bool encryptionAvailable,
  required bool isSelf,
  required bool isBot,
  required bool roleKnown,
  required bool isAi,
  required bool hasDeviceKeys,
}) {
  if (!enabled) return 'flag-off';
  if (!encryptionAvailable) return 'encryption-unavailable';
  if (isSelf) return 'self';
  if (isBot || isAi) return 'bot';
  if (!roleKnown) return 'roles-unknown';
  if (!hasDeviceKeys) return 'no-device-keys';
  return null;
}

/// Собирает факты о [peer] и применяет [dmEncryptionSkipReason].
///
/// Условия шифрования (все сразу): серверный флаг `dm_encryption` включён;
/// E2EE в клиенте доступен; [peer] не бот (бот-хоумсервер / ИИ-localpart /
/// BotFather / support / роль `ai`); роль [peer] известна каталогу (сбой
/// загрузки — не «человек»); у [peer] есть опубликованные ключи устройств —
/// иначе `otherPartyCanReceiveMessages` заблокирует поле ввода, а первое
/// сообщение до join не расшифруется.
Future<bool> shouldEncryptDm({
  required Client client,
  required String peer,
  required UserRoleService roles,
  bool? enabled,
  @visibleForTesting bool? encryptionAvailable,
  Duration timeout = dmEncryptionLookupTimeout,
}) async {
  final on = enabled ?? UpdatePolicyController.dmEncryptionEnabled;
  final available = encryptionAvailable ?? client.encryptionEnabled;
  final localpart = peer.split(':').first.replaceFirst('@', '');
  final isBot =
      isBotLikeMxid(peer) ||
      botFatherLocalparts.contains(localpart) ||
      _serviceBotLocalparts.contains(localpart);
  final isSelf = peer == client.userID;

  // Дорогие запросы — только если дешёвые условия ещё не дали отказ.
  var roleKnown = false;
  var hasKeys = false;
  if (on && available && !isSelf && !isBot) {
    if (roles.getRole(peer) == null) {
      try {
        await roles
            .fetchRoles([peer], client: client, retries: 0)
            .timeout(timeout);
      } catch (_) {}
    }
    roleKnown = roles.getRole(peer) != null;
    if (roleKnown && !roles.isAiUser(peer)) {
      bool probe() =>
          client.userDeviceKeys[peer]?.deviceKeys.values.isNotEmpty == true;
      hasKeys = probe();
      if (!hasKeys) {
        try {
          await client
              .updateUserDeviceKeys(additionalUsers: {peer})
              .timeout(timeout);
        } catch (_) {}
        hasKeys = probe();
      }
    }
  }

  final reason = dmEncryptionSkipReason(
    enabled: on,
    encryptionAvailable: available,
    isSelf: isSelf,
    isBot: isBot,
    roleKnown: roleKnown,
    isAi: roleKnown && roles.isAiUser(peer),
    hasDeviceKeys: hasKeys,
  );
  if (reason != null && reason != 'flag-off') {
    Logs().i('[dm-encrypt] skipped: $reason ($peer)');
  }
  return reason == null;
}

import 'package:matrix/matrix.dart';

import 'package:liza/utils/access_admin_service.dart';
import 'package:liza/utils/channel_stories.dart';
import 'package:liza/utils/chat_topology.dart';
import 'package:liza/utils/company_scope.dart';

/// Признаки технических комнат сторисов и обсуждений каналов, которых не должно
/// быть в карточке участника компании.
bool isTechnicalDossierEntry(DossierEntry entry, Client client) {
  final name = entry.name?.trim();
  if (name != null && (name == 'Stories' || name.startsWith('Stories - '))) {
    return true;
  }
  final room = client.getRoomById(entry.roomId);
  if (room != null) {
    if (room.isHiddenChat ||
        room.lizaChatType == 'stories' ||
        room.isChannelDiscussion ||
        room.channelIdOfStoriesRoom != null) {
      return true;
    }
  }
  return false;
}

/// Собирает множество room_id текущей компании: само корневое пространство и
/// всё его активное поддерево `m.space.child` (плюс известные комнаты иерархии).
Set<String> companyDossierAllowedRoomIds(
  Room space,
  Client client, {
  Iterable<String> extraSubtreeIds = const [],
}) => {
  space.id,
  ...collectSpaceSubtreeRoomIds(space, client),
  ...extraSubtreeIds,
};

/// Клиентская изоляция досье участника рамками текущей компании.
///
/// Дублирует серверный фильтр `?space_id=`, защищая интерфейс в т.ч. на
/// инстансах Synapse до обновления серверного модуля: отсекает чужие каналы
/// (например, «Liza News»), чужие компании, личные DM и технические комнаты
/// сторисов («Без названия» / «Stories - ...»).
AccessDossier filterDossierForCompany({
  required AccessDossier dossier,
  required Room space,
  required Client client,
  Iterable<String> extraSubtreeIds = const [],
}) {
  final allowed = companyDossierAllowedRoomIds(
    space,
    client,
    extraSubtreeIds: extraSubtreeIds,
  );

  bool keep(DossierEntry entry, {required bool isSpaceGroup}) {
    if (!allowed.contains(entry.roomId)) return false;
    if (isTechnicalDossierEntry(entry, client)) return false;
    final room = client.getRoomById(entry.roomId);
    if (!isSpaceGroup && room != null && room.isDirectChat) return false;
    // Безымянный технический артефакт, не являющийся известным живым чатом.
    if (!isSpaceGroup && entry.name == null && room == null) return false;
    return true;
  }

  return dossier.copyWith(
    spaces: dossier.spaces
        .where((e) => keep(e, isSpaceGroup: true))
        .toList(growable: false),
    channels: dossier.channels
        .where((e) => keep(e, isSpaceGroup: false))
        .toList(growable: false),
    bots: dossier.bots
        .where((e) => keep(e, isSpaceGroup: false))
        .toList(growable: false),
    chats: dossier.chats
        .where((e) => keep(e, isSpaceGroup: false))
        .toList(growable: false),
  );
}

/// Режим удаления участника из компании.
enum CompanyRemovalMode {
  /// Исключить из компании и всех её чатов.
  full,

  /// Исключить только из пространства компании, оставив в текущих чатах.
  companyOnly,
}

/// Доступные для назначения уровни прав в комнате при уровне вызывающего
/// [ownPowerLevel] (модель владельца: 100 / 99 / 50 / 0).
List<int> assignableDossierRoleLevels(int ownPowerLevel) {
  final maxLevel = assignableRoleMaxLevel(ownPowerLevel);
  return [
    if (maxLevel >= adminPowerLevel) adminPowerLevel,
    if (maxLevel >= moderatorPowerLevel) moderatorPowerLevel,
    0,
  ];
}

/// Нормализация произвольного power level к стандартной роли карточки.
int normalizedDossierRoleLevel(int powerLevel) {
  if (isOwnerLevel(powerLevel)) return ownerPowerLevel;
  if (powerLevel >= adminPowerLevel) return adminPowerLevel;
  if (powerLevel >= moderatorPowerLevel) return moderatorPowerLevel;
  return 0;
}

AccessLevel accessLevelFromPower(int powerLevel) {
  if (powerLevel >= adminPowerLevel) return AccessLevel.admin;
  if (powerLevel >= moderatorPowerLevel) return AccessLevel.moderator;
  return AccessLevel.user;
}

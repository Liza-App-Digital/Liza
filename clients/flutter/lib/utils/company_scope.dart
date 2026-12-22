import 'package:matrix/matrix.dart';

import 'package:liza/pages/chat_list/chat_list.dart';
import 'package:liza/utils/company_invite_gate.dart';
import 'package:liza/utils/invite_contacts.dart';

/// Режим экрана приглашения — определяет, кого показывать и кого скрывать.
enum CompanyInviteMode {
  /// Сценарий С1: приглашение в саму компанию (root-space) — текущие участники и боты скрыты.
  toCompany,

  /// Сценарий С2+С6: приглашение в группу/канал компании — только участники root-space и агенты компании.
  toCompanyChat,

  /// Сценарий С3: личная группа вне компаний.
  toPersonalChat,
}

/// Служебные боты и инфраструктурные бриджи, которые никогда не должны
/// предлагаться для добавления в чаты (№23).
const serviceBotLocalparts = <String>{
  'botfather',
  'bot_father',
  'support',
  'reports',
  'capsules-admin',
  'tg-bot-adapter',
  'manage-admin-db',
};

bool isAgentAddress(String userId) =>
    userId.endsWith(':bots.liza.ru') || userId == '@cup:liza.cyber-agro.ru';

bool isServiceBotMxid(String userId) {
  if (!userId.startsWith('@')) return false;
  final sep = userId.indexOf(':');
  final localpart = (sep > 1 ? userId.substring(1, sep) : userId.substring(1))
      .trim()
      .toLowerCase();
  return serviceBotLocalparts.contains(localpart);
}

/// Собрать все room_id поддерева пространства (группы, каналы, подпространства).
/// Обход в ширину с защитой от циклов.
Set<String> collectSpaceSubtreeRoomIds(
  Room rootSpace,
  Client client, {
  int maxDepth = 10,
}) {
  final result = <String>{};
  final visitedSpaces = <String>{rootSpace.id};
  var frontier = <Room>[rootSpace];
  var depth = 0;

  while (frontier.isNotEmpty && depth < maxDepth) {
    final next = <Room>[];
    for (final space in frontier) {
      for (final child in space.spaceChildren) {
        final id = child.roomId;
        if (id == null || id.isEmpty || child.via.isEmpty) continue;
        result.add(id);
        final childRoom = client.getRoomById(id);
        if (childRoom != null &&
            childRoom.isSpace &&
            visitedSpaces.add(childRoom.id)) {
          next.add(childRoom);
        }
      }
    }
    frontier = next;
    depth++;
  }
  return result;
}

/// Публичные дети, ещё не попавшие в список чатов. Ответ hierarchy может
/// запаздывать относительно sync, поэтому перепроверяем связь в родителе.
List<SpaceRoomsChunk$2> publicSpaceChildren(
  Room space,
  Iterable<SpaceRoomsChunk$2> rooms,
) {
  final linked = {
    for (final child in space.spaceChildren)
      if (child.via.isNotEmpty) child.roomId,
  };
  final seen = {space.id};
  return rooms.where((room) {
    if (!linked.contains(room.roomId) ||
        !seen.add(room.roomId) ||
        room.joinRule != 'public') {
      return false;
    }
    final known = space.client.getRoomById(room.roomId);
    return known == null || known.membership == Membership.leave;
  }).toList();
}

/// Определить room_id корневого пространства компании, к которому относится [target].
/// Для ЛС и личных групп вне компаний возвращает `null`.
String? resolveCompanySpaceIdForRoom(Room target, Client client) {
  if (target.isSpace) {
    return companyRootOf(target).id;
  }
  if (target.isDirectChat) return null;

  for (final space in client.rooms) {
    if (!space.isSpace || space.membership == Membership.leave) continue;
    final hasChild = space.spaceChildren.any(
      (c) => c.roomId == target.id && c.via.isNotEmpty,
    );
    if (hasChild) {
      return companyRootOf(space).id;
    }
  }

  for (final state
      in target.states[EventTypes.SpaceParent]?.values ??
          const <StrippedStateEvent>[]) {
    final parentId = state.stateKey;
    if (parentId == null || parentId.isEmpty) continue;
    final via = state.content.tryGetList<String>('via');
    if (via == null || via.isEmpty) continue;
    final parent = client.getRoomById(parentId);
    if (parent != null && parent.isSpace) {
      return companyRootOf(parent).id;
    }
  }
  return null;
}

/// Определить сценарий приглашения (С1 / С2 / С3) строго по целевой комнате.
CompanyInviteMode inviteModeForRoom(Room target, Client client) {
  if (target.isSpace) return CompanyInviteMode.toCompany;
  if (resolveCompanySpaceIdForRoom(target, client) != null) {
    return CompanyInviteMode.toCompanyChat;
  }
  return CompanyInviteMode.toPersonalChat;
}

/// Показывать ли вкладку-чип «Компании» в ряду фильтров (№18).
/// На широком экране есть боковая панель компаний — дубль чипа скрываем;
/// внутри выбранной компании чип тоже не нужен.
bool shouldShowCompaniesFilterChip({
  required bool hasNavigationRail,
  required String? activeSpaceId,
}) => !hasNavigationRail && activeSpaceId == null;

/// Сохранить активный фильтр при переключении контекста (№17), сбросив на «Все»
/// только если текущий чип недоступен в новом контексте.
ActiveFilter normalizeFilterForScope({
  required ActiveFilter current,
  required bool showCompanies,
  required bool showChannels,
}) {
  if (current == ActiveFilter.spaces && !showCompanies) {
    return ActiveFilter.allChats;
  }
  if (current == ActiveFilter.channels && !showChannels) {
    return ActiveFilter.allChats;
  }
  return current;
}

/// Относится ли комната [room] к выбранной компании [spaceId].
///
/// Группы/каналы/подпространства определяются по иерархии [subtreeRoomIds],
/// а ЛС (у которых в Matrix нет `m.space.child`) — по принадлежности собеседника
/// к участникам root-space [companyMemberIds] или подключённым агентам [companyAgentIds].
bool roomBelongsToCompany({
  required Room room,
  required String spaceId,
  required Set<String> subtreeRoomIds,
  required Set<String>? companyMemberIds,
  required Set<String>? companyAgentIds,
  required String lizaMxid,
  required bool Function(String userId) isBotOrAi,
}) {
  if (room.id == spaceId) return false;
  if (!room.isDirectChat) return subtreeRoomIds.contains(room.id);

  final peer = room.directChatMatrixID;
  if (peer == null) return false;
  if (isServiceBotMxid(peer)) return false;

  // Подключённый агент компании (из allowlist /liza/bots/available) всегда
  // виден в её контексте — даже для ботов вне bots.liza.ru до загрузки ролей.
  if (companyAgentIds != null && companyAgentIds.contains(peer)) return true;

  // Совпадение домена и даже членство в корне не отменяют запрет реестра.
  if (isBotOrAi(peer) || peer == lizaMxid || isAgentAddress(peer)) return false;
  if (companyMemberIds == null) return false;
  return companyMemberIds.contains(peer);
}

/// Отфильтровать быстрые контакты приглашения по сценарию С1 / С2 / С3 (№19–23).
List<InviteContact> filterInviteContactsByScope({
  required List<InviteContact> contacts,
  required CompanyInviteMode mode,
  required Set<String>? companyMemberIds,
  required Set<String>? companyAgentIds,
  required Set<String>? personalAvailableAgentIds,
  String? companySpaceId,
  Set<String> existingRoomParticipants = const {},
  Set<String> knownBotIds = const {},
}) {
  final out = <InviteContact>[];
  for (final contact in contacts) {
    final isBot =
        contact.isBotOrAi ||
        knownBotIds.contains(contact.userId) ||
        isAgentAddress(contact.userId) ||
        (companyAgentIds?.contains(contact.userId) ?? false) ||
        isServiceBotMxid(contact.userId);
    if (isBot && isServiceBotMxid(contact.userId)) continue;
    switch (mode) {
      case CompanyInviteMode.toCompany:
        if (companyMemberIds == null || isBot) continue;
        if (companyMemberIds.contains(contact.userId)) {
          continue;
        }
        if (existingRoomParticipants.contains(contact.userId)) continue;
        out.add(contact);
      case CompanyInviteMode.toCompanyChat:
        if (isBot) {
          if (companyAgentIds?.contains(contact.userId) ?? false) {
            out.add(contact);
          }
        } else {
          if (companyMemberIds != null &&
              companyMemberIds.contains(contact.userId)) {
            out.add(contact);
          }
        }
      case CompanyInviteMode.toPersonalChat:
        if (isBot) {
          if (personalAvailableAgentIds == null ||
              personalAvailableAgentIds.contains(contact.userId)) {
            out.add(contact);
          }
        } else {
          out.add(contact);
        }
    }
  }
  return out;
}

/// Отфильтровать выдачу поиска людей и агентов по сценарию С1 / С2 / С3 / С5.
List<Profile> filterSearchProfilesByScope({
  required Iterable<Profile> profiles,
  required CompanyInviteMode mode,
  required Set<String>? companyMemberIds,
  required Set<String>? companyAgentIds,
  required Set<String>? personalAvailableAgentIds,
  required bool Function(String userId) isBotOrAi,
  String? companySpaceId,
  Set<String> knownBotIds = const {},
}) {
  final out = <Profile>[];
  for (final profile in profiles) {
    final uid = profile.userId;
    final isBot =
        isBotOrAi(uid) ||
        knownBotIds.contains(uid) ||
        isAgentAddress(uid) ||
        (companyAgentIds?.contains(uid) ?? false) ||
        isServiceBotMxid(uid);
    if (isBot && isServiceBotMxid(uid)) continue;
    switch (mode) {
      case CompanyInviteMode.toCompany:
        if (companyMemberIds == null || isBot) continue;
        if (companyMemberIds.contains(uid)) {
          continue;
        }
        out.add(profile);
      case CompanyInviteMode.toCompanyChat:
        if (isBot) {
          if (companyAgentIds?.contains(uid) ?? false) {
            out.add(profile);
          }
        } else {
          if (companyMemberIds != null && companyMemberIds.contains(uid)) {
            out.add(profile);
          }
        }
      case CompanyInviteMode.toPersonalChat:
        if (isBot) {
          if (personalAvailableAgentIds == null ||
              personalAvailableAgentIds.contains(uid)) {
            out.add(profile);
          }
        } else {
          out.add(profile);
        }
    }
  }
  return out;
}

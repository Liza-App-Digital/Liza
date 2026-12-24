import 'package:flutter/material.dart';

import 'package:collection/collection.dart';

import 'package:matrix/matrix.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/utils/company_scope.dart';
import 'package:liza/utils/miniapp_room.dart'
    show botsHomeserver, miniAppLaunchForRoom;
import 'package:liza/utils/single_space_service.dart';
import 'package:liza/widgets/matrix.dart';
import 'package:liza/widgets/app_toast.dart';

/// Гейт приглашений в компанию (задача 13, спека
/// 2026-10-14-search-sections-and-company-invite-admin-only; звонок 22.12).
///
/// Право — факт настройки компании: порог `invite` в power_levels её главного
/// пространства, не константа. У кого права нет, у того входов «Пригласить» и
/// «Получить ссылку-приглашение» нет вовсе (правило 14.10 «видно всем, без
/// права плашка» отменено). Плашка осталась у ссылки «в Лизу» и QR профиля и на
/// случай экрана, открытого до смены прав. На общих серверах, вне компании и на
/// старом сервере без поля `company` гейт молчит — поведение прежнее.

/// Top-level пространство, в иерархию которого входит [space] (среди комнат
/// клиента). Подпространство может жить на чужом домене (его создал участник
/// с другого инстанса), поэтому класс компании определяется по корню.
Room companyRootOf(Room space) {
  final rooms = space.client.rooms;
  var current = space;
  final seen = <String>{current.id};
  while (true) {
    final parent = rooms.firstWhereOrNull(
      (s) =>
          s.isSpace &&
          !seen.contains(s.id) &&
          s.spaceChildren.any((c) => c.roomId == current.id),
    );
    if (parent == null) return current;
    seen.add(parent.id);
    current = parent;
  }
}

String? _domainOf(String id) {
  final i = id.indexOf(':');
  return i < 0 ? null : id.substring(i + 1);
}

/// Пространство [space] — часть компании ЭТОГО инстанса: инстанс-компания и
/// корень иерархии на домене пользователя.
bool isOwnCompanySpace(Room space, {required bool companyInstance}) {
  if (!companyInstance || !space.isSpace) return false;
  final userId = space.client.userID;
  if (userId == null) return false;
  final rootDomain = _domainOf(companyRootOf(space).id);
  return rootDomain != null && rootDomain == _domainOf(userId);
}

/// Чистая таблица: приглашение надо отклонить плашкой.
bool companyInviteBlocked({
  required bool companySpace,
  required bool canInvite,
}) => companySpace && !canInvite;

void showInviteNotAllowed(BuildContext context) {
  showAppToast(
    context,
    L10n.of(context).inviteNotAllowed,
    tone: AppToastTone.error,
  );
}

/// Общие серверы: пространство там не компания (`auto_add_new` выключен).
const _sharedServers = {'user.liza.ru', botsHomeserver};

/// Главное пространство компании, в дереве которой лежит [room], либо null:
/// [room] вне компании, чат mini App, на общем сервере или корень клиенту не виден. Класс
/// чужого сервера клиенту неизвестен, поэтому чужой корень — компания, если это
/// не общий сервер.
Room? companyOf(Room room, {required bool companyInstance}) {
  final rootId = resolveCompanySpaceIdForRoom(room, room.client);
  final root = rootId == null ? null : room.client.getRoomById(rootId);
  final domain = root == null ? null : _domainOf(root.id);
  if (root == null || domain == null) return null;
  // Ссылка чата mini App ведёт в приложение, а не в компанию — как на сервере.
  if (miniAppLaunchForRoom(room) != null) return null;
  final isCompany = domain == _domainOf(room.client.userID ?? '')
      ? companyInstance
      : !_sharedServers.contains(domain);
  return isCompany ? root : null;
}

/// Можно ли приглашать в компанию, которой принадлежит [room]. null — [room]
/// не в компании, решает прежнее правило самой комнаты.
bool? companyInviteRight(BuildContext context, Room room) {
  final root = companyOf(
    room,
    companyInstance: Matrix.of(context).singleSpaceService.isCompanyInstance,
  );
  if (root == null) return null;
  return root.membership == Membership.join && root.canInvite;
}

/// Вход «Пригласить» в пространство [room]: показывать ли его. В компании —
/// только при праве компании и самого пространства; иначе [legacyVisible].
bool companyInviteEntryVisible(
  BuildContext context,
  Room room, {
  required bool legacyVisible,
}) {
  final right = companyInviteRight(context, room);
  return right == null ? legacyVisible : right && room.canInvite;
}

/// Перед приглашением в пространство [room]: false + плашка, если это
/// пространство компании и права приглашать нет. Людей в чаты не касается.
bool ensureCanInviteToSpace(BuildContext context, Room room) {
  if (!room.isSpace ||
      companyInviteEntryVisible(context, room, legacyVisible: true)) {
    return true;
  }
  showInviteNotAllowed(context);
  return false;
}

/// Перед созданием ссылки на [room] (чат, канал или пространство): ссылка
/// вводит и в компанию, поэтому нужно право компании.
bool ensureCanCreateInviteLink(BuildContext context, Room room) {
  if (companyInviteRight(context, room) ?? true) return true;
  showInviteNotAllowed(context);
  return false;
}

/// Перед приглашением в Лизу (ссылка регистрации): на инстансе-компании
/// регистрация по ссылке автоматически вводит в компанию, поэтому право
/// проверяется по главному пространству. Главное пространство ещё не
/// известно клиенту — не блокируем (сервер перепроверит).
bool ensureCanInviteToLiza(BuildContext context) {
  final service = Matrix.of(context).singleSpaceService;
  final client = Matrix.of(context).client;
  final mainRoom = mainCompanyRoom(service, client);
  if (mainRoom == null) return true;
  if (!companyInviteBlocked(
    companySpace: true,
    canInvite: mainRoom.canInvite,
  )) {
    return true;
  }
  showInviteNotAllowed(context);
  return false;
}

/// Главное пространство инстанса-компании среди комнат [client], либо null.
Room? mainCompanyRoom(SingleSpaceService service, Client client) {
  if (!service.isCompanyInstance) return null;
  final mainId = service.mainRootSpaceId;
  if (mainId == null) return null;
  return client.getRoomById(mainId);
}

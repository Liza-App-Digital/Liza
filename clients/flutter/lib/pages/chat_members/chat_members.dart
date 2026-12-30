import 'dart:async';

import 'package:flutter/material.dart';

import 'package:matrix/matrix.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat_members/company_dossier_filter.dart';
import 'package:liza/pages/chat_members/remove_from_company_dialog.dart';
import 'package:liza/utils/access_admin_service.dart';
import 'package:liza/utils/chat_topology.dart';
import 'package:liza/utils/knock_requests.dart';
import 'package:liza/utils/localized_exception_extension.dart';
import 'package:liza/utils/member_list_state.dart';
import 'package:liza/utils/matrix_sdk_extensions/matrix_locals.dart';
import 'package:liza/widgets/adaptive_dialogs/show_ok_cancel_alert_dialog.dart';
import 'package:liza/widgets/future_loading_dialog.dart';
import '../../widgets/matrix.dart';
import 'chat_members_view.dart';
import 'company_member_entry.dart';
import 'member_role_filter.dart';
import 'package:liza/widgets/app_toast.dart';

class ChatMembersPage extends StatefulWidget {
  final String roomId;
  final bool companyRoster;

  const ChatMembersPage({
    required this.roomId,
    this.companyRoster = false,
    super.key,
  });

  @override
  State<ChatMembersPage> createState() => ChatMembersController();
}

class ChatMembersController extends State<ChatMembersPage> {
  int _loadVersion = 0;
  bool get companyRoster {
    if (!mounted) return widget.companyRoster;
    return _isSpaceRoom && (widget.companyRoster || isCompanyRoom);
  }
  int? get companyMemberCount =>
      members?.where((m) => !_isHiddenForViewer(m.id)).length;
  List<User>? members;
  List<User>? filteredMembers;
  Object? error;
  Membership membershipFilter = Membership.join;
  MemberRoleFilter roleFilter = MemberRoleFilter.all;

  /// Чекбоксы под табами ролей. Оба сняты по умолчанию — видно всех, включая
  /// федеративных и тех, кто состоит только в дочерних сущностях.
  bool onServerOnly = false;
  bool inCompanyOnly = false;

  /// Меняет ли чекбокс список (см. [memberFilterUsefulness]). Бесполезный
  /// чекбокс не рисуется; если бесполезны оба — вместо них плашка.
  bool serverFilterUseful = false;
  bool companyFilterUseful = false;

  /// Пуста ли база расчёта пользы — тогда ни чекбоксов, ни плашки.
  bool filterBaseEmpty = true;

  /// Первая загрузка [spaceMembers] завершилась (успехом или ошибкой). До
  /// неё польза «В компании» у админа неизвестна: без флага плашка «все из
  /// компании» мелькала бы и сменялась чекбоксом.
  bool _spaceMembersSettled = false;

  /// Показывать ли скрытых участников (LABA-2381). По умолчанию выключено —
  /// скрытые не видны. Тумблер доступен только тому, кто вправе скрывать
  /// (PL>=99): включив, админ видит скрытых с бейджем «скрыт», чтобы вернуть.
  bool showHiddenMembers = false;

  /// Участники всего поддерева пространства (space_members, Task 7), ключ —
  /// userId. Заполняется отдельно от [members]: включает и тех, кто состоит
  /// ТОЛЬКО в дочерних сущностях (чат/канал/суб-пространство), а не в самом
  /// пространстве — их не видно через requestParticipants(spaceId).
  final Map<String, SpaceMember> spaceMembers = {};

  /// Участники ТОЛЬКО дочерних сущностей — их нет в [members] (нет User-
  /// объекта из SDK, т.к. они не вступали в саму комнату widget.roomId).
  /// Фильтры применяются к ним так же, как к остальным: роль считается по
  /// данным space_members, а не по PL синтетического User (тот всегда 0).
  List<SpaceMember> get childOnlySpaceMembers => companyRoster
      ? const []
      : spaceMembers.values
            .where((m) => m.membershipInSpace == null)
            .where(
              (m) => matchesCompanyFilters(
                userId: m.userId,
                roomPowerLevel: 0,
                joinedRoom: false,
                spaceMember: m,
              ),
            )
            .toList();

  /// Домен сервера компании — по нему чекбокс «состоит на сервере» отличает
  /// свои аккаунты от федеративных.
  String get companyServerName => _serverNameOf(widget.roomId);

  static String _serverNameOf(String roomId) {
    final separator = roomId.indexOf(':');
    return separator < 0 ? '' : roomId.substring(separator + 1);
  }

  bool get _isSpaceRoom =>
      Matrix.of(context).client.getRoomById(widget.roomId)?.isSpace ?? false;

  bool get _needsSpaceMembers => _isSpaceRoom && canManageAccess;

  /// Можно ли уже решать, какие чекбоксы показывать.
  bool get membershipFiltersReady =>
      _spaceMembersSettled || !_needsSpaceMembers;

  /// Имя открытого пространства для «В компании {имя}» / «В пространстве
  /// {имя}»; вне пространства не нужно. Берём только у самой комнаты: имя
  /// другой комнаты того же домена на общих инстансах было бы чужим.
  String get spaceLabel {
    final room = Matrix.of(context).client.getRoomById(widget.roomId);
    if (room == null || !room.isSpace) return '';
    return room.getLocalizedDisplayname(MatrixLocals(L10n.of(context)));
  }

  /// База расчёта пользы чекбоксов: участники текущей вкладки членства (и
  /// на вкладке join — участники только дочерних сущностей, как во вьюхе),
  /// без скрытых для зрителя. Роль, чекбоксы и поиск НЕ учитываются.
  /// childOnlySpaceMembers не годится — он уже прогнан через чекбоксы.
  List<MemberFilterFacts> _filterBase() {
    final serverName = companyServerName;
    return [
      for (final m in members ?? const <User>[])
        if (m.membership == membershipFilter && !_isHiddenForViewer(m.id))
          (
            belongsToServer: memberBelongsToServer(
              userId: m.id,
              serverName: serverName,
            ),
            joinedCompany: memberJoinedCompany(
              joinedRoom: m.membership == Membership.join,
              spaceMember: spaceMembers[m.id],
            ),
          ),
      if (membershipFilter == Membership.join)
        for (final m in spaceMembers.values)
          if (m.membershipInSpace == null && !_isHiddenForViewer(m.userId))
            (
              belongsToServer: memberBelongsToServer(
                userId: m.userId,
                serverName: serverName,
              ),
              joinedCompany: false,
            ),
    ];
  }

  /// Пересчёт пользы чекбоксов. Скрытый чекбокс сбрасывается ДО фильтрации:
  /// иначе отмеченный, а затем скрытый (смена вкладки, догрузка) фильтр
  /// продолжал бы сужать список, и снять его было бы нечем.
  void _updateFilterUsefulness() {
    final base = _filterBase();
    final useful = memberFilterUsefulness(
      base: base,
      hasServerName: companyServerName.isNotEmpty,
      isSpace: _isSpaceRoom,
    );
    filterBaseEmpty = base.isEmpty;
    serverFilterUseful = useful.server;
    companyFilterUseful = useful.company;
    if (!serverFilterUseful) onServerOnly = false;
    if (!companyFilterUseful) inCompanyOnly = false;
  }

  /// Единый предикат для ВСЕХ участников — и тех, кто состоит в самой комнате,
  /// и тех, кто виден только через дочерние сущности. Раньше вторые обходили
  /// фильтр ролей и попадали в таб «Модераторы» с нулевым PL.
  /// Скрыт ли участник из витрины для ТЕКУЩЕГО зрителя. При включённом тумблере
  /// «показать скрытых» не скрываем никого (видим всех, скрытых — с бейджем).
  bool _isHiddenForViewer(String userId) {
    if (showHiddenMembers) return false;
    final room = Matrix.of(context).client.getRoomById(widget.roomId);
    return room?.isMemberHiddenForMe(userId) ?? false;
  }

  bool matchesCompanyFilters({
    required String userId,
    required int roomPowerLevel,
    required bool joinedRoom,
    SpaceMember? spaceMember,
  }) {
    // Скрытие — ДОБАВЛЕННЫЙ конъюнктивный предикат поверх роли/сервера/компании
    // и ЕДИНСТВЕННАЯ точка фильтрации: закрывает и обычных [members], и
    // childOnlySpaceMembers (у последних нет SDK-User, иначе бы обошли скрытие).
    if (_isHiddenForViewer(userId)) return false;
    final power = effectiveMemberPowerLevel(
      roomPowerLevel: roomPowerLevel,
      spaceMember: spaceMember,
    );
    if (!matchesRoleFilter(power, roleFilter)) return false;
    return matchesMembershipCheckboxes(
      onServerOnly: onServerOnly,
      inCompanyOnly: inCompanyOnly,
      belongsToServer: memberBelongsToServer(
        userId: userId,
        serverName: companyServerName,
      ),
      joinedCompany: memberJoinedCompany(
        joinedRoom: joinedRoom,
        spaceMember: spaceMember,
      ),
    );
  }

  /// Открыт ли список участников из корневого пространства-компании, а не
  /// суб-пространства — влияет на подпись бейджа роли («компании» vs
  /// «пространства»). См. isCompanySpace (chat_topology.dart) — почему не
  /// spaceParents.
  bool get isCompanyRoom {
    final client = Matrix.of(context).client;
    final room = client.getRoomById(widget.roomId);
    if (room == null) return false;
    return isCompanySpace(space: room, allRooms: client.rooms);
  }

  final TextEditingController filterController = TextEditingController();

  AccessAdminService? _accessService;
  final Map<String, AccessDossier> _dossiers = {};
  final Set<String> _loadingDossiers = {};
  final Map<String, Set<String>> _busyDossierRooms = {};
  String? expandedAccessUserId;
  final Map<String, Object?> accessErrors = {};

  /// Доступна ли панель управления доступами: только в пространстве и только
  /// администратору сервера (роль) либо администратору этого пространства.
  bool get canManageAccess {
    final room = Matrix.of(context).client.getRoomById(widget.roomId);
    if (room == null || !room.isSpace) return false;
    if (Matrix.of(context).userRoleService.isCurrentUserAdmin) return true;
    return room.ownPowerLevel.level >= adminPowerLevel;
  }

  AccessDossier? dossierFor(String userId) => _dossiers[userId];

  bool isDossierLoading(String userId) => _loadingDossiers.contains(userId);

  Set<String> busyDossierRoomsFor(String userId) =>
      _busyDossierRooms[userId] ?? const {};

  bool canRemoveFromCompany(String userId) {
    final client = Matrix.of(context).client;
    final room = client.getRoomById(widget.roomId);
    if (room == null || !room.isSpace) return false;
    if (userId == client.userID || !room.canKick) return false;
    return room.getPowerLevelByUserId(userId).level < room.ownPowerLevel.level;
  }

  AccessAdminService get _access =>
      _accessService ??= AccessAdminService(() => Matrix.of(context).client);

  void toggleAccessPanel(String userId) {
    setState(() {
      expandedAccessUserId = expandedAccessUserId == userId ? null : userId;
      accessErrors.remove(userId);
    });
    if (expandedAccessUserId == userId && !_dossiers.containsKey(userId)) {
      _loadDossier(userId);
    }
  }

  Future<void> _loadDossier(String userId) async {
    setState(() => _loadingDossiers.add(userId));
    try {
      final client = Matrix.of(context).client;
      final space = client.getRoomById(widget.roomId);
      final isSpace = space != null && space.isSpace;
      final rawDossier = await _access.fetchDossier(
        userId,
        spaceId: isSpace ? widget.roomId : null,
      );
      if (!mounted) return;
      final dossier = isSpace
          ? filterDossierForCompany(
              dossier: rawDossier,
              space: space,
              client: client,
              extraSubtreeIds:
                  spaceMembers[userId]?.elevatedRooms.map((r) => r.roomId) ??
                  const [],
            )
          : rawDossier;
      setState(() => _dossiers[userId] = dossier);
    } catch (e, s) {
      Logs().w('Не удалось загрузить досье доступов', e, s);
      if (!mounted) return;
      setState(() => accessErrors[userId] = e);
    } finally {
      if (mounted) setState(() => _loadingDossiers.remove(userId));
    }
  }

  void _setDossierRoomBusy(String userId, String roomId, bool busy) {
    setState(() {
      final set = _busyDossierRooms.putIfAbsent(userId, () => <String>{});
      if (busy) {
        set.add(roomId);
      } else {
        set.remove(roomId);
        if (set.isEmpty) _busyDossierRooms.remove(userId);
      }
    });
  }

  void _updateDossierEntryRole(
    String userId,
    String roomId,
    int newPowerLevel,
  ) {
    final current = _dossiers[userId];
    if (current == null) return;
    final newAccessLevel = accessLevelFromPower(newPowerLevel);
    List<DossierEntry> mapList(List<DossierEntry> list) => list
        .map(
          (e) => e.roomId == roomId
              ? e.copyWith(level: newAccessLevel, powerLevel: newPowerLevel)
              : e,
        )
        .toList(growable: false);
    setState(() {
      _dossiers[userId] = current.copyWith(
        spaces: mapList(current.spaces),
        channels: mapList(current.channels),
        bots: mapList(current.bots),
        chats: mapList(current.chats),
      );
    });
  }

  void _removeDossierEntry(String userId, String roomId) {
    final current = _dossiers[userId];
    if (current == null) return;
    List<DossierEntry> filterOut(List<DossierEntry> list) =>
        list.where((e) => e.roomId != roomId).toList(growable: false);
    setState(() {
      _dossiers[userId] = current.copyWith(
        spaces: filterOut(current.spaces),
        channels: filterOut(current.channels),
        bots: filterOut(current.bots),
        chats: filterOut(current.chats),
      );
    });
  }

  Future<void> changeDossierRole(
    String userId,
    DossierEntry entry,
    int newPowerLevel,
  ) async {
    final client = Matrix.of(context).client;
    final room = client.getRoomById(entry.roomId);
    if (room == null || room.membership != Membership.join) return;

    final messenger = AppToastMessenger.of(context);
    final successLabel = L10n.of(context).accessRoleChanged;
    _setDossierRoomBusy(userId, entry.roomId, true);
    try {
      await room.postLoad();
      if (newPowerLevel >= adminPowerLevel) {
        await promoteMemberToAdmin(room, userId);
      } else {
        await room.setPower(userId, newPowerLevel);
      }
      if (!mounted) return;
      _updateDossierEntryRole(userId, entry.roomId, newPowerLevel);
      messenger.show(successLabel, tone: AppToastTone.success);
      if (entry.roomId == widget.roomId) {
        refreshMembers();
      } else {
        unawaited(_loadSpaceMembers());
      }
    } catch (e, s) {
      Logs().w('Не удалось изменить роль $userId в ${entry.roomId}', e, s);
      if (mounted) {
        messenger.show(
          e.toLocalizedString(context),
          tone: AppToastTone.error,
        );
      }
    } finally {
      if (mounted) _setDossierRoomBusy(userId, entry.roomId, false);
    }
  }

  Future<void> kickFromDossierRoom(String userId, DossierEntry entry) async {
    final client = Matrix.of(context).client;
    final room = client.getRoomById(entry.roomId);
    if (room == null || room.membership != Membership.join) return;

    final l10n = L10n.of(context);
    final userName = _dossiers[userId]?.displayName ?? userId;
    final roomName =
        entry.name ?? room.getLocalizedDisplayname(MatrixLocals(l10n));

    final confirmed = await showOkCancelAlertDialog(
      context: context,
      title: l10n.accessKickConfirmTitle,
      message: l10n.accessKickConfirmMessage(userName, roomName),
      okLabel: l10n.accessKickAction,
      cancelLabel: l10n.cancel,
      isDestructive: true,
    );
    if (confirmed != OkCancelResult.ok || !mounted) return;

    final messenger = AppToastMessenger.of(context);
    final successLabel = l10n.accessKickSuccess(userName, roomName);
    _setDossierRoomBusy(userId, entry.roomId, true);
    try {
      await room.kick(userId);
      if (!mounted) return;
      _removeDossierEntry(userId, entry.roomId);
      messenger.show(successLabel, tone: AppToastTone.success);
      unawaited(_loadSpaceMembers());
    } catch (e, s) {
      Logs().w('Не удалось исключить $userId из ${entry.roomId}', e, s);
      if (mounted) {
        messenger.show(
          e.toLocalizedString(context),
          tone: AppToastTone.error,
        );
      }
    } finally {
      if (mounted) _setDossierRoomBusy(userId, entry.roomId, false);
    }
  }

  Future<void> removeFromCompany(String userId) async {
    final client = Matrix.of(context).client;
    final space = client.getRoomById(widget.roomId);
    if (space == null || !space.isSpace) return;

    final l10n = L10n.of(context);
    final userName = _dossiers[userId]?.displayName ?? userId;
    final companyName = spaceLabel.isNotEmpty
        ? spaceLabel
        : space.getLocalizedDisplayname(MatrixLocals(l10n));

    final mode = await showRemoveFromCompanyDialog(
      context,
      userName: userName,
      companyName: companyName,
    );
    if (mode == null || !mounted || !canRemoveFromCompany(userId)) return;

    final messenger = AppToastMessenger.of(context);
    final dossier = _dossiers[userId];
    var failedChildCount = 0;

    final result = await showFutureLoadingDialog(
      context: context,
      future: () async {
        if (mode == CompanyRemovalMode.full) {
          final allowed = companyDossierAllowedRoomIds(
            space,
            client,
            extraSubtreeIds:
                spaceMembers[userId]?.elevatedRooms.map((r) => r.roomId) ??
                const [],
          );
          final childIds = <String>{
            if (dossier != null)
              for (final entry in [
                ...dossier.channels,
                ...dossier.bots,
                ...dossier.chats,
                ...dossier.spaces,
              ])
                if (entry.roomId != space.id && allowed.contains(entry.roomId))
                  entry.roomId,
            for (final roomId in allowed)
              if (roomId != space.id)
                if (client.getRoomById(roomId) case final child?)
                  if (child.membership == Membership.join &&
                      child.getParticipants().any(
                        (u) => u.id == userId && u.membership == Membership.join,
                      ))
                    roomId,
          };

          for (final childId in childIds) {
            final child = client.getRoomById(childId);
            if (child == null ||
                child.membership != Membership.join ||
                !child.canKick ||
                child.getPowerLevelByUserId(userId).level >=
                    child.ownPowerLevel.level) {
              failedChildCount++;
              continue;
            }
            try {
              await child.kick(userId);
            } catch (e, s) {
              Logs().w(
                'removeFromCompany: не удалось исключить $userId из $childId',
                e,
                s,
              );
              failedChildCount++;
            }
          }
        }
        await space.kick(userId);
      },
    );
    if (result.error != null || !mounted) return;

    setState(() {
      if (expandedAccessUserId == userId) expandedAccessUserId = null;
      _dossiers.remove(userId);
    });
    if (mode == CompanyRemovalMode.full) {
      messenger.show(
        failedChildCount == 0
            ? l10n.accessRemovedFromCompanyFull(userName)
            : l10n.accessRemovedFromCompanyPartial(userName, failedChildCount),
        tone: failedChildCount == 0
            ? AppToastTone.success
            : AppToastTone.info,
      );
    } else {
      messenger.show(
        l10n.accessRemovedFromCompanyOnly(userName),
        tone: AppToastTone.success,
      );
    }
    refreshMembers();
  }

  Future<void> toggleAccountActive(String userId) async {
    final dossier = _dossiers[userId];
    if (dossier == null) return;

    final l10n = L10n.of(context);
    final name = dossier.displayName ?? userId;
    final reactivating = dossier.deactivated;

    final confirmed = await showOkCancelAlertDialog(
      context: context,
      title: reactivating
          ? l10n.accessReactivateConfirmTitle
          : l10n.accessDeactivateConfirmTitle,
      message: reactivating
          ? l10n.accessReactivateConfirmMessage(name)
          : l10n.accessDeactivateConfirmMessage(name),
      okLabel: reactivating
          ? l10n.accessReactivateAccount
          : l10n.accessDeactivateAccount,
      cancelLabel: l10n.cancel,
      isDestructive: !reactivating,
    );
    if (confirmed != OkCancelResult.ok) return;

    final messenger = AppToastMessenger.of(context);
    final successLabel = reactivating
        ? l10n.accessAccountReactivated
        : l10n.accessAccountDeactivated;

    final result = await showFutureLoadingDialog(
      context: context,
      future: () => _access.setActive(userId, active: reactivating),
    );
    if (result.error != null || !mounted) return;

    messenger.show(successLabel, tone: AppToastTone.success);
    await _loadDossier(userId);
  }

  void setMembershipFilter(Membership membership) {
    membershipFilter = membership;
    setFilter();
  }

  void setRoleFilter(MemberRoleFilter filter) {
    roleFilter = filter;
    setFilter();
  }

  void setOnServerOnly(bool value) {
    onServerOnly = value;
    setFilter();
  }

  void setInCompanyOnly(bool value) {
    inCompanyOnly = value;
    setFilter();
  }

  void setShowHiddenMembers(bool value) {
    showHiddenMembers = value;
    setFilter();
  }

  /// Сортировка по убыванию эффективного PL (тот же расчёт, что и в
  /// фильтре — иначе участник, попавший в таб «Администраторы» по PL из
  /// дочерней сущности, проваливается в конец списка по сырому PL комнаты,
  /// который у него всегда 0), при равенстве — по id по возрастанию.
  int _compareByEffectivePowerLevel(User a, User b) {
    final powerA = effectiveMemberPowerLevel(
      roomPowerLevel: a.powerLevel.level,
      spaceMember: spaceMembers[a.id],
    );
    final powerB = effectiveMemberPowerLevel(
      roomPowerLevel: b.powerLevel.level,
      spaceMember: spaceMembers[b.id],
    );
    final byPower = powerB.compareTo(powerA);
    if (byPower != 0) return byPower;
    return a.id.compareTo(b.id);
  }

  void setFilter([dynamic _]) async {
    _updateFilterUsefulness();
    final filter = filterController.text.toLowerCase().trim();

    final members = this.members
        ?.where(
          (member) =>
              member.membership == membershipFilter &&
              matchesCompanyFilters(
                userId: member.id,
                roomPowerLevel: member.powerLevel.level,
                joinedRoom: member.membership == Membership.join,
                spaceMember: spaceMembers[member.id],
              ),
        )
        .toList();

    if (filter.isEmpty) {
      setState(() {
        filteredMembers = members?..sort(_compareByEffectivePowerLevel);
      });
      return;
    }
    setState(() {
      filteredMembers =
          members
              ?.where(
                (user) =>
                    user.displayName?.toLowerCase().contains(filter) ??
                    user.id.toLowerCase().contains(filter),
              )
              .toList()
            ?..sort(_compareByEffectivePowerLevel);
    });
  }

  void refreshMembers([dynamic _]) async {
    Logs().d('Load room members from', widget.roomId);
    final version = ++_loadVersion;
    final matrix = Matrix.of(context);
    final client = matrix.client;
    final roster = companyRoster;
    bool current() =>
        mounted && version == _loadVersion && matrix.client == client;
    try {
      setState(() {
        error = null;
      });
      final participants = await client
          .getRoomById(widget.roomId)
          ?.requestParticipants(
            roster
                ? [Membership.join]
                : ([...Membership.values]..remove(Membership.leave)),
          );

      if (!current()) return;
      final ids = roster
          ? await matrix.federatedUserSearchService.fetchCompanyMembers(
              widget.roomId,
            )
          : null;
      if (!current()) return;

      final room = client.getRoomById(widget.roomId);
      final canReview = room != null && canReviewKnockRequests(room);
      setState(() {
        members = ids == null
            ? participants
                  ?.where((m) => m.membership != Membership.knock || canReview)
                  .toList()
            : participants
                  ?.where((m) => isCompanyRosterMember(m.id, m.membership, ids))
                  .toList();
        membershipFilter = activeMembershipFilter(
          membershipFilter,
          (members ?? const <User>[]).map((member) => member.membership),
        );
      });
      setFilter();
      _loadSpaceMembers();
    } catch (e, s) {
      Logs().d(
        'Unable to request participants. Try again in 3 seconds...',
        e,
        s,
      );
      if (!current()) return;
      setState(() {
        error = e;
        if (roster) members = filteredMembers = null;
      });
    }
  }

  /// Подтягивает участников всего поддерева пространства (Task 7). Только
  /// для space-комнат и только у того, кто вправе управлять доступами —
  /// эндпоинт админский, обычному участнику пространства он вернёт 403.
  ///
  /// Список участников самой комнаты ([members]) уже показан обычным путём —
  /// сбой этого запроса не должен ломать экран, поэтому ошибка только
  /// логируется.
  Future<void> _loadSpaceMembers() async {
    final room = Matrix.of(context).client.getRoomById(widget.roomId);
    if (room == null || !room.isSpace || !canManageAccess) return;
    try {
      final loaded = await _access.fetchSpaceMembers(widget.roomId);
      if (!mounted) return;
      spaceMembers
        ..clear()
        ..addEntries(loaded.map((m) => MapEntry(m.userId, m)));
    } catch (e, s) {
      Logs().w('Не удалось загрузить участников поддерева', e, s);
      if (!mounted) return;
    }
    // Ошибка тоже «завершает» загрузку: видимый список правдив и без
    // поддерева, а держать строку чекбоксов скрытой навсегда нельзя.
    _spaceMembersSettled = true;
    setFilter();
  }

  StreamSubscription? _updateSub;
  StreamSubscription? _hiddenSub;

  @override
  void didUpdateWidget(ChatMembersPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.roomId == oldWidget.roomId &&
        widget.companyRoster == oldWidget.companyRoster) {
      return;
    }
    members = filteredMembers = null;
    spaceMembers.clear();
    membershipFilter = Membership.join;
    onServerOnly = inCompanyOnly = showHiddenMembers = false;
    refreshMembers();
  }

  @override
  void initState() {
    super.initState();
    refreshMembers();

    _updateSub = Matrix.of(context).client.onSync.stream
        .where(
          (syncUpdate) =>
              syncUpdate.rooms?.join?[widget.roomId]?.timeline?.events?.any(
                (state) =>
                    state.type == EventTypes.RoomMember ||
                    state.type == EventTypes.RoomPowerLevels,
              ) ??
              false,
        )
        .listen(refreshMembers);

    // Скрытие участника (LABA-2381) — это room state [hiddenMembersState], оно
    // приходит НЕ в timeline (где ловит _updateSub), а в state-секции /sync.
    // Слушаем onRoomState: он срабатывает и на оптимистичный локальный setState
    // (у скрывшего — мгновенно), и на sync-эхо у остальных админов. Пере-
    // фильтровываем список без повторного requestParticipants (состав тот же).
    _hiddenSub = Matrix.of(context).client.onRoomState.stream
        .where(
          (update) =>
              update.roomId == widget.roomId &&
              update.state.type == hiddenMembersState,
        )
        .listen((_) {
          if (mounted) setFilter();
        });
  }

  @override
  void dispose() {
    _updateSub?.cancel();
    _hiddenSub?.cancel();
    _accessService?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ChatMembersView(this);
}

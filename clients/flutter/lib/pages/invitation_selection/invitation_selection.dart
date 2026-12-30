import 'dart:async';

import 'package:flutter/material.dart';

import 'package:matrix/matrix.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/invitation_selection/invitation_selection_view.dart';
import 'package:liza/utils/bot_interactive_api.dart';
import 'package:liza/utils/chat_topology.dart';
import 'package:liza/utils/company_scope.dart';
import 'package:liza/utils/federated_user_search_service.dart';
import 'package:liza/utils/invite_contacts.dart';
import 'package:liza/utils/invite_target.dart';
import 'package:liza/utils/invite_with_timeout.dart';
import 'package:liza/utils/stories/frequent_contacts.dart';
import 'package:liza/widgets/app_toast.dart';
import 'package:liza/widgets/future_loading_dialog.dart';
import 'package:liza/widgets/interactive_bot_permissions.dart';
import 'package:liza/widgets/matrix.dart';

class InvitationSelection extends StatefulWidget {
  final String roomId;
  const InvitationSelection({super.key, required this.roomId});

  @override
  InvitationSelectionController createState() =>
      InvitationSelectionController();
}

/// Публикуем состав, разрешённых агентов и режим одновременно. До ответа
/// сервера даже комната без локальных связей не считается личной.
/// Агент должен быть разрешён обоими источниками. Для исключения из людей
/// хватает любого из них, даже если один из ответов уже устарел.
class _InviteScope {
  _InviteScope({
    required this.room,
    required this.target,
    required this.members,
    required List<AvailableBot>? available,
    required Set<String> hidden,
    required Set<String> agents,
    this.roomMemberships = const {},
  }) : _privateBots = hidden,
       available = target.spaceId == null
           ? available
           : available?.where((bot) => agents.contains(bot.mxid)).toList(),
       knownBots = {
         ...agents,
         ...hidden,
         for (final bot in available ?? const <AvailableBot>[]) bot.mxid,
       };

  final Room room;
  final InviteTarget target;
  String? get root => target.spaceId;
  final Set<String> members;
  final List<AvailableBot>? available;
  final Set<String> _privateBots;
  final Map<String, Membership> roomMemberships;
  // В личном каталоге корпоративный агент может быть частным ботом.
  // Исключение действует только в рабочем чате и только при подтверждении
  // Synapse и Bot API для одного корня.
  late final hidden = _privateBots.difference(companyAgents ?? const {});
  final Set<String> knownBots;

  late final mode = root == null
      ? CompanyInviteMode.toPersonalChat
      : root == room.id
      ? CompanyInviteMode.toCompany
      : CompanyInviteMode.toCompanyChat;
  late final botIds = available?.map((bot) => bot.mxid).toSet();
  Set<String>? get companyAgents =>
      mode == CompanyInviteMode.toCompanyChat ? botIds : null;
  Set<String>? get personalAgents =>
      mode == CompanyInviteMode.toPersonalChat ? botIds : null;

  bool isBot(MatrixState matrix, String id) =>
      knownBots.contains(id) || isAgentAddress(id) || matrix.isBotOrAiUser(id);

  bool visibleInDirectory(MatrixState matrix, String id) =>
      target.canSearchPeople &&
      (sameUserDirectory(room.client.userID, id) ||
          isAgentAddress(id) ||
          knownBots.contains(id) ||
          matrix.isAiUser(id));

  bool isParticipant(String id) {
    if (mode == CompanyInviteMode.toCompany && members.contains(id)) {
      return true;
    }
    final remote = roomMemberships[id];
    if (remote == Membership.join ||
        remote == Membership.invite ||
        remote == Membership.knock) {
      return true;
    }
    final membership = room
        .getState(EventTypes.RoomMember, id)
        ?.content
        .tryGet<String>('membership');
    return const {'join', 'invite', 'knock'}.contains(membership);
  }

  Set<String> get activeParticipantIds => {
    for (final u in room.getParticipants())
      if (u.membership == Membership.join ||
          u.membership == Membership.invite ||
          u.membership == Membership.knock)
        u.id,
    for (final entry in roomMemberships.entries)
      if (entry.value == Membership.join ||
          entry.value == Membership.invite ||
          entry.value == Membership.knock)
        entry.key,
    if (mode == CompanyInviteMode.toCompany) ...members,
  };

  List<Profile> filter(MatrixState matrix, Iterable<Profile> candidates) =>
      filterSearchProfilesByScope(
        profiles: candidates.where(
          (p) =>
              p.userId != room.client.userID &&
              visibleInDirectory(matrix, p.userId) &&
              !hidden.contains(p.userId) &&
              (mode != CompanyInviteMode.toCompany || !isParticipant(p.userId)),
        ),
        mode: mode,
        companyMemberIds: members,
        companyAgentIds: companyAgents,
        personalAvailableAgentIds: personalAgents,
        isBotOrAi: matrix.isBotOrAiUser,
        knownBotIds: knownBots,
      );
}

class InvitationSelectionController extends State<InvitationSelection> {
  final controller = TextEditingController();
  String currentSearchTerm = '';
  bool loading = false;
  bool inviting = false;
  Timer? _coolDown;
  int _searchEpoch = 0;
  List<Profile> _matches = const [];
  VerifiedInvitee? _exact;
  bool employeeCompanyChanged = false;
  final _sent = <String>{};
  late Client _account;
  late ValueNotifier<int> _rolesVersion;

  // Порядок контактов фиксируем на момент открытия, чтобы строки не прыгали.
  final _activity = <String, int>{};
  StreamSubscription<Object>? _roomUpdates;
  Timer? _reloadTimer;
  String? _watchedRoot;
  BotInteractiveApi? _api;
  _InviteScope? _scope;
  Map<String, Profile> _memberProfiles = const {};
  Map<String, Membership> _roomMemberships = const {};
  CompanyLoadFailure? scopeFailure;
  bool get scopeError => scopeFailure != null;
  bool get scopeLoading => _scope == null && !scopeError;
  CompanyInviteMode? get inviteMode => _scope?.mode;
  String? get companySpaceId => _scope?.root;
  InviteTarget? get target => _scope?.target;
  VerifiedInvitee? get verifiedInvitee {
    final api = _api;
    final candidate = _exact;
    if (api == null ||
        !_isCurrent(api) ||
        candidate == null ||
        candidate.userId != currentSearchTerm ||
        _scope?.room.canInvite != true) {
      return null;
    }
    return candidate;
  }

  Map<String, Membership> get knownRoomMemberships {
    final scope = _scope;
    if (scope == null) return const {};
    return {
      if (scope.mode == CompanyInviteMode.toCompany)
        for (final id in scope.members) id: Membership.join,
      ...scope.roomMemberships,
      ..._roomMemberships,
      for (final id in _sent) id: Membership.invite,
    };
  }

  Room? get companySpaceRoom {
    final root = companySpaceId;
    if (root == null) return null;
    return Matrix.of(context).client.getRoomById(root);
  }

  bool _isCurrent(BotInteractiveApi api) =>
      mounted &&
      identical(api, _api) &&
      api.isCurrent &&
      identical(Matrix.of(context).client, api.client);

  bool _canPublish(BotInteractiveApi api) {
    if (!mounted || !identical(api, _api)) return false;
    if (_isCurrent(api)) return true;
    _failScope();
    return false;
  }

  @override
  void initState() {
    super.initState();
    _rolesVersion = Matrix.of(context).userRoleService.rolesVersion
      ..addListener(_checkAccount);
    _openRoom();
  }

  // MatrixState.setActiveClient уведомляет подписчиков rolesVersion сразу,
  // даже когда маршрут выбора остаётся открытым в соседней панели.
  void _checkAccount() {
    if (!mounted || identical(_account, Matrix.of(context).client)) return;
    _openRoom();
  }

  void _openRoom() {
    final client = Matrix.of(context).client;
    _account = client;
    controller.clear();
    currentSearchTerm = '';
    _sent.clear();
    _activity.clear();
    for (final a in FrequentContactsCache.instance.cached(client.userID)) {
      _activity[a.userId] = (_activity[a.userId] ?? 0) + a.messageCount;
    }
    _watchedRoot = null;
    _roomUpdates?.cancel();
    _roomUpdates = client.onRoomState.stream.listen((update) {
      if (!mounted || !identical(_account, client)) return;
      final event = update.state;
      final inRoom = update.roomId == widget.roomId;
      if (inRoom && event.type == EventTypes.RoomMember) {
        final id = event.stateKey;
        if (id != null) {
          _sent.remove(id);
          if (_roomMemberships.containsKey(id)) {
            _roomMemberships = {..._roomMemberships}..remove(id);
          }
        }
      }
      final membershipChanged =
          event.type == EventTypes.RoomMember &&
          (update.roomId == _watchedRoot ||
              (inRoom &&
                  (event.stateKey == client.userID ||
                      event.stateKey == _exact?.userId)));
      // Связь с компанией может измениться у промежуточного пространства,
      // которое ещё не загружено в локальное дерево.
      if (membershipChanged ||
          (inRoom && event.type == EventTypes.RoomPowerLevels) ||
          event.type == EventTypes.SpaceChild ||
          event.type == EventTypes.SpaceParent) {
        setState(_resetScope);
        _reloadTimer?.cancel();
        _reloadTimer = Timer(const Duration(milliseconds: 150), reloadScope);
      }
    });
    unawaited(reloadScope());
    unawaited(
      FrequentContactsCache.instance
          .refreshIfStale(client)
          .then((_) {}, onError: (_) {}),
    );
  }

  @override
  void didUpdateWidget(covariant InvitationSelection oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.roomId != widget.roomId ||
        !identical(_account, Matrix.of(context).client) ||
        (_api != null && !_isCurrent(_api!))) {
      _openRoom();
    }
  }

  void _resetScope() {
    _api?.dispose();
    _api = null;
    _scope = null;
    scopeFailure = null;
    _memberProfiles = const {};
    _roomMemberships = const {};
    _clearSearch();
  }

  void _clearSearch() {
    _coolDown?.cancel();
    _searchEpoch++;
    _matches = const [];
    _exact = null;
    employeeCompanyChanged = false;
    loading = false;
  }

  void _failScope([CompanyLoadFailure failure = CompanyLoadFailure.members]) {
    setState(() {
      _resetScope();
      scopeFailure = failure;
    });
  }

  @override
  void dispose() {
    _rolesVersion.removeListener(_checkAccount);
    _roomUpdates?.cancel();
    _reloadTimer?.cancel();
    _coolDown?.cancel();
    _api?.dispose();
    controller.dispose();
    super.dispose();
  }

  Future<void> reloadScope() async {
    await _refreshScope();
  }

  Future<_InviteScope?> _refreshScope({
    String? invitee,
    bool bot = false,
  }) async {
    _reloadTimer?.cancel();
    setState(_resetScope);
    final matrix = Matrix.of(context);
    final client = matrix.client;
    final room = client.getRoomById(widget.roomId);
    if (room == null ||
        room.isDirectChat ||
        room.membership != Membership.join) {
      return null;
    }
    final api = _api = BotInteractiveApi(client);
    final service = matrix.federatedUserSearchService;
    var stage = CompanyLoadFailure.space;
    try {
      final target = await service.inviteTarget(
        room.id,
        userId: bot ? null : invitee,
      );
      if (!_canPublish(api)) return null;
      if (!target.canInvite || !room.canInvite) {
        _failScope(CompanyLoadFailure.forbidden);
        return null;
      }
      final root = target.spaceId;
      if (room.isSpace && root == null) {
        throw const CompanyScopeFetchException('Missing company root');
      }
      _watchedRoot = root;
      if (!target.canSearchPeople) {
        // Гость с правом приглашать в чате не получает справочник компании,
        // роли сотрудников, быстрые контакты или данные каталога ботов.
        final scope = _InviteScope(
          room: room,
          target: target,
          members: const {},
          agents: const {},
          available: const [],
          hidden: const {},
        );
        setState(() => _scope = scope);
        if (currentSearchTerm.isNotEmpty) unawaited(_search());
        return scope;
      }
      stage = CompanyLoadFailure.members;
      final directory = root == null
          ? (members: const <String>{}, agents: const <String>{})
          : await service.fetchCompanyDirectory(root);
      if (!_canPublish(api)) return null;
      stage = CompanyLoadFailure.agents;
      final (available, hidden) = await (
        _availableBots(api, root),
        _foreignBots(api),
      ).wait;
      if (!_canPublish(api)) return null;
      stage = CompanyLoadFailure.members;
      final inviteeMemberships =
          invitee != null && root != null && root == room.id
          ? await _fetchRoomMemberships(api, room, const [
              Membership.invite,
              Membership.knock,
            ])
          : const <String, Membership>{};
      if (!_canPublish(api)) return null;
      final scope = _InviteScope(
        room: room,
        target: target,
        members: directory.members
            .where((id) => sameUserDirectory(client.userID, id))
            .toSet(),
        agents: directory.agents,
        available: available,
        hidden: hidden,
        roomMemberships: inviteeMemberships,
      );
      // В корпоративном чате сервер уже разделил людей и агентов. Для
      // внешнего контакта и личной группы проверяем также реестр ботов.
      final candidate =
          invitee != null &&
              scope.filter(matrix, [Profile(userId: invitee)]).isNotEmpty
          ? invitee
          : null;
      if (candidate != null &&
          scope.mode != CompanyInviteMode.toCompanyChat &&
          !scope.isBot(matrix, candidate)) {
        if (await api.resolve(mxid: candidate, force: true) != null) {
          scope.knownBots.add(candidate);
        }
        if (!_canPublish(api)) return null;
      }
      // Запрос из getContacts (build) замыкал цикл fetchRoles → rolesVersion.
      final targets = <String>{
        if (candidate != null)
          candidate
        else if (scope.mode == CompanyInviteMode.toCompanyChat) ...[
          ...scope.members,
          ...?scope.botIds,
        ] else
          for (final r in client.rooms)
            if (r.isDirectChat &&
                r.directChatMatrixID != null &&
                scope.visibleInDirectory(matrix, r.directChatMatrixID!))
              r.directChatMatrixID!,
      };
      if (targets.isNotEmpty) {
        final roles = matrix.userRoleService.fetchRoles(targets, retries: 0);
        if (scope.mode == CompanyInviteMode.toCompany || invitee != null) {
          await roles.timeout(const Duration(seconds: 12));
        } else {
          unawaited(roles.catchError((Object _) {}));
        }
      }
      if (!_canPublish(api)) return null;
      setState(() => _scope = scope);
      if (scope.mode == CompanyInviteMode.toCompanyChat) {
        unawaited(_loadMemberProfiles(scope, api));
        unawaited(_loadRoomMemberships(scope, api));
      } else if (scope.mode == CompanyInviteMode.toCompany && invitee == null) {
        unawaited(_loadRoomMemberships(scope, api));
      }
      if (currentSearchTerm.isNotEmpty) unawaited(_search());
      return scope;
    } catch (e, s) {
      if (mounted && identical(api, _api)) {
        Logs().w('[InvitationSelection] Scope load failed', e, s);
        _failScope(companyLoadFailure(e, stage));
      }
      return null;
    }
  }

  Future<List<AvailableBot>?> _availableBots(
    BotInteractiveApi api,
    String? root,
  ) async {
    try {
      return await api.availableBots(spaceId: root);
    } catch (_) {
      if (root != null) rethrow;
      // В личной группе при недоступности каталога сохраняем собственных
      // ботов в контактах. Приглашение всё равно требует свежего подтверждения.
      return null;
    }
  }

  Future<Set<String>> _foreignBots(BotInteractiveApi api) async {
    try {
      return await api.foreignPrivateBots();
    } catch (_) {
      return const {};
    }
  }

  /// Догружает фактический состав комнаты (join/invite/knock) напрямую с сервера,
  /// не трогая onRoomState: при ленивой загрузке Matrix SDK в локальном кэше
  /// комнаты может не быть федеративных или ожидающих приглашение участников.
  Future<Map<String, Membership>> _fetchRoomMemberships(
    BotInteractiveApi api,
    Room room,
    List<Membership> statuses,
  ) async {
    final lists = await Future.wait(
      statuses.map((status) async {
        try {
          final events = await api.client.getMembersByRoom(
            room.id,
            membership: status,
          );
          if (events == null) return const <MapEntry<String, Membership>>[];
          return [
            for (final event in events)
              if (event.stateKey != null && event.stateKey!.isNotEmpty)
                MapEntry(event.stateKey!, status),
          ];
        } catch (_) {
          // Не роняем экран при сбое вспомогательного запроса; остаются
          // справочник компании с сервера и локальное состояние комнаты.
          return const <MapEntry<String, Membership>>[];
        }
      }),
    );
    return {
      for (final batch in lists)
        for (final entry in batch) entry.key: entry.value,
    };
  }

  Future<void> _loadRoomMemberships(
    _InviteScope scope,
    BotInteractiveApi api,
  ) async {
    final statuses = scope.mode == CompanyInviteMode.toCompany
        ? const [Membership.invite, Membership.knock]
        : const [Membership.join, Membership.invite, Membership.knock];
    final loaded = await _fetchRoomMemberships(api, scope.room, statuses);
    if (!_canPublish(api) || !identical(_scope, scope) || loaded.isEmpty) {
      return;
    }
    setState(() => _roomMemberships = loaded);
  }

  Future<void> _loadMemberProfiles(
    _InviteScope scope,
    BotInteractiveApi api,
  ) async {
    final root = companySpaceRoom;
    if (root != null &&
        scope.members.every(
          (id) =>
              root
                  .getState(EventTypes.RoomMember, id)
                  ?.content['displayname'] !=
              null,
        )) {
      return;
    }
    // Только подписи к уже подтверждённым участникам. requestParticipants()
    // пишет в onRoomState и сам запускал бы повторную загрузку состава.
    try {
      final events = await api.client.getMembersByRoom(
        scope.root!,
        membership: Membership.join,
      );
      if (!_canPublish(api) || events == null) return;
      final profiles = <String, Profile>{};
      for (final event in events) {
        final id = event.stateKey;
        if (id == null || !scope.members.contains(id)) continue;
        final avatar = event.content.tryGet<String>('avatar_url');
        profiles[id] = Profile(
          userId: id,
          displayName: event.content.tryGet<String>('displayname'),
          avatarUrl: avatar == null ? null : Uri.tryParse(avatar),
        );
      }
      setState(() => _memberProfiles = profiles);
    } catch (_) {
      // Для подписи остаются локальные имя и ник.
    }
  }

  List<InviteContact> getContacts() {
    final matrix = Matrix.of(context);
    final scope = _scope;
    if (scope == null || !_isCurrent(_api!) || !scope.target.canSearchPeople) {
      return const [];
    }

    final contacts = inviteContactPeers(
      matrix.client.rooms,
      lizaMxid: MatrixState.lizaMxid,
      isAi: matrix.isAiUser,
      isBotOrAi: (id) => scope.isBot(matrix, id),
      activity: _activity,
      hiddenUserIds: scope.hidden,
    );
    final result = filterInviteContactsByScope(
      contacts: contacts
          .where((c) => scope.visibleInDirectory(matrix, c.userId))
          .toList(),
      mode: scope.mode,
      companyMemberIds: scope.members,
      companyAgentIds: scope.companyAgents,
      personalAvailableAgentIds: scope.personalAgents,
      existingRoomParticipants: {
        ...scope.activeParticipantIds,
        ..._sent,
        for (final entry in _roomMemberships.entries)
          if (entry.value == Membership.join ||
              entry.value == Membership.invite ||
              entry.value == Membership.knock)
            entry.key,
      },
      knownBotIds: scope.knownBots,
    );
    if (scope.mode != CompanyInviteMode.toCompanyChat) return result;

    final seen = {
      matrix.client.userID,
      ...scope.hidden,
      for (final c in result) c.userId,
    };
    final root = companySpaceRoom;
    final people = <InviteContact>[];
    for (final id in scope.members) {
      if (seen.contains(id) ||
          scope.isBot(matrix, id) ||
          isServiceBotMxid(id)) {
        continue;
      }
      final state = root?.getState(EventTypes.RoomMember, id)?.content;
      final profile = _memberProfiles[id];
      final name = profile?.displayName ?? state?.tryGet<String>('displayname');
      final avatar = state?.tryGet<String>('avatar_url');
      people.add(
        InviteContact(
          userId: id,
          displayName: (name == null || name.trim().isEmpty) ? null : name,
          avatarUrl:
              profile?.avatarUrl ??
              (avatar == null ? null : Uri.tryParse(avatar)),
          isAi: false,
        ),
      );
      seen.add(id);
    }
    people.sort(
      (a, b) => (a.displayName ?? a.userId).toLowerCase().compareTo(
        (b.displayName ?? b.userId).toLowerCase(),
      ),
    );
    final firstBot = result.indexWhere((c) => c.isBotOrAi);
    result.insertAll(firstBot < 0 ? result.length : firstBot, people);

    for (final bot in scope.available!) {
      if (isServiceBotMxid(bot.mxid) || !seen.add(bot.mxid)) continue;
      result.add(
        InviteContact(
          userId: bot.mxid,
          displayName: bot.name,
          avatarUrl: null,
          isAi: bot.isSystem || matrix.isAiUser(bot.mxid),
          isBotOrAi: true,
        ),
      );
    }
    return result;
  }

  /// Берём свежий состав перед отправкой, даже если изменения в /sync ещё
  /// не пришли. При переносе комнаты в другую компанию нужен новый выбор.
  Future<void> inviteAction(String id) async {
    final original = _scope;
    if (original == null ||
        inviting ||
        !_isCurrent(_api!) ||
        _sent.contains(id)) {
      return;
    }
    final exact = verifiedInvitee;
    if (exact != null) {
      if (exact.userId == id && exact.membership == null) {
        await _inviteExact(original, exact);
      }
      return;
    }
    final matrix = Matrix.of(context);
    final room = original.room;
    if (original.filter(matrix, [Profile(userId: id)]).isEmpty) return;
    final wasBot = original.isBot(matrix, id);
    final l10n = L10n.of(context);
    setState(() => inviting = true);
    try {
      final result =
          await showFutureLoadingDialog<({String text, AppToastTone tone})?>(
            context: context,
            future: () async {
              final scope = await _refreshScope(invitee: id, bot: wasBot);
              if (scope == null) {
                return scopeError
                    ? null
                    : (text: l10n.inviteScopeChanged, tone: AppToastTone.error);
              }
              bool allowed() =>
                  mounted &&
                  identical(scope, _scope) &&
                  _isCurrent(_api!) &&
                  original.target.sameDestination(scope.target) &&
                  room.membership == Membership.join &&
                  room.canInvite &&
                  !room.isDirectChat &&
                  !_sent.contains(id) &&
                  !scope.isParticipant(id) &&
                  scope.filter(matrix, [Profile(userId: id)]).isNotEmpty;
              if (!allowed()) {
                return (
                  text: l10n.inviteScopeChanged,
                  tone: AppToastTone.error,
                );
              }
              if (wasBot || scope.isBot(matrix, id)) {
                if (scope.available == null) {
                  return (
                    text: l10n.noConnectionToTheServer,
                    tone: AppToastTone.error,
                  );
                }
                if (scope.botIds?.contains(id) != true) {
                  return (
                    text: l10n.inviteScopeChanged,
                    tone: AppToastTone.error,
                  );
                }
                try {
                  if (!await inviteBotAsUser(room, id, stillAllowed: allowed)) {
                    return (
                      text: l10n.inviteScopeChanged,
                      tone: AppToastTone.error,
                    );
                  }
                } on BotInviteLevelException catch (e) {
                  return (
                    text: e.invited
                        ? l10n.botInviteLevelCheckFailed
                        : l10n.botInviteLevelBlocked,
                    tone: AppToastTone.error,
                  );
                }
              } else {
                final recipient = scope.target.invitee;
                if (recipient == null ||
                    recipient.userId != id ||
                    recipient.external) {
                  return (
                    text: l10n.contactInviteFailed,
                    tone: AppToastTone.error,
                  );
                }
                if (recipient.membership != null) {
                  setState(() {
                    _roomMemberships = {
                      ..._roomMemberships,
                      id: recipient.membership!,
                    };
                  });
                  return (
                    text: _membershipLabel(l10n, recipient.membership!),
                    tone: AppToastTone.info,
                  );
                }
                final failure = await _sendPerson(scope, id, l10n);
                if (failure != null) {
                  return (text: failure, tone: AppToastTone.error);
                }
              }
              if (scope.mode == CompanyInviteMode.toCompany || room.isSpace) {
                return (
                  text: l10n.companyInvitationSent,
                  tone: AppToastTone.success,
                );
              }
              return (
                text: room.isChannel
                    ? l10n.channelInvitationSent
                    : l10n.contactHasBeenInvitedToTheGroup,
                tone: AppToastTone.success,
              );
            },
          );
      if (!mounted ||
          widget.roomId != room.id ||
          matrix.client != room.client) {
        return;
      }
      final feedback = result.asValue?.value;
      if (feedback != null) {
        showAppToast(context, feedback.text, tone: feedback.tone);
      }
    } finally {
      if (mounted) setState(() => inviting = false);
    }
  }

  String _membershipLabel(L10n l10n, Membership membership) =>
      switch (membership) {
        Membership.join => l10n.contactInviteJoined,
        Membership.knock => l10n.knocking,
        _ => l10n.contactInviteSent,
      };

  Future<String?> _sendPerson(_InviteScope scope, String id, L10n l10n) async {
    final api = _api!;
    final room = scope.room;
    try {
      await room.inviteWithTimeout(id);
      if (_isCurrent(api)) setState(() => _sent.add(id));
      return null;
    } on InviteOutcomeUnknownException {
      return l10n.inviteResultUnknown;
    } catch (_) {
      // Отказ может означать как скрытого адресата, так и потерю права
      // после проверки. Не показываем сырой ответ Matrix с данными человека.
      if (!_isCurrent(api)) return l10n.inviteScopeChanged;
      try {
        final latest = await Matrix.of(
          context,
        ).federatedUserSearchService.inviteTarget(room.id);
        if (_isCurrent(api) && (!latest.canInvite || !room.canInvite)) {
          _failScope(CompanyLoadFailure.forbidden);
          return l10n.contactInvitePermissionsChanged;
        }
      } catch (e) {
        if (_isCurrent(api)) {
          _failScope(companyLoadFailure(e, CompanyLoadFailure.space));
        }
      }
      if (_isCurrent(api)) setState(_clearSearch);
      return l10n.contactInviteFailed;
    }
  }

  Future<void> _inviteExact(
    _InviteScope scope,
    VerifiedInvitee original,
  ) async {
    final api = _api!;
    final room = scope.room;
    final l10n = L10n.of(context);
    final id = original.userId;
    bool current() =>
        _isCurrent(api) &&
        identical(_exact, original) &&
        currentSearchTerm == id &&
        identical(_scope, scope);
    setState(() => inviting = true);
    try {
      final checked = await Matrix.of(
        context,
      ).federatedUserSearchService.inviteTarget(room.id, userId: id);
      if (!current()) return;
      if (!_checkTarget(scope, checked)) return;
      final candidate = checked.invitee;
      if (candidate == null ||
          candidate.userId != id ||
          candidate.external != original.external ||
          candidate.personal != original.personal ||
          scope.isBot(Matrix.of(context), id)) {
        setState(_clearSearch);
        showAppToast(
          context,
          l10n.contactInviteFailed,
          tone: AppToastTone.error,
        );
        return;
      }
      if (candidate.accountCompanyName != original.accountCompanyName) {
        setState(() {
          _exact = candidate;
          employeeCompanyChanged = true;
        });
        return;
      }
      if (candidate.membership != null ||
          scope.isParticipant(id) ||
          _sent.contains(id)) {
        setState(() => _exact = candidate);
        return;
      }
      final failure = await _sendPerson(scope, id, l10n);
      if (!mounted ||
          !identical(_account, room.client) ||
          room.id != widget.roomId) {
        return;
      }
      if (failure != null) {
        if (!scopeError) {
          showAppToast(context, failure, tone: AppToastTone.error);
        }
        return;
      }
      showAppToast(
        context,
        room.isSpace ? l10n.companyInvitationSent : l10n.contactInviteSent,
        tone: AppToastTone.success,
      );
    } catch (e) {
      if (current()) {
        _failScope(companyLoadFailure(e, CompanyLoadFailure.search));
      }
    } finally {
      if (mounted) setState(() => inviting = false);
    }
  }

  bool _checkTarget(_InviteScope scope, InviteTarget checked) {
    if (!scope.room.canInvite || !checked.canInvite) {
      _failScope(CompanyLoadFailure.forbidden);
      return false;
    }
    if (!scope.target.sameDestination(checked) ||
        scope.target.canSearchPeople != checked.canSearchPeople ||
        scope.room.isDirectChat) {
      showAppToast(
        context,
        L10n.of(context).inviteScopeChanged,
        tone: AppToastTone.error,
      );
      unawaited(reloadScope());
      return false;
    }
    return true;
  }

  void searchUserWithCoolDown(String text) {
    setState(() {
      _clearSearch();
      currentSearchTerm = text.trim();
      loading = currentSearchTerm.isNotEmpty && _scope != null;
    });
    if (loading) {
      _coolDown = Timer(const Duration(milliseconds: 500), _search);
    }
  }

  /// Повторная фильтрация при изменении роли не запрашивает роли заново.
  PeopleAndBots get foundProfiles {
    final scope = _scope;
    if (scope == null || !_isCurrent(_api!)) return const PeopleAndBots();
    final matrix = Matrix.of(context);
    return partitionPeopleAndBots(
      scope
          .filter(matrix, _matches)
          .where(
            (p) =>
                scope.mode != CompanyInviteMode.toCompany ||
                !const {
                  Membership.join,
                  Membership.invite,
                  Membership.knock,
                }.contains(_roomMemberships[p.userId]),
          ),
      isBotOrAi: (id) => scope.isBot(matrix, id),
      lizaMxid: MatrixState.lizaMxid,
    );
  }

  Future<void> _search() async {
    final scope = _scope;
    final api = _api;
    final text = currentSearchTerm;
    if (scope == null || api == null || text.isEmpty || !_isCurrent(api)) {
      return;
    }
    final epoch = ++_searchEpoch;
    bool current() => _searchEpoch == epoch && _canPublish(api);
    setState(() => loading = true);
    final matrix = Matrix.of(context);
    final exclude = scope.mode == CompanyInviteMode.toCompany;
    try {
      if (isAddressQuery(text)) {
        if (!isFullUserAddress(text) ||
            text == api.client.userID ||
            isServiceBotMxid(text) ||
            scope.hidden.contains(text)) {
          setState(() => loading = false);
          return;
        }
        if (scope.isBot(matrix, text)) {
          final bot = scope.available?.where((b) => b.mxid == text).firstOrNull;
          setState(() {
            if (bot != null) {
              _matches = scope.filter(matrix, [
                Profile(userId: bot.mxid, displayName: bot.name),
              ]);
            }
            loading = false;
          });
          return;
        }
        final checked = await matrix.federatedUserSearchService.inviteTarget(
          scope.room.id,
          userId: text,
        );
        if (!current() || !_checkTarget(scope, checked)) return;
        final candidate = checked.invitee;
        setState(() {
          _exact =
              candidate?.userId == text &&
                  !scope.isBot(matrix, text) &&
                  (!exclude || !scope.isParticipant(text))
              ? candidate
              : null;
          loading = false;
        });
        return;
      }
      if (!scope.target.canSearchPeople) {
        setState(() => loading = false);
        return;
      }
      final (local, federated, handles) = await (
        scope.root == null
            ? api.client
                  .searchUserDirectory(text, limit: 20)
                  .then((r) => r.results)
            : Future.value(const <Profile>[]),
        text.length >= 2
            ? matrix.federatedUserSearchService.searchUsers(
                text,
                spaceId: scope.root,
                excludeSpaceMembers: exclude,
              )
            : Future.value(const <FederatedUserEntry>[]),
        matrix.userHandleService.searchHandles(
          text,
          companySpaceId: scope.root,
          excludeSpaceMembers: exclude,
        ),
      ).wait;
      if (!current()) return;
      final merged = mergeSearchResults(
        local: local,
        federated: [
          ...federated,
          for (final match in handles) FederatedUserEntry(userId: match.mxid),
        ],
      );
      if (!exclude) {
        final query = text.toLowerCase().replaceFirst('@', '');
        for (final bot in scope.available ?? const <AvailableBot>[]) {
          if ((bot.name.toLowerCase().contains(query) ||
                  bot.mxid.toLowerCase().contains(query)) &&
              merged.every((p) => p.userId != bot.mxid)) {
            merged.add(Profile(userId: bot.mxid, displayName: bot.name));
          }
        }
      }
      // Чужой профиль не должен попасть даже в запросы гидратации и ролей.
      final scoped = scope.filter(matrix, merged);
      if (scoped.isNotEmpty) {
        final roles = matrix.userRoleService.fetchRoles(
          scoped.map((p) => p.userId),
          retries: 0,
        );
        if (exclude) {
          await roles.timeout(const Duration(seconds: 12));
        } else {
          await waitForRolesBounded(roles);
        }
        if (!current()) return;
      }
      final hydrated = await hydrateProfilesWithoutDisplayName(
        api.client,
        scope.filter(matrix, scoped),
      );
      if (!current()) return;
      setState(() {
        _matches = hydrated;
        loading = false;
      });
    } catch (e) {
      if (!current()) return;
      _failScope(companyLoadFailure(e, CompanyLoadFailure.search));
    }
  }

  @override
  Widget build(BuildContext context) => InvitationSelectionView(this);
}

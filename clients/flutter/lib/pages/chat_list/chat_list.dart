import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'package:app_links/app_links.dart';
import 'package:cross_file/cross_file.dart';
import 'package:flutter_shortcuts_new/flutter_shortcuts_new.dart';
import 'package:go_router/go_router.dart';
import 'package:matrix/matrix.dart' as sdk;
import 'package:matrix/matrix.dart';
import 'package:receive_sharing_intent/receive_sharing_intent.dart';

import 'package:liza/pages/opening/invitation_gate.dart';
import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat/mini_app_manager.dart';
import 'package:liza/pages/chat_list/chat_list_view.dart';
import 'package:liza/pages/chat_list/space_view.dart';
import 'package:liza/utils/bot_interactive_api.dart';
import 'package:liza/utils/company_invite_gate.dart';
import 'package:liza/utils/company_scope.dart';
import 'package:liza/utils/create_subspace.dart';
import 'package:liza/utils/personal_archive.dart';
import 'package:liza/utils/localized_exception_extension.dart';
import 'package:liza/utils/matrix_sdk_extensions/matrix_locals.dart';
import 'package:liza/utils/miniapp_room.dart';
import 'package:liza/utils/monitoring.dart';
import 'package:liza/utils/platform_infos.dart';
import 'package:liza/utils/upload_error_classifier.dart';
import 'package:liza/utils/show_scaffold_dialog.dart';
import 'package:liza/utils/incoming_uri_policy.dart';
import 'package:liza/utils/incoming_share_dedup.dart';
import 'package:liza/utils/invite_link_parser.dart';
import 'package:liza/utils/invite_target.dart';
import 'package:liza/utils/bot_deep_link.dart';
import 'package:liza/utils/pending_deep_link.dart';
import 'package:liza/utils/pending_invite_code.dart';
import 'package:liza/utils/voice_recording_guard.dart';
import 'package:liza/widgets/adaptive_dialogs/show_modal_action_popup.dart';
import 'package:liza/widgets/adaptive_dialogs/show_ok_cancel_alert_dialog.dart';
import 'package:liza/widgets/adaptive_dialogs/show_text_input_dialog.dart';
import 'package:liza/widgets/avatar.dart';
import 'package:liza/widgets/company_actions_menu.dart';
import 'package:liza/widgets/future_loading_dialog.dart';
import 'package:liza/widgets/share_scaffold_dialog.dart';
import 'package:liza/widgets/update_read_only_bar.dart';
import '../../utils/url_launcher.dart';
import '../../widgets/matrix.dart';
import 'package:liza/utils/auth_proxy_service.dart';
import 'package:liza/utils/channel_handle.dart';
import 'package:liza/utils/chat_topology.dart';
import 'package:liza/utils/unread_dot.dart';
import 'package:liza/utils/confirmed_read_state.dart';
import 'package:liza/utils/read_receipt_outbox.dart';
export 'package:liza/utils/chat_topology.dart' show roomVisibleForRole;
import 'package:liza/utils/phone_number.dart';
import 'package:liza/utils/company_deletion.dart';
import 'package:liza/utils/company_membership.dart';
import 'package:liza/utils/owner_leave.dart';
import 'package:liza/utils/federated_user_search_service.dart';
import 'package:liza/utils/single_space_service.dart';
import 'package:liza/utils/leave_room.dart';
import 'package:liza/widgets/app_toast.dart';

enum PopupMenuAction {
  settings,
  invite,
  newGroup,
  newSpace,
  setStatus,
  archive,
}

enum ActiveFilter { allChats, agents, people, groups, unread, spaces, channels }

/// Порядок чипов по умолчанию (задание Надежды 18.10:
/// «Все → Агенты и боты → Люди → Компании → Группы…»). Пользователь меняет его
/// зажатием чипа — см. [resolveFilterOrder].
const chatListFilterOrder = [
  ActiveFilter.allChats,
  ActiveFilter.agents,
  ActiveFilter.people,
  ActiveFilter.spaces,
  ActiveFilter.groups,
  ActiveFilter.channels,
  ActiveFilter.unread,
];

/// Стабильные id чипов для сохранённого порядка: имя значения enum менять
/// можно, id — нет (иначе порядок пользователя молча сбросится).
const _filterIds = {
  ActiveFilter.allChats: 'all',
  ActiveFilter.agents: 'agents',
  ActiveFilter.people: 'people',
  ActiveFilter.spaces: 'companies',
  ActiveFilter.groups: 'groups',
  ActiveFilter.channels: 'channels',
  ActiveFilter.unread: 'unread',
};

/// Ключ SharedPreferences с порядком чипов — свой у каждого аккаунта. Порядок
/// локален для устройства: синхронизацию Надежда не просила («не приоритет»).
String filterOrderPrefsKey(String userId) => 'chat_list.filter_order.$userId';

/// Порядок чипов из сохранённых id: «Все» всегда первая и не переставляется,
/// неизвестные id и повторы отбрасываются, чипы, которых нет в сохранённом
/// (новые в этой версии), дописываются в конец в порядке по умолчанию.
/// ledger:RL-chat-list-filter-reorder
List<ActiveFilter> resolveFilterOrder(List<String>? storedIds) {
  final byId = {for (final e in _filterIds.entries) e.value: e.key};
  final order = <ActiveFilter>[ActiveFilter.allChats];
  for (final id in storedIds ?? const <String>[]) {
    final filter = byId[id];
    if (filter != null && !order.contains(filter)) order.add(filter);
  }
  for (final filter in chatListFilterOrder) {
    if (!order.contains(filter)) order.add(filter);
  }
  return order;
}

/// id для сохранения порядка; «Все» не пишется — она всегда первая.
List<String> encodeFilterOrder(List<ActiveFilter> order) => [
  for (final filter in order)
    if (filter != ActiveFilter.allChats) _filterIds[filter]!,
];

/// Попадает ли комната под чип списка чатов.
///
/// «Агенты» и «Люди» делят DM по собеседнику через [isBotOrAi] — тот же
/// классификатор, что разбивает поиск и исключает ботов из сторис
/// (`MatrixState.isBotOrAiUser`). Роли он читает из кэша, сети не трогает.
///
/// Компания (пространство, в котором пользователь состоит) — не чат: её место
/// на левой панели и во вкладке «Компании», поэтому «Все» и «Непрочитанные»
/// её не показывают. Иначе любое `m.space.child` (кто-то добавил чат в
/// компанию) поднимало строку «Prodamus · 8 чатов» в ленту чатов (03.12).
/// Приглашение в компанию остаётся видно — принять его больше негде.
/// ledger:RL-chat-list-agents-people-tabs
/// ledger:RL-chat-list-no-joined-spaces
bool roomMatchesFilter(
  Room room,
  ActiveFilter filter, {
  required bool Function(String userId) isBotOrAi,
}) {
  final isJoinedSpace = room.isSpace && room.membership == Membership.join;
  switch (filter) {
    case ActiveFilter.allChats:
      return !isJoinedSpace;
    case ActiveFilter.agents:
    case ActiveFilter.people:
      if (room.isSpace || !room.isDirectChat) return false;
      final partner = room.directChatMatrixID;
      final isAgent = partner != null && isBotOrAi(partner);
      return filter == ActiveFilter.agents ? isAgent : !isAgent;
    case ActiveFilter.groups:
      return !room.isSpace && !room.isDirectChat && !room.isChannel;
    case ActiveFilter.unread:
      // Персональное приглашение доступно до ответа, даже если сообщений нет.
      return !isJoinedSpace &&
          (room.membership == Membership.invite || UnreadDotState.of(room).shown);
    case ActiveFilter.spaces:
      return room.isSpace;
    case ActiveFilter.channels:
      return room.isChannel;
  }
}

/// Глобальный поиск (публичные чаты/каналы, компании, каталог людей) идёт
/// только по непустому запросу: пустая лупа показывает свои чаты, как в
/// популярных мессенджерах, и не тянет чужие публичные комнаты (задание Надежды 18.10).
/// ledger:RL-chat-list-search-empty-and-order
bool shouldRunGlobalSearch(String text) => text.trim().isNotEmpty;

extension LocalizedActiveFilter on ActiveFilter {
  String toLocalizedString(BuildContext context) {
    switch (this) {
      case ActiveFilter.allChats:
        return L10n.of(context).all;
      case ActiveFilter.agents:
        return L10n.of(context).agentsAndBots;
      case ActiveFilter.people:
        return L10n.of(context).searchSectionPeople;
      case ActiveFilter.unread:
        return L10n.of(context).unread;
      case ActiveFilter.groups:
        return L10n.of(context).groups;
      case ActiveFilter.spaces:
        return L10n.of(context).companies;
      case ActiveFilter.channels:
        return L10n.of(context).channels;
    }
  }
}

class ChatList extends StatefulWidget {
  static BuildContext? contextForVoip;
  final String? activeChat;
  final String? activeSpace;
  final bool displayNavigationRail;

  const ChatList({
    super.key,
    required this.activeChat,
    this.activeSpace,
    this.displayNavigationRail = false,
  });

  @override
  ChatListController createState() => ChatListController();
}

class ChatListController extends State<ChatList>
    with TickerProviderStateMixin, RouteAware {
  StreamSubscription? _intentDataStreamSubscription;

  StreamSubscription? _intentFileStreamSubscription;

  StreamSubscription? _intentUriStreamSubscription;

  late ActiveFilter activeFilter;

  String? _activeSpaceId;
  String? get activeSpaceId => _activeSpaceId;
  bool get canRequestLiza =>
      _activeSpaceId == null ||
      (activeSpaceAgents?.contains(MatrixState.lizaMxid) ?? false);

  Set<String>? activeSpaceMembers;
  Set<String>? activeSpaceAgents;
  List<AvailableBot> activeSpaceAvailableBots = const [];
  CompanyLoadFailure? scopeFailure;
  bool get activeSpaceScopeError => scopeFailure != null;
  int _spaceLoadEpoch = 0;

  Room? get activeSpaceRoom {
    final id = _activeSpaceId;
    if (id == null) return null;
    return Matrix.of(context).client.getRoomById(id);
  }

  Set<String> get activeSpaceSubtreeIds {
    final space = activeSpaceRoom;
    if (space == null) return const {};
    return collectSpaceSubtreeRoomIds(space, Matrix.of(context).client);
  }

  String? _companyRootId;
  bool get inSubspace =>
      _companyRootId != null && _companyRootId != _activeSpaceId;

  void leaveSpaceView() {
    if (inSubspace &&
        Matrix.of(context).client.getRoomById(_companyRootId!) != null) {
      setActiveSpace(_companyRootId!);
    } else {
      clearActiveSpace();
    }
  }

  int _searchEpoch = 0;
  StreamSubscription<Object>? _roomUpdates;
  Timer? _scopeRefresh;
  Timer? _scopeDebounce;
  // Иерархия загружается отдельно от состава компании. До последней страницы
  // отсутствие локальных комнат ещё не означает, что список пуст.
  AsyncSnapshot<List<SpaceRoomsChunk$2>> publicChildren =
      const AsyncSnapshot.waiting();

  void _invalidateSearch() {
    _coolDown?.cancel();
    _searchEpoch++;
    userSearchResult = null;
    userSearchSections = null;
    roomSearchResult = null;
    companySearchResult = const [];
    handleSearchResult = null;
    isSearching = false;
  }

  void _clearDirectory() {
    _invalidateSearch();
    _companyRootId = null;
    activeSpaceMembers = null;
    activeSpaceAgents = null;
    activeSpaceAvailableBots = const [];
    scopeFailure = null;
  }

  void _clearScope() {
    _clearDirectory();
    publicChildren = const AsyncSnapshot.waiting();
  }

  void _stopWatchingSpace() {
    _spaceLoadEpoch++;
    _roomUpdates?.cancel();
    _scopeDebounce?.cancel();
    _scopeRefresh?.cancel();
  }

  void _selectSpace(String? spaceId) {
    _stopWatchingSpace();
    _clearScope();
    if (_activeSpaceId != spaceId) activeFilter = ActiveFilter.allChats;
    _activeSpaceId = spaceId;
  }

  void closeUnrelatedChat() {
    context.go(
      Uri(
        path: '/rooms',
        queryParameters: {'spaceId': _activeSpaceId!},
      ).toString(),
    );
  }

  void setActiveSpace(String spaceId) {
    final client = Matrix.of(context).client;
    final space = client.getRoomById(spaceId);
    if (space == null) return;
    final previousChat = activeChat;
    final changedSpace = _activeSpaceId != spaceId;
    setState(() => _selectSpace(spaceId));
    if (changedSpace &&
        previousChat != null &&
        !activeSpaceSubtreeIds.contains(previousChat)) {
      closeUnrelatedChat();
    }
    _roomUpdates = client.onRoomState.stream.listen((update) {
      if (!mounted || _activeSpaceId != spaceId) return;
      final type = update.state.type;
      if (type == EventTypes.RoomMember &&
              (update.roomId == _companyRootId || update.roomId == spaceId) ||
          type == EventTypes.SpaceChild ||
          type == EventTypes.SpaceParent) {
        _spaceLoadEpoch++;
        setState(_clearScope);
        _scopeDebounce?.cancel();
        _scopeDebounce = Timer(
          const Duration(milliseconds: 200),
          reloadActiveSpaceScope,
        );
      }
    });
    // Отзыв доступа к агенту не порождает Matrix-события.
    _scopeRefresh = Timer.periodic(const Duration(minutes: 1), (_) {
      if (mounted && _activeSpaceId == spaceId) {
        unawaited(
          _loadActiveSpaceScope(spaceId, ++_spaceLoadEpoch, refresh: true),
        );
      }
    });
    unawaited(_loadActiveSpaceScope(spaceId, _spaceLoadEpoch));
  }

  Future<void> reloadActiveSpaceScope() async {
    final id = _activeSpaceId;
    if (id == null) return;
    setState(_clearScope);
    await _loadActiveSpaceScope(id, ++_spaceLoadEpoch);
  }

  Future<void> _loadActiveSpaceScope(
    String spaceId,
    int epoch, {
    bool refresh = false,
  }) async {
    final matrix = Matrix.of(context);
    final client = matrix.client;
    final service = matrix.federatedUserSearchService;
    bool stale() =>
        !mounted || _spaceLoadEpoch != epoch || matrix.client != client;

    var stage = CompanyLoadFailure.space;
    try {
      final space = client.getRoomById(spaceId);
      if (space == null) throw StateError('Unknown space');
      unawaited(_loadPublicChildren(space, epoch));
      if (!refresh) await space.postLoad();
      if (stale()) return;
      final root = await service.resolveCompanyForRoom(spaceId);
      if (stale()) return;
      if (root == null) {
        // Личное пространство показывает только свою иерархию.
        setState(() {
          _clearDirectory();
          activeSpaceMembers = const {};
          activeSpaceAgents = const {};
        });
      } else {
        stage = CompanyLoadFailure.members;
        final directory = await service.fetchCompanyDirectory(root);
        if (stale()) return;
        var bots = const <AvailableBot>[];
        var botsFailed = false;
        if (directory.agents.isNotEmpty) {
          final api = BotInteractiveApi(client);
          try {
            bots = (await api.availableBots(
              spaceId: root,
            )).where((bot) => directory.agents.contains(bot.mxid)).toList();
          } catch (e, s) {
            Logs().w('[ChatList] Company agents unavailable', e, s);
            botsFailed = true;
          } finally {
            api.dispose();
          }
        }
        if (stale()) return;
        final agents = bots.map((bot) => bot.mxid).toSet();
        final changed =
            _companyRootId != root ||
            !setEquals(activeSpaceMembers, directory.members) ||
            !setEquals(activeSpaceAgents, agents);
        setState(() {
          if (changed) _invalidateSearch();
          _companyRootId = root;
          scopeFailure = botsFailed ? CompanyLoadFailure.agents : null;
          activeSpaceMembers = directory.members;
          activeSpaceAvailableBots = bots;
          activeSpaceAgents = agents;
        });
        if (changed) {
          final roleTargets = <String>{
            for (final r in client.rooms)
              if (r.isDirectChat &&
                  directory.members.contains(r.directChatMatrixID))
                r.directChatMatrixID!,
            ...agents,
          };
          if (roleTargets.isNotEmpty) {
            unawaited(matrix.userRoleService.fetchRoles(roleTargets));
          }
          if (isSearchMode && shouldRunGlobalSearch(searchController.text)) {
            _search();
          }
        }
      }
    } catch (e, s) {
      if (stale()) return;
      Logs().w('[ChatList] Company scope unavailable', e, s);
      setState(() {
        _clearDirectory();
        scopeFailure = companyLoadFailure(e, stage);
      });
    }
  }

  Future<void> _loadPublicChildren(Room space, int epoch) async {
    final seen = <String>{};
    final rooms = <SpaceRoomsChunk$2>[];
    String? next;
    try {
      do {
        final page = await space.client.getSpaceHierarchy(
          space.id,
          maxDepth: 1,
          from: next,
        );
        if (!mounted || epoch != _spaceLoadEpoch) return;
        rooms.addAll(page.rooms);
        next = page.nextBatch;
      } while (next != null && seen.add(next));
      final visible = publicSpaceChildren(space, rooms);
      setState(() {
        publicChildren = AsyncSnapshot.withData(ConnectionState.done, visible);
      });
    } catch (e, s) {
      if (!mounted || epoch != _spaceLoadEpoch) return;
      Logs().w('[ChatList] Unable to refresh public space children', e, s);
      // Сбой фонового обновления не должен стирать уже загруженные чаты.
      if (publicChildren.hasData) return;
      setState(() {
        publicChildren = AsyncSnapshot.withError(ConnectionState.done, e, s);
      });
    }
  }

  void clearActiveSpace() {
    setState(() => _selectSpace(null));
    if (isSearchMode && shouldRunGlobalSearch(searchController.text)) _search();
  }

  Future<void> onCompanyAction(SpaceActions action) async {
    final spaceId = _activeSpaceId;
    if (spaceId == null) return;
    final client = Matrix.of(context).client;
    final space = client.getRoomById(spaceId);
    if (space == null) return;

    switch (action) {
      case SpaceActions.details:
        await space.postLoad();
        if (mounted) context.push('/rooms/$spaceId/details/info');
        return;
      case SpaceActions.editDescription:
        await space.postLoad();
        if (mounted) await editRoomTopicDialog(context, space);
        return;
      case SpaceActions.newSubspace:
        final name = await showAddRoomNameDialog(context, AddRoomType.subspace);
        if (name == null || !mounted) return;
        final companyInstance = Matrix.of(
          context,
        ).singleSpaceService.isCompanyInstance;
        await showFutureLoadingDialog(
          context: context,
          future: () async {
            await space.postLoad();
            await createSubspace(
              parent: space,
              name: name,
              companyInstance: isOwnCompanySpace(
                space,
                companyInstance: companyInstance,
              ),
            );
          },
        );
        return;
      case SpaceActions.settings:
        await space.postLoad();
        if (mounted) context.push('/rooms/$spaceId/details');
        return;
      case SpaceActions.invite:
        final root = _companyRootId;
        if (root == null) {
          await reloadActiveSpaceScope();
          if (!mounted || spaceId != _activeSpaceId) return;
          if (_companyRootId == null) {
            showAppToast(
              context,
              (scopeFailure ?? CompanyLoadFailure.space).label(
                L10n.of(context),
              ),
              tone: AppToastTone.error,
            );
            return;
          }
        }
        final target = client.getRoomById(_companyRootId!);
        if (target == null) return;
        await target.postLoad();
        if (!mounted || _companyRootId != target.id) return;
        if (!ensureCanInviteToSpace(context, target)) return;
        context.push('/rooms/${target.id}/invite');
        return;
      case SpaceActions.members:
        await space.postLoad();
        if (!mounted || spaceId != _activeSpaceId) return;
        final roster = !inSubspace && companyRootOf(space).id == spaceId;
        context.push(
          '/rooms/$spaceId/details/members${roster ? '?company=1' : ''}',
        );
        return;
      case SpaceActions.deleteCompanyViaSupport:
        await requestCompanyDeletion(context, space);
        return;
      case SpaceActions.leave:
        final ownerOutcome = await handleSoleOwnerLeave(context, space);
        if (!mounted) return;
        if (ownerOutcome == OwnerLeaveOutcome.left) clearActiveSpace();
        if (ownerOutcome != OwnerLeaveOutcome.notHandled) return;
        final leaveKind = leaveActionKindFor(context, space);
        final leaveLabel = leaveActionLabel(L10n.of(context), leaveKind);
        final confirmed = await showOkCancelAlertDialog(
          context: context,
          title: leaveLabel,
          message: leaveActionMessage(L10n.of(context), leaveKind),
          okLabel: leaveLabel,
          cancelLabel: L10n.of(context).cancel,
          isDestructive: true,
        );
        if (!mounted || confirmed != OkCancelResult.ok) return;
        final success = await showFutureLoadingDialog(
          context: context,
          future: () => space.leave(),
        );
        if (!mounted || success.error != null) return;
        clearActiveSpace();
    }
  }

  void onChatTap(Room room) async {
    // В двухпанельном режиме тап по другому чату сразу пересобирает правую
    // колонку и молча обрывает идущую запись голосового — сначала спросим.
    if (!await VoiceRecordingGuard.confirmLeave(context)) return;
    if (!mounted) return;

    if (room.membership == Membership.invite) {
      if (!await confirmRoomInvitation(context, room.client, room.id) || !mounted) return;
    }

    if (room.membership == Membership.ban) {
      showAppToast(
        context,
        L10n.of(context).youHaveBeenBannedFromThisChat,
        tone: AppToastTone.error,
      );
      return;
    }

    if (room.membership == Membership.leave) {
      context.go('/rooms/archive/${room.id}');
      return;
    }

    if (room.isSpace) {
      setActiveSpace(room.id);
      return;
    }

    context.go('/rooms/${room.id}');
  }

  List<Room> get filteredRooms => roomsForFilter(activeFilter);

  List<Room> roomsForFilter(ActiveFilter selected) {
    final matrix = Matrix.of(context);
    final spaceId = _activeSpaceId;
    final subtreeIds = spaceId == null
        ? const <String>{}
        : activeSpaceSubtreeIds;
    // Поиск — по всем чатам текущего контекста, независимо от выбранного чипа;
    // сам activeFilter не сбрасываем — после выхода из поиска чип прежний.
    final filter = isSearchMode
        ? ActiveFilter.allChats
        : normalizeFilterForScope(
            current: selected,
            showCompanies: spaceId == null,
            showChannels: ownIsDeveloper(matrix.client),
          );
    final rooms = matrix.client.rooms
        .where((r) => !r.isHiddenChat)
        // Личный архив: в поиске чат находится, в списке — нет (как в TG).
        .where((r) => isSearchMode || r.membership == Membership.invite ||
            !isPersonallyArchived(r))
        .where(
          (r) =>
              roomVisibleForRole(r, isDeveloper: ownIsDeveloper(matrix.client)),
        )
        .where((r) {
          if (spaceId != null) {
            return roomBelongsToCompany(
              room: r,
              spaceId: spaceId,
              subtreeRoomIds: subtreeIds,
            );
          }
          // В общем поиске компания находится по имени, как и раньше.
          return (r.isSpace && isSearchMode) ||
              roomMatchesFilter(r, filter, isBotOrAi: matrix.isBotOrAiUser);
        })
        .toList();
    // Pin @liza assistant chat to top without disturbing SDK sort order.
    final lizaIndex = rooms.indexWhere(
      (r) => isLizaAssistantRoom(r, MatrixState.lizaMxid),
    );
    if (lizaIndex > 0) {
      rooms.insert(0, rooms.removeAt(lizaIndex));
    }
    return rooms;
  }

  bool isSearchMode = false;
  Future<QueryPublicRoomsResponse>? publicRoomsResponse;
  String? searchServer;
  Timer? _coolDown;
  SearchUserDirectoryResponse? userSearchResult;

  /// Опубликованная выдача людей, разбитая на «Люди» / «Боты и ИИ»
  /// (RL-search-people-vs-bots-sections). Разбиение считается здесь, при
  /// публикации, гидратации и позднем приходе ролей, — не в build().
  PeopleAndBots? userSearchSections;
  QueryPublicRoomsResponse? roomSearchResult;
  List<CompanyEntry> companySearchResult = const [];

  /// Канал, найденный по точному нику через auth-proxy. Отдельно от
  /// queryPublicRooms: тот ищет по своему HS, а ник глобален.
  ChannelHandleResolved? handleSearchResult;

  bool isSearching = false;
  static const String _serverStoreNamespace = 'im.fluffychat.search.server';

  void setServer() async {
    final newServer = await showTextInputDialog(
      useRootNavigator: false,
      title: L10n.of(context).changeTheHomeserver,
      context: context,
      okLabel: L10n.of(context).ok,
      cancelLabel: L10n.of(context).cancel,
      prefixText: 'https://',
      hintText: Matrix.of(context).client.homeserver?.host,
      initialText: searchServer,
      keyboardType: TextInputType.url,
      autocorrect: false,
      validator: (server) => server.contains('.') == true
          ? null
          : L10n.of(context).invalidServerName,
    );
    if (newServer == null) return;
    Matrix.of(context).store.setString(_serverStoreNamespace, newServer);
    setState(() {
      searchServer = newServer;
    });
    _coolDown?.cancel();
    if (shouldRunGlobalSearch(searchController.text)) {
      _coolDown = Timer(const Duration(milliseconds: 500), _search);
    }
  }

  final TextEditingController searchController = TextEditingController();
  final FocusNode searchFocusNode = FocusNode();

  void _search() async {
    final epoch = ++_searchEpoch;
    // Запрос стёрт до пробелов — снимаем прежнюю выдачу, в сеть не ходим.
    if (!shouldRunGlobalSearch(searchController.text)) {
      setState(() {
        this.roomSearchResult = null;
        this.userSearchResult = null;
        userSearchSections = null;
        companySearchResult = const [];
        handleSearchResult = null;
        isSearching = false;
      });
      return;
    }
    // Захватываем ОДИН раз до первого await: ниже цепочка из нескольких
    // сетевых ожиданий, а Matrix.of(context) на размонтированном State бросает.
    final matrix = Matrix.of(context);
    final client = matrix.client;
    if (!isSearching) {
      setState(() {
        isSearching = true;
      });
    }
    SearchUserDirectoryResponse? userSearchResult;
    QueryPublicRoomsResponse? roomSearchResult;
    final searchQuery = searchController.text.trim();
    final addressQuery = isAddressQuery(searchQuery);
    final scopedSpaceId = _companyRootId;
    bool current() =>
        mounted &&
        isSearchMode &&
        _searchEpoch == epoch &&
        matrix.client == client &&
        searchController.text.trim() == searchQuery;

    // Проверяем один личный адрес независимо от фильтра компании.
    // Ответ не объединяется с каталогом, подсказками и поиском комнат.
    final direct = externalPersonalAddress(client.userID, searchQuery);
    if (direct != null) {
      var people = const <Profile>[];
      try {
        people = await matrix.federatedUserSearchService.directTarget(direct);
      } catch (e) {
        if (!current()) return;
        showAppToast(
          context,
          e.toLocalizedString(context),
          tone: AppToastTone.error,
        );
      }
      if (!current()) return;
      setState(() {
        this.roomSearchResult = null;
        this.userSearchResult = SearchUserDirectoryResponse(
          results: people,
          limited: false,
        );
        userSearchSections = PeopleAndBots(people: people);
        companySearchResult = const [];
        handleSearchResult = null;
        isSearching = false;
      });
      return;
    }

    // Внутри компании (fail-closed) не делаем глобального поиска по чужим
    // компаниям и публичным комнатам; при сбое загрузки состава компании
    // выдачу людей оставляем пустой до повтора.
    if (_activeSpaceId != null && scopedSpaceId == null) {
      setState(() {
        this.roomSearchResult = null;
        this.userSearchResult = null;
        userSearchSections = const PeopleAndBots();
        companySearchResult = const [];
        handleSearchResult = null;
        isSearching = false;
      });
      return;
    }

    if (scopedSpaceId == null && !addressQuery) {
      matrix.singleSpaceService.fetchCompanies(searchQuery).then((
        companyResults,
      ) {
        if (!current()) return;
        setState(() {
          companySearchResult = companyResults;
        });
      });
      setState(() => handleSearchResult = null);
      if (validateChannelHandle(searchQuery) == null) {
        AuthProxyService()
            .resolveChannelHandle(normalizeChannelHandle(searchQuery))
            .then((resolved) {
              if (!current()) return;
              if (searchController.text.trim() != searchQuery) return;
              setState(() => handleSearchResult = resolved);
            })
            .catchError((Object e, StackTrace s) {
              Logs().v('Резолв ника канала не удался', e, s);
            });
      }
      try {
        roomSearchResult = await client.queryPublicRooms(
          server: searchServer,
          filter: PublicRoomQueryFilter(genericSearchTerm: searchQuery),
          limit: 20,
        );

        if (searchQuery.isValidMatrixIdStrict() &&
            searchQuery.sigil == '#' &&
            roomSearchResult.chunk.any(
                  (room) => room.canonicalAlias == searchQuery,
                ) ==
                false) {
          final response = await client.getRoomIdByAlias(searchQuery);
          final roomId = response.roomId;
          if (roomId != null) {
            roomSearchResult.chunk.add(
              PublishedRoomsChunk(
                name: searchQuery,
                guestCanJoin: false,
                numJoinedMembers: 0,
                roomId: roomId,
                worldReadable: false,
                canonicalAlias: searchQuery,
              ),
            );
          }
        }
      } catch (e, s) {
        if (!current()) return;
        Logs().w('Room search has crashed', e, s);
        if (mounted) {
          showAppToast(
            context,
            e.toLocalizedString(context),
            tone: AppToastTone.error,
          );
        }
      }
    } else {
      companySearchResult = const [];
      handleSearchResult = null;
    }
    if (!current()) return;
    try {
      final phone = addressQuery ? null : completePhoneOrNull(searchQuery);
      final response = scopedSpaceId == null
          ? await client.searchUserDirectory(searchQuery, limit: 20)
          : SearchUserDirectoryResponse(results: <Profile>[], limited: false);
      if (!current()) return;
      final (federated, handleMatches) = await (
        searchQuery.length >= 2 && (scopedSpaceId == null || phone == null)
            ? matrix.federatedUserSearchService.searchUsers(
                searchQuery,
                spaceId: scopedSpaceId,
              )
            : Future.value(const <FederatedUserEntry>[]),
        matrix.userHandleService.searchHandles(
          searchQuery,
          companySpaceId: scopedSpaceId,
        ),
      ).wait;
      if (!current()) return;
      final merged = mergeSearchResults(
        local: response.results,
        federated: [
          ...federated,
          ...handleMatches.map((m) => FederatedUserEntry(userId: m.mxid)),
        ],
      );
      if (scopedSpaceId != null) {
        final q = searchQuery.toLowerCase().replaceFirst('@', '');
        for (final bot in activeSpaceAvailableBots) {
          final match =
              bot.name.toLowerCase().contains(q) ||
              bot.mxid.toLowerCase().contains(q);
          if (match && merged.every((p) => p.userId != bot.mxid)) {
            merged.add(Profile(userId: bot.mxid, displayName: bot.name));
          }
        }
      }
      if (phone != null) {
        final matches = await AuthProxyService().lookupContacts(
          phones: [phone],
          accessToken: client.accessToken ?? '',
          companySpaceId: scopedSpaceId,
        );
        if (!current()) return;
        final mxid = matches[phone];
        if (mxid != null && merged.every((p) => p.userId != mxid)) {
          merged.insert(0, Profile(userId: mxid));
        }
      }
      final filtered = filterSearchProfilesByScope(
        profiles: merged.where((profile) {
          final id = profile.userId;
          if (addressQuery &&
              (!isFullUserAddress(searchQuery) || id != searchQuery)) {
            return false;
          }
          return sameUserDirectory(client.userID, id) ||
              isAgentAddress(id) ||
              matrix.isAiUser(id) ||
              (activeSpaceAgents?.contains(id) ?? false);
        }),
        mode: scopedSpaceId != null
            ? CompanyInviteMode.toCompanyChat
            : CompanyInviteMode.toPersonalChat,
        companyMemberIds: scopedSpaceId != null ? activeSpaceMembers : null,
        companyAgentIds: scopedSpaceId != null ? activeSpaceAgents : null,
        personalAvailableAgentIds: null,
        isBotOrAi: matrix.isBotOrAiUser,
        companySpaceId: scopedSpaceId,
        knownBotIds: activeSpaceAgents ?? const {},
      );
      // Не публикуем непроверенную выдачу даже при ошибке поиска телефона.
      final published = SearchUserDirectoryResponse(
        results: filtered,
        limited: response.limited,
      );
      userSearchResult = published;
      await waitForRolesBounded(
        matrix.userRoleService.fetchRoles(
          published.results.map((p) => p.userId),
        ),
        onLate: () => _repartitionUserSearch(matrix, published, searchQuery),
      );
    } catch (e, s) {
      if (!current()) return;
      Logs().w('User search has crashed', e, s);
      if (scopedSpaceId != null) {
        setState(() {
          _clearDirectory();
          scopeFailure = companyLoadFailure(e, CompanyLoadFailure.search);
        });
        return;
      }
      if (mounted) {
        showAppToast(
          context,
          e.toLocalizedString(context),
          tone: AppToastTone.error,
        );
      }
    }
    if (!current()) return;
    final result = userSearchResult;
    setState(() {
      isSearching = false;
      this.roomSearchResult = roomSearchResult;
      this.userSearchResult = result;
      userSearchSections = result == null
          ? null
          : _partitionUserSearch(matrix, result);
    });
    // Стадия 2: находки по нику / MXID / телефону опубликованы выше голым
    // Profile(userId) (карусель показывает их по `@ник`), имя и аватар
    // догружаем уже поверх показанного списка — как резолв ника канала выше,
    // отдельным setState, не задерживая остальные разделы поиска.
    if (result != null) {
      unawaited(_hydrateUserSearchResult(matrix, client, result, searchQuery));
    }
  }

  PeopleAndBots _partitionUserSearch(
    MatrixState matrix,
    SearchUserDirectoryResponse published,
  ) => partitionPeopleAndBots(
    published.results,
    isBotOrAi: (id) =>
        matrix.isBotOrAiUser(id) || (activeSpaceAgents?.contains(id) ?? false),
    lizaMxid: MatrixState.lizaMxid,
  );

  /// Роли пришли после таймаута ожидания: переразбить УЖЕ показанную выдачу,
  /// если она всё ещё актуальна. Ответ устаревшего запроса (пользователь
  /// дописал символы, поиск закрыт, выдача заменена) не показывается.
  void _repartitionUserSearch(
    MatrixState matrix,
    SearchUserDirectoryResponse published,
    String searchQuery,
  ) {
    if (!mounted || !isSearchMode) return;
    if (searchController.text.trim() != searchQuery) return;
    if (!identical(userSearchResult, published)) return;
    setState(() {
      userSearchSections = _partitionUserSearch(matrix, published);
    });
  }

  /// Догружает профили в УЖЕ опубликованный [published] и перерисовывает
  /// карусель. Список подменяется по индексу, а не пересоздаётся: карусель
  /// читает именно `published.results`, а дедуп/телефон на индексе 0 уже
  /// выполнены стадией 1 и не перезапускаются. Разделы пересчитываются по
  /// обновлённому списку (классификация по userId при этом не меняется).
  Future<void> _hydrateUserSearchResult(
    MatrixState matrix,
    Client client,
    SearchUserDirectoryResponse published,
    String searchQuery,
  ) async {
    final snapshot = List<Profile>.of(published.results);
    if (snapshot.every((p) => p.displayName?.isNotEmpty ?? false)) return;
    final hydrated = await hydrateProfilesWithoutDisplayName(client, snapshot);
    // Те же гейты, что у стадии 1: экран ушёл, поиск закрыт, пользователь
    // дописал символы или результат уже заменён более свежим запросом —
    // ничего не трогаем.
    if (!mounted || !isSearchMode || matrix.client != client) return;
    if (searchController.text.trim() != searchQuery) return;
    if (!identical(userSearchResult, published)) return;
    if (applyHydratedProfiles(published.results, hydrated)) {
      setState(() {
        userSearchSections = _partitionUserSearch(matrix, published);
      });
    }
  }

  void onSearchEnter(String text, {bool globalSearch = true}) {
    if (text.isEmpty) {
      cancelSearch(unfocus: false);
      return;
    }

    setState(() {
      _invalidateSearch();
      isSearchMode = true;
    });
    _coolDown?.cancel();
    if (globalSearch) {
      _coolDown = Timer(const Duration(milliseconds: 500), _search);
    }
  }

  void startSearch() {
    setState(() {
      _invalidateSearch();
      isSearchMode = true;
    });
    searchFocusNode.requestFocus();
    _coolDown?.cancel();
    if (shouldRunGlobalSearch(searchController.text)) {
      _coolDown = Timer(const Duration(milliseconds: 500), _search);
    }
  }

  void cancelSearch({bool unfocus = true}) {
    setState(() {
      searchController.clear();
      isSearchMode = false;
      _invalidateSearch();
    });
    if (unfocus) searchFocusNode.unfocus();
  }

  BoxConstraints? snappingSheetContainerSize;

  final ScrollController scrollController = ScrollController();
  final ValueNotifier<bool> scrolledToTop = ValueNotifier(true);

  final StreamController<Client> _clientStream = StreamController.broadcast();

  Stream<Client> get clientStream => _clientStream.stream;

  void addAccountAction() => context.go('/rooms/settings/account');

  void _onScroll() {
    final newScrolledToTop = scrollController.position.pixels <= 0;
    if (newScrolledToTop != scrolledToTop.value) {
      scrolledToTop.value = newScrolledToTop;
    }
  }

  void editSpace(BuildContext context, String spaceId) async {
    await Matrix.of(context).client.getRoomById(spaceId)!.postLoad();
    if (mounted) {
      context.push('/rooms/$spaceId/details');
    }
  }

  // Needs to match GroupsSpacesEntry for 'separate group' checking.
  List<Room> get spaces => Matrix.of(context).client.rooms
      .where((r) => r.isSpace && r.membership != Membership.leave)
      .toList();

  String? get activeChat => widget.activeChat;

  final IncomingShareDeduplicator _shareDeduplicator =
      IncomingShareDeduplicator();

  void _processIncomingSharedMedia(List<SharedMediaFile> files) {
    if (!mounted) return;
    if (files.isEmpty) return;

    // Ссылка Liza (`me.liza.ru/{c,s,i,u}/…` или `liza://…`), отданная ОС каналу
    // как shared-url, должна ОТКРЫТЬ цель внутри приложения, а не попадать в
    // форвард-пикер. Плагин помечает такой одиночный элемент `SharedMediaType.url`
    // (ветка ACTION_VIEW-без-type), тогда как форвард текста приходит как
    // `SharedMediaType.text` — по этому типу мы и различаем «открыть» vs
    // «переслать». Резолвер — тот же `resolveInternalRoute`, что у in-app-тапа
    // (`UrlLauncher`) и deep-link (`_processIncomingUris`), не третий парсер.
    // [[RL-share-intent-opens-channel]]
    if (files.length == 1 && files.single.type == SharedMediaType.url) {
      final uri = Uri.tryParse(files.single.path);
      final route = uri == null ? null : resolveInternalRoute(uri);
      if (route != null) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted) return;
          context.go(route);
        });
        return;
      }
    }
    // Режим чтения обязательного обновления: переслать в Liza нельзя.
    // Ссылки Liza выше — это навигация, их пропускаем.
    if (blockedByUpdateReadOnly(context)) return;

    // Защита от двойной доставки одного батча (iOS UIScene / getInitialMedia +
    // getMediaStream): не стекаем второй ShareScaffoldDialog поверх первого.
    if (!_shareDeduplicator.tryBegin(files)) return;

    final initialCaption = files
        .map((f) => f.message?.trim() ?? '')
        .firstWhere((m) => m.isNotEmpty, orElse: () => '');

    showScaffoldDialog(
      context: context,
      builder: (context) => ShareScaffoldDialog(
        initialCaption: initialCaption.isEmpty ? null : initialCaption,
        items: files.map((file) {
          if ({SharedMediaType.text, SharedMediaType.url}.contains(file.type)) {
            return TextShareItem(file.path);
          }
          return FileShareItem(
            XFile(
              file.path.replaceFirst('file://', ''),
              mimeType: file.mimeType,
            ),
          );
        }).toList(),
      ),
    ).whenComplete(() {
      final next = _shareDeduplicator.markClosed();
      if (next != null && next.isNotEmpty && mounted) {
        _processIncomingSharedMedia(next);
      }
    });
  }

  void _processIncomingUris(Uri? uri, {bool isInitialLink = false}) async {
    if (uri == null) return;
    // `ShareMedia-<bundleId>:share` — служебная ссылка расширения «Поделиться»:
    // медиа приходит отдельным потоком `receive_sharing_intent`. app_links
    // пересылает и её; без этого возврата fallback ниже делал `go('/rooms')`
    // поверх выбора чата (жалоба 2026-11-05). iOS отдаёт схему в нижнем регистре.
    if (uri.scheme.toLowerCase().startsWith('sharemedia-')) return;
    // На вебе initial-link — URL самой страницы, уже разобранный роутером
    // (webInitialLocation); иначе fallback ниже уводил бы с /opening в /rooms.
    if (!shouldHandleIncomingUri(isWeb: kIsWeb, isInitialLink: isInitialLink)) {
      return;
    }
    // Все три типа ссылок разбираются ЗДЕСЬ по scheme+host и переводятся во
    // ВНУТРЕННИЙ путь роутера. Полагаться на то, что go_router сам съест App
    // Link раньше этого колбэка, нельзя: платформенный deep-linking выключен
    // на всех платформах (Android — meta-data flutter_deeplinking_enabled,
    // iOS/macOS — дефолт), потому что go_router матчит только uri.path и
    // теряет host у custom-scheme (`liza://story/<code>` → path `/<code>`).
    // См. [[RL-deeplink-single-path]].
    final botLink = parseBotLink(uri);
    if (botLink != null) {
      final firstTime = await PendingDeepLinkStore.markDeepLinkHandled(
        botLink.route,
      );
      if (isInitialLink && !firstTime) return;
      if (!mounted) return;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) context.go(botLink.route);
      });
      return;
    }
    final storyCode = parseStoryLinkCode(uri);
    if (storyCode != null) {
      if (!mounted) return;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        context.go('/s/$storyCode');
      });
      return;
    }
    final inviteCode = parseInviteCode(uri);
    if (inviteCode != null) {
      if (!PendingInviteCode.shouldOpen(inviteCode, initial: isInitialLink)) return;
      if (!mounted) return;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        context.go('/i/$inviteCode');
      });
      return;
    }
    // Ссылка на канал `me.liza.ru/c/<ник>` (и deep-link `liza://channel/<ник>`).
    // Без этой ветки ник (строка без сигила) проваливался в fallback ниже, где
    // openMatrixToUrl трактовал его как user-id и открывал ЛС вместо канала
    // — [[RL-channel-link-open]].
    final channelHandle = parseChannelHandle(uri);
    if (channelHandle != null) {
      if (!mounted) return;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        context.go('/c/$channelHandle');
      });
      return;
    }
    // Ссылка на профиль `me.liza.ru/u/<ник>` (и deep-link `liza://user/<ник>`).
    // Та же причина, что у канала: без этой ветки ник провалился бы в
    // fallback ниже и openMatrixToUrl трактовал бы его как user-id.
    final userHandle = parseUserHandle(uri);
    if (userHandle != null) {
      if (!mounted) return;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        context.go('/u/$userHandle');
      });
      return;
    }
    context.go('/rooms');
    WidgetsBinding.instance.addPostFrameCallback((_) {
      UrlLauncher(context, uri.toString()).openMatrixToUrl();
    });
  }

  /// «Поделиться» из другого приложения (видео из мессенджера) падал в `print`:
  /// пользователь не видел ничего, сервер — тоже.
  void _reportShareFailure(Object e) {
    Logs().w('Share intent failed', e);
    Monitoring.reportMediaSendFailure(
      reason: 'share',
      kind: classifySendErrorCause(e).name,
      media: 'file',
      error: e,
    );
  }

  void _initReceiveSharingIntent() {
    // AppLinks подписан на всех платформах, чтобы invite-ссылки работали и на
    // desktop (macOS принимает liza://invite/<code> через URL scheme).
    // ReceiveSharingIntent остаётся mobile-only.
    if (PlatformInfos.isMobile) {
      _intentFileStreamSubscription = ReceiveSharingIntent.instance
          .getMediaStream()
          .listen((files) {
            if (files.isEmpty) return;
            _processIncomingSharedMedia(files);
            // Сбрасываем буфер плагина и после stream-события: иначе при
            // пересоздании ChatList getInitialMedia() повторно откроет пикер.
            unawaited(ReceiveSharingIntent.instance.reset());
          }, onError: _reportShareFailure);
      ReceiveSharingIntent.instance
          .getInitialMedia()
          .then((files) {
            if (files.isEmpty) return;
            _processIncomingSharedMedia(files);
            unawaited(ReceiveSharingIntent.instance.reset());
          })
          .catchError(_reportShareFailure);
    }

    final appLinks = AppLinks();
    _intentUriStreamSubscription = appLinks.uriLinkStream.listen(
      _processIncomingUris,
    );
    appLinks.getInitialLink().then(
      (uri) => _processIncomingUris(uri, isInitialLink: true),
    );

    if (PlatformInfos.isAndroid) {
      final shortcuts = FlutterShortcuts();
      shortcuts.initialize().then(
        (_) => shortcuts.listenAction((action) {
          if (!mounted) return;
          UrlLauncher(context, action).launchUrl();
        }),
      );
    }
  }

  @override
  void initState() {
    activeFilter = ActiveFilter.allChats;
    _initReceiveSharingIntent();
    _activeSpaceId = widget.activeSpace;
    if (_activeSpaceId != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        final initialSpace = _activeSpaceId;
        if (mounted && initialSpace != null) {
          setActiveSpace(initialSpace);
        }
      });
    }

    scrollController.addListener(_onScroll);
    _waitForFirstSync();
    _hackyWebRTCFixForWeb();
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (mounted) {
        searchServer = Matrix.of(
          context,
        ).store.getString(_serverStoreNamespace);
        Matrix.of(context).backgroundPush?.setupPush();
      }

      // Workaround for system UI overlay style not applied on app start
      SystemChrome.setSystemUIOverlayStyle(
        Theme.of(context).appBarTheme.systemOverlayStyle!,
      );
    });

    super.initState();
  }

  @override
  void dispose() {
    // В dispose дерево заблокировано — хост пересчитается после кадра.
    scheduleMicrotask(
      () => MiniAppManager.instance.releaseChatListCompactable(this),
    );
    _intentDataStreamSubscription?.cancel();
    _intentFileStreamSubscription?.cancel();
    _intentUriStreamSubscription?.cancel();
    // Отменяем дебаунс-таймер поиска: иначе после размонтирования он выстрелит
    // на мёртвом State и (с добавленным сетевым lookup) уйдёт лишний запрос.
    _coolDown?.cancel();
    _stopWatchingSpace();
    scrollController.removeListener(_onScroll);
    super.dispose();
  }

  void chatContextAction(
    Room room,
    BuildContext posContext, [
    Room? space,
    VoidCallback? manageInSpace,
  ]) async {
    final overlay =
        Overlay.of(posContext).context.findRenderObject() as RenderBox;

    final button = posContext.findRenderObject() as RenderBox;

    final position = RelativeRect.fromRect(
      Rect.fromPoints(
        button.localToGlobal(const Offset(0, -65), ancestor: overlay),
        button.localToGlobal(
          button.size.bottomRight(Offset.zero) + const Offset(-50, 0),
          ancestor: overlay,
        ),
      ),
      Offset.zero & overlay.size,
    );

    final displayname = room.getLocalizedDisplayname(
      MatrixLocals(L10n.of(context)),
    );

    final spacesWithPowerLevels = room.client.rooms
        .where(
          (space) =>
              space.isSpace &&
              space.membership != Membership.leave &&
              space.canChangeStateEvent(EventTypes.SpaceChild) &&
              !space.spaceChildren.any((c) => c.roomId == room.id),
        )
        .toList();

    final leaveKind = leaveActionKindFor(context, room);
    final isLizaAssistant = isLizaAssistantRoom(room, MatrixState.lizaMxid);

    // Снимок на момент открытия: не помечаем прочитанным то, что пришло позже.
    final readAction = ChatReadAction(room);
    final action = await showMenu<ChatContextAction>(
      context: posContext,
      position: position,
      items: [
        PopupMenuItem(
          value: ChatContextAction.open,
          child: Row(
            mainAxisSize: .min,
            spacing: 12.0,
            children: [
              Avatar(mxContent: room.avatar, name: displayname),
              ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 128),
                child: Text(
                  displayname,
                  style: TextStyle(
                    color: Theme.of(context).colorScheme.onSurface,
                  ),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
          ),
        ),
        const PopupMenuDivider(),
        if (space != null)
          PopupMenuItem(
            value: ChatContextAction.goToSpace,
            child: Row(
              mainAxisSize: .min,
              children: [
                Avatar(
                  mxContent: space.avatar,
                  size: Avatar.defaultSize / 2,
                  name: space.getLocalizedDisplayname(),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    L10n.of(context).goToSpace(space.getLocalizedDisplayname()),
                  ),
                ),
              ],
            ),
          ),
        if (room.membership == Membership.join) ...[
          if (!isLizaAssistant || room.pushRuleState != PushRuleState.notify)
            PopupMenuItem(
              value: ChatContextAction.mute,
              child: Row(
                mainAxisSize: .min,
                children: [
                  Icon(
                    room.pushRuleState == PushRuleState.notify
                        ? Icons.notifications_off_outlined
                        : Icons.notifications_off,
                  ),
                  const SizedBox(width: 12),
                  Flexible(
                    child: Text(
                      room.pushRuleState == PushRuleState.notify
                          ? L10n.of(context).muteChat
                          : L10n.of(context).unmuteChat,
                    ),
                  ),
                ],
              ),
            ),
          PopupMenuItem(
            value: ChatContextAction.markUnread,
            child: readAction.label(L10n.of(context)),
          ),
          if (manageInSpace != null)
            PopupMenuItem(
              value: ChatContextAction.manageInSpace,
              child: Row(
                children: [
                  const Icon(Icons.edit_outlined),
                  const SizedBox(width: 12),
                  Flexible(child: Text(L10n.of(context).manageSpaceChild)),
                ],
              ),
            ),
          if (room.directChatMatrixID?.localpart != 'liza')
            PopupMenuItem(
              value: ChatContextAction.favorite,
              child: Row(
                mainAxisSize: .min,
                children: [
                  Icon(
                    room.isFavourite ? Icons.push_pin : Icons.push_pin_outlined,
                  ),
                  const SizedBox(width: 12),
                  Flexible(
                    child: Text(
                      room.isFavourite
                          ? L10n.of(context).unpin
                          : L10n.of(context).pin,
                    ),
                  ),
                ],
              ),
            ),
          if (canArchivePersonally(room, lizaMxid: MatrixState.lizaMxid))
            PopupMenuItem(
              value: ChatContextAction.archive,
              child: Row(
                mainAxisSize: .min,
                children: [
                  Icon(
                    isPersonallyArchived(room)
                        ? Icons.unarchive_outlined
                        : Icons.archive_outlined,
                  ),
                  const SizedBox(width: 12),
                  Flexible(
                    child: Text(
                      isPersonallyArchived(room)
                          ? L10n.of(context).unarchiveChatAction
                          : L10n.of(context).archiveChatAction,
                    ),
                  ),
                ],
              ),
            ),
          if (!isLizaAssistant && spacesWithPowerLevels.isNotEmpty)
            PopupMenuItem(
              value: ChatContextAction.addToSpace,
              child: Row(
                mainAxisSize: .min,
                children: [
                  const Icon(Icons.group_work_outlined),
                  const SizedBox(width: 12),
                  Flexible(child: Text(L10n.of(context).addToSpace)),
                ],
              ),
            ),
        ],
        if (shouldShowBlockAction(
          isDirectChat: room.isDirectChat,
          isLizaDirectChat:
              isLizaAssistant ||
              room.directChatMatrixID == MatrixState.lizaMxid,
        ))
          PopupMenuItem(
            value: ChatContextAction.block,
            child: Row(
              mainAxisSize: .min,
              children: [
                Icon(
                  Icons.block_outlined,
                  color: Theme.of(context).colorScheme.onErrorContainer,
                ),
                const SizedBox(width: 12),
                Flexible(
                  child: Text(
                    L10n.of(context).block,
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.onErrorContainer,
                    ),
                  ),
                ),
              ],
            ),
          ),
        // LABA-2540: подпись пункта = то, что реально произойдёт. Раньше все
        // три ветви вели в один диалог «чат переместится в архив», хотя у
        // приглашения чата ещё нет, а у компании выход — это отписка.
        // LABA-2533: админу своей компании — заявка в поддержку, не корзина.
        if (leaveKind == LeaveActionKind.deleteCompanyViaSupport)
          PopupMenuItem(
            value: ChatContextAction.deleteCompanyViaSupport,
            child: Row(
              mainAxisSize: .min,
              children: [
                const Icon(Icons.support_agent_outlined),
                const SizedBox(width: 12),
                Flexible(
                  child: Text(leaveActionLabel(L10n.of(context), leaveKind)),
                ),
              ],
            ),
          )
        else if (leaveKind != LeaveActionKind.hidden)
          PopupMenuItem(
            value: ChatContextAction.leave,
            child: Row(
              mainAxisSize: .min,
              children: [
                Icon(
                  leaveKind == LeaveActionKind.declineInvite
                      ? Icons.delete_outlined
                      : Icons.logout_outlined,
                  color: Theme.of(context).colorScheme.onErrorContainer,
                ),
                const SizedBox(width: 12),
                Flexible(
                  child: Text(
                    leaveActionLabel(L10n.of(context), leaveKind),
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.onErrorContainer,
                    ),
                  ),
                ),
              ],
            ),
          ),
      ],
    );

    if (action == null) return;
    if (!mounted) return;

    switch (action) {
      case ChatContextAction.open:
        onChatTap(room);
        return;
      case ChatContextAction.goToSpace:
        setActiveSpace(space!.id);
        return;
      case ChatContextAction.manageInSpace:
        manageInSpace?.call();
        return;
      case ChatContextAction.favorite:
        await showFutureLoadingDialog(
          context: context,
          future: () => room.setFavourite(!room.isFavourite),
        );
        return;
      case ChatContextAction.archive:
        final archiving = !isPersonallyArchived(room);
        final result = await showFutureLoadingDialog(
          context: context,
          future: () =>
              archiving ? archivePersonally(room) : unarchivePersonally(room),
        );
        if (!mounted || result.error != null || !archiving) return;
        showChatArchivedSnackBar(context);
        return;
      case ChatContextAction.markUnread:
        await showFutureLoadingDialog(
          context: context,
          future: readAction.apply,
        );
        return;
      case ChatContextAction.mute:
        await showFutureLoadingDialog(
          context: context,
          future: () => room.setPushRuleState(
            room.pushRuleState == PushRuleState.notify
                ? PushRuleState.mentionsOnly
                : PushRuleState.notify,
          ),
        );
        return;
      case ChatContextAction.block:
        final targetId = room.directChatMatrixID;
        if (targetId == null) return;
        context.go('/rooms/settings/security/ignorelist', extra: targetId);
        return;
      case ChatContextAction.leave:
        // Уходит единственный владелец — передача владения (как в ⋮ шапки).
        final ownerOutcome = await handleSoleOwnerLeave(context, room);
        if (ownerOutcome != OwnerLeaveOutcome.notHandled) return;
        if (!mounted) return;
        final leaveLabel = leaveActionLabel(L10n.of(context), leaveKind);
        final confirmed = await showOkCancelAlertDialog(
          context: context,
          title: leaveLabel,
          message: leaveActionMessage(L10n.of(context), leaveKind),
          okLabel: leaveLabel,
          cancelLabel: L10n.of(context).cancel,
          isDestructive: true,
        );
        if (confirmed == OkCancelResult.cancel) return;
        if (!mounted) return;

        await showFutureLoadingDialog(
          context: context,
          future: () => leaveRoomTolerant(room),
        );

        return;
      case ChatContextAction.deleteCompanyViaSupport:
        await requestCompanyDeletion(context, room);
        return;
      case ChatContextAction.addToSpace:
        final space = await showModalActionPopup(
          context: context,
          title: L10n.of(context).space,
          actions: spacesWithPowerLevels
              .map(
                (space) => AdaptiveModalAction(
                  value: space,
                  label: space.getLocalizedDisplayname(
                    MatrixLocals(L10n.of(context)),
                  ),
                ),
              )
              .toList(),
        );
        if (space == null) return;
        await showFutureLoadingDialog(
          context: context,
          future: () => space.setSpaceChild(room.id),
        );
    }
  }

  void setStatus() async {
    final client = Matrix.of(context).client;
    final currentPresence = await client.fetchCurrentPresence(client.userID!);
    final input = await showTextInputDialog(
      useRootNavigator: false,
      context: context,
      title: L10n.of(context).setStatus,
      message: L10n.of(context).leaveEmptyToClearStatus,
      okLabel: L10n.of(context).ok,
      cancelLabel: L10n.of(context).cancel,
      hintText: L10n.of(context).statusExampleMessage,
      maxLines: 6,
      minLines: 1,
      maxLength: 255,
      initialText: currentPresence.statusMsg,
    );
    if (input == null) return;
    if (!mounted) return;
    await showFutureLoadingDialog(
      context: context,
      future: () => client.setPresence(
        client.userID!,
        PresenceType.online,
        statusMsg: input,
      ),
    );
  }

  bool waitForFirstSync = false;

  Future<void> _waitForFirstSync() async {
    final client = Matrix.of(context).client;
    await client.roomsLoading;
    await client.accountDataLoading;
    await client.userDeviceKeysLoading;
    if (client.prevBatch == null) {
      await client.onSyncStatus.stream.firstWhere(
        (status) => status.status == SyncStatus.finished,
      );

      if (!mounted) return;
      setState(() {
        waitForFirstSync = true;
      });
    }
    if (!mounted) return;
    setState(() {
      waitForFirstSync = true;
    });
  }

  void setActiveFilter(ActiveFilter filter) {
    setState(() {
      activeFilter = filter;
    });
  }

  void setActiveClient(Client client) {
    context.go('/rooms');
    setState(() {
      activeFilter = ActiveFilter.allChats;
      _selectSpace(null);
      Matrix.of(context).setActiveClient(client);
    });
    _clientStream.add(client);
  }

  void setActiveBundle(String bundle) {
    context.go('/rooms');
    setState(() {
      _selectSpace(null);
      Matrix.of(context).activeBundle = bundle;
      final bundleClients = Matrix.of(context).currentBundle;
      if (bundleClients.isNotEmpty &&
          !bundleClients.any((client) => client == Matrix.of(context).client)) {
        Matrix.of(context).setActiveClient(bundleClients.first);
      }
    });
  }

  void resetActiveBundle() {
    WidgetsBinding.instance.addPostFrameCallback((timeStamp) {
      setState(() {
        Matrix.of(context).activeBundle = null;
      });
    });
  }

  @override
  Widget build(BuildContext context) {
    _publishCompactable();
    return ChatListView(this);
  }

  // Можно ли свернуть список до аватарок ради широкой панели mini App: открыт
  // чат (на пустой /rooms справа «Новый запрос», сворачивать незачем), нет
  // поиска и пространства. Хост читает это после кадра — менять
  // ValueNotifier посреди build нельзя.
  bool get _compactable => activeChat != null && !isSearchMode;

  void _publishCompactable() {
    if (MiniAppManager.instance.chatListCompactable.value == _compactable) {
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        MiniAppManager.instance.publishChatListCompactable(this, _compactable);
      }
    });
  }

  void _hackyWebRTCFixForWeb() {
    ChatList.contextForVoip = context;
  }

  Future<void> dehydrate() => Matrix.of(context).dehydrateAction(context);
}

class ChatReadAction {
  final Room room;
  final UnreadDotState _indicator;
  final String? _lastId;
  final ReadCoverageSnapshot? _snapshot;

  ChatReadAction(this.room)
    : _indicator = UnreadDotState.of(room),
      _lastId = room.lastEvent?.eventId,
      _snapshot = ConfirmedReadState.forClient(
        room.client,
      ).capturePreview(room);

  Widget label(L10n l10n) => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      Icon(
        _indicator.shown
            ? Icons.mark_email_read_outlined
            : Icons.mark_as_unread_outlined,
      ),
      const SizedBox(width: 12),
      Flexible(
        child: Text(_indicator.shown ? l10n.markAsRead : l10n.markAsUnread),
      ),
    ],
  );

  Future<void> apply() async {
    var confirmed = false;
    try {
      confirmed = await _apply();
    } finally {
      // Обе уже открытые строки должны перечитать и ручную отметку,
      // и квитанцию, даже если больше нет событий синхронизации.
      if (!confirmed) {
        ConfirmedReadState.forClient(room.client).invalidateProjection();
      }
    }
  }

  Future<bool> _apply() async {
    if (!_indicator.shown) {
      await room.markUnread(true);
      return false;
    }
    if (room.markedUnread) await room.markUnread(false);
    // Ручная пометка прочитанного чата не требует повторной квитанции.
    final id = _lastId;
    if (id != null &&
        id.startsWith(r'$') &&
        (_indicator.hasNewMessages || _indicator.hasNotifications)) {
      await sendReadMarkerViaOutbox(room, id, writer: ReadReceiptWriter.chat);
      final snapshot = _snapshot;
      if (snapshot != null) {
        return ConfirmedReadState.forClient(
          room.client,
        ).confirm(room, snapshot);
      }
    }
    return false;
  }
}

enum InviteActions { accept, decline, block }

void showChatArchivedSnackBar(BuildContext context) {
  // Плашка живёт дольше списка — кнопка не должна держать его context.
  final router = GoRouter.of(context);
  final l10n = L10n.of(context);
  showAppToast(
    context,
    l10n.chatArchived,
    tone: AppToastTone.info,
    duration: appToastActionDuration,
    actionLabel: l10n.archive,
    onAction: () => router.go('/rooms/archive'),
  );
}

enum ChatContextAction {
  open,
  manageInSpace,
  goToSpace,
  favorite,
  markUnread,
  mute,
  archive,
  leave,
  deleteCompanyViaSupport,
  addToSpace,
  block,
}

bool shouldShowBlockAction({
  required bool isDirectChat,
  bool isLizaDirectChat = false,
}) => isDirectChat && !isLizaDirectChat;

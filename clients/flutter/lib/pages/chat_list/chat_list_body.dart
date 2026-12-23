import 'package:liza/utils/confirmed_read_state.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'package:async/async.dart';
import 'package:go_router/go_router.dart';
import 'package:matrix/matrix.dart';

import 'package:liza/config/setting_keys.dart';
import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat_list/chat_list.dart';
import 'package:liza/pages/chat_list/chat_list_filter_row.dart';
import 'package:liza/pages/chat_list/chat_list_item.dart';
import 'package:liza/pages/chat_list/compact_chat_list_column.dart';
import 'package:liza/pages/chat_list/company_context_bar.dart';
import 'package:liza/pages/chat_list/create_company_list_tile.dart';
import 'package:liza/pages/chat_list/dummy_chat_list_item.dart';
import 'package:liza/pages/chat_list/install_banner.dart';
import 'package:liza/pages/chat_list/new_liza_request_list_tile.dart';
import 'package:liza/pages/chat_list/search_carousel_item.dart';
import 'package:liza/pages/chat_list/search_title.dart';
import 'package:liza/pages/chat_list/search_users_horizontal_list.dart';
import '../stories/stories_bar.dart';
import 'package:liza/pages/chat_list/update_banner.dart';
import 'package:liza/pages/chat_list/mac_update_banner.dart';
import 'package:liza/pages/chat_list/web_update_banner.dart';
import 'package:liza/pages/chat/mini_app_manager.dart';
import 'package:liza/utils/chat_topology.dart';
import 'package:liza/utils/company_scope.dart';
import 'package:liza/utils/direct_chat_draft.dart';
import 'package:liza/utils/federated_user_search_service.dart';
import 'package:liza/utils/matrix_sdk_extensions/matrix_locals.dart';
import 'package:liza/utils/single_space_service.dart';
import 'package:liza/utils/stream_extension.dart';
import 'package:liza/utils/version_gate_service.dart';
import 'package:liza/widgets/adaptive_dialogs/public_room_dialog.dart';
import 'package:liza/widgets/future_loading_dialog.dart';
import 'package:liza/widgets/horizontal_mouse_wheel.dart';
import 'package:liza/widgets/layouts/mini_app_host_scope.dart';
import 'package:liza/widgets/search_people_bots_sections.dart';
import '../../config/themes.dart';
import '../../widgets/matrix.dart';
import 'chat_list_header.dart';

class ChatListViewBody extends StatelessWidget {
  final ChatListController controller;

  const ChatListViewBody(this.controller, {super.key});

  @override
  Widget build(BuildContext context) {
    final matrix = Matrix.of(context);
    return ListenableBuilder(
      listenable: Listenable.merge([
        ConfirmedReadState.forClient(matrix.client).revision,
        matrix.userRoleService.rolesVersion,
      ]),
      builder: (context, _) => _build(context),
    );
  }

  Widget _build(BuildContext context) {
    final theme = Theme.of(context);

    final client = Matrix.of(context).client;
    final activeSpace = controller.activeSpaceId;
    final activeSpaceRoom = controller.activeSpaceRoom;
    final hasNavigationRail =
        LizaThemes.isColumnMode(context) ||
        AppSettings.displayNavigationRail.value;
    final showCompaniesChip = shouldShowCompaniesFilterChip(
      hasNavigationRail: hasNavigationRail,
      activeSpaceId: activeSpace,
    );
    final effectiveFilter = normalizeFilterForScope(
      current: controller.activeFilter,
      showCompanies: showCompaniesChip,
      showChannels: ownIsDeveloper(client),
    );
    final spaces = client.rooms.where((r) => r.isSpace);
    final spaceDelegateCandidates = <String, Room>{};
    for (final space in spaces) {
      for (final spaceChild in space.spaceChildren) {
        final roomId = spaceChild.roomId;
        if (roomId == null) continue;
        spaceDelegateCandidates[roomId] = space;
      }
    }

    // Рядом широкая панель mini App — список свёрнут до аватарок. Тот же
    // controller.scrollController: полный список в этот момент размонтирован,
    // так что к контроллеру прикреплён ровно один scroll view. Чип и поиск
    // живут в контроллере и переживают свёртку.
    if (MiniAppHostScope.compactChatListOf(context) &&
        !controller.isSearchMode) {
      return StreamBuilder(
        stream: client.onSync.stream
            .where((s) => s.hasRoomUpdate)
            .rateLimit(const Duration(seconds: 1)),
        builder: (context, _) => CompactChatListColumn(
          rooms: controller.roomsForFilter(effectiveFilter),
          activeChat: controller.activeChat,
          filterActive: effectiveFilter != ActiveFilter.allChats,
          scrollController: controller.scrollController,
          onTap: controller.onChatTap,
          onContextAction: (room, ctx) => controller.chatContextAction(
            room,
            ctx,
            spaceDelegateCandidates[room.id],
          ),
          onExpand: MiniAppManager.instance.expandChatList,
        ),
      );
    }

    // Каналы помечены room_type='com.liza.channel' модулем channel_guard:
    // publicRooms не отдаёт com.liza.chat.type, только стандартный тип.
    final nonSpaceResults = controller.roomSearchResult?.chunk
        .where((room) => room.roomType != 'm.space')
        .toList();
    // Канал, найденный по точному нику, — выше результатов текстового поиска:
    // точное совпадение адреса всегда релевантнее частичного совпадения имени.
    final handleHit = controller.handleSearchResult;
    final handleChunk = handleHit == null
        ? null
        : PublishedRoomsChunk(
            name: handleHit.name ?? handleHit.handle,
            roomId: handleHit.roomId,
            numJoinedMembers: handleHit.membersCount ?? 0,
            avatarUrl: handleHit.avatarUrl != null
                ? Uri.parse(handleHit.avatarUrl!)
                : null,
            // Без roomType элемент не пройдёт фильтр publicChannels ниже.
            roomType: lizaChannelRoomType,
            guestCanJoin: false,
            worldReadable: false,
          );
    final publicChannels = (nonSpaceResults == null && handleChunk == null)
        ? null
        : <PublishedRoomsChunk>[
            if (handleChunk != null) handleChunk,
            ...?nonSpaceResults
                ?.where((room) => room.roomType == lizaChannelRoomType)
                // Дубль: тот же канал мог прийти и из queryPublicRooms.
                .where((room) => room.roomId != handleChunk?.roomId),
          ];
    final publicRooms = nonSpaceResults
        ?.where((room) => room.roomType != lizaChannelRoomType)
        .toList();
    final companies = controller.companySearchResult;
    const dummyChatCount = 4;
    final filter = controller.searchController.text.toLowerCase();
    Widget buildList() => StreamBuilder(
      key: ValueKey(client.userID.toString()),
      // Слушаем и /sync (новые комнаты, события), и onRoomState (изменения
      // member-state без sync, например от prefetchDmHeroes — он мержит
      // displayName/avatar партнёра DM через room.setState, что эмитит
      // onRoomState, но не onSync). Без этой подписки имена партнёров
      // подтягивались только после ручной прокрутки списка.
      stream: StreamGroup.merge<Object?>([
        client.onSync.stream.where((s) => s.hasRoomUpdate),
        client.onRoomState.stream,
      ]).rateLimit(const Duration(seconds: 1)),
      builder: (context, _) {
        final rooms = controller.roomsForFilter(effectiveFilter);
        final publicChildren = activeSpaceRoom == null
            ? const <SpaceRoomsChunk$2>[]
            : publicSpaceChildren(
                activeSpaceRoom,
                controller.publicChildren.data ?? const [],
              ).where((child) {
                final channel = child.roomType == lizaChannelRoomType;
                if (channel && !ownIsDeveloper(client)) return false;
                if (controller.isSearchMode) {
                  return (child.name ?? child.canonicalAlias ?? '')
                      .toLowerCase()
                      .contains(filter);
                }
                return effectiveFilter == ActiveFilter.allChats ||
                    (effectiveFilter == ActiveFilter.groups &&
                        !channel &&
                        child.roomType != 'm.space') ||
                    (effectiveFilter == ActiveFilter.channels && channel);
              }).toList();
        final showNewRequestRow =
            controller.canRequestLiza &&
            shouldShowNewRequestRow(
              effectiveFilter,
              isSearchMode: controller.isSearchMode,
              synced: client.prevBatch != null,
            );
        // Плашка «Создать компанию» — последней строкой на чипе «Компании».
        final showCreateCompanyRow =
            activeSpace == null &&
            shouldShowCreateCompanyRow(
              effectiveFilter,
              isSearchMode: controller.isSearchMode,
            );

        return ValueListenableBuilder<String?>(
          // Плеер голосового — это MaterialBanner от app-level ScaffoldMessenger;
          // он уже отступает от статус-бара. Под ним инсет статус-бара повторно
          // добавляют ДВА виджета: SafeArea(top) и SliverAppBar(primary: true) в
          // шапке — отсюда большой пробел до поиска (виден только когда играет
          // аудио). Пока плеер активен, убираем верхний инсет из MediaQuery
          // целиком — тогда его не добавляет ни SafeArea, ни шапка.
          valueListenable: Matrix.of(context).voiceMessageEventId,
          builder: (context, voiceEventId, child) => MediaQuery.removePadding(
            context: context,
            removeTop: voiceEventId != null,
            child: child!,
          ),
          child: SafeArea(
            bottom: false,
            child: CustomScrollView(
              key: const PageStorageKey('chatListScrollView'),
              controller: controller.scrollController,
              slivers: [
                const SliverToBoxAdapter(child: MacUpdateBanner()),
                const SliverToBoxAdapter(child: UpdateBanner()),
                SliverToBoxAdapter(
                  child: WebUpdateBanner(
                    updateAvailable: Matrix.of(
                      context,
                    ).webUpdateChecker.updateAvailable,
                  ),
                ),
                SliverToBoxAdapter(
                  child: ValueListenableBuilder<VersionGateResult>(
                    valueListenable: Matrix.of(context).versionGateResult,
                    builder: (context, result, _) =>
                        InstallBanner(installUrl: result.installUrl),
                  ),
                ),
                ChatListHeader(controller: controller),
                SliverList(
                  delegate: SliverChildListDelegate([
                    if (activeSpaceRoom != null)
                      CompanyContextBar(
                        space: activeSpaceRoom,
                        showBackButton:
                            !hasNavigationRail || controller.inSubspace,
                        onBack: controller.leaveSpaceView,
                        onAction: controller.onCompanyAction,
                        memberCount: controller.inSubspace
                            ? activeSpaceRoom.summary.mJoinedMemberCount
                            : controller.activeSpaceMembers?.length,
                      ),
                    if (activeSpace != null && controller.activeSpaceScopeError)
                      Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 16,
                          vertical: 12,
                        ),
                        child: Card(
                          key: const ValueKey('company_search_scope_error'),
                          child: ListTile(
                            leading: Icon(
                              Icons.cloud_off_outlined,
                              color: theme.colorScheme.error,
                            ),
                            title: Text(
                              L10n.of(context).companyScopeLoadFailed,
                            ),
                            trailing: TextButton(
                              onPressed: controller.reloadActiveSpaceScope,
                              child: Text(L10n.of(context).retryAction),
                            ),
                          ),
                        ),
                      ),
                    if (controller.isSearchMode)
                      ...chatListSearchSections(
                        context,
                        query: controller.searchController.text,
                        people: controller.userSearchSections,
                        companies: companies,
                        publicRooms: publicRooms,
                        publicChannels: publicChannels,
                        hasChats:
                            publicChildren.isNotEmpty ||
                            rooms.any(
                              (room) => room
                                  .getLocalizedDisplayname(
                                    MatrixLocals(L10n.of(context)),
                                  )
                                  .toLowerCase()
                                  .contains(filter),
                            ),
                        onUserTap: (userId) =>
                            _openDirectChat(context, client, userId),
                      ),
                    if (!controller.isSearchMode &&
                        AppSettings.showPresences.value)
                      StoriesBar(
                        key: ValueKey('storiesBar:${activeSpace ?? 'hub'}'),
                        allowedUserIds: activeSpace == null
                            ? null
                            : (controller.activeSpaceMembers ??
                                  const <String>{}),
                        allowedAgentIds: activeSpace == null
                            ? null
                            : (controller.activeSpaceAgents ??
                                  const <String>{}),
                        allowedChannelIds: activeSpace == null
                            ? null
                            : controller.activeSpaceSubtreeIds,
                      ),
                    if (client.rooms.isNotEmpty && !controller.isSearchMode)
                      ChatListFilterRow(
                        key: ValueKey('filters:${activeSpace ?? 'hub'}'),
                        activeFilter: effectiveFilter,
                        onSelected: controller.setActiveFilter,
                        store: Matrix.of(context).store,
                        userId: Matrix.of(context).client.userID,
                        showChannels: ownIsDeveloper(Matrix.of(context).client),
                        showCompanies: showCompaniesChip,
                        developerMark: true,
                      ),
                    for (final child in publicChildren)
                      ListTile(
                        key: ValueKey('public_space_child_${child.roomId}'),
                        leading: Icon(
                          child.roomType == 'm.space'
                              ? Icons.folder_outlined
                              : Icons.forum_outlined,
                        ),
                        title: Text(
                          child.name ??
                              child.canonicalAlias ??
                              L10n.of(context).group,
                        ),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () => showAdaptiveDialog<bool>(
                          context: context,
                          builder: (_) => PublicRoomDialog(
                            chunk: child,
                            via: activeSpaceRoom?.spaceChildren
                                .where((link) => link.roomId == child.roomId)
                                .firstOrNull
                                ?.via,
                          ),
                        ),
                      ),
                    if (client.prevBatch != null &&
                        rooms.isEmpty &&
                        publicChildren.isEmpty &&
                        !controller.isSearchMode &&
                        !showCreateCompanyRow &&
                        !controller.activeSpaceScopeError)
                      _listStatus(context, client),
                  ]),
                ),
                if (client.prevBatch == null)
                  SliverList(
                    delegate: SliverChildBuilderDelegate(
                      (context, i) => DummyChatListItem(
                        opacity: (dummyChatCount - i) / dummyChatCount,
                        animate: true,
                      ),
                      childCount: dummyChatCount,
                    ),
                  ),
                if (client.prevBatch != null)
                  SliverList.builder(
                    itemCount:
                        rooms.length +
                        (showNewRequestRow ? 1 : 0) +
                        (showCreateCompanyRow ? 1 : 0),
                    itemBuilder: (BuildContext context, int i) {
                      // Строка «+ Новый запрос» — ПОСЛЕДНИМ элементом, ПОД
                      // всеми переписками: новичку с пустым списком она видна
                      // сразу, старичка не оттесняет в топе. Комнаты идут по
                      // индексу без сдвига; ключи ChatListItem привязаны к room.id.
                      if (showNewRequestRow && i == rooms.length) {
                        return const NewLizaRequestListTile(
                          key: ValueKey('new_request_row'),
                        );
                      }
                      // Хвостовые строки взаимоисключающие: «Новый запрос» живёт
                      // на «Все»/«Агентах», плашка компании — только на «Компаниях».
                      if (showCreateCompanyRow && i == rooms.length) {
                        return const CreateCompanyListTile(
                          key: ValueKey('create_company_row'),
                        );
                      }
                      final room = rooms[i];
                      final space = spaceDelegateCandidates[room.id];
                      return ChatListItem(
                        room,
                        space: space,
                        key: Key('chat_list_item_${room.id}'),
                        filter: filter,
                        onTap: () => controller.onChatTap(room),
                        onLongPress: (context) =>
                            controller.chatContextAction(room, context, space),
                        activeChat: controller.activeChat == room.id,
                      );
                    },
                  ),
              ],
            ),
          ),
        );
      },
    );

    // Роль может прийти уже после рендера: роль `ai` собеседника (DM бота
    // переезжает из «Люди» в «Агенты») и роль developer текущего юзера (чип и
    // чаты «Каналы» появляются/исчезают) — всё без /sync. Поэтому список
    // перестраивается на каждую смену rolesVersion на любом фильтре.
    return ValueListenableBuilder<int>(
      valueListenable: Matrix.of(context).userRoleService.rolesVersion,
      builder: (context, _, _) => buildList(),
    );
  }

  Widget _listStatus(BuildContext context, Client client) {
    final l10n = L10n.of(context);
    if (controller.activeSpaceId != null) {
      final hierarchy = controller.publicChildren;
      if (hierarchy.hasError) {
        return Center(
          child: TextButton.icon(
            onPressed: controller.reloadActiveSpaceScope,
            icon: const Icon(Icons.refresh, size: 18),
            label: Text(l10n.retryAction),
          ),
        );
      }
      if (!hierarchy.hasData) {
        return Padding(
          padding: const EdgeInsets.symmetric(vertical: 14),
          child: Center(
            child: Semantics(
              label: l10n.loadingPleaseWait,
              child: const CupertinoActivityIndicator(radius: 8),
            ),
          ),
        );
      }
    }
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      child: Text(
        client.rooms.isEmpty ? l10n.noChatsFoundHere : l10n.noMoreChatsFound,
        textAlign: TextAlign.center,
        style: theme.textTheme.bodyMedium?.copyWith(
          color: theme.colorScheme.onSurfaceVariant,
        ),
      ),
    );
  }
}

enum SearchSection {
  agentsAndBots,
  people,
  companies,
  publicRooms,
  publicChannels,
  chats,
}

/// Порядок разделов поиска главного экрана — тот же, что у чипов списка
/// чатов (задание Надежды 18.10: «порядок должен быть таким же… чтобы у нас
/// было единообразие»). [chatListSearchSections] строит разметку обходом
/// этого списка, так что порядок задан ровно здесь.
/// ledger:RL-chat-list-search-empty-and-order
List<SearchSection> searchSectionOrder() => const [
  SearchSection.agentsAndBots,
  SearchSection.people,
  SearchSection.companies,
  SearchSection.publicRooms,
  SearchSection.publicChannels,
  SearchSection.chats,
];

const companiesSectionKey = ValueKey('search_section_companies');
const publicRoomsSectionKey = ValueKey('search_section_public_rooms');
const publicChannelsSectionKey = ValueKey('search_section_public_channels');
const chatsSectionKey = ValueKey('search_section_chats');

/// Выдача поиска главного экрана над списком своих чатов. Пустой запрос —
/// ни одного раздела (видны только свои чаты); пустой раздел скрыт вместе с
/// заголовком. Кнопки «Пригласить людей» здесь нет: приглашение живёт в «+».
List<Widget> chatListSearchSections(
  BuildContext context, {
  required String query,
  required PeopleAndBots? people,
  required List<CompanyEntry> companies,
  required List<PublishedRoomsChunk>? publicRooms,
  required List<PublishedRoomsChunk>? publicChannels,
  required bool hasChats,
  required void Function(String userId) onUserTap,
}) {
  if (!shouldRunGlobalSearch(query)) return const [];
  final l10n = L10n.of(context);
  Widget users(List<Profile> profiles) =>
      SearchUsersHorizontalList(profiles: profiles, onItemTap: onUserTap);
  return [
    for (final section in searchSectionOrder())
      ...switch (section) {
        // Поиск людей видят ВСЕ участники (задача 13): Надежда ограничивает
        // приглашение, а не поиск (RL-search-people-vs-bots-sections).
        SearchSection.agentsAndBots => botsSearchSection(
          context,
          people,
          buildBody: users,
        ),
        SearchSection.people => peopleSearchSection(
          context,
          people,
          buildBody: users,
        ),
        // Компании приватны по умолчанию (опт-ин на публичность), поэтому у
        // массового пользователя раздел обычно скрыт целиком. См. spec
        // 2026-08-25-companies-private-by-default.
        SearchSection.companies => [
          if (companies.isNotEmpty) ...[
            SearchTitle(
              key: companiesSectionKey,
              title: l10n.companies,
              icon: const Icon(Icons.domain_outlined),
            ),
            _CompaniesHorizontalList(companies: companies),
          ],
        ],
        SearchSection.publicRooms => [
          if (publicRooms != null && publicRooms.isNotEmpty) ...[
            SearchTitle(
              key: publicRoomsSectionKey,
              title: l10n.publicRooms,
              icon: const Icon(Icons.explore_outlined),
            ),
            PublicRoomsHorizontalList(publicRooms: publicRooms),
          ],
        ],
        SearchSection.publicChannels => [
          if (publicChannels != null && publicChannels.isNotEmpty) ...[
            SearchTitle(
              key: publicChannelsSectionKey,
              title: l10n.publicChannels,
              icon: const Icon(Icons.campaign_outlined),
            ),
            PublicRoomsHorizontalList(publicRooms: publicChannels),
          ],
        ],
        // Сами строки чатов идут ниже отдельным sliver'ом — здесь только
        // заголовок над ними.
        SearchSection.chats => [
          if (hasChats)
            SearchTitle(
              key: chatsSectionKey,
              title: l10n.chats,
              icon: const Icon(Icons.forum_outlined),
            ),
        ],
      },
  ];
}

class PublicRoomsHorizontalList extends StatefulWidget {
  const PublicRoomsHorizontalList({super.key, required this.publicRooms});

  final List<PublishedRoomsChunk>? publicRooms;

  @override
  State<PublicRoomsHorizontalList> createState() =>
      _PublicRoomsHorizontalListState();
}

class _PublicRoomsHorizontalListState extends State<PublicRoomsHorizontalList> {
  // Собственный контроллер изолирует горизонтальный скролл от родительского
  // CustomScrollView — иначе вертикальный жест по списку чатов мог сдвигать
  // эту карусель.
  final ScrollController _scrollController = ScrollController();

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final publicRooms = widget.publicRooms;
    return AnimatedContainer(
      clipBehavior: Clip.hardEdge,
      decoration: const BoxDecoration(),
      height: publicRooms == null || publicRooms.isEmpty ? 0 : 106,
      duration: LizaThemes.animationDuration,
      curve: LizaThemes.animationCurve,
      child: publicRooms == null
          ? null
          : HorizontalMouseWheel(
              controller: _scrollController,
              child: PrimaryScrollController.none(
                child: ListView.builder(
                  primary: false,
                  controller: _scrollController,
                  scrollDirection: Axis.horizontal,
                  physics: const ClampingScrollPhysics(),
                  itemCount: publicRooms.length,
                  itemBuilder: (context, i) => SearchCarouselItem(
                    title:
                        publicRooms[i].name ??
                        publicRooms[i].canonicalAlias?.localpart ??
                        L10n.of(context).group,
                    avatar: publicRooms[i].avatarUrl,
                    onPressed: () => _joinAndOpenRoom(context, publicRooms[i]),
                    onLongPress: () {
                      HapticFeedback.heavyImpact();
                      showAdaptiveDialog(
                        context: context,
                        builder: (c) => PublicRoomDialog(
                          roomAlias:
                              publicRooms[i].canonicalAlias ??
                              publicRooms[i].roomId,
                          chunk: publicRooms[i],
                        ),
                      );
                    },
                  ),
                ),
              ),
            ),
    );
  }
}

void _openDirectChat(BuildContext context, Client client, String userId) {
  // Чат/приглашение — только с первым сообщением: существующий DM открываем
  // сразу, иначе ведём в черновик (комната родится при отправке).
  openDirectChatOrDraft(GoRouter.of(context), client, userId);
}

void _joinAndOpenRoom(BuildContext context, PublishedRoomsChunk chunk) async {
  final client = Matrix.of(context).client;
  final existingRoom = client.getRoomById(chunk.roomId);
  if (existingRoom != null && existingRoom.membership != Membership.leave) {
    if (existingRoom.isSpace) {
      GoRouter.of(context).go('/rooms?spaceId=${chunk.roomId}');
    } else {
      GoRouter.of(context).go('/rooms/${chunk.roomId}');
    }
    return;
  }
  final knock = chunk.joinRule == 'knock';
  final result = await showFutureLoadingDialog<String>(
    context: context,
    future: () async {
      final roomId = knock
          ? await client.knockRoom(chunk.roomId)
          : await client.joinRoom(chunk.canonicalAlias ?? chunk.roomId);
      if (!knock && client.getRoomById(roomId) == null) {
        await client.waitForRoomInSync(roomId);
      }
      return roomId;
    },
  );
  if (result.error != null) return;
  final roomId = result.result;
  if (roomId == null) return;
  if (!context.mounted) return;
  if (chunk.roomType == 'm.space' ||
      client.getRoomById(roomId)?.isSpace == true) {
    GoRouter.of(context).go('/rooms?spaceId=$roomId');
  } else {
    GoRouter.of(context).go('/rooms/$roomId');
  }
}

class _CompaniesHorizontalList extends StatefulWidget {
  const _CompaniesHorizontalList({required this.companies});

  final List<CompanyEntry> companies;

  @override
  State<_CompaniesHorizontalList> createState() =>
      _CompaniesHorizontalListState();
}

class _CompaniesHorizontalListState extends State<_CompaniesHorizontalList> {
  final ScrollController _scrollController = ScrollController();

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final companies = widget.companies;
    return AnimatedContainer(
      clipBehavior: Clip.hardEdge,
      decoration: const BoxDecoration(),
      height: companies.isEmpty ? 0 : 106,
      duration: LizaThemes.animationDuration,
      curve: LizaThemes.animationCurve,
      child: HorizontalMouseWheel(
        controller: _scrollController,
        child: PrimaryScrollController.none(
          child: ListView.builder(
            primary: false,
            controller: _scrollController,
            scrollDirection: Axis.horizontal,
            physics: const ClampingScrollPhysics(),
            itemCount: companies.length,
            itemBuilder: (context, i) {
              final company = companies[i];
              final displayName = company.name ?? company.roomId;
              return SearchCarouselItem(
                title: displayName,
                avatar: company.avatarUrl != null
                    ? Uri.tryParse(company.avatarUrl!)
                    : null,
                onPressed: () => showAdaptiveDialog(
                  context: context,
                  builder: (_) => PublicRoomDialog(
                    chunk: PublishedRoomsChunk(
                      roomId: company.roomId,
                      numJoinedMembers: company.numJoinedMembers,
                      worldReadable: false,
                      guestCanJoin: false,
                      name: company.name,
                      topic: company.topic,
                      avatarUrl: company.avatarUrl != null
                          ? Uri.tryParse(company.avatarUrl!)
                          : null,
                      roomType: 'm.space',
                    ),
                    via: company.via,
                    isCompany: true,
                  ),
                ),
              );
            },
          ),
        ),
      ),
    );
  }
}

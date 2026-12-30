import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';
import 'package:matrix/matrix.dart';

import '../../l10n/l10n.dart';
import '../../utils/app_foreground_clock.dart';
import '../../utils/channel_stories.dart';
import '../../utils/invite_target.dart';
import '../../utils/journey.dart';
import '../../utils/journey_stories.dart';
import '../../utils/miniapp_room.dart';
import '../../utils/stories/active_stories_provider.dart';
import '../../utils/stories/deleted_stories_store.dart';
import '../../utils/stories/frequent_contacts.dart';
import '../../utils/stories/online_tracker.dart';
import '../../utils/stories/stories_bar_order.dart';
import '../../utils/stories/stories_extension.dart';
import '../../utils/stories/stories_seen_store.dart';
import '../../utils/stories/story_media_picker.dart';
import '../../widgets/avatar.dart';
import '../../widgets/horizontal_mouse_wheel.dart';
import '../../widgets/matrix.dart';
import '../../widgets/mxc_image.dart';
import '../../widgets/online_dot.dart';
import '../../widgets/story_avatar_ring.dart';
import 'story_viewer.dart';

/// Горизонтальная лента сторисов (первый элемент: "Мой сторис [+]").
/// Заменяет presence-ленту StatusMessageList в chat_list_body.
class StoriesBar extends StatefulWidget {
  const StoriesBar({
    super.key,
    this.allowedUserIds,
    this.allowedAgentIds,
    this.allowedChannelIds,
  });

  /// Ограничение ленты аватарок людьми выбранной компании (№17–18).
  /// `null` — общий хаб «Чаты» (без фильтра по компании).
  final Set<String>? allowedUserIds;

  /// Подключённые к выбранной компании ИИ-агенты (видны в полосе компании).
  final Set<String>? allowedAgentIds;

  /// Комнаты/каналы, входящие в иерархию выбранной компании.
  final Set<String>? allowedChannelIds;

  /// Размер аватарки в ленте. Было 76; уменьшено на 15% по просьбе владельца
  /// (02.11.2026), высота ленты — те же -15% (96 → 82).
  static const double avatarSize = 65;

  /// Высота виджета: аватарка 65px + ListView padding vertical:8 = 81px.
  static const double height = 82;

  @override
  State<StoriesBar> createState() => _StoriesBarState();
}

class _StoriesBarState extends State<StoriesBar>
    with AutomaticKeepAliveClientMixin {
  /// Лента живёт в ленивом SliverList списка чатов: без keep-alive при
  /// прокрутке чатов вниз и обратно State пересоздавался — горизонтальная
  /// позиция аватаров сбрасывалась в начало (виделось как «автоскролл»).
  @override
  bool get wantKeepAlive => true;

  /// Кеш активных сторисов: roomId -> список Event.
  /// Заполняется асинхронно, build читает синхронно.
  final Map<String, List<Event>> _activeByRoom = {};

  /// Активность личных чатов для блока «частые собеседники». Считается в
  /// [FrequentContactsCache] (TTL, без сети), build только ранжирует.
  List<DmActivity> _dmActivity = const [];
  static const _contactsWait = Duration(seconds: 2);
  Future<List<DmActivity>>? _lateContacts;

  /// Все годные личные чаты (без окна и порога сообщений): из них берётся
  /// категория «онлайн» — человек онлайн виден, даже если давно не переписывались.
  List<DmActivity> _dmCandidates = const [];

  /// Ленивый singleton для текущего State-цикла.
  /// Инициализируется при первом вызове build, не пересоздаётся при перестройках.
  StoriesSeenStore? _seenStore;
  StoriesSeenStore _seenStoreOf(BuildContext context) =>
      _seenStore ??= StoriesSeenStore(
        Matrix.of(context).store,
        scope: Matrix.of(context).client.userID,
      );

  /// Контроллер ленты нужен [HorizontalMouseWheel]: без него вертикальное
  /// колесо мыши (Windows/Linux) над аватарками уходит родительскому списку
  /// чатов и лента «залипает» (остальные горизонтальные ряды списка чатов
  /// обёрнуты с LABA-2240, этот был пропущен).
  final ScrollController _scrollController = ScrollController();

  /// Подписка на Matrix-синхронизацию: лента обновляется сама при новых
  /// сторисах/протухании, без захода в чат и обратно.
  StreamSubscription<SyncUpdate>? _syncSub;
  StreamSubscription<CachedPresence>? _presenceSub;
  Timer? _reloadDebounce;

  /// «В сети» и порядок онлайн-блока; живёт дольше State (см. [OnlineTracker]).
  OnlineTracker? _tracker;
  Timer? _releaseTimer;

  /// Кому уже прочитано значение «в сети» из кэша и по кому пришло живое.
  final Set<String> _seededPresence = {};
  final Set<String> _livePresence = {};
  bool _verifying = false;
  Timer? _verifyTimer;

  /// Загрузка ленты — не больше одной за раз: пришедшее во время неё
  /// отмечается и дочитывается следом.
  Future<void>? _loading;
  bool _dirty = false;
  bool _fullRequested = true;
  int _lastFullMs = 0;
  final Set<String> _touchedRooms = {};
  final Set<String> _failedRooms = {};

  /// Чтения, ещё не вернувшиеся после таймаута: второе поверх не запускается.
  final Set<String> _readingRooms = {};

  /// Упавшую комнату повторяем с растущей паузой, чтобы она не тормозила
  /// каждый проход; новое событие в ней паузу отменяет.
  final Map<String, ({int fails, int retryAtMs})> _roomRetry = {};

  /// Раз в этот срок перечитываются все комнаты, а не только из sync.
  static const Duration _fullReloadEvery = Duration(seconds: 60);
  static const Duration _roomTimeout = Duration(seconds: 15);

  /// Сколько опоздавшему чтению даётся сверх [_roomTimeout], прежде чем это отказ.
  static const Duration _lateGrace = Duration(seconds: 45);
  static const Duration _retryStep = Duration(seconds: 10);

  /// Дольше без подтверждения «онлайн» считается подозрительным.
  static const Duration _onlineConfirmFor = Duration(minutes: 5);
  static const int _verifyAtOnce = 8;
  static const int _roomsAtOnce = 4;
  static const Duration _probeDelay = Duration(seconds: 60);
  static const int _rolesAtOnce = 200;
  static const Duration _burstWindow = Duration(seconds: 60);
  static const int _burstReorders = 5;

  // Для датчика `stories_feed_open`.
  final int _startedMs = Journey.clock();
  int? _firstLoadMs;
  int? _pendingSyncMs;
  int _maxRefreshGapMs = 0;
  int _joinFailed = 0;
  Timer? _probeTimer;
  List<StoriesFeedTile> _shownTiles = const [];
  StoriesFeedTile? _shownMyRoom;

  /// Порядок авторов и онлайн-контактов на прошлом кадре и когда он менялся.
  /// Блок «недавние диалоги» не считается: он и должен двигаться от сообщений.
  List<String> _stableOrder = const [];
  final List<int> _reorderTimes = [];
  int _reorders = 0;
  bool _burstReported = false;

  /// Роли (ai → шестиугольник) грузятся асинхронно: без подписки тайл бота
  /// оставался круглым до следующей перезагрузки ленты.
  ValueNotifier<int>? _rolesVersion;

  /// Кому уже запрошена роль за жизнь ленты: префетч при старте берёт только
  /// DM-партнёров, а автор-бот сторис может им не быть. Запрос — один раз на
  /// id, иначе сбой сервера ролей повторялся бы на каждом sync.
  final Set<String> _rolesRequested = {};

  void _onRolesChanged() {
    if (mounted) setState(() {});
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final client = Matrix.of(context).client;
      _tracker = OnlineTracker.of(client);
      // Подписки — до первого await: сбой или зависание приглашения не должны
      // оставить ленту без обновлений (LABA-3003).
      _syncSub = client.onSync.stream.listen(_onSync);
      _presenceSub = client.onPresenceChanged.stream.listen(_onPresence);
      _verifyTimer = Timer.periodic(
        const Duration(minutes: 2),
        (_) => unawaited(_verifyOnline(client)),
      );
      _rolesVersion = Matrix.of(context).userRoleService.rolesVersion
        ..addListener(_onRolesChanged);
      JourneyStories.avatarState = MxcImage.avatarState;
      unawaited(_joinInvites(client));
      unawaited(_loadActiveStories());
      // Замер не ждёт конца первой загрузки: не загрузившаяся лента — тоже
      // результат.
      _scheduleProbe();
    });
  }

  Future<void> _joinInvites(Client client) async {
    try {
      _joinFailed = await client.autoJoinStoryInvites();
    } catch (e, s) {
      _joinFailed = 1;
      Logs().w('[StoriesBar] приглашения в сторис не приняты', e, s);
    }
    if (mounted) _scheduleReload();
  }

  void _onSync(SyncUpdate update) {
    _touchedRooms
      ..addAll(update.rooms?.join?.keys ?? const [])
      ..addAll(update.rooms?.leave?.keys ?? const []);
    _pendingSyncMs ??= Journey.clock();
    _scheduleReload();
  }

  /// Значение «в сети» из кэша SDK (память, после перезапуска — БД), без сети.
  Future<void> _seedPresence(Client client, Iterable<String> userIds) async {
    final fresh = userIds.where(_seededPresence.add).toList();
    if (fresh.isEmpty) return;
    var changed = false;
    await Future.wait([
      for (final userId in fresh)
        () async {
          try {
            final cached = await client.fetchCurrentPresence(
              userId,
              fetchOnlyFromCached: true,
            );
            if (!mounted || _livePresence.contains(userId)) return;
            if (_tracker!.apply(
              userId,
              online: cached.presence == PresenceType.online,
              since:
                  cached.lastActiveTimestamp ??
                  DateTime.fromMillisecondsSinceEpoch(0),
              confirmedAt:
                  cached.lastActiveTimestamp ??
                  DateTime.fromMillisecondsSinceEpoch(0),
            )) {
              changed = true;
            }
          } catch (e, s) {
            _seededPresence.remove(userId);
            Logs().w('[StoriesBar] статус «в сети» не прочитан', e, s);
          }
        }(),
    ]);
    if (changed && mounted) {
      setState(() {});
      _scheduleRelease();
    }
    unawaited(_verifyOnline(client));
  }

  /// Точка из кэша или давнего события может быть залипшей: переспросить сервер
  /// про тех, кого давно не подтверждали, — не больше [_verifyAtOnce] за проход.
  Future<void> _verifyOnline(Client client) async {
    if (_verifying || !mounted) return;
    _verifying = true;
    try {
      final stale = _tracker?.staleOnline(_onlineConfirmFor) ?? const [];
      var changed = false;
      for (var i = 0; i < stale.length && i < _verifyAtOnce; i += 4) {
        await Future.wait([
          for (final id in stale.skip(i).take(4))
            () async {
              try {
                final p = await client.getPresence(id);
                if (!mounted) return;
                if (_tracker!.apply(
                  id,
                  online: p.presence == PresenceType.online,
                )) {
                  changed = true;
                }
              } catch (e) {
                Logs().w('[StoriesBar] «в сети» не подтверждён', e);
              }
            }(),
        ]);
      }
      if (changed && mounted) {
        setState(() {});
        _scheduleRelease();
      }
    } finally {
      _verifying = false;
    }
  }

  void _onPresence(CachedPresence p) {
    if (!mounted) return;
    _livePresence.add(p.userid);
    if (_tracker!.apply(p.userid, online: p.presence == PresenceType.online)) {
      setState(() {});
      _scheduleRelease();
    }
  }

  /// Перерисовать, когда вышедший из сети перестанет держать место.
  void _scheduleRelease() {
    _releaseTimer?.cancel();
    final rest = _tracker?.nextRelease();
    if (rest == null) return;
    _releaseTimer = Timer(rest + const Duration(milliseconds: 1), () {
      if (!mounted) return;
      setState(() {});
      _scheduleRelease();
    });
  }

  /// Не переносит уже назначенную загрузку: при sync каждую секунду сброс
  /// таймера откладывал бы обновление бесконечно.
  void _scheduleReload() {
    _reloadDebounce ??= Timer(const Duration(seconds: 3), () {
      _reloadDebounce = null;
      if (mounted) _loadActiveStories(full: false);
    });
  }

  @override
  void dispose() {
    _syncSub?.cancel();
    _presenceSub?.cancel();
    _verifyTimer?.cancel();
    _reloadDebounce?.cancel();
    _releaseTimer?.cancel();
    _probeTimer?.cancel();
    _rolesVersion?.removeListener(_onRolesChanged);
    _scrollController.dispose();
    super.dispose();
  }

  /// Загружает активные сторисы и кеширует. [full] — перечитать все комнаты.
  Future<void> _loadActiveStories({bool full = true}) {
    if (full) _fullRequested = true;
    _dirty = true;
    return _loading ??= _drainLoads().whenComplete(() {
      _loading = null;
      if (_dirty && mounted) unawaited(_loadActiveStories(full: false));
    });
  }

  Future<void> _drainLoads() async {
    while (_dirty && mounted) {
      _dirty = false;
      try {
        await _loadOnce();
      } catch (e, s) {
        Logs().w('[StoriesBar] лента не обновлена', e, s);
        return;
      }
    }
  }

  /// Активные сторис комнаты или null, если прочитать не удалось. `complete`
  /// false — история не догрузилась и список может быть неполным.
  Future<({List<Event> events, bool complete})?> _readRoom(
    Client client,
    Room room,
    DeletedStoriesStore deleted,
  ) async {
    var complete = true;
    final read = client.activeStoriesWithTimeline(
      room,
      deleted: deleted,
      onIncomplete: () => complete = false,
    );
    final mark = AppForegroundClock.mark();
    try {
      final loaded = await read.timeout(_roomTimeout);
      if (loaded == null) return null;
      loaded.$1.cancelSubscriptions();
      return (events: loaded.$2, complete: complete);
    } catch (e, s) {
      if (e is TimeoutException) {
        _readingRooms.add(room.id);
        // Таймаут — ещё не отказ: опоздавшее чтение перечитывает комнату. Отказ
        // пишем, только если оно упало или не пришло за [_lateGrace] на экране.
        var settled = false;
        final grace = Timer(_lateGrace, () {
          if (!settled && !mark.bgDuring) {
            JourneyStories.roomFail('load', room.id, e);
          }
        });
        unawaited(
          read
              .then(
                (late) {
                  settled = true;
                  grace.cancel();
                  // Опоздавший таймлайн отписать и перечитать комнату.
                  late?.$1.cancelSubscriptions();
                  if (late == null || !mounted) return;
                  _touchedRooms.add(room.id);
                  _scheduleReload();
                },
                onError: (Object lateError) {
                  settled = true;
                  grace.cancel();
                  JourneyStories.roomFail('load', room.id, lateError);
                },
              )
              .whenComplete(() => _readingRooms.remove(room.id)),
        );
      } else {
        JourneyStories.roomFail('load', room.id, e);
      }
      Logs().w('[StoriesBar] сторис комнаты не прочитаны', e, s);
      return null;
    }
  }

  /// Показать комнату сразу, не дожидаясь остальных: одна зависшая не должна
  /// держать пустой всю ленту.
  void _publishRoom(
    Client client,
    Room room,
    List<Event>? events,
    DeletedStoriesStore deleted,
  ) {
    if (events == null || !mounted) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    final deletedIds = deleted.ids;
    final active = [
      for (final e in events)
        if (isActiveStoryEvent(e, nowMs: now, deletedIds: deletedIds)) e,
    ];
    if (listEquals(
      [for (final e in active) e.eventId],
      [for (final e in _activeByRoom[room.id] ?? const <Event>[]) e.eventId],
    )) {
      return;
    }
    ActiveStoriesProvider.instance.setRoomActive(
      room.id,
      client.storyOwnerOf(room),
      active,
    );
    setState(() => _activeByRoom[room.id] = active);
  }

  Future<void> _loadOnce() async {
    if (!mounted) return;
    final client = Matrix.of(context).client;
    _seenStore?.invalidateCache();
    final deleted = DeletedStoriesStore(
      Matrix.of(context).store,
      scope: client.userID,
    );
    final full =
        _fullRequested ||
        Journey.clock() - _lastFullMs >= _fullReloadEvery.inMilliseconds;
    _fullRequested = false;
    final touched = {..._touchedRooms};
    _touchedRooms.clear();
    final syncMark = _pendingSyncMs;
    _pendingSyncMs = null;

    final rooms = client.storiesRooms;
    _failedRooms.retainAll({for (final room in rooms) room.id});
    _roomRetry.removeWhere((id, _) => !_failedRooms.contains(id));
    final read = <String, List<Event>>{};
    final started = Journey.clock();
    final wanted = [
      for (final room in rooms)
        if (!_readingRooms.contains(room.id) &&
            (touched.contains(room.id) ||
                started >= (_roomRetry[room.id]?.retryAtMs ?? 0)) &&
            (full ||
                !_activeByRoom.containsKey(room.id) ||
                touched.contains(room.id) ||
                _failedRooms.contains(room.id)))
          room,
    ];
    void fail(String roomId) {
      _failedRooms.add(roomId);
      final fails = (_roomRetry[roomId]?.fails ?? 0) + 1;
      var pause = _retryStep * (fails > 6 ? 6 : fails);
      if (pause > _fullReloadEvery) pause = _fullReloadEvery;
      _roomRetry[roomId] = (
        fails: fails,
        retryAtMs: Journey.clock() + pause.inMilliseconds,
      );
    }

    for (var i = 0; i < wanted.length; i += _roomsAtOnce) {
      await Future.wait([
        for (final room in wanted.skip(i).take(_roomsAtOnce))
          () async {
            final loaded = await _readRoom(client, room, deleted);
            if (loaded == null) {
              fail(room.id);
            } else if (loaded.complete) {
              _failedRooms.remove(room.id);
              read[room.id] = loaded.events;
            } else {
              // Неполное чтение не убирает показанное, а только добавляет.
              fail(room.id);
              final ids = {for (final e in loaded.events) e.eventId};
              read[room.id] = [
                ...loaded.events,
                for (final e in _activeByRoom[room.id] ?? const <Event>[])
                  if (!ids.contains(e.eventId)) e,
              ]..sort((a, b) => a.originServerTs.compareTo(b.originServerTs));
            }
            _publishRoom(client, room, read[room.id], deleted);
          }(),
      ]);
      if (!mounted) return;
    }
    if (full) _lastFullMs = Journey.clock();

    // Не перечитанные и упавшие комнаты держат прежний список, но без
    // истёкших и удалённых.
    final now = DateTime.now().millisecondsSinceEpoch;
    final deletedIds = deleted.ids;
    final result = <String, List<Event>>{};
    for (final room in rooms) {
      final events = read[room.id] ?? _activeByRoom[room.id];
      if (events == null) continue;
      result[room.id] = [
        for (final e in events)
          if (isActiveStoryEvent(e, nowMs: now, deletedIds: deletedIds)) e,
      ];
      ActiveStoriesProvider.instance.setRoomActive(
        room.id,
        client.storyOwnerOf(room),
        result[room.id]!,
      );
    }
    var activity = _dmActivity;
    try {
      final counting = FrequentContactsCache.instance.refreshIfStale(client);
      activity = await counting.timeout(
        _contactsWait,
        onTimeout: () {
          unawaited(_applyContactsLate(client, counting));
          return _dmActivity;
        },
      );
    } catch (e, s) {
      Logs().w('[StoriesBar] частые собеседники не посчитаны', e, s);
    }
    if (!mounted) return;
    setState(() {
      _activeByRoom
        ..clear()
        ..addAll(result);
      _dmActivity = activity;
      _dmCandidates = _collectDmCandidates(client);
    });
    _firstLoadMs ??= Journey.clock() - _startedMs;
    if (syncMark != null) {
      final gap = Journey.clock() - syncMark;
      if (gap > _maxRefreshGapMs) _maxRefreshGapMs = gap;
    }
    final people = [
      for (final room in rooms) ?client.storyOwnerOf(room),
      for (final d in _dmCandidates) d.userId,
    ];
    unawaited(_seedPresence(client, people));
    _requestRoles(people);
    _scheduleProbe();
  }

  /// Подсчёт собеседников не держит ленту и повтор упавших комнат: не успел —
  /// их порядок применится, когда посчитается.
  Future<void> _applyContactsLate(
    Client client,
    Future<List<DmActivity>> counting,
  ) async {
    if (identical(_lateContacts, counting)) return;
    _lateContacts = counting;
    try {
      final activity = await counting;
      if (!mounted || Matrix.of(context).client != client) return;
      setState(() => _dmActivity = activity);
    } catch (e, s) {
      Logs().w('[StoriesBar] частые собеседники не посчитаны', e, s);
    }
  }

  /// Замер `stories_feed_open` — через минуту после показа ленты, не чаще
  /// раза в 6 часов на аккаунт и только пока ленту видно.
  void _scheduleProbe() {
    if (_probeTimer != null) return;
    final matrix = Matrix.of(context);
    if (!JourneyStories.due(matrix.store, matrix.client.userID)) return;
    final mark = AppForegroundClock.mark();
    _probeTimer = Timer(_probeDelay, () {
      _probeTimer = null;
      if (!mounted) return;
      if (mark.bgDuring || !_feedVisible) {
        _scheduleProbe();
        return;
      }
      unawaited(
        JourneyStories.measure(
          matrix.client,
          matrix.store,
          _snapshot,
        ).catchError((Object e, StackTrace s) {
          Logs().w('[StoriesBar] замер ленты не удался', e, s);
        }),
      );
    });
  }

  bool get _feedVisible =>
      !AppForegroundClock.inBackground &&
      TickerMode.valuesOf(context).enabled &&
      (ModalRoute.of(context)?.isCurrent ?? true);

  StoriesFeedSnapshot? _snapshot() => !mounted || !_feedVisible
      ? null
      : StoriesFeedSnapshot(
          tiles: _shownTiles,
          myRoom: _shownMyRoom,
          firstLoadMs: _firstLoadMs ?? 0,
          maxRefreshGapMs: _maxRefreshGapMs,
          roomsFailed: _failedRooms.length,
          joinFailed: _joinFailed,
          reorders: _reorders,
          loaded: _firstLoadMs != null,
        );

  void _requestRoles(Iterable<String> userIds) {
    final fresh = userIds.where(_rolesRequested.add).toList();
    final service = Matrix.of(context).userRoleService;
    // Сервис берёт не больше [_rolesAtOnce] за вызов и остальных молча бросает.
    for (var i = 0; i < fresh.length; i += _rolesAtOnce) {
      final chunk = fresh.skip(i).take(_rolesAtOnce).toList();
      unawaited(
        service.refreshIfStale(chunk).catchError((Object e) {
          // Повторить со следующей загрузкой ленты, а не никогда.
          _rolesRequested.removeAll(chunk);
          Logs().w('[StoriesBar] роли авторов не загружены', e);
        }),
      );
    }
  }

  void _countReorders(List<String> order) {
    final previous = _stableOrder;
    _stableOrder = order;
    final kept = order.toSet().intersection(previous.toSet());
    if (listEquals(
      previous.where(kept.contains).toList(),
      order.where(kept.contains).toList(),
    )) {
      return;
    }
    _reorders++;
    final now = Journey.clock();
    _reorderTimes
      ..add(now)
      ..removeWhere((t) => now - t > _burstWindow.inMilliseconds);
    if (!_burstReported && _reorderTimes.length >= _burstReorders) {
      _burstReported = true;
      JourneyStories.ux('reorder_burst', _reorderTimes.length);
    }
  }

  /// Личные чаты-кандидаты без сети: время — по последнему событию комнаты.
  List<DmActivity> _collectDmCandidates(Client client) => [
    for (final room in client.rooms)
      if (isFrequentContactCandidateRoom(room))
        DmActivity(
          userId: room.directChatMatrixID!,
          roomId: room.id,
          messageCount: 0,
          lastMessageTs: _liveLastTs(room),
        ),
  ];

  /// Время последнего сообщения комнаты из живого состояния SDK (обновляется
  /// каждым sync), а не из 10-минутного кэша активности.
  int _liveLastTs(Room room) =>
      room.lastEvent?.originServerTs.millisecondsSinceEpoch ?? 0;

  /// [DmActivity] с временем не старше живого последнего события комнаты.
  DmActivity _fresh(Client client, DmActivity d) {
    final room = client.getRoomById(d.roomId);
    final live = room == null ? 0 : _liveLastTs(room);
    if (live <= d.lastMessageTs) return d;
    return DmActivity(
      userId: d.userId,
      roomId: d.roomId,
      messageCount: d.messageCount,
      lastMessageTs: live,
    );
  }

  bool _isBot(MatrixState matrix, String userId) =>
      matrix.isBotOrAiUser(userId) ||
      botFatherLocalparts.contains(userId.localpart);

  Future<void> _addStory() async {
    final composer = await pickStoryMediaComposer(context);
    if (composer == null || !mounted) return;
    await Navigator.of(
      context,
    ).push(MaterialPageRoute(builder: (_) => composer));
    if (mounted) await _loadActiveStories();
  }

  void _openViewer(String roomId) {
    final client = Matrix.of(context).client;
    final queue = ActiveStoriesProvider.instance.orderedRoomsWithActive(client);
    var start = queue.indexWhere((r) => r.id == roomId);
    final roomIds = start >= 0
        ? queue.map((r) => r.id).toList()
        : [roomId]; // кеш не прогрет - деградация до одного автора
    if (start < 0) start = 0;
    Navigator.of(context)
        .push(
          MaterialPageRoute(
            builder: (_) => StoryViewer(roomIds: roomIds, initialIndex: start),
          ),
        )
        .then((_) {
          // Перезагрузить после просмотра (кольцо seen/unseen обновится).
          if (mounted) _loadActiveStories();
        });
  }

  /// Запомнить, что именно сейчас нарисовано, — для датчика ленты.
  void _rememberShown(
    Client client,
    MatrixState matrix,
    Room? myRoom,
    List<Room> authorRooms,
    List<DmActivity> contacts,
  ) {
    List<String> ids(Room room) => [
      for (final e in _activeByRoom[room.id] ?? const <Event>[]) e.eventId,
    ];
    _shownMyRoom = myRoom == null
        ? null
        : StoriesFeedTile(roomId: myRoom.id, shownIds: ids(myRoom));
    _shownTiles = [
      for (final room in authorRooms)
        () {
          final channelId = room.channelIdOfStoriesRoom;
          final owner = client.storyOwnerOf(room);
          final person =
              channelId == null && owner != null && !_isBot(matrix, owner)
              ? owner
              : null;
          return StoriesFeedTile(
            roomId: room.id,
            userId: person,
            avatar: channelId == null
                ? client.storyOwnerAvatar(room, owner)
                : client.getRoomById(channelId)?.avatar,
            dot: person == null ? null : _tracker?.isOnline(person) ?? false,
            shownIds: ids(room),
          );
        }(),
      for (final c in contacts)
        () {
          final room = client.getRoomById(c.roomId);
          return StoriesFeedTile(
            userId: c.userId,
            avatar: room == null
                ? null
                : client.storyOwnerAvatar(room, c.userId),
            dot: _tracker?.isOnline(c.userId) ?? false,
          );
        }(),
    ];
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final matrix = Matrix.of(context);
    final client = matrix.client;
    final seenStore = _seenStoreOf(context);
    final myRoom = client.myStoriesRoom;

    // Есть ли у меня активные сторисы (баг №3: кольцо и тап).
    final myActiveEvents = myRoom != null
        ? (_activeByRoom[myRoom.id] ?? const [])
        : const <Event>[];
    final hasMyActiveStories = myActiveEvents.isNotEmpty;

    // Кольцо моего тайла через единый предикат (Task 2/3, позиционная семантика).
    final myRing = myRoom == null
        ? StoryRingState.none
        : client.ringStateFromActive(myRoom, myActiveEvents, seenStore);

    final allowedUsers = widget.allowedUserIds;
    final allowedAgents = widget.allowedAgentIds;
    final allowedChannels = widget.allowedChannelIds;
    final inCompanyScope = allowedUsers != null || allowedAgents != null;

    bool allowedAuthor(Room room) {
      if (!inCompanyScope) return true;
      final channelId = room.channelIdOfStoriesRoom;
      if (channelId != null) {
        return allowedChannels?.contains(channelId) ?? false;
      }
      final owner = client.storyOwnerOf(room);
      if (owner == null) return false;
      return (allowedUsers?.contains(owner) ?? false) ||
          (allowedAgents?.contains(owner) ?? false);
    }

    bool allowedContact(DmActivity d) {
      if (allowedAgents != null && allowedAgents.contains(d.userId)) {
        return true;
      }
      if (!sameUserDirectory(client.userID, d.userId)) return false;
      if (!inCompanyScope) return true;
      final isBot = _isBot(matrix, d.userId);
      if (isBot) return false;
      return allowedUsers?.contains(d.userId) ?? false;
    }

    // Комнаты с непустым кешем активных сторисов (кроме своей комнаты).
    // Категория 1: авторы сторис, свежая публикация — левее (боты наравне).
    final otherRooms = sortByLatestStory<Room>(
      client.storiesRooms
          .where((r) => r.id != myRoom?.id)
          .where((r) => (_activeByRoom[r.id]?.isNotEmpty) == true)
          .where(allowedAuthor),
      latestTs: (r) => latestStoryTs(_activeByRoom[r.id] ?? const []),
      tiebreak: (r) => r.id,
    );

    // Категория 2 — онлайн, 3 — остальные люди (и подключённые ИИ компании)
    // по последнему сообщению в личке. Без дублей с вышестоящими.
    final shown = <String>{
      ?client.userID,
      // Главный чат Лизы закреплён в списке чатов, в ленте не дублируем.
      MatrixState.lizaMxid,
      for (final room in otherRooms) ?client.storyOwnerOf(room),
    };
    final scopedCandidates = _dmCandidates.where(allowedContact).toList();
    final online = rankOnlineContacts(
      scopedCandidates,
      onlineSince: _tracker?.ordering() ?? const {},
      excludedUserIds: shown,
      isBot: (id) => _isBot(matrix, id),
    );
    final recentCutoff = DateTime.now()
        .subtract(frequentContactsWindow)
        .millisecondsSinceEpoch;
    final recentPeople = rankRecentDialogs(
      [
        ..._dmActivity.map((d) => _fresh(client, d)),
        // Новый диалог/сообщение, которых ещё нет в 10-минутном кэше.
        ...scopedCandidates.where((d) => d.lastMessageTs >= recentCutoff),
      ].where(
        (d) =>
            allowedContact(d) &&
            !_isBot(matrix, d.userId) &&
            !(allowedAgents?.contains(d.userId) ?? false),
      ),
      excludedUserIds: {...shown, for (final c in online) c.userId},
    );
    // В контексте компании добавляем подключённых ИИ-агентов (голосовое 13:15).
    final companyAgents = inCompanyScope && allowedAgents != null
        ? [
            for (final d in scopedCandidates)
              if (allowedAgents.contains(d.userId) && !shown.contains(d.userId))
                d,
          ]
        : const <DmActivity>[];
    bool isOnline(String userId) => _tracker?.isOnline(userId) ?? false;
    final frequent = [...online, ...recentPeople, ...companyAgents];
    _rememberShown(client, matrix, myRoom, otherRooms, frequent);
    _countReorders([
      for (final room in otherRooms) room.id,
      for (final c in online) c.userId,
    ]);

    return SizedBox(
      height: StoriesBar.height,
      child: HorizontalMouseWheel(
        controller: _scrollController,
        child: ListView(
          controller: _scrollController,
          scrollDirection: Axis.horizontal,
          physics: const ClampingScrollPhysics(),
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
          children: [
            _StoryTile(
              key: const ValueKey('myStory'),
              // Создание сторис доступно на ВСЕХ платформах, включая desktop и
              // web (прежний запрет "только смотреть" снят). Редактор режет
              // кадр под 9:16 на широком окне - см. storyFrameRect(maxAspect).
              showAdd: true,
              // Аватарка из синхронизированного стейта, без сетевого профиля:
              // не мерцает на авто-reload ленты и не обнуляется при сбое сети.
              // Кольцо рисует сам Avatar (storyRing) - та же модель, что везде,
              // концентрично и без рассинхрона размеров (бокс всегда avatarSize).
              avatar: Avatar(
                mxContent: client.myAvatarFromState(),
                letterWhileLoading: true,
                name: client.userID?.localpart ?? client.userID,
                size: StoriesBar.avatarSize,
                isHexagonal:
                    client.userID != null && matrix.isAiUser(client.userID!),
                storyRing: myRing == StoryRingState.none ? null : myRing,
              ),
              // Баг №3: тап по аватарке-кольцу открывает просмотр если есть
              // сторисы, иначе добавление (на всех платформах).
              onTap: hasMyActiveStories && myRoom != null
                  ? () => _openViewer(myRoom.id)
                  : _addStory,
              // Кнопка-плюс ВСЕГДА открывает добавление.
              onAddPressed: _addStory,
            ),
            for (final room in otherRooms)
              Builder(
                key: ValueKey('storyAuthor:${room.id}'),
                builder: (context) {
                  final events = _activeByRoom[room.id] ?? const <Event>[];
                  // Баг №1: показываем аватарку/имя автора, а не имя комнаты
                  // "Stories". Источник — синхронизированный стейт (m.room.member
                  // автора → room.avatar), БЕЗ сетевого getProfileFromUserId,
                  // который падал M_INVALID_PARAM/таймаутом и обнулял аватарку
                  // в букву → «пропали все аватарки кроме моей».
                  //
                  // Истории канала (маркер com.liza.channel.stories_of в
                  // creation_content) — исключение: тайл должен показывать
                  // аватар/имя КАНАЛА, а не создателя служебной stories-комнаты
                  // (создатель — бот/сервисный аккаунт, не сам канал).
                  final channelId = room.channelIdOfStoriesRoom;
                  final channelRoom = channelId == null
                      ? null
                      : client.getRoomById(channelId);
                  final owner = client.storyOwnerOf(room);
                  final ring = client.ringStateFromActive(
                    room,
                    events,
                    seenStore,
                  );
                  return _StoryTile(
                    showAdd: false,
                    avatar: Avatar(
                      mxContent: channelRoom != null
                          ? channelRoom.avatar
                          : client.storyOwnerAvatar(room, owner),
                      name: channelRoom != null
                          ? channelRoom.getLocalizedDisplayname()
                          : client.storyOwnerName(room, owner),
                      size: StoriesBar.avatarSize,
                      letterWhileLoading: true,
                      // Бот — сотой, как везде (Роман 13.11); канал — круг.
                      isHexagonal:
                          channelRoom == null &&
                          owner != null &&
                          matrix.isAiUser(owner),
                      storyRing: ring == StoryRingState.none ? null : ring,
                    ),
                    onTap: () => _openViewer(room.id),
                    // Автор активной сторис тоже может быть онлайн: точка
                    // рисуется и у него (у каналов и ботов её нет).
                    onlineDotKey:
                        channelId == null &&
                            owner != null &&
                            isOnline(owner) &&
                            !_isBot(matrix, owner)
                        ? ValueKey('onlineDot:$owner')
                        : null,
                  );
                },
              ),
            for (final contact in frequent)
              _FrequentContactTile(
                key: ValueKey('frequentContact:${contact.userId}'),
                contact: contact,
                online: isOnline(contact.userId),
              ),
          ],
        ),
      ),
    );
  }
}

/// Тайл частого собеседника: аватар без кольца, зелёная точка «в сети» только
/// у категории «онлайн» (Надежда 05.11 — иначе порядок не проверить), тап — его личный чат. Аватар и имя — из
/// member-стейта DM без сетевого профиля (тот же источник, что у авторов,
/// RL-stories-bar-avatar).
class _FrequentContactTile extends StatelessWidget {
  const _FrequentContactTile({
    super.key,
    required this.contact,
    required this.online,
  });

  final DmActivity contact;
  final bool online;

  @override
  Widget build(BuildContext context) {
    final client = Matrix.of(context).client;
    final room = client.getRoomById(contact.roomId);
    final name = room == null
        ? contact.userId.localpart ?? contact.userId
        : client.storyOwnerName(room, contact.userId) ?? contact.userId;
    return Semantics(
      button: true,
      label: L10n.of(context).storiesBarOpenChatWith(name),
      excludeSemantics: true,
      child: _StoryTile(
        showAdd: false,
        avatar: Avatar(
          mxContent: room == null
              ? null
              : client.storyOwnerAvatar(room, contact.userId),
          name: name,
          size: StoriesBar.avatarSize,
          letterWhileLoading: true,
          isHexagonal: Matrix.of(context).isAiUser(contact.userId),
        ),
        onTap: () => context.go('/rooms/${contact.roomId}'),
        onlineDotKey: online ? ValueKey('onlineDot:${contact.userId}') : null,
      ),
    );
  }
}

class _StoryTile extends StatelessWidget {
  const _StoryTile({
    super.key,
    required this.avatar,
    required this.onTap,
    required this.showAdd,
    this.onAddPressed,
    this.onlineDotKey,
  });

  /// Не null — рисуем зелёную точку «в сети» (ключ нужен стражу).
  final Key? onlineDotKey;

  /// Аватарка уже с кольцом (Avatar.storyRing) - концентрично, бокс avatarSize.
  final Widget avatar;

  /// Null - тайл неактивен (сейчас не используется: создание доступно на всех
  /// платформах, поэтому тап всегда ведёт в просмотр или в добавление).
  final VoidCallback? onTap;
  final bool showAdd;

  /// Колбэк кнопки-плюс. Если null и showAdd=true - используется onTap.
  final VoidCallback? onAddPressed;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 6),
      child: GestureDetector(
        onTap: onTap,
        child: Stack(
          alignment: Alignment.bottomRight,
          children: [
            avatar,
            if (onlineDotKey != null)
              Positioned(
                right: 2,
                bottom: 2,
                child: OnlineDot(key: onlineDotKey, size: 16),
              ),
            if (showAdd)
              SizedBox(
                width: 24,
                height: 24,
                child: FloatingActionButton.small(
                  heroTag: null,
                  onPressed: onAddPressed ?? onTap,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: const Icon(Icons.add_outlined, size: 16),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

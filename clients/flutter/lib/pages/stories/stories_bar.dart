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

  /// Полная ширина плитки (аватар 65 + padding horizontal:6 с двух сторон).
  static const double tileExtent = avatarSize + 12;

  /// Высота виджета: аватарка 65px + ListView padding vertical:8 = 81px.
  static const double height = 82;

  /// Пауза между парами запросов `GET /presence` (2 запроса / 500 мс = ≤4 req/s).
  /// Переопределяется в unit-тестах ради детерминированной скорости.
  @visibleForTesting
  static Duration verifyPairInterval = const Duration(milliseconds: 500);

  /// Окно объединения повторных `resumed` для перепроверки присутствия.
  @visibleForTesting
  static Duration resumeVerifyDebounce = const Duration(seconds: 5);

  /// Срок свежести офлайн-статуса видимого автора (LABA-3368).
  @visibleForTesting
  static Duration offlineConfirmFor = const Duration(seconds: 90);

  /// Срок свежести онлайн-статуса (LABA-3003/3368).
  @visibleForTesting
  static Duration onlineConfirmFor = const Duration(minutes: 5);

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
  AppLifecycleListener? _lifecycleListener;
  Timer? _reloadDebounce;
  Timer? _retryTimer;
  Timer? _cooldownTimer;

  /// «В сети» и порядок онлайн-блока; живёт дольше State (см. [OnlineTracker]).
  OnlineTracker? _tracker;
  Client? _boundClient;
  String? _boundUserId;
  Timer? _releaseTimer;

  /// Кому уже прочитано значение «в сети» из кэша и по кому пришло живое.
  final Set<String> _seededPresence = {};
  final Set<String> _livePresence = {};
  bool _verifying = false;
  bool _verifyAgain = false;
  int _verifyCursor = 0;
  bool _wasBackgrounded = false;
  int _lastResumeVerifyMs = 0;
  Timer? _verifyTimer;

  /// Загрузка ленты — не больше одной за раз: пришедшее во время неё
  /// отмечается и дочитывается следом.
  Future<void>? _loading;
  bool _dirty = false;
  bool _fullRequested = true;
  int _lastFullMs = 0;
  final Set<String> _touchedRooms = {};
  final Set<String> _failedRooms = {};

  /// Комнаты в ожидании позднего ответа в пределах [_lateGrace]: ещё не отказ.
  final Set<String> _latePendingRooms = {};

  /// Чтения, ещё не вернувшиеся после таймаута (`roomId -> gen`): второе
  /// поверх не запускается до истечения [_lateGrace], после чего логический
  /// слот освобождается, а старое поколение аннулируется.
  final Map<String, int> _readingRooms = {};

  /// Монотонное поколение чтения по каждой комнате: старый ответ никогда не
  /// перезапишет более свежий результат (LABA-3367).
  final Map<String, int> _roomGen = {};

  /// Стабилизация viewport по ID видимых элементов (LABA-3367).
  List<String> _lastTileIds = const [];
  bool _userDragging = false;

  /// Упавшую комнату повторяем с растущей паузой, чтобы она не тормозила
  /// каждый проход; новое событие в ней паузу отменяет.
  final Map<String, ({int fails, int retryAtMs})> _roomRetry = {};

  /// Комнаты, чей retry-таймер реально сработал (защита от сдвига wall-clock).
  final Set<String> _retryDueRooms = {};

  /// Раз в этот срок перечитываются все комнаты, а не только из sync.
  static const Duration _fullReloadEvery = Duration(seconds: 60);
  static const Duration _roomTimeout = Duration(seconds: 15);

  /// Сколько опоздавшему чтению даётся сверх [_roomTimeout], прежде чем это отказ.
  static const Duration _lateGrace = Duration(seconds: 45);
  static const Duration _retryStep = Duration(seconds: 10);

  /// Потолок одновременно зависших фоновых чтений комнат (LABA-3367 P1).
  static const int _maxStalledReads = 12;
  static const int _verifyConcurrency = 2;
  static const int _roomsAtOnce = 4;
  static const Duration _probeDelay = Duration(seconds: 60);
  static const int _rolesAtOnce = 200;
  static const Duration _burstWindow = Duration(seconds: 60);
  static const int _burstReorders = 5;

  // Для датчика `stories_feed_open`.
  final int _startedMs = Journey.clock();
  int? _firstContactsMs;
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
    _lifecycleListener = AppLifecycleListener(
      onStateChange: (state) {
        if (state == AppLifecycleState.paused ||
            state == AppLifecycleState.hidden) {
          _wasBackgrounded = true;
        } else if (state == AppLifecycleState.resumed) {
          _onAppResume();
        }
      },
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final client = Matrix.of(context).client;
      _boundClient = client;
      _boundUserId = client.userID;
      _tracker = OnlineTracker.of(client);
      // Подписки — до первого await: сбой или зависание приглашения не должны
      // оставить ленту без обновлений (LABA-3003).
      _syncSub = client.onSync.stream.listen(_onSync);
      _presenceSub = client.onPresenceChanged.stream.listen(_onPresence);
      _verifyTimer = Timer.periodic(
        const Duration(minutes: 2),
        (_) => unawaited(_verifyOnline(client, includeOffline: true)),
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

  bool _isSameAccount(Client client, String? userId) =>
      mounted &&
      identical(Matrix.of(context).client, client) &&
      client.userID == userId;

  void _onAppResume() {
    if (!mounted || !_wasBackgrounded) return;
    _wasBackgrounded = false;
    final now = Journey.clock();
    if (now - _lastResumeVerifyMs <
        StoriesBar.resumeVerifyDebounce.inMilliseconds) {
      return;
    }
    _lastResumeVerifyMs = now;
    final matrix = Matrix.of(context);
    final client = matrix.client;
    final people = _visiblePresenceCandidates(client, matrix);
    _tracker?.markNeedsRefresh(people);
    unawaited(_verifyOnline(client, includeOffline: true));
  }

  /// Видимые в ленте люди (без ботов, каналов и запрещённых компанией) —
  /// именно их статусы проверяем двусторонне (LABA-3368).
  List<String> _visiblePresenceCandidates(Client client, MatrixState matrix) {
    final ids = <String>[];
    final seen = <String>{};
    void addIfEligible(String? userId) {
      if (userId == null || userId.isEmpty || userId == client.userID) return;
      if (_isBot(matrix, userId)) return;
      if (widget.allowedUserIds != null &&
          !widget.allowedUserIds!.contains(userId)) {
        return;
      }
      if (!sameUserDirectory(client.userID, userId)) return;
      if (seen.add(userId)) ids.add(userId);
    }

    // Приоритет: уже показанные на экране тайлы, затем кандидаты DM.
    for (final t in _shownTiles) {
      addIfEligible(t.userId);
    }
    for (final room in client.storiesRooms) {
      if (room.channelIdOfStoriesRoom != null) continue;
      addIfEligible(client.storyOwnerOf(room));
    }
    for (final c in _dmCandidates) {
      addIfEligible(c.userId);
    }
    return ids;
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
    final userIdAtStart = client.userID;
    final tracker = _tracker;
    if (tracker == null) return;
    final fresh = userIds.where(_seededPresence.add).toList();
    if (fresh.isEmpty) return;
    var changed = false;
    await Future.wait([
      for (final userId in fresh)
        () async {
          final req = tracker.beginRequest(userId);
          try {
            final cached = await client.fetchCurrentPresence(
              userId,
              fetchOnlyFromCached: true,
            );
            if (!_isSameAccount(client, userIdAtStart) ||
                _livePresence.contains(userId)) {
              return;
            }
            if (tracker.apply(
              userId,
              online: cached.presence == PresenceType.online,
              since:
                  cached.lastActiveTimestamp ??
                  DateTime.fromMillisecondsSinceEpoch(0),
              confirmedAt:
                  cached.lastActiveTimestamp ??
                  DateTime.fromMillisecondsSinceEpoch(0),
              token: req,
            )) {
              changed = true;
            }
          } catch (e, s) {
            _seededPresence.remove(userId);
            Logs().w('[StoriesBar] статус «в сети» не прочитан', e, s);
          }
        }(),
    ]);
    if (changed && _isSameAccount(client, userIdAtStart)) {
      _setStatePreservingViewport(() {});
      _scheduleRelease();
    }
    unawaited(_verifyOnline(client));
  }

  /// Двусторонняя перепроверка устаревших статусов «в сети» / «не в сети»
  /// (LABA-3368): без потолка в 8 авторов, с ограничением конкурентности (2),
  /// темпа (≤4 req/s), ротацией курсора, защитой от устаревших ответов и
  /// общим per-account cooldown на HTTP 429.
  Future<void> _verifyOnline(
    Client client, {
    bool includeOffline = false,
  }) async {
    if (!mounted) return;
    if (_verifying) {
      _verifyAgain = true;
      return;
    }
    final tracker = _tracker;
    if (tracker == null) return;
    final userIdAtStart = client.userID;
    if (tracker.inCooldown) {
      _scheduleCooldownResume(client, tracker.cooldownRemaining!);
      return;
    }
    _verifying = true;
    try {
      final matrix = Matrix.of(context);
      final visible = _visiblePresenceCandidates(client, matrix);
      final stale = includeOffline
          ? tracker.staleCandidates(
              visible,
              onlineMaxAge: StoriesBar.onlineConfirmFor,
              offlineMaxAge: StoriesBar.offlineConfirmFor,
            )
          : tracker.staleOnline(StoriesBar.onlineConfirmFor);
      if (stale.isEmpty) return;

      // Справедливая ротация курсора: сбои первых 8 не блокируют 9..N.
      final start = _verifyCursor % stale.length;
      final ordered = [
        ...stale.skip(start),
        ...stale.take(start),
      ];
      _verifyCursor = (start + _verifyConcurrency) % stale.length;

      var rateLimited = false;
      for (var i = 0; i < ordered.length && !rateLimited; i += _verifyConcurrency) {
        if (!_isSameAccount(client, userIdAtStart)) return;
        if (tracker.inCooldown) {
          _scheduleCooldownResume(client, tracker.cooldownRemaining!);
          return;
        }
        final activeVisible = includeOffline
            ? _visiblePresenceCandidates(client, Matrix.of(context)).toSet()
            : null;
        final batch = [
          for (final id in ordered.skip(i).take(_verifyConcurrency))
            if (activeVisible == null ||
                activeVisible.contains(id) ||
                tracker.isOnline(id))
              id,
        ];
        if (batch.isEmpty) continue;

        var batchChanged = false;
        await Future.wait([
          for (final id in batch)
            () async {
              final req = tracker.beginRequest(id);
              try {
                final p = await client.getPresence(id);
                if (!_isSameAccount(client, userIdAtStart)) return;
                if (tracker.apply(
                  id,
                  online: p.presence == PresenceType.online,
                  token: req,
                )) {
                  batchChanged = true;
                }
              } on MatrixException catch (e) {
                if (e.response?.statusCode == 429) {
                  rateLimited = true;
                  final retryMs = e.retryAfterMs ?? 15000;
                  final cooldown = Duration(
                    milliseconds: retryMs.clamp(1000, 60000),
                  );
                  tracker.setCooldown(cooldown);
                  _scheduleCooldownResume(client, cooldown);
                } else {
                  Logs().w('[StoriesBar] «в сети» не подтверждён', e);
                }
              } catch (e) {
                // Ошибка сети не сбрасывает статус в offline и не трогает rooms_failed.
                Logs().w('[StoriesBar] «в сети» не подтверждён', e);
              }
            }(),
        ]);
        if (batchChanged && _isSameAccount(client, userIdAtStart)) {
          _setStatePreservingViewport(() {});
          _scheduleRelease();
        }
        if (!rateLimited &&
            i + _verifyConcurrency < ordered.length &&
            StoriesBar.verifyPairInterval > Duration.zero) {
          await Future<void>.delayed(StoriesBar.verifyPairInterval);
        }
      }
    } finally {
      _verifying = false;
      if (_verifyAgain && _isSameAccount(client, userIdAtStart)) {
        _verifyAgain = false;
        unawaited(_verifyOnline(client, includeOffline: true));
      }
    }
  }

  void _scheduleCooldownResume(Client client, Duration delay) {
    _cooldownTimer?.cancel();
    _cooldownTimer = Timer(delay + const Duration(milliseconds: 50), () {
      _cooldownTimer = null;
      if (mounted && identical(Matrix.of(context).client, client)) {
        unawaited(_verifyOnline(client, includeOffline: true));
      }
    });
  }

  void _onPresence(CachedPresence p) {
    if (!mounted) return;
    _livePresence.add(p.userid);
    if (_tracker!.apply(
      p.userid,
      online: p.presence == PresenceType.online,
      live: true,
    )) {
      _setStatePreservingViewport(() {});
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
    _lifecycleListener?.dispose();
    _syncSub?.cancel();
    _presenceSub?.cancel();
    _verifyTimer?.cancel();
    _reloadDebounce?.cancel();
    _retryTimer?.cancel();
    _cooldownTimer?.cancel();
    _releaseTimer?.cancel();
    _probeTimer?.cancel();
    _rolesVersion?.removeListener(_onRolesChanged);
    _scrollController.dispose();
    super.dispose();
  }

  /// Сохранить положение видимого элемента по его ID (устойчиво к вставкам,
  /// удалениям самого якоря и перестановкам, LABA-3367).
  void _setStatePreservingViewport(VoidCallback fn) {
    if (!mounted) return;
    List<String>? anchorCandidates;
    var oldIdx = 0;
    var remainder = 0.0;
    if (!_userDragging &&
        _scrollController.hasClients &&
        _scrollController.offset > 0 &&
        _lastTileIds.isNotEmpty) {
      final offset = _scrollController.offset;
      oldIdx = (offset / StoriesBar.tileExtent).floor().clamp(
        0,
        _lastTileIds.length - 1,
      );
      remainder = offset - oldIdx * StoriesBar.tileExtent;
      // Порядок fallback: сам элемент, затем ближайшие соседи справа/слева.
      anchorCandidates = [
        _lastTileIds[oldIdx],
        for (var d = 1; d < _lastTileIds.length; d++) ...[
          if (oldIdx + d < _lastTileIds.length) _lastTileIds[oldIdx + d],
          if (oldIdx - d >= 0) _lastTileIds[oldIdx - d],
        ],
      ];
    }
    setState(fn);
    if (anchorCandidates != null) {
      final candidates = anchorCandidates;
      final prevIdx = oldIdx;
      final rem = remainder;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || _userDragging || !_scrollController.hasClients) return;
        for (final id in candidates) {
          final newIdx = _lastTileIds.indexOf(id);
          if (newIdx >= 0) {
            if (newIdx != prevIdx) {
              final target = (newIdx * StoriesBar.tileExtent + rem).clamp(
                0.0,
                _scrollController.position.maxScrollExtent,
              );
              _scrollController.jumpTo(target);
            }
            return;
          }
        }
      });
    }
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
  Future<({List<Event> events, bool complete, bool latePending})?> _readRoom(
    Client client,
    String? userId,
    Room room,
    DeletedStoriesStore deleted,
    int gen,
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
      return (events: loaded.$2, complete: complete, latePending: false);
    } catch (e, s) {
      if (e is TimeoutException) {
        _readingRooms[room.id] = gen;
        _latePendingRooms.add(room.id);
        void releaseSlot() {
          if (_readingRooms[room.id] == gen) {
            _readingRooms.remove(room.id);
          }
        }

        // Таймаут — ещё не отказ: опоздавшее чтение напрямую публикует
        // результат без повторного чтения. Комната остаётся в `_readingRooms`
        // до завершения Future (чтобы не плодить повторные чтения одной и той
        // же зависшей комнаты — AC-16), но после `_lateGrace` освобождает слот
        // в `_latePendingRooms`, чтобы 12 вечно висящих комнат не запирали 13-ю.
        var settled = false;
        final grace = Timer(_lateGrace, () {
          if (settled) return;
          // AC:RL-stories-bar-load-resilience/16: комната остаётся в
          // `_readingRooms` пока Future не вернётся (чтения не копятся,
          // поздний ответ публикуется), но освобождает слот `_latePendingRooms`,
          // чтобы 12 зависших комнат не запирали 13-ю.
          _latePendingRooms.remove(room.id);
          if (_isSameAccount(client, userId)) {
            _markRoomFailed(room.id);
          }
          if (!mark.bgDuring) {
            JourneyStories.roomFail('load', room.id, e);
          }
          if (mounted && _failedRooms.isNotEmpty) {
            _scheduleRetryTimer();
          }
        });
        unawaited(
          read
              .then(
                (late) {
                  releaseSlot();
                  settled = true;
                  grace.cancel();
                  late?.$1.cancelSubscriptions();
                  if (!_isSameAccount(client, userId) ||
                      _roomGen[room.id] != gen) {
                    return;
                  }
                  _latePendingRooms.remove(room.id);
                  if (late == null) {
                    _markRoomFailed(room.id);
                    return;
                  }
                  final freshDeleted = DeletedStoriesStore(
                    Matrix.of(context).store,
                    scope: client.userID,
                  );
                  if (complete) {
                    _failedRooms.remove(room.id);
                    _roomRetry.remove(room.id);
                    _publishRoom(
                      client,
                      userId,
                      room,
                      late.$2,
                      freshDeleted,
                      gen: gen,
                    );
                  } else {
                    _markRoomFailed(room.id);
                    _publishMergedRoom(
                      client,
                      userId,
                      room,
                      late.$2,
                      freshDeleted,
                      gen: gen,
                    );
                  }
                },
                onError: (Object lateError) {
                  releaseSlot();
                  settled = true;
                  grace.cancel();
                  if (_roomGen[room.id] != gen) return;
                  _latePendingRooms.remove(room.id);
                  if (_isSameAccount(client, userId)) {
                    _markRoomFailed(room.id);
                  }
                  JourneyStories.roomFail('load', room.id, lateError);
                },
              )
              .whenComplete(() {
                releaseSlot();
                if (mounted && _roomRetry.isNotEmpty && _retryTimer == null) {
                  _scheduleRetryTimer();
                }
              }),
        );
        return (events: const <Event>[], complete: false, latePending: true);
      } else {
        JourneyStories.roomFail('load', room.id, e);
      }
      Logs().w('[StoriesBar] сторис комнаты не прочитаны', e, s);
      return null;
    }
  }

  void _markRoomFailed(String roomId) {
    _failedRooms.add(roomId);
    final fails = (_roomRetry[roomId]?.fails ?? 0) + 1;
    var pause = _retryStep * (fails > 6 ? 6 : fails);
    if (pause > _fullReloadEvery) pause = _fullReloadEvery;
    final jitterMs = roomId.hashCode.abs() % 500;
    _roomRetry[roomId] = (
      fails: fails,
      retryAtMs: Journey.clock() + pause.inMilliseconds + jitterMs,
    );
    _scheduleRetryTimer();
  }

  /// Единый таймер ближайшего повтора упавших комнат (LABA-3367): догружает
  /// пропущенные комнаты даже при полном отсутствии `/sync`.
  void _scheduleRetryTimer() {
    _retryTimer?.cancel();
    _retryTimer = null;
    if (!mounted || _roomRetry.isEmpty) return;
    final now = Journey.clock();
    int? earliest;
    for (final entry in _roomRetry.entries) {
      if (_readingRooms.containsKey(entry.key)) continue;
      final at = entry.value.retryAtMs;
      if (earliest == null || at < earliest) earliest = at;
    }
    if (earliest == null) return;
    final cutoff = earliest + 500;
    final dueIds = [
      for (final entry in _roomRetry.entries)
        if (!_readingRooms.containsKey(entry.key) &&
            entry.value.retryAtMs <= cutoff)
          entry.key,
    ];
    final waitMs = (earliest - now).clamp(50, _fullReloadEvery.inMilliseconds);
    _retryTimer = Timer(Duration(milliseconds: waitMs), () {
      _retryTimer = null;
      _retryDueRooms.addAll(dueIds);
      if (mounted) unawaited(_loadActiveStories(full: false));
    });
  }

  /// Показать комнату сразу, не дожидаясь остальных: одна зависшая не должна
  /// держать пустой всю ленту. Проверяет все 5 условий актуальности (LABA-3367).
  void _publishRoom(
    Client client,
    String? userId,
    Room room,
    List<Event>? events,
    DeletedStoriesStore deleted, {
    required int gen,
  }) {
    if (events == null || !_isSameAccount(client, userId)) return;
    if (_roomGen[room.id] != gen) return;
    final liveRoom = client.getRoomById(room.id);
    if (liveRoom == null || liveRoom.membership != Membership.join) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    final deletedIds = deleted.ids;
    final active = [
      for (final e in events)
        if (isActiveStoryEvent(e, nowMs: now, deletedIds: deletedIds)) e,
    ];
    final hadCached = _activeByRoom.containsKey(room.id);
    if (listEquals(
      [for (final e in active) e.eventId],
      [for (final e in _activeByRoom[room.id] ?? const <Event>[]) e.eventId],
    )) {
      if (!hadCached) {
        // Фиксируем пустую комнату в кэше, чтобы инкрементальные проходы не
        // перечитывали 70 пустых комнат повторно.
        _activeByRoom[room.id] = active;
      }
      return;
    }
    ActiveStoriesProvider.instance.setRoomActive(
      room.id,
      client.storyOwnerOf(liveRoom),
      active,
    );
    _setStatePreservingViewport(() => _activeByRoom[room.id] = active);
  }

  void _publishMergedRoom(
    Client client,
    String? userId,
    Room room,
    List<Event> loadedEvents,
    DeletedStoriesStore deleted, {
    required int gen,
  }) {
    final ids = {for (final e in loadedEvents) e.eventId};
    final merged = [
      ...loadedEvents,
      for (final e in _activeByRoom[room.id] ?? const <Event>[])
        if (!ids.contains(e.eventId)) e,
    ]..sort((a, b) => a.originServerTs.compareTo(b.originServerTs));
    _publishRoom(client, userId, room, merged, deleted, gen: gen);
  }

  Future<void> _loadOnce() async {
    if (!mounted) return;
    final client = Matrix.of(context).client;
    final userId = client.userID;
    if (!identical(_boundClient, client) || _boundUserId != userId) {
      _boundClient = client;
      _boundUserId = userId;
      _retryTimer?.cancel();
      _cooldownTimer?.cancel();
      _failedRooms.clear();
      _latePendingRooms.clear();
      _readingRooms.clear();
      _roomRetry.clear();
      _retryDueRooms.clear();
      _roomGen.clear();
      _activeByRoom.clear();
      _seededPresence.clear();
      _livePresence.clear();
      _tracker = OnlineTracker.of(client);
    }
    _seenStore?.invalidateCache();
    final deleted = DeletedStoriesStore(
      Matrix.of(context).store,
      scope: userId,
    );
    final full =
        _fullRequested ||
        Journey.clock() - _lastFullMs >= _fullReloadEvery.inMilliseconds;
    _fullRequested = false;
    final touched = {..._touchedRooms};
    _touchedRooms.clear();
    final retryDue = {..._retryDueRooms};
    _retryDueRooms.clear();
    final syncMark = _pendingSyncMs;
    _pendingSyncMs = null;

    // 1. LABA-3367: контакты и DM-кандидаты публикуем СРАЗУ до обхода комнат
    // сторис — зависание 3–4 из 74 комнат больше не держит всю ленту пустой.
    final dmCandidates = _collectDmCandidates(client);
    if (_firstContactsMs == null ||
        !_sameDmCandidates(dmCandidates, _dmCandidates)) {
      _firstContactsMs ??= Journey.clock() - _startedMs;
      _setStatePreservingViewport(() => _dmCandidates = dmCandidates);
    }
    final contactsFuture = FrequentContactsCache.instance.refreshIfStale(
      client,
    );
    unawaited(
      contactsFuture
          .timeout(
            _contactsWait,
            onTimeout: () {
              unawaited(_applyContactsLate(client, contactsFuture));
              return _dmActivity;
            },
          )
          .then((activity) {
            if (_isSameAccount(client, userId) && !identical(activity, _dmActivity)) {
              _setStatePreservingViewport(() => _dmActivity = activity);
            }
          })
          .catchError((Object e, StackTrace s) {
            Logs().w('[StoriesBar] частые собеседники не посчитаны', e, s);
          }),
    );

    final rooms = client.storiesRooms;
    final roomIds = {for (final room in rooms) room.id};
    _failedRooms.retainAll(roomIds);
    _latePendingRooms.retainAll(roomIds);
    _roomRetry.removeWhere((id, _) => !_failedRooms.contains(id));
    final started = Journey.clock();
    final wanted = [
      for (final room in rooms)
        if (!_readingRooms.containsKey(room.id) &&
            (touched.contains(room.id) ||
                retryDue.contains(room.id) ||
                started >= (_roomRetry[room.id]?.retryAtMs ?? 0)) &&
            (full ||
                !_activeByRoom.containsKey(room.id) ||
                touched.contains(room.id) ||
                _failedRooms.contains(room.id)))
          room,
    ];

    // 2. Постепенный обход комнат батчами с ограничением на зависшие операции.
    for (var i = 0; i < wanted.length; i += _roomsAtOnce) {
      if (!_isSameAccount(client, userId)) return;
      final batch = <Room>[];
      for (final room in wanted.skip(i).take(_roomsAtOnce)) {
        if (_latePendingRooms.length >= _maxStalledReads) {
          // Предел зависших в grace-окне достигнут — откладываем через
          // retryTimer, не раздувая бесконечный фон; как только grace истечёт,
          // слоты освободятся и остальные комнаты догрузятся.
          _markRoomFailed(room.id);
          continue;
        }
        batch.add(room);
      }
      if (batch.isEmpty) continue;
      await Future.wait([
        for (final room in batch)
          () async {
            final gen = (_roomGen[room.id] = (_roomGen[room.id] ?? 0) + 1);
            final loaded = await _readRoom(client, userId, room, deleted, gen);
            if (!_isSameAccount(client, userId)) return;
            if (loaded == null) {
              _markRoomFailed(room.id);
            } else if (loaded.latePending) {
              // Ожидает в пределах _lateGrace: не помечаем отказом до истечения.
            } else if (loaded.complete) {
              _failedRooms.remove(room.id);
              _roomRetry.remove(room.id);
              _publishRoom(
                client,
                userId,
                room,
                loaded.events,
                deleted,
                gen: gen,
              );
            } else {
              _markRoomFailed(room.id);
              _publishMergedRoom(
                client,
                userId,
                room,
                loaded.events,
                deleted,
                gen: gen,
              );
            }
          }(),
      ]);
      if (!_isSameAccount(client, userId)) return;
    }
    if (full) _lastFullMs = Journey.clock();
    if (_roomRetry.isNotEmpty && _retryTimer == null) {
      _scheduleRetryTimer();
    }

    // 3. Без массовой перезаписи _activeByRoom: только чистим удалённые комнаты
    // и протухшие/удалённые события на месте (сохраняя свежие sync/late записи).
    final now = DateTime.now().millisecondsSinceEpoch;
    final deletedIds = deleted.ids;
    var prunedChanged = false;
    final removedRooms = [
      for (final id in _activeByRoom.keys)
        if (!roomIds.contains(id)) id,
    ];
    for (final id in removedRooms) {
      _activeByRoom.remove(id);
      prunedChanged = true;
    }
    for (final room in rooms) {
      final current = _activeByRoom[room.id];
      if (current == null) continue;
      final filtered = [
        for (final e in current)
          if (isActiveStoryEvent(e, nowMs: now, deletedIds: deletedIds)) e,
      ];
      if (filtered.length != current.length) {
        _activeByRoom[room.id] = filtered;
        ActiveStoriesProvider.instance.setRoomActive(
          room.id,
          client.storyOwnerOf(room),
          filtered,
        );
        prunedChanged = true;
      }
    }
    final latestDmCandidates = _collectDmCandidates(client);
    if (prunedChanged || !_sameDmCandidates(latestDmCandidates, _dmCandidates)) {
      _setStatePreservingViewport(() {
        _dmCandidates = latestDmCandidates;
      });
    }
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
    _scheduleRetryTimer();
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
  bool _sameDmCandidates(List<DmActivity> a, List<DmActivity> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i].roomId != b[i].roomId ||
          a[i].userId != b[i].userId ||
          a[i].lastMessageTs != b[i].lastMessageTs) {
        return false;
      }
    }
    return true;
  }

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
    _lastTileIds = [
      'my',
      for (final room in otherRooms) 'story:${room.id}',
      for (final c in frequent) 'contact:${c.userId}',
    ];
    _rememberShown(client, matrix, myRoom, otherRooms, frequent);
    _countReorders([
      for (final room in otherRooms) room.id,
      for (final c in online) c.userId,
    ]);

    return SizedBox(
      height: StoriesBar.height,
      child: NotificationListener<ScrollNotification>(
        onNotification: (n) {
          if (n is ScrollStartNotification) {
            _userDragging = n.dragDetails != null;
          } else if (n is ScrollEndNotification) {
            _userDragging = false;
          }
          return false;
        },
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

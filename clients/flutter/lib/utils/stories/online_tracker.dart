import 'package:matrix/matrix.dart';

/// Токен асинхронного запроса присутствия (LABA-3368): привязывает ответ к
/// поколению аккаунта, монотонной версии пользователя и конкретному запросу,
/// исключая перезапись живого события или более нового конкурентного GET.
typedef PresenceRequestToken = ({int epoch, int version, int requestId});

/// «Кто в сети» для порядка ленты (LABA-3003, усилено в LABA-3368). Живёт вне
/// State ленты, на аккаунт: лента пересоздаётся (поиск, перезаход), и порядок
/// не должен начинаться заново.
///
/// Мобильный клиент в фоне объявляет себя `unavailable`, поэтому переходы
/// online↔offline идут каждые несколько секунд. Точка гаснет сразу, а место в
/// ленте человек держит [hold]; вернулся в пределах [remember] — стоит там же,
/// где стоял, а не прыгает в начало.
///
/// Версия и время подтверждения сохраняются для ОБА направления
/// (`online → offline` и `offline → online`), поэтому запоздалый старый ответ
/// не возвращает погасшую точку и не стирает свежий приход в сеть.
class OnlineTracker {
  OnlineTracker({DateTime Function()? now}) : _now = now ?? DateTime.now;

  static const Duration hold = Duration(seconds: 60);
  static const Duration remember = Duration(minutes: 10);

  static final Expando<OnlineTracker> _byClient = Expando('onlineTracker');

  static OnlineTracker of(Client client) {
    final tracker = _byClient[client] ??= OnlineTracker();
    tracker.syncAccount(userId: client.userID, deviceId: client.deviceID);
    return tracker;
  }

  final DateTime Function() _now;
  final Map<String, DateTime> _online = {};

  /// Последнее подтверждённое время состояния (НЕ стирается при уходе в
  /// offline — нужно для двусторонней перепроверки и защиты от устаревших).
  final Map<String, DateTime> _confirmed = {};

  /// Монотонная версия состояния по каждому пользователю (растёт на любое
  /// принятое изменение — живое или подтверждённое сервером).
  final Map<String, int> _versions = {};

  /// Последний выданный id асинхронного GET/seed запроса на пользователя.
  final Map<String, int> _latestRequestId = {};
  int _nextRequestId = 0;

  /// Поколение аккаунта/сессии: при повторном входе или смене устройства все
  /// ранее выданные [PresenceRequestToken] мгновенно становятся устаревшими.
  int _accountEpoch = 1;
  String? _accountUserId;
  String? _accountDeviceId;

  /// Общий per-account cooldown после HTTP 429 на `/presence`.
  DateTime? _cooldownUntil;

  final Map<String, ({DateTime since, DateTime at})> _left = {};

  int get accountEpoch => _accountEpoch;

  bool get inCooldown {
    final until = _cooldownUntil;
    return until != null && _now().isBefore(until);
  }

  Duration? get cooldownRemaining {
    final until = _cooldownUntil;
    if (until == null) return null;
    final rem = until.difference(_now());
    return rem > Duration.zero ? rem : null;
  }

  void setCooldown(Duration duration) {
    if (duration <= Duration.zero) return;
    final candidate = _now().add(duration);
    final current = _cooldownUntil;
    if (current == null || candidate.isAfter(current)) {
      _cooldownUntil = candidate;
    }
  }

  /// Привязать трекер к текущему аккаунту и устройству: при смене (включая
  /// повторный вход в тот же аккаунт с новым deviceId или после логаута)
  /// сбрасываем состояние и повышаем [_accountEpoch].
  void syncAccount({String? userId, String? deviceId}) {
    if (_accountUserId == null && _accountDeviceId == null) {
      _accountUserId = userId;
      _accountDeviceId = deviceId;
      return;
    }
    if (_accountUserId == userId && _accountDeviceId == deviceId) return;
    resetAccount(userId: userId, deviceId: deviceId);
  }

  /// Явный сброс при выходе / повторном входе (инвалидирует все in-flight GET).
  void resetAccount({String? userId, String? deviceId}) {
    _accountEpoch++;
    _accountUserId = userId;
    _accountDeviceId = deviceId;
    _online.clear();
    _confirmed.clear();
    _versions.clear();
    _latestRequestId.clear();
    _left.clear();
    _cooldownUntil = null;
  }

  int versionOf(String userId) => _versions[userId] ?? 0;

  /// Зафиксировать начало асинхронного чтения (GET /presence или кэш БД).
  /// Вызывающий обязан передать токен обратно в [apply].
  PresenceRequestToken beginRequest(String userId) {
    final reqId = ++_nextRequestId;
    _latestRequestId[userId] = reqId;
    return (
      epoch: _accountEpoch,
      version: versionOf(userId),
      requestId: reqId,
    );
  }

  bool isOnline(String userId) => _online.containsKey(userId);

  /// Применить живое событие, значение из кэша или ответ `GET /presence`.
  ///
  /// - [token] != null (асинхронный ответ): отбрасывается, если сменилось
  ///   поколение аккаунта, выросла версия пользователя (например, пришло живое
  ///   событие) или стартовал более новый конкурентный запрос по тому же userId.
  /// - [live] == true: живое событие `onPresenceChanged` — всегда продвигает
  ///   версию, аннулируя любые находящиеся в полёте GET/seed.
  bool apply(
    String userId, {
    required bool online,
    DateTime? since,
    DateTime? confirmedAt,
    PresenceRequestToken? token,
    bool live = false,
  }) {
    if (token != null) {
      if (token.epoch != _accountEpoch) return false;
      if (token.version != versionOf(userId)) return false;
      if (_latestRequestId[userId] != token.requestId) return false;
    }
    final now = _now();
    final at = confirmedAt ?? now;
    final prevConfirmed = _confirmed[userId];
    // Не-живой (кэшированный) ответ со старой меткой времени не перетирает
    // более свежее подтверждённое состояние.
    if (!live &&
        token == null &&
        prevConfirmed != null &&
        at.isBefore(prevConfirmed)) {
      return false;
    }
    _versions[userId] = versionOf(userId) + 1;
    if (prevConfirmed == null || at.isAfter(prevConfirmed)) {
      _confirmed[userId] = at;
    } else if (live) {
      _confirmed[userId] = now;
    }

    if (online) {
      if (_online.containsKey(userId)) return false;
      final left = _left.remove(userId);
      _online[userId] = left != null && now.difference(left.at) <= remember
          ? left.since
          : since ?? now;
      return true;
    }
    final was = _online.remove(userId);
    if (was == null) return false;
    _left[userId] = (since: was, at: now);
    return true;
  }

  /// Пометить пользователей к перепроверке (например, при возврате из фона):
  /// сбрасывает только срок подтверждения, не стирая текущую точку и версию.
  void markNeedsRefresh(Iterable<String> userIds) {
    final stale = DateTime.fromMillisecondsSinceEpoch(0);
    for (final id in userIds) {
      _confirmed[id] = stale;
    }
  }

  /// Онлайн, но не подтверждённые дольше [maxAge] — их надо спросить у сервера.
  List<String> staleOnline(Duration maxAge) {
    final now = _now();
    return [
      for (final id in _online.keys)
        if (_confirmed[id] == null || now.difference(_confirmed[id]!) > maxAge)
          id,
    ];
  }

  /// Двусторонняя выборка устаревших видимых кандидатов (LABA-3368):
  /// сначала устаревшие `online` (> [onlineMaxAge]), затем устаревшие `offline`
  /// (> [offlineMaxAge]) из [visibleUserIds], без дублей.
  List<String> staleCandidates(
    Iterable<String> visibleUserIds, {
    required Duration onlineMaxAge,
    required Duration offlineMaxAge,
  }) {
    final now = _now();
    final seen = <String>{};
    final staleOn = <String>[];
    final staleOff = <String>[];
    for (final id in visibleUserIds) {
      if (!seen.add(id)) continue;
      final confirmed = _confirmed[id];
      if (_online.containsKey(id)) {
        if (confirmed == null || now.difference(confirmed) > onlineMaxAge) {
          staleOn.add(id);
        }
      } else {
        if (confirmed == null || now.difference(confirmed) > offlineMaxAge) {
          staleOff.add(id);
        }
      }
    }
    return [...staleOn, ...staleOff];
  }

  /// userId → момент входа: онлайн и недавно вышедшие, ещё держащие место.
  Map<String, DateTime> ordering() {
    final now = _now();
    _left.removeWhere((_, v) => now.difference(v.at) > remember);
    return {
      for (final e in _left.entries)
        if (now.difference(e.value.at) < hold) e.key: e.value.since,
      ..._online,
    };
  }

  /// Через сколько освободится ближайшее удерживаемое место; null — никто.
  Duration? nextRelease() {
    final now = _now();
    Duration? next;
    for (final v in _left.values) {
      final rest = hold - now.difference(v.at);
      if (rest > Duration.zero && (next == null || rest < next)) next = rest;
    }
    return next;
  }
}

import 'package:matrix/matrix.dart';

/// «Кто в сети» для порядка ленты (LABA-3003). Живёт вне State ленты, на
/// аккаунт: лента пересоздаётся (поиск, перезаход), и порядок не должен
/// начинаться заново.
///
/// Мобильный клиент в фоне объявляет себя `unavailable`, поэтому переходы
/// online↔offline идут каждые несколько секунд. Точка гаснет сразу, а место в
/// ленте человек держит [hold]; вернулся в пределах [remember] — стоит там же,
/// где стоял, а не прыгает в начало.
class OnlineTracker {
  OnlineTracker({DateTime Function()? now}) : _now = now ?? DateTime.now;

  static const Duration hold = Duration(seconds: 60);
  static const Duration remember = Duration(minutes: 10);

  static final Expando<OnlineTracker> _byClient = Expando('onlineTracker');

  static OnlineTracker of(Client client) =>
      _byClient[client] ??= OnlineTracker();

  final DateTime Function() _now;
  final Map<String, DateTime> _online = {};

  /// Когда «онлайн» последний раз подтверждён: живым событием или чтением с
  /// сервера. Кэш SDK срока годности не имеет, а Synapse не присылает офлайн
  /// при полном sync — без подтверждения точка залипает.
  final Map<String, DateTime> _confirmed = {};
  final Map<String, ({DateTime since, DateTime at})> _left = {};

  bool isOnline(String userId) => _online.containsKey(userId);

  /// Живое событие или значение из кэша. [since] — момент входа для уже
  /// онлайн на старте; null — вошёл сейчас. [confirmedAt] — когда значение
  /// получено от сервера; null — только что. true — что-то изменилось.
  bool apply(
    String userId, {
    required bool online,
    DateTime? since,
    DateTime? confirmedAt,
  }) {
    final now = _now();
    if (online) {
      final known = _confirmed[userId];
      final at = confirmedAt ?? now;
      if (known == null || at.isAfter(known)) _confirmed[userId] = at;
      if (_online.containsKey(userId)) return false;
      final left = _left.remove(userId);
      _online[userId] = left != null && now.difference(left.at) <= remember
          ? left.since
          : since ?? now;
      return true;
    }
    _confirmed.remove(userId);
    final was = _online.remove(userId);
    if (was == null) return false;
    _left[userId] = (since: was, at: now);
    return true;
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

import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:matrix/matrix.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/utils/push_journal.dart';

/// Текущее состояние подписки push-уведомлений для одного аккаунта (LABA-3363).
///
/// `recovered` — не текущее состояние, а факт завершённого эпизода отказа
/// ([recoveredCount] > 0 и [lastRecoveredAtMs] >= [lastFailedAtMs]), иначе
/// историческое восстановление замаскировало бы следующий отказ.
enum PushSubscriptionStatus {
  unknown,
  registered,
  failedTransient,
  failedPermanent,
  osDenied,
  loggedOut;

  String get wireName => switch (this) {
    PushSubscriptionStatus.unknown => 'unknown',
    PushSubscriptionStatus.registered => 'registered',
    PushSubscriptionStatus.failedTransient => 'failed_transient',
    PushSubscriptionStatus.failedPermanent => 'failed_permanent',
    PushSubscriptionStatus.osDenied => 'os_denied',
    PushSubscriptionStatus.loggedOut => 'logged_out',
  };

  static PushSubscriptionStatus fromWire(String? raw) => switch (raw) {
    'registered' => PushSubscriptionStatus.registered,
    'failed_transient' => PushSubscriptionStatus.failedTransient,
    'failed_permanent' => PushSubscriptionStatus.failedPermanent,
    'os_denied' => PushSubscriptionStatus.osDenied,
    'logged_out' => PushSubscriptionStatus.loggedOut,
    _ => PushSubscriptionStatus.unknown,
  };
}

/// Классификация ошибки `postPusher` (AC #1 / AC #3 / P2-3).
enum PusherErrorKind {
  /// Временный сбой сети, таймаут, 5xx или 429 — допускает ретрай и авто-восстановление.
  transient,

  /// Сессия отозвана (`M_UNKNOWN_TOKEN` / 401 / `!isLogged`) — немедленно остановить.
  sessionRevoked,

  /// Постоянный 4xx-отказ сервера — не долбить в цикле, зафиксировать дефект.
  permanent,

  /// Непредвиденная программная ошибка — не маскировать под сетевой `post_pusher_exhausted`.
  unknown,
}

/// Мутабельное состояние подписки одного аккаунта (`client.clientName`).
/// Все мутации сериализуются через [PushSubscriptionManager.runSerialized].
class PushSubscriptionState {
  PushSubscriptionState({required this.clientName});

  final String clientName;
  String? userId;
  String? deviceId;

  /// Ключ вышедшей сессии (`userId|deviceId|hash8(accessToken)`): не даёт
  /// позднему callback токена сбросить `loggedOut` до явного нового логина.
  String? loggedOutSessionKey;

  /// Монотонное поколение подписки: увеличивается на смену токена, выход и
  /// запрет ОС; любое устаревшее поколение немедленно прекращает ретраи.
  int generation = 0;

  PushSubscriptionStatus status = PushSubscriptionStatus.unknown;

  /// Желаемый токен и параметры транспорта (включая UnifiedPush).
  String? desiredToken;
  String? desiredGatewayUrl;
  bool useDeviceSpecificAppId = false;

  /// Последний токен, подтверждённый сервером.
  String? confirmedToken;

  /// Старые токены этой установки, ожидающие удаления ПОСЛЕ подтверждения нового.
  final Set<String> pendingDeleteTokens = {};

  /// Безопасные `hash128` ожидающих очистки токенов (переживают перезапуск).
  final Set<String> pendingDeleteHashes = {};

  /// Токены, чей `POST` завершился неоднозначно (сеть/таймаут): сервер мог
  /// успеть записать пушер, поэтому требуется отложенная повторная сверка.
  final Set<String> ambiguousTokens = {};

  /// Токены, зарегистрированные этой установкой (для сверки и очистки).
  final Set<String> ownedTokens = {};

  /// Требуется обязательная сверка с сервером (`GET /pushers`), например
  /// после позднего завершения старого POST или сбоя GET.
  bool needsServerReconcile = false;

  /// Выполняется активная операция `setupPusher` / backoff для этого аккаунта.
  bool inFlight = false;

  /// Атомарный замок выполняющегося цикла `recoverFailedSubscriptions`.
  bool recoveryInFlight = false;

  /// Сеть вернулась во время активного backoff / cooldown — выполнить сверку
  /// сразу по завершении текущей операции или по истечении cooldown.
  bool pendingRecovery = false;

  /// Счётчик циклов авто-восстановления внутри текущего эпизода отказа.
  int recoveryCyclesInEpisode = 0;
  int? lastRecoveryAttemptMs;

  /// Идентификатор и метрики эпизода отказа/восстановления (переживают рестарт).
  String? lastEpisodeId;
  int? lastFailedAtMs;
  int? lastRecoveredAtMs;
  int exhaustedCount = 0;
  int recoveredCount = 0;

  /// Есть ли открытый (ещё не восстановленный) эпизод отказа.
  bool get hasOpenFailureEpisode =>
      lastFailedAtMs != null &&
      (lastRecoveredAtMs == null || lastRecoveredAtMs! < lastFailedAtMs!);

  /// Требует ли аккаунт тихого восстановления при возврате сети/sync.
  bool get needsRecovery {
    if (status == PushSubscriptionStatus.loggedOut ||
        status == PushSubscriptionStatus.osDenied ||
        status == PushSubscriptionStatus.failedPermanent) {
      return false;
    }
    return status == PushSubscriptionStatus.failedTransient ||
        needsServerReconcile ||
        pendingDeleteTokens.isNotEmpty ||
        pendingDeleteHashes.isNotEmpty ||
        ambiguousTokens.isNotEmpty ||
        (desiredToken != null && confirmedToken != desiredToken);
  }

  /// Санитизированный снимок для `Monitoring.collectPushAccounts` (AC #4).
  /// Никаких сырых токенов, `pushkey`, `room_id`, `event_id` или PII.
  Map<String, Object?> toReportMap() => {
    'status': status.wireName,
    'generation': generation,
    if (lastEpisodeId != null) 'last_episode_id': lastEpisodeId,
    if (lastFailedAtMs != null) 'last_failed_at_ms': lastFailedAtMs,
    if (lastRecoveredAtMs != null) 'last_recovered_at_ms': lastRecoveredAtMs,
    'exhausted_count': exhaustedCount,
    'recovered_count': recoveredCount,
    'pending_cleanup':
        pendingDeleteTokens.length +
        pendingDeleteHashes.length +
        ambiguousTokens.length,
    'needs_reconcile': needsServerReconcile,
  };
}

/// Сериализованный менеджер подписок per-client (LABA-3363):
/// 1. Исключает параллельные `GET/POST/DELETE /pushers` внутри одного аккаунта.
/// 2. Выход (`invalidateForLogout`) немедленно увеличивает поколение ДО первого
///    `await` и запоминает `loggedOutSessionKey`, запрещая позднему callback
///    токена самовольно сбрасывать logout до явного [beginSession].
/// 3. Атомарно резервирует попытки авто-восстановления ([tryReserveRecovery])
///    ДО первого `await`, исключая обход бюджета конкурентными сигналами.
/// 4. Эпизоды и хэши ожидающей очистки сохраняются в `SharedPreferences` по
///    устойчивой идентичности `(clientName, userId, deviceId)`.
class PushSubscriptionManager {
  PushSubscriptionManager({int Function()? clock})
    : _clock = clock ?? (() => DateTime.now().millisecondsSinceEpoch);

  static const int maxRecoveryCyclesPerEpisode = 3;
  static const Duration recoveryCooldown = Duration(seconds: 15);
  static const Duration maxRetryAfter = Duration(minutes: 5);
  static const String _prefsPrefix = 'push_sub_episode_v2.';
  static final RegExp _episodeIdRe = RegExp(r'^[0-9a-f]{8}$');
  static final RegExp _hash128Re = RegExp(r'^[0-9a-f]{32}$');

  final int Function() _clock;
  final Map<String, PushSubscriptionState> _states = {};
  final Map<String, Future<void>> _chains = {};
  final Map<String, Future<void>> _loadFutures = {};

  int get nowMs => _clock();

  static String sessionKeyFor(Client client) =>
      '${client.userID ?? ''}|${client.deviceID ?? ''}|'
      '${PushJournal.hash8(client.accessToken ?? '')}';

  PushSubscriptionState stateFor(Client client) {
    final name = client.clientName;
    final state = _states.putIfAbsent(
      name,
      () => PushSubscriptionState(clientName: name),
    );
    final uid = client.userID;
    final did = client.deviceID;
    if (uid != null &&
        ((state.userId != null && state.userId != uid) ||
            (state.deviceId != null &&
                did != null &&
                state.deviceId != did))) {
      // Новый пользователь или устройство на том же clientName (P2-2):
      // полностью очищаем состояние и историю предыдущей идентичности.
      state.generation++;
      state
        ..userId = uid
        ..deviceId = did
        ..loggedOutSessionKey = null
        ..status = PushSubscriptionStatus.unknown
        ..desiredToken = null
        ..desiredGatewayUrl = null
        ..useDeviceSpecificAppId = false
        ..confirmedToken = null
        ..pendingDeleteTokens.clear()
        ..pendingDeleteHashes.clear()
        ..ambiguousTokens.clear()
        ..ownedTokens.clear()
        ..needsServerReconcile = false
        ..inFlight = false
        ..recoveryInFlight = false
        ..pendingRecovery = false
        ..recoveryCyclesInEpisode = 0
        ..lastRecoveryAttemptMs = null
        ..lastEpisodeId = null
        ..lastFailedAtMs = null
        ..lastRecoveredAtMs = null
        ..exhaustedCount = 0
        ..recoveredCount = 0;
    } else if (uid != null) {
      state.userId ??= uid;
      state.deviceId ??= did;
    }
    return state;
  }

  PushSubscriptionState? existingState(String clientName) =>
      _states[clientName];

  /// Полная синхронная инвалидация UnifiedPush-цели при `onUnregistered`
  /// (B2): инкрементирует поколение, сбрасывает `desiredToken`/`needsRecovery`
  /// и блокирует повторную регистрацию отозванного endpoint на восстановлении сети.
  int clearUnifiedPushDesired(Client client, {String? revokedEndpoint}) {
    final state = stateFor(client);
    state.generation++;
    if (state.useDeviceSpecificAppId ||
        (revokedEndpoint != null &&
            revokedEndpoint.isNotEmpty &&
            state.desiredToken == revokedEndpoint)) {
      state
        ..desiredToken = null
        ..desiredGatewayUrl = null
        ..useDeviceSpecificAppId = false
        ..pendingRecovery = false
        ..recoveryInFlight = false
        ..recoveryCyclesInEpisode = 0
        ..needsServerReconcile = false;
      if (state.status != PushSubscriptionStatus.loggedOut &&
          state.status != PushSubscriptionStatus.osDenied) {
        state.status = PushSubscriptionStatus.unknown;
      }
      if (revokedEndpoint != null && revokedEndpoint.isNotEmpty) {
        state.pendingDeleteTokens.add(revokedEndpoint);
        state.pendingDeleteHashes.add(PushJournal.hash128(revokedEndpoint));
      }
    }
    return state.generation;
  }

  /// Явное открытие новой залогиненной сессии на подтверждённом
  /// `LoginState.loggedIn` (P0-1). Не снимает logout для той же отозванной
  /// сессии (`sessionKey == loggedOutSessionKey`).
  void beginSession(Client client) {
    if (!client.isLogged()) return;
    final state = stateFor(client);
    final key = sessionKeyFor(client);
    if (state.loggedOutSessionKey != null && state.loggedOutSessionKey == key) {
      return;
    }
    if (state.status == PushSubscriptionStatus.loggedOut) {
      state.generation++;
      state
        ..status = PushSubscriptionStatus.unknown
        ..loggedOutSessionKey = null
        ..pendingRecovery = false
        ..recoveryInFlight = false
        ..recoveryCyclesInEpisode = 0;
    }
  }

  /// Проверить, заблокирован ли клиент активным/завершённым logout.
  bool isLoggedOutSession(Client client) {
    if (!client.isLogged()) return true;
    final state = existingState(client.clientName);
    if (state == null) return false;
    if (state.status == PushSubscriptionStatus.loggedOut) return true;
    final key = sessionKeyFor(client);
    return state.loggedOutSessionKey != null &&
        state.loggedOutSessionKey == key;
  }

  /// Выполнить мутацию подписки строго последовательно для [clientName].
  Future<T> runSerialized<T>(
    String clientName,
    Future<T> Function() action,
  ) {
    final prev = _chains[clientName] ?? Future<void>.value();
    final completer = Completer<T>();
    final next = prev.then<void>((_) async {
      try {
        completer.complete(await action());
      } catch (e, s) {
        completer.completeError(e, s);
      }
    });
    _chains[clientName] = next.catchError((Object _, StackTrace _) {});
    return completer.future;
  }

  /// Классификация ошибки `postPusher`: временная (сеть/5xx/429), отзыв сессии,
  /// постоянный 4xx отказ сервера или неизвестная программная ошибка (P2-3).
  static PusherErrorKind classifyError(
    Object error, {
    required bool clientLoggedIn,
    required bool Function(Object) isTransientNetworkOrServer,
  }) {
    if (!clientLoggedIn) return PusherErrorKind.sessionRevoked;
    if (error is MatrixException) {
      if (error.error == MatrixError.M_UNKNOWN_TOKEN ||
          error.response?.statusCode == 401) {
        return PusherErrorKind.sessionRevoked;
      }
      final code = error.response?.statusCode;
      if (error.error == MatrixError.M_LIMIT_EXCEEDED ||
          code == 429 ||
          (code != null && code >= 500)) {
        return PusherErrorKind.transient;
      }
      return PusherErrorKind.permanent;
    }
    if (isTransientNetworkOrServer(error)) {
      return PusherErrorKind.transient;
    }
    return PusherErrorKind.unknown;
  }

  /// Извлечь серверный `retry_after_ms` для 429 (`M_LIMIT_EXCEEDED`), с верхней
  /// границей [maxRetryAfter].
  static Duration? retryAfter(Object error) {
    if (error is! MatrixException) return null;
    final rawMs = error.raw['retry_after_ms'];
    final ms = rawMs is num ? rawMs.toInt() : null;
    if (ms == null || ms <= 0) return null;
    final clamped = ms > maxRetryAfter.inMilliseconds
        ? maxRetryAfter.inMilliseconds
        : ms;
    return Duration(milliseconds: clamped);
  }

  /// Зафиксировать новый желаемый токен. Возвращает новое/текущее поколение
  /// либо `-1`, если клиент находится в состоянии `loggedOut` (P0-1: этот метод
  /// НИКОГДА сам не сбрасывает logout!).
  int setDesiredToken(
    Client client,
    String token, {
    Iterable<String> extraRetiredTokens = const [],
    String? gatewayUrl,
    bool? useDeviceSpecificAppId,
  }) {
    final state = stateFor(client);
    if (isLoggedOutSession(client)) {
      return -1;
    }
    final previous = state.desiredToken;
    var bumped = false;
    if (previous != null && previous != token) {
      state.pendingDeleteTokens.add(previous);
      state.pendingDeleteHashes.add(PushJournal.hash128(previous));
      state.needsServerReconcile = true;
      state.generation++;
      bumped = true;
    }
    for (final old in extraRetiredTokens) {
      if (old.isNotEmpty && old != token) {
        state.pendingDeleteTokens.add(old);
        state.pendingDeleteHashes.add(PushJournal.hash128(old));
      }
    }
    // Если вернулся прежний токен (T1 -> T2 -> T1), его нельзя удалять!
    final tokenHash128 = PushJournal.hash128(token);
    state.pendingDeleteTokens.remove(token);
    state.pendingDeleteHashes.remove(tokenHash128);
    state.ambiguousTokens.remove(token);
    state.desiredToken = token;
    if (gatewayUrl != null && gatewayUrl.isNotEmpty) {
      state.desiredGatewayUrl = gatewayUrl;
    }
    if (useDeviceSpecificAppId != null) {
      state.useDeviceSpecificAppId = useDeviceSpecificAppId;
    }
    state.ownedTokens.add(token);
    if (!bumped && state.generation == 0) {
      state.generation = 1;
    }
    return state.generation;
  }

  /// Синхронная инвалидация при выходе из аккаунта (ДО первого `await`).
  void invalidateForLogout(Client client) {
    final state = stateFor(client);
    state.generation++;
    state
      ..loggedOutSessionKey = sessionKeyFor(client)
      ..status = PushSubscriptionStatus.loggedOut
      ..desiredToken = null
      ..pendingRecovery = false
      ..recoveryInFlight = false
      ..recoveryCyclesInEpisode = 0;
    if (state.confirmedToken != null) {
      state.pendingDeleteTokens.add(state.confirmedToken!);
      state.pendingDeleteHashes.add(PushJournal.hash128(state.confirmedToken!));
      state.confirmedToken = null;
    }
    unawaited(persistEpisode(client, state));
  }

  /// Зафиксировать запрет уведомлений на уровне ОС: прекращает авто-подписку.
  void markOsDenied(Client client) {
    final state = stateFor(client);
    if (state.status == PushSubscriptionStatus.loggedOut) return;
    state.generation++;
    state
      ..status = PushSubscriptionStatus.osDenied
      ..pendingRecovery = false
      ..recoveryInFlight = false
      ..recoveryCyclesInEpisode = 0;
    unawaited(persistEpisode(client, state));
  }

  /// Разрешение ОС снова включено пользователем — снимаем `osDenied`.
  void clearOsDenied(Client client) {
    final state = stateFor(client);
    if (state.status == PushSubscriptionStatus.osDenied) {
      state
        ..status = PushSubscriptionStatus.unknown
        ..needsServerReconcile = true;
    }
  }

  /// Успешная регистрация/подтверждение токена на сервере.
  void markRegistered(Client client, String token, {required int generation}) {
    final state = stateFor(client);
    if (state.generation != generation || isLoggedOutSession(client)) {
      return;
    }
    final wasOpenFailure = state.hasOpenFailureEpisode;
    final tokenHash128 = PushJournal.hash128(token);
    state
      ..status = PushSubscriptionStatus.registered
      ..confirmedToken = token
      ..ownedTokens.add(token)
      ..pendingDeleteTokens.remove(token)
      ..pendingDeleteHashes.remove(tokenHash128)
      ..ambiguousTokens.remove(token)
      ..recoveryCyclesInEpisode = 0;
    if (wasOpenFailure) {
      state.recoveredCount++;
      state.lastRecoveredAtMs = nowMs;
    }
    unawaited(persistEpisode(client, state));
  }

  /// Зафиксировать неоднозначный результат `POST` (сеть/таймаут — сервер мог
  /// успеть записать этот токен): требует повторной сверки и сохраняется в prefs.
  void markAmbiguousPost(Client client, String token) {
    final state = stateFor(client);
    state.ambiguousTokens.add(token);
    state.needsServerReconcile = true;
    if (state.desiredToken != token) {
      state.pendingDeleteTokens.add(token);
      state.pendingDeleteHashes.add(PushJournal.hash128(token));
    }
    unawaited(persistEpisode(client, state));
  }

  /// Исчерпание попыток регистрации (временный отказ сети/5xx/429).
  void markExhausted(Client client, {required int generation}) {
    final state = stateFor(client);
    if (state.generation != generation ||
        state.status == PushSubscriptionStatus.loggedOut ||
        state.status == PushSubscriptionStatus.osDenied) {
      return;
    }
    if (!state.hasOpenFailureEpisode) {
      state.lastEpisodeId = _newEpisodeId();
    }
    state.exhaustedCount++;
    state
      ..status = PushSubscriptionStatus.failedTransient
      ..lastFailedAtMs = nowMs
      ..needsServerReconcile = true;
    unawaited(persistEpisode(client, state));
  }

  /// Постоянный 4xx отказ сервера.
  void markPermanentFailure(Client client, {required int generation}) {
    final state = stateFor(client);
    if (state.generation != generation ||
        state.status == PushSubscriptionStatus.loggedOut ||
        state.status == PushSubscriptionStatus.osDenied) {
      return;
    }
    if (!state.hasOpenFailureEpisode) {
      state.lastEpisodeId = _newEpisodeId();
    }
    state
      ..status = PushSubscriptionStatus.failedPermanent
      ..lastFailedAtMs = nowMs;
    unawaited(persistEpisode(client, state));
  }

  /// Оставшееся время cooldown для восстановления (null, если cooldown не активен).
  Duration? recoveryCooldownRemaining(Client client) {
    final state = stateFor(client);
    final last = state.lastRecoveryAttemptMs;
    if (last == null) return null;
    final elapsed = nowMs - last;
    if (elapsed >= 0 && elapsed < recoveryCooldown.inMilliseconds) {
      return Duration(milliseconds: recoveryCooldown.inMilliseconds - elapsed);
    }
    return null;
  }

  /// Проверка бюджета и cooldown без захвата замка (для тестов и диагностики).
  bool canAttemptRecovery(Client client, {bool ignoreCooldown = false}) {
    final state = stateFor(client);
    if (isLoggedOutSession(client) || !state.needsRecovery) return false;
    if (state.recoveryInFlight) return false;
    if (state.recoveryCyclesInEpisode >= maxRecoveryCyclesPerEpisode) {
      return false;
    }
    if (!ignoreCooldown) {
      final rem = recoveryCooldownRemaining(client);
      if (rem != null) {
        state.pendingRecovery = true;
        return false;
      }
    }
    return true;
  }

  /// Атомарно (синхронно ДО первого `await`) резервирует попытку восстановления
  /// (P1-1 / P1-2):
  /// - если идёт `inFlight` или `recoveryInFlight`, запоминает `pendingRecovery`
  ///   чтобы не потерять сигнал сети, пришедший до `markExhausted`;
  /// - если активен cooldown, ставит `pendingRecovery` и возвращает `retryAfter`
  ///   для одного отменяемого таймера;
  /// - иначе синхронно занимает `recoveryInFlight` и списывает 1 цикл бюджета.
  ({bool reserved, Duration? retryAfter}) tryReserveRecovery(
    Client client, {
    bool ignoreCooldown = false,
  }) {
    final state = stateFor(client);
    if (isLoggedOutSession(client) ||
        state.status == PushSubscriptionStatus.osDenied ||
        state.status == PushSubscriptionStatus.failedPermanent) {
      return (reserved: false, retryAfter: null);
    }
    if (state.inFlight || state.recoveryInFlight) {
      state.pendingRecovery = true;
      return (reserved: false, retryAfter: null);
    }
    if (!state.needsRecovery) {
      return (reserved: false, retryAfter: null);
    }
    if (state.recoveryCyclesInEpisode >= maxRecoveryCyclesPerEpisode) {
      return (reserved: false, retryAfter: null);
    }
    if (!ignoreCooldown) {
      final rem = recoveryCooldownRemaining(client);
      if (rem != null) {
        state.pendingRecovery = true;
        return (reserved: false, retryAfter: rem);
      }
    }
    state.recoveryCyclesInEpisode++;
    state
      ..recoveryInFlight = true
      ..lastRecoveryAttemptMs = nowMs
      ..pendingRecovery = false;
    return (reserved: true, retryAfter: null);
  }

  /// Освободить замок восстановления в `finally`.
  void releaseRecovery(Client client) {
    final state = existingState(client.clientName);
    if (state != null) {
      state.recoveryInFlight = false;
    }
  }

  void noteRecoveryStarted(Client client) {
    final state = stateFor(client);
    state.recoveryCyclesInEpisode++;
    state
      ..lastRecoveryAttemptMs = nowMs
      ..pendingRecovery = false;
  }

  /// Снимок подписок для `Monitoring.collectPushAccounts`.
  Map<String, Map<String, Object?>> reportSnapshots() => {
    for (final e in _states.entries) e.key: e.value.toReportMap(),
  };

  /// Загрузить сохранённый эпизод из `SharedPreferences` (общая `Future` для
  /// конкурентных вызовов — P0-2; ключ по устойчивой идентичности — P2-2).
  Future<void> loadPersistedEpisode(Client client) {
    final key = _prefsKey(client);
    return _loadFutures.putIfAbsent(
      key,
      () => _loadPersistedEpisodeImpl(client, key),
    );
  }

  Future<void> _loadPersistedEpisodeImpl(Client client, String key) async {
    final state = stateFor(client);
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(key);
      if (raw == null || raw.isEmpty) return;
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return;
      final ep = decoded['last_episode_id'];
      if (ep is String && _episodeIdRe.hasMatch(ep)) {
        state.lastEpisodeId ??= ep;
      }
      if (decoded['last_failed_at_ms'] case final int v when v > 0) {
        state.lastFailedAtMs ??= v;
      }
      if (decoded['last_recovered_at_ms'] case final int v when v > 0) {
        state.lastRecoveredAtMs ??= v;
      }
      if (decoded['exhausted_count'] case final int v when v > 0) {
        if (state.exhaustedCount < v) state.exhaustedCount = v;
      }
      if (decoded['recovered_count'] case final int v when v > 0) {
        if (state.recoveredCount < v) state.recoveredCount = v;
      }
      if (decoded['needs_reconcile'] == true) {
        state.needsServerReconcile = true;
      }
      final hashes = decoded['pending_delete_hashes'];
      if (hashes is List) {
        for (final h in hashes) {
          if (h is String && _hash128Re.hasMatch(h)) {
            state.pendingDeleteHashes.add(h);
          }
        }
      }
      if (state.status == PushSubscriptionStatus.unknown &&
          decoded['status'] is String) {
        final restored = PushSubscriptionStatus.fromWire(
          decoded['status'] as String,
        );
        // После перезапуска старый `loggedOut` не блокирует новый залогиненный клиент.
        if (restored != PushSubscriptionStatus.loggedOut || !client.isLogged()) {
          state.status = restored;
        }
      }
    } catch (_) {
      // Повреждённый кэш телеметрии не влияет на регистрацию пушей.
    }
  }

  Future<void> persistEpisode(
    Client client,
    PushSubscriptionState state,
  ) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final hashes = <String>{
        ...state.pendingDeleteHashes,
        for (final t in state.pendingDeleteTokens) PushJournal.hash128(t),
        for (final t in state.ambiguousTokens)
          if (t != state.desiredToken) PushJournal.hash128(t),
      };
      await prefs.setString(
        _prefsKey(client),
        jsonEncode({
          'status': state.status.wireName,
          if (state.lastEpisodeId != null)
            'last_episode_id': state.lastEpisodeId,
          if (state.lastFailedAtMs != null)
            'last_failed_at_ms': state.lastFailedAtMs,
          if (state.lastRecoveredAtMs != null)
            'last_recovered_at_ms': state.lastRecoveredAtMs,
          'exhausted_count': state.exhaustedCount,
          'recovered_count': state.recoveredCount,
          'needs_reconcile': state.needsServerReconcile,
          if (hashes.isNotEmpty) 'pending_delete_hashes': hashes.toList(),
        }),
      );
    } catch (_) {}
  }

  static String _prefsKey(Client client) {
    final identity =
        '${client.clientName}|${client.userID ?? ''}|${client.deviceID ?? ''}';
    return '$_prefsPrefix${PushJournal.hash128(identity)}';
  }

  static String _newEpisodeId() {
    final rng = Random.secure();
    return List.generate(
      4,
      (_) => rng.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
  }

  /// Санитизация словаря `subscription` перед включением в `push_report`.
  static Map<String, Object?>? sanitizeSubscriptionForReport(Object? raw) {
    if (raw is! Map) return null;
    final status = raw['status'];
    if (status is! String ||
        !const {
          'unknown',
          'registered',
          'failed_transient',
          'failed_permanent',
          'os_denied',
          'logged_out',
        }.contains(status)) {
      return null;
    }
    final out = <String, Object?>{'status': status};
    for (final key in const [
      'generation',
      'exhausted_count',
      'recovered_count',
      'pending_cleanup',
    ]) {
      final v = raw[key];
      if (v is int && v >= 0 && v <= 1000000) out[key] = v;
    }
    for (final key in const ['last_failed_at_ms', 'last_recovered_at_ms']) {
      final v = raw[key];
      if (v is int && v > 0) out[key] = v;
    }
    final ep = raw['last_episode_id'];
    if (ep is String && _episodeIdRe.hasMatch(ep)) {
      out['last_episode_id'] = ep;
    }
    if (raw['needs_reconcile'] is bool) {
      out['needs_reconcile'] = raw['needs_reconcile'];
    }
    return out;
  }
}

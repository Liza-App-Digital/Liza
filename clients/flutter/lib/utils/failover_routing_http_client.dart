import 'dart:async';
import 'dart:convert';
import 'dart:io' show HttpException, SocketException, TlsException;

import 'package:flutter/foundation.dart';

import 'package:http/http.dart' as http;
import 'package:matrix/matrix.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/config/app_config.dart';
import 'package:liza/utils/custom_http_client.dart';
import 'package:liza/utils/journey.dart';
import 'package:liza/utils/mirror_manifest.dart';
import 'package:liza/utils/net_error_class.dart';

/// Режим переключения контура (для скрытого QA/debug-меню; для обычных
/// пользователей всегда [auto]).
enum ContourModeOverride { auto, forcePrimary, forceMirror }

/// Один кандидат на зеркальный хост из упорядоченного списка контуров.
typedef MirrorCandidate = ({String contourId, String host});

/// Откуда брать запасной адрес хоста (LABA-3213/3214).
///
/// Источник истины — верифицированный [MirrorManifestStore] (встроенный дефолт
/// с контурами по приоритету: 1. `vk-w-liza-ru` `*.w.liza.ru`, 2. живой
/// `selectel-hc-alias` `prod.hc.liza.ru` + Ed25519-подписанный `mirrors.json`
/// из `version-gate` или bootstrap S3). В тестах подменяется через [override].
abstract final class EndpointSource {
  @visibleForTesting
  static Map<String, String>? override;

  static const String _overrideContourId = '_override';

  /// Все зеркальные кандидаты для [host] в порядке приоритета контуров.
  static List<MirrorCandidate> aliasesFor(String host) {
    final ov = override;
    if (ov != null) {
      final mapped = ov[host];
      return mapped == null
          ? const []
          : [(contourId: _overrideContourId, host: mapped)];
    }
    final out = <MirrorCandidate>[];
    final seen = <String>{};
    for (final contour in MirrorManifestStore.instance.current.orderedContours) {
      final mapped = contour.mirrorFor(host);
      if (mapped != null && seen.add(mapped)) {
        out.add((contourId: contour.id, host: mapped));
      }
    }
    return out;
  }

  /// Активное зеркало для [host]: если контур уже закреплён на конкретном
  /// [contourId] — берём адрес из него; иначе — из наиболее приоритетного
  /// контура.
  static String? aliasFor(String host, {String? contourId}) {
    final ov = override;
    if (ov != null) return ov[host];
    final activeId = contourId ?? FailoverState.activeContourId;
    if (activeId != null) {
      return MirrorManifestStore.instance.current
          .contourById(activeId)
          ?.mirrorFor(host);
    }
    final candidates = aliasesFor(host);
    return candidates.isEmpty ? null : candidates.first.host;
  }

  /// SNI-алиас на том же edge Selectel (для `NetSnapshotProbe`, проверяющего
  /// фильтрацию SNI на IP Selectel, а не на отдельном IP VK Cloud).
  static String? sameEdgeAliasFor(String host) =>
      override?[host] ?? AppConfig.homeserverAliases[host];

  /// URL лёгкой пробы для кандидата [candidate].
  static Uri probeUriForCandidate(MirrorCandidate candidate) {
    if (override == null) {
      final raw = MirrorManifestStore.instance.current
          .contourById(candidate.contourId)
          ?.probeUrl;
      if (raw != null) {
        final uri = Uri.tryParse(raw);
        if (uri != null && uri.scheme == 'https') return uri;
      }
    }
    return Uri.https(candidate.host, '/_matrix/client/versions');
  }

  /// Является ли [targetHost] доверенным зеркалом [primaryHost] согласно
  /// встроенному или Ed25519-подписанному манифесту.
  static bool isVerifiedMirrorOf(String targetHost, String primaryHost) {
    final target = targetHost.toLowerCase();
    final primary = primaryHost.toLowerCase();
    for (final c in aliasesFor(primary)) {
      if (c.host.toLowerCase() == target) return true;
    }
    for (final c in MirrorManifestStore.instance.current.contours) {
      if (c.mirrorFor(primary)?.toLowerCase() == target) return true;
    }
    return false;
  }

  /// Принадлежит ли [host] любому верифицированному зеркальному контуру.
  static bool isKnownMirrorHost(String host) {
    final h = host.toLowerCase();
    final ov = override;
    if (ov != null) {
      return ov.values.any((v) => v.toLowerCase() == h);
    }
    return MirrorManifestStore.instance.current.contours.any(
      (c) => c.ownsMirrorHost(h),
    );
  }

  /// Текущий эффективный URI с учётом активного контура (для `E2eeMediaProxy`
  /// и прямых потоков, идущих мимо `package:http`).
  static Uri effectiveUri(Uri uri) {
    if (!AppConfig.hostFailoverEnabled) return uri;
    if (!FailoverState.onAlias(uri.host)) return uri;
    final alias = aliasFor(uri.host);
    if (alias == null) return uri;
    return uri.replace(host: alias);
  }

  /// Плоская карта `канонический хост -> зеркальный хост` для синхронизации в
  /// нативные расширения (iOS/macOS App Group NSE).
  static Map<String, String> resolvedMirrorMap([
    Iterable<String> extraHosts = const [],
  ]) {
    final ov = override;
    if (ov != null) return Map<String, String>.from(ov);
    final activeId = FailoverState.activeContourId;
    final contour = activeId != null
        ? MirrorManifestStore.instance.current.contourById(activeId) ??
              MirrorManifestStore.instance.current.primaryContour
        : MirrorManifestStore.instance.current.primaryContour;
    if (contour == null) return const {};
    return contour.resolvedMapFor(extraHosts);
  }
}

/// Состояние активного контура маршрутизации (обычный Selectel ↔ белый контур).
///
/// Живёт в статике: HTTP-клиенты пересоздаются (`_refreshHttpClients` на смене
/// сети), а липкость контура должна пережить пересоздание.
abstract final class FailoverState {
  static const String modeOverridePrefsKey = 'liza.contour.mode_override.v1';

  /// Сколько держимся зеркального контура без принудительного сброса.
  static const stickyFor = Duration(minutes: 10);

  /// Не чаще этого фоново проверяем, ожил ли основной контур Selectel.
  static const probeEvery = Duration(minutes: 1);

  static const probeTimeout = Duration(seconds: 5);

  /// Задержка до параллельной пробы зеркала при зависшем connect/TLS
  /// (режимы 1.1 DROP и 1.4 TLS-hang: укладываемся в бюджет `≤ 8 с`).
  @visibleForTesting
  static Duration staggerDelay = const Duration(seconds: 3);

  @visibleForTesting
  static Duration staggerProbeTimeout = const Duration(seconds: 3);

  @visibleForTesting
  static int Function() clock = () => DateTime.now().millisecondsSinceEpoch;

  /// Проба основного хоста; подменяется в тестах.
  @visibleForTesting
  static Future<bool> Function(String host) probePrimary = _probePrimary;

  /// Проба зеркального хоста для staggered probe; подменяется в тестах.
  @visibleForTesting
  static Future<bool> Function(String aliasHost) probeMirror = _probeMirror;

  /// Колбэк смены активного режима (например, синк в App Group NSE).
  static VoidCallback? onStateChanged;

  static ContourModeOverride _modeOverride = ContourModeOverride.auto;
  static ContourModeOverride get modeOverride => _modeOverride;

  /// Контурная липкость: помним, какой именно контур ответил
  /// (например `vk-w-liza-ru` или `selectel-hc-alias`).
  static int? _contourStickyUntil;
  static String? _activeContourId;
  static String? _lastPrimaryHost;
  static int _lastProbeAt = 0;
  static Future<bool>? _probingPrimary;
  static final Map<String, Future<bool>> _probingMirrors = {};
  static final Set<String> _bothDown = {};

  /// На Web, если приложение открыто с зеркального origin (`web.w.liza.ru`),
  /// фиксируем сессию на соответствующем зеркальном контуре.
  static String? _webLockedContourId;
  static bool get isWebMirrorActive => _webLockedContourId != null;

  /// Идентификатор активного зеркального контура (null, если на основном).
  static String? get activeContourId {
    if (_modeOverride == ContourModeOverride.forcePrimary) return null;
    if (_webLockedContourId != null) return _webLockedContourId;
    if (_modeOverride == ContourModeOverride.forceMirror) {
      return _activeContourId ??
          MirrorManifestStore.instance.current.primaryContour?.id;
    }
    final until = _contourStickyUntil;
    if (until == null) return null;
    if (clock() < until) return _activeContourId;
    _contourStickyUntil = null;
    _activeContourId = null;
    return null;
  }

  /// Загрузить скрытый QA/debug override из SharedPreferences.
  static Future<void> loadModeOverride({SharedPreferences? prefs}) async {
    try {
      final p = prefs ?? await SharedPreferences.getInstance();
      final raw = p.getString(modeOverridePrefsKey);
      _modeOverride = switch (raw) {
        'forcePrimary' => ContourModeOverride.forcePrimary,
        'forceMirror' => ContourModeOverride.forceMirror,
        _ => ContourModeOverride.auto,
      };
    } catch (_) {}
  }

  /// Изменить режим из скрытого QA/debug меню.
  static Future<void> setModeOverride(
    ContourModeOverride mode, {
    SharedPreferences? prefs,
  }) async {
    final prevMirror = isOnMirror;
    _modeOverride = mode;
    if (mode == ContourModeOverride.forcePrimary) {
      _contourStickyUntil = null;
      _activeContourId = null;
    }
    try {
      final p = prefs ?? await SharedPreferences.getInstance();
      if (mode == ContourModeOverride.auto) {
        await p.remove(modeOverridePrefsKey);
      } else {
        await p.setString(modeOverridePrefsKey, mode.name);
      }
    } catch (_) {}
    final nowMirror = isOnMirror;
    if (prevMirror != nowMirror) {
      _recordSwitch(
        nowMirror ? 'to_mirror' : 'to_primary',
        reason: 'manual',
        forced: true,
      );
      onStateChanged?.call();
    }
  }

  /// Определение зеркального Web-origin при старте Flutter Web
  /// (например `https://web.w.liza.ru`).
  static bool bootstrapWebOrigin([String? hostOverride]) {
    final host = (hostOverride ?? (kIsWeb ? Uri.base.host : '')).toLowerCase();
    if (host.isEmpty) return false;
    final contour = MirrorManifestStore.instance.current.contourForWebOrigin(
      host,
    );
    if (contour == null) return false;
    _webLockedContourId = contour.id;
    Logs().i(
      '[failover] Web открыт с зеркала $host — активен контур ${contour.id}',
    );
    return true;
  }

  /// Текущее состояние контура (для телеметрии и UI отладки).
  static bool get isOnMirror {
    if (_modeOverride == ContourModeOverride.forcePrimary) return false;
    if (_modeOverride == ContourModeOverride.forceMirror) return true;
    if (_webLockedContourId != null) return true;
    final until = _contourStickyUntil;
    if (until == null) return false;
    if (clock() < until) return true;
    _contourStickyUntil = null;
    _activeContourId = null;
    return false;
  }

  /// Не ответил ни основной, ни запасной: адрес ни при чём, это сеть. Где
  /// ходят запросы, не меняем; в журнал — один раз на эпизод.
  static void bothDown(String host) {
    if (_bothDown.add(host)) {
      Logs().w('[failover] $host: не соединяются оба адреса');
    }
  }

  static void answered(String host) => _bothDown.remove(host);

  /// Запросы к [host] сейчас должны идти на зеркальный адрес активного контура.
  static bool onAlias(String host) {
    if (!isOnMirror) return false;
    final cid = activeContourId;
    if (cid != null && EndpointSource.override == null) {
      return EndpointSource.aliasFor(host, contourId: cid) != null;
    }
    return EndpointSource.aliasFor(host) != null;
  }

  static void stick(
    String host, {
    String? contourId,
    String reason = 'connect_fail',
    int? switchMs,
    String? errClass,
  }) {
    final wasOnMirror = isOnMirror;
    final resolvedCid =
        contourId ??
        EndpointSource.aliasesFor(host).firstOrNull?.contourId ??
        MirrorManifestStore.instance.current.primaryContour?.id;
    final changedContour = _activeContourId != resolvedCid;
    _contourStickyUntil = clock() + stickyFor.inMilliseconds;
    _activeContourId = resolvedCid;
    _lastPrimaryHost = host;
    if (!wasOnMirror || changedContour) {
      Logs().w(
        '[failover] $host недоступен для соединения — контур ${resolvedCid ?? "mirror"}',
      );
      if (!wasOnMirror) {
        _recordSwitch(
          'to_mirror',
          reason: reason,
          switchMs: switchMs,
          errClass: errClass,
        );
      }
      onStateChanged?.call();
    }
  }

  static void unstick(String host, {String reason = 'primary_probe'}) {
    if (_contourStickyUntil != null || _activeContourId != null) {
      _contourStickyUntil = null;
      _activeContourId = null;
      Logs().i('[failover] $host снова доступен — основной контур');
      _recordSwitch('to_primary', reason: reason);
      onStateChanged?.call();
    }
  }

  /// Пока на зеркале (в режиме `auto`) — фоновая проба основного контура,
  /// одна за раз и не чаще [probeEvery]. Успех возвращает запросы на Selectel.
  static void maybeProbePrimary(String host, {bool force = false}) {
    if (_modeOverride != ContourModeOverride.auto ||
        _webLockedContourId != null) {
      return;
    }
    final now = clock();
    if (_probingPrimary != null) return;
    if (!force && now - _lastProbeAt < probeEvery.inMilliseconds) return;
    _lastProbeAt = now;
    final target = _lastPrimaryHost ?? host;
    final reason = force ? 'net_change' : 'primary_probe';
    final probe = _probingPrimary = probePrimary(target);
    probe
        .then((ok) {
          if (ok) unstick(target, reason: reason);
        }, onError: (_) {})
        .whenComplete(() => _probingPrimary = null);
  }

  /// Вызывается при смене сети (Wi-Fi ↔ LTE): если сейчас на белом контуре,
  /// немедленно перепроверяем доступность Selectel, чтобы не залипать на VK.
  static void onNetworkChanged() {
    if (_modeOverride != ContourModeOverride.auto ||
        _webLockedContourId != null) {
      return;
    }
    if (!isOnMirror) return;
    final host = _lastPrimaryHost ?? 'synapse.liza.laba.prodamus.tech';
    maybeProbePrimary(host, force: true);
  }

  /// Single-flight проба одного зеркального хоста.
  static Future<bool> checkMirrorAlive(String aliasHost) {
    final existing = _probingMirrors[aliasHost];
    if (existing != null) return existing;
    final future = _probingMirrors[aliasHost] = probeMirror(aliasHost)
        .catchError((_) => false);
    future.whenComplete(() {
      if (identical(_probingMirrors[aliasHost], future)) {
        _probingMirrors.remove(aliasHost);
      }
    });
    return future;
  }

  /// Перебирает кандидатов в порядке приоритета и возвращает первый живой.
  static Future<MirrorCandidate?> findAliveCandidate(
    List<MirrorCandidate> candidates,
  ) async {
    for (final candidate in candidates) {
      final ok = await checkMirrorAlive(candidate.host);
      if (ok) return candidate;
    }
    return null;
  }

  static void _recordSwitch(
    String outcome, {
    required String reason,
    int? switchMs,
    String? errClass,
    bool forced = false,
  }) {
    try {
      Journey.record('contour_switch', outcome, {
        'reason': reason,
        'forced': forced,
        if (switchMs != null && switchMs >= 0) 'switch_ms': switchMs,
        if (errClass != null) 'err_class': errClass,
      });
    } catch (_) {}
  }

  /// Ответ `/_matrix/client/versions` подтверждает живой Matrix-хост, а не
  /// страницу-заглушку прокси/captive-portal или невалидный JSON (LABA-3372 P1-6).
  static bool isValidVersionsResponse(http.Response response) {
    if (response.statusCode != 200) return false;
    try {
      final decoded = jsonDecode(response.body);
      if (decoded is! Map<String, dynamic>) return false;
      final versions = decoded['versions'];
      return versions is List &&
          versions.isNotEmpty &&
          versions.every((v) => v is String && v.isNotEmpty);
    } catch (_) {
      return false;
    }
  }

  static Future<bool> _probePrimary(String host) async {
    final client = CustomHttpClient.probeTransport();
    try {
      final response = await client
          .get(Uri.https(host, '/_matrix/client/versions'))
          .timeout(probeTimeout);
      return isValidVersionsResponse(response);
    } catch (_) {
      return false;
    } finally {
      client.close();
    }
  }

  static Future<bool> _probeMirror(String aliasHost) async {
    final client = CustomHttpClient.probeTransport();
    try {
      final response = await client
          .get(Uri.https(aliasHost, '/_matrix/client/versions'))
          .timeout(staggerProbeTimeout);
      return isValidVersionsResponse(response);
    } catch (_) {
      return false;
    } finally {
      client.close();
    }
  }

  @visibleForTesting
  static void resetForTest() {
    _contourStickyUntil = null;
    _activeContourId = null;
    _lastPrimaryHost = null;
    _lastProbeAt = 0;
    _probingPrimary = null;
    _probingMirrors.clear();
    _bothDown.clear();
    _modeOverride = ContourModeOverride.auto;
    _webLockedContourId = null;
    onStateChanged = null;
    staggerDelay = const Duration(seconds: 3);
    staggerProbeTimeout = const Duration(seconds: 3);
    clock = () => DateTime.now().millisecondsSinceEpoch;
    probePrimary = _probePrimary;
    probeMirror = _probeMirror;
  }
}

/// Контурный роутер переключения «обычный Selectel ↔ белый контур VK Cloud»
/// (LABA-3210/3214; спеки `2026-12-18-voice-send-resilience-host-failover-design.md`
/// и `2026-12-25-laba-3210-whitelist-mode-design.md`).
///
/// Поддерживает упорядоченный список зеркальных контуров (приоритет 1:
/// `vk-w-liza-ru` `*.w.liza.ru`, приоритет 2: `selectel-hc-alias`
/// `prod.hc.liza.ru`): пока VK Cloud не настроен, сохраняется прежняя защита
/// от SNI-блокировки через `prod.hc.liza.ru`; как только `*.w.liza.ru`
/// поднимается, приоритет автоматически переходит на белый контур.
class FailoverRoutingHttpClient extends http.BaseClient {
  FailoverRoutingHttpClient(this._inner, {bool? enabled})
    : _enabledOverride = enabled;

  final http.Client _inner;
  final bool? _enabledOverride;

  bool get _isEnabled =>
      _enabledOverride ??
      (AppConfig.hostFailoverEnabled &&
          (!kIsWeb || FailoverState.isWebMirrorActive));

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final host = request.url.host;
    final candidates = _isEnabled ? EndpointSource.aliasesFor(host) : const <MirrorCandidate>[];
    if (candidates.isEmpty) return _inner.send(request);

    final override = FailoverState.modeOverride;
    if (override == ContourModeOverride.forcePrimary) {
      return _inner.send(request);
    }
    if (override == ContourModeOverride.forceMirror ||
        FailoverState.isWebMirrorActive) {
      final target = EndpointSource.aliasFor(host) ?? candidates.first.host;
      return _inner.send(_copy(request, target, request.finalize()));
    }

    final body = _ReplayableBody(request.finalize());
    final viaAlias = FailoverState.onAlias(host);
    if (viaAlias) FailoverState.maybeProbePrimary(host);
    final startedAt = FailoverState.clock();

    if (!viaAlias && FailoverState.staggerDelay > Duration.zero) {
      return _sendPrimaryWithStagger(request, host, candidates, body, startedAt);
    }

    if (viaAlias) {
      final activeAlias = EndpointSource.aliasFor(host) ?? candidates.first.host;
      try {
        final response = await _inner.send(
          _copy(request, activeAlias, body.attempt()),
        );
        FailoverState.answered(host);
        return response;
      } catch (e) {
        if (!_safeToRetry(e, body)) {
          body.dispose();
          rethrow;
        }
        try {
          final response = await _inner.send(
            _copy(request, host, body.attempt()),
          );
          FailoverState.unstick(host, reason: 'mirror_down');
          FailoverState.answered(host);
          return response;
        } catch (e2) {
          body.dispose();
          if (isConnectFailure(e2)) FailoverState.bothDown(host);
          rethrow;
        }
      }
    }

    // Последовательный режим (staggerDelay == 0).
    try {
      final response = await _inner.send(_copy(request, host, body.attempt()));
      FailoverState.answered(host);
      return response;
    } catch (e) {
      if (!_safeToRetry(e, body)) {
        body.dispose();
        rethrow;
      }
      return _tryCandidatesAfterPrimaryFail(
        request,
        host,
        candidates,
        body,
        startedAt,
        e,
      );
    }
  }

  Future<http.StreamedResponse> _tryCandidatesAfterPrimaryFail(
    http.BaseRequest request,
    String host,
    List<MirrorCandidate> candidates,
    _ReplayableBody body,
    int startedAt,
    Object primaryError,
  ) async {
    var lastError = primaryError;
    StackTrace? lastStack;
    for (final candidate in candidates) {
      final switchDecisionMs = FailoverState.clock() - startedAt;
      try {
        final resp = await _inner.send(
          _copy(request, candidate.host, body.attempt()),
        );
        FailoverState.stick(
          host,
          contourId: candidate.contourId,
          reason: 'connect_fail',
          switchMs: switchDecisionMs,
          errClass: netErrorClass(primaryError),
        );
        FailoverState.answered(host);
        return resp;
      } catch (e, st) {
        lastError = e;
        lastStack = st;
        if (!_safeToRetry(e, body)) {
          body.dispose();
          rethrow;
        }
      }
    }
    body.dispose();
    if (isConnectFailure(lastError)) FailoverState.bothDown(host);
    if (lastStack != null) Error.throwWithStackTrace(lastError, lastStack);
    throw lastError;
  }

  /// Отправка на primary с отложенной гонкой (staggered probe): если за
  /// [FailoverState.staggerDelay] (3 с) соединение всё ещё не завершилось,
  /// параллельно пробуем зеркальные контуры по приоритету. На здоровом
  /// интернете таймер отменяется раньше 3 с и на зеркала уходит 0 запросов.
  Future<http.StreamedResponse> _sendPrimaryWithStagger(
    http.BaseRequest request,
    String host,
    List<MirrorCandidate> candidates,
    _ReplayableBody body,
    int startedAt,
  ) async {
    final primaryAbort = Completer<void>();
    final callerAbort = request is http.Abortable ? request.abortTrigger : null;
    if (callerAbort != null) {
      unawaited(
        callerAbort.then((_) {
          if (!primaryAbort.isCompleted) primaryAbort.complete();
        }, onError: (_) {}),
      );
    }

    final result = Completer<http.StreamedResponse>();
    var primaryDone = false;
    var switchedByStagger = false;

    final primaryFuture = _inner.send(
      _copy(request, host, body.attempt(), abortTrigger: primaryAbort.future),
    );

    final timer = Timer(FailoverState.staggerDelay, () async {
      if (primaryDone || result.isCompleted) return;
      if (!_safeForStaggerAbort(request, body)) return;

      // Штатный long-poll `/sync?timeout=30000&since=...` законно ждёт
      // события до 30 с при полностью здоровом primary (LABA-3372). Прежде чем
      // рвать такой запрос и уводить весь клиент на зеркало, проверяем сам
      // primary: если он отвечает `/versions` — long-poll жив, не трогаем.
      if (isLongPollSyncRequest(request)) {
        var primaryAlive = false;
        try {
          primaryAlive = await FailoverState.probePrimary(host);
        } catch (_) {}
        if (primaryAlive || primaryDone || result.isCompleted) return;
      }

      final alive = await FailoverState.findAliveCandidate(candidates);
      if (alive == null || primaryDone || result.isCompleted) return;
      if (!_safeForStaggerAbort(request, body)) return;

      switchedByStagger = true;
      final switchDecisionMs = FailoverState.clock() - startedAt;
      if (!primaryAbort.isCompleted) primaryAbort.complete();
      try {
        final resp = await _inner.send(
          _copy(request, alive.host, body.attempt()),
        );
        FailoverState.stick(
          host,
          contourId: alive.contourId,
          reason: 'staggered_probe',
          switchMs: switchDecisionMs,
          errClass: 'timeout',
        );
        FailoverState.answered(host);
        if (!result.isCompleted) result.complete(resp);
      } catch (e, st) {
        body.dispose();
        if (isConnectFailure(e)) FailoverState.bothDown(host);
        if (!result.isCompleted) result.completeError(e, st);
      }
    });

    unawaited(
      primaryFuture.then(
        (resp) {
          primaryDone = true;
          timer.cancel();
          if (switchedByStagger || result.isCompleted) {
            unawaited(resp.stream.drain<void>().catchError((_) {}));
            return;
          }
          FailoverState.answered(host);
          result.complete(resp);
        },
        onError: (Object e, StackTrace st) async {
          primaryDone = true;
          timer.cancel();
          if (switchedByStagger || result.isCompleted) return;
          if (!_safeToRetry(e, body)) {
            body.dispose();
            result.completeError(e, st);
            return;
          }
          try {
            final resp = await _tryCandidatesAfterPrimaryFail(
              request,
              host,
              candidates,
              body,
              startedAt,
              e,
            );
            if (!result.isCompleted) result.complete(resp);
          } catch (e2, st2) {
            if (!result.isCompleted) result.completeError(e2, st2);
          }
        },
      ),
    );

    return result.future;
  }

  /// Является ли запрос штатным long-poll `/sync` (с `timeout > 0` и `since`),
  /// который законно держит соединение открытым до 30 с на здоровом primary.
  @visibleForTesting
  static bool isLongPollSyncRequest(http.BaseRequest request) {
    if (request.method != 'GET') return false;
    if (!request.url.path.endsWith('/sync')) return false;
    final timeout = int.tryParse(request.url.queryParameters['timeout'] ?? '');
    final since = request.url.queryParameters['since'];
    return timeout != null && timeout > 0 && since != null && since.isNotEmpty;
  }

  /// Можно ли безопасно оборвать зависший primary и переотправить на зеркало
  /// по таймеру staggered probe (до получения ошибки от primary).
  static bool _safeForStaggerAbort(
    http.BaseRequest request,
    _ReplayableBody body,
  ) {
    if ((request.method == 'GET' || request.method == 'HEAD') &&
        body.replayable) {
      return true;
    }
    return !body.listened;
  }

  /// Повтор безопасен, когда запрос заведомо не дошёл до сервера.
  static bool _safeToRetry(Object e, _ReplayableBody body) {
    if (!isConnectFailure(e)) return false;
    if (!body.listened) return true;
    return (e is ConnectTimeoutException || isNativeNoConnect(e)) &&
        body.replayable;
  }

  /// Коды NSURLError, при которых соединение с сервером не установлено.
  static bool isNativeNoConnect(Object e) {
    final code = nsUrlErrorCode(e);
    if (code == null) return false;
    return code == -1003 ||
        code == -1004 ||
        code == -1006 ||
        (code <= -1200 && code >= -1206);
  }

  /// Отказ установить соединение: DNS, TCP, TLS-рукопожатие или
  /// `connectionTimeout`. Ответ сервера и отмена пользователем — не сюда.
  static bool isConnectFailure(Object e) =>
      e is! http.RequestAbortedException &&
      (e is SocketException ||
          e is TlsException ||
          e is HttpException ||
          e is TimeoutException ||
          e is http.ClientException);

  static http.BaseRequest _copy(
    http.BaseRequest request,
    String host,
    Stream<List<int>> body, {
    Future<void>? abortTrigger,
  }) {
    final trigger =
        abortTrigger ??
        (request is http.Abortable ? request.abortTrigger : null);
    final copy =
        _BodyRequest(
            request.method,
            request.url.replace(host: host),
            body,
            trigger,
          )
          ..headers.addAll(request.headers)
          ..followRedirects = request.followRedirects
          ..maxRedirects = request.maxRedirects
          ..persistentConnection = request.persistentConnection
          ..contentLength = request.contentLength;
    return copy;
  }

  @override
  void close() => _inner.close();
}

/// Тело запроса, которое можно отдать второй попытке (буфер ≤ 2 МБ).
class _ReplayableBody {
  _ReplayableBody(this._source);

  static const replayLimit = 2 * 1024 * 1024;

  final Stream<List<int>> _source;
  final List<List<int>> _read = [];
  int _readBytes = 0;
  bool _overflow = false;
  bool _done = false;
  bool listened = false;
  StreamSubscription<List<int>>? _sub;
  StreamController<List<int>>? _current;

  bool get replayable => !_overflow;

  Stream<List<int>> attempt() {
    _hold(true);
    final replay = listened;
    var paused = false;
    late final StreamController<List<int>> c;
    c = StreamController<List<int>>(
      sync: true,
      onListen: () {
        listened = true;
        if (replay) _read.forEach(c.add);
        if (_done) {
          c.close();
        } else if (_sub == null) {
          _sub = _source.listen(
            _onData,
            onError: (Object e, StackTrace st) => _current?.addError(e, st),
            onDone: () {
              _done = true;
              _current?.close();
            },
          );
        } else {
          _hold(false);
        }
      },
      onPause: () {
        paused = true;
        _sub?.pause();
      },
      onResume: () {
        paused = false;
        _sub?.resume();
      },
      onCancel: () {
        if (identical(_current, c)) _hold(true);
        if (paused) _sub?.resume();
      },
    );
    _current = c;
    return c.stream;
  }

  bool _held = false;

  void _hold(bool hold) {
    final sub = _sub;
    if (sub == null || hold == _held) return;
    _held = hold;
    hold ? sub.pause() : sub.resume();
  }

  void dispose() => _sub?.cancel();

  void _onData(List<int> chunk) {
    if (!_overflow) {
      _readBytes += chunk.length;
      if (_readBytes > replayLimit) {
        _overflow = true;
        _read.clear();
      } else {
        _read.add(chunk);
      }
    }
    _current?.add(chunk);
  }
}

/// Запрос с готовым потоком тела (как `_ProxyRequest` прогресса заливки).
class _BodyRequest extends http.BaseRequest implements http.Abortable {
  _BodyRequest(super.method, super.url, this._body, this.abortTrigger);

  final Stream<List<int>> _body;

  @override
  final Future<void>? abortTrigger;

  @override
  http.ByteStream finalize() {
    super.finalize();
    return http.ByteStream(_body);
  }
}

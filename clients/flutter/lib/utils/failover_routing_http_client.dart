import 'dart:async';
import 'dart:convert';
import 'dart:io' show HttpException, SocketException, TlsException;

import 'package:flutter/foundation.dart';

import 'package:http/http.dart' as http;
import 'package:matrix/matrix.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/config/app_config.dart';
import 'package:liza/utils/background_http_request.dart';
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

  /// Активное зеркало для [host]: учитывает асимметричный контур (глобальный
  /// Matrix-контур или локальный контур вспомогательного хоста); при отсутствии
  /// активного — возвращает адрес из наиболее приоритетного контура.
  static String? aliasFor(String host, {String? contourId}) {
    final ov = override;
    if (ov != null) return ov[host];
    final activeId = contourId ?? FailoverState.activeContourIdForHost(host);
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

  /// Проверенные health-эндпоинты вспомогательных сервисов Лизы (P2-4).
  /// Возвращает `null`, если у хоста нет подтверждённого health-эндпоинта.
  static Uri? probeUriForHostOrNull(
    String host, {
    String? canonicalPrimaryHost,
  }) {
    final canonical = (canonicalPrimaryHost ?? host).toLowerCase();
    if (!FailoverState.isAuxiliaryHost(canonical)) {
      return Uri.https(host, '/_matrix/client/versions');
    }
    return switch (canonical) {
      'auth.tech.liza.ru' => Uri.https(host, '/healthz'),
      'bot.tech.liza.ru' ||
      'versions.tech.liza.ru' ||
      'transcribe.tech.liza.ru' => Uri.https(host, '/health'),
      _ => null,
    };
  }

  /// Сервис-специфичный путь лёгкой пробы для [host] (основного или зеркального).
  ///
  /// Для Matrix homeserver — `/_matrix/client/versions`, для вспомогательных
  /// сервисов с подтверждённым health-эндпоинтом (`auth`, `bot`, `versions`,
  /// `transcribe`) — их реальные health-эндпоинты.
  static Uri probeUriForHost(String host, {String? canonicalPrimaryHost}) =>
      probeUriForHostOrNull(
        host,
        canonicalPrimaryHost: canonicalPrimaryHost,
      ) ??
      Uri.https(host, '/health');

  /// URL лёгкой пробы для кандидата [candidate].
  ///
  /// Если передан [canonicalPrimaryHost] вспомогательного сервиса, строит
  /// сервис-специфичный URI именно на [candidate.host], не подменяя его
  /// Matrix `probeUrl` контура.
  static Uri probeUriForCandidate(
    MirrorCandidate candidate, {
    String? canonicalPrimaryHost,
  }) {
    if (canonicalPrimaryHost != null &&
        FailoverState.isAuxiliaryHost(canonicalPrimaryHost)) {
      return probeUriForHost(
        candidate.host,
        canonicalPrimaryHost: canonicalPrimaryHost,
      );
    }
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

  /// Задержка обратного stagger (зеркало → primary) для безопасных запросов,
  /// чтобы при деградации/зависании зеркала быстро вернуться на здоровый primary.
  @visibleForTesting
  static Duration reverseStaggerDelay = const Duration(milliseconds: 1500);

  /// Дедлайн ожидания HTTP-заголовков для Matrix `PUT /send/.../<txnId>`:
  /// `matrix` SDK таймаутит поток ответа только ПОСЛЕ заголовков, поэтому
  /// зависший `inner.send()` блокировал бы очередь комнаты на 30+ секунд.
  @visibleForTesting
  static Duration sendHeaderDeadline = const Duration(seconds: 8);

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

  /// Классификация: относится ли [host] к вспомогательным сервисам, чей отказ
  /// НЕ должен переключать глобальный Matrix-контур (но которые всё равно
  /// переводятся на зеркало, когда сам Matrix-контур переключён —
  /// `RL-whitelist-contour-routing` AC-4).
  ///
  /// Корпоративные Matrix homeserver (`synapse.liza.laba.prodamus.tech`,
  /// `liza.cyber-agro.ru`, `<company>.liza.ru`) и тестовые override-хосты
  /// НЕ являются вспомогательными и управляют глобальным контуром.
  static bool isAuxiliaryHost(String host) {
    final h = host.trim().toLowerCase();
    if (h.isEmpty) return false;
    if (h == 'web.liza.ru' || h == 'me.liza.ru') return true;
    return h.endsWith('.tech.liza.ru');
  }

  /// Контурная липкость Matrix (глобальная): помним, какой именно контур
  /// ответил (например `vk-w-liza-ru` или `selectel-hc-alias`).
  static int? _contourStickyUntil;
  static String? _activeContourId;
  static String? _lastPrimaryHost;
  static int _lastProbeAt = 0;
  static int _globalGeneration = 0;
  static Future<bool>? _probingPrimary;
  static String? _probingPrimaryHost;
  static ({int global, int aux})? _probingPrimaryGen;
  static final Map<String, _AuxHostFailoverState> _auxStates = {};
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

  /// Активный контур с учётом асимметрии: для Matrix — глобальный, для
  /// вспомогательных хостов — глобальный (если Matrix на зеркале) либо
  /// локальный контур самого вспомогательного хоста.
  static String? activeContourIdForHost(String host) {
    if (_modeOverride == ContourModeOverride.forcePrimary) return null;
    final globalCid = activeContourId;
    if (globalCid != null) return globalCid;
    if (!isAuxiliaryHost(host)) return null;
    return _auxActiveContourId(host);
  }

  static String? _auxActiveContourId(String host) {
    final h = host.toLowerCase();
    final state = _auxStates[h];
    if (state == null) return null;
    final until = state.stickyUntil;
    if (until == null) return null;
    if (clock() < until) return state.contourId;
    state.stickyUntil = null;
    state.contourId = null;
    return null;
  }

  static bool _isAuxOnMirror(String host) => _auxActiveContourId(host) != null;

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
    _globalGeneration++;
    for (final aux in _auxStates.values) {
      aux.generation++;
    }
    if (mode == ContourModeOverride.forcePrimary) {
      _contourStickyUntil = null;
      _activeContourId = null;
      _auxStates.clear();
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
    if (_modeOverride == ContourModeOverride.forcePrimary) return false;
    final globalOn = isOnMirror;
    if (!globalOn && !(isAuxiliaryHost(host) && _isAuxOnMirror(host))) {
      return false;
    }
    final cid = activeContourIdForHost(host);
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
    final resolvedCid =
        contourId ??
        EndpointSource.aliasesFor(host).firstOrNull?.contourId ??
        MirrorManifestStore.instance.current.primaryContour?.id;

    // Асимметричная липкость: отказ вспомогательного хоста (`bot.tech.liza.ru`,
    // `versions.tech.liza.ru` и т.п.) закрепляет ТОЛЬКО этот хост и не
    // переводит Matrix-контур на зеркало.
    if (isAuxiliaryHost(host)) {
      final h = host.toLowerCase();
      final state = _auxStates.putIfAbsent(h, _AuxHostFailoverState.new);
      final wasAuxOnMirror = _isAuxOnMirror(h);
      final changedContour = state.contourId != resolvedCid;
      state.stickyUntil = clock() + stickyFor.inMilliseconds;
      state.contourId = resolvedCid;
      state.generation++;
      // Сбрасываем in-flight пробу прошлого поколения, чтобы новый stagger
      // никогда не подхватил её устаревший результат (P1-4).
      state.probingPrimary = null;
      if (!wasAuxOnMirror || changedContour) {
        Logs().w(
          '[failover] $host (aux) недоступен для соединения — зеркало ${resolvedCid ?? "mirror"}',
        );
      }
      return;
    }

    final wasOnMirror = isOnMirror;
    final changedContour = _activeContourId != resolvedCid;
    _contourStickyUntil = clock() + stickyFor.inMilliseconds;
    _activeContourId = resolvedCid;
    _lastPrimaryHost = host;
    _globalGeneration++;
    // Сбрасываем in-flight пробы прошлого поколения (P1-4).
    _probingPrimary = null;
    _probingMirrors.clear();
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
    // Ответ/проба вспомогательного сервиса снимает ТОЛЬКО его локальную
    // липкость и никогда не отменяет глобальный Matrix-контур.
    if (isAuxiliaryHost(host)) {
      final h = host.toLowerCase();
      final state = _auxStates[h];
      if (state != null &&
          (state.stickyUntil != null || state.contourId != null)) {
        state.stickyUntil = null;
        state.contourId = null;
        state.generation++;
        Logs().i('[failover] $host (aux) снова доступен — основной адрес');
      }
      return;
    }
    if (_contourStickyUntil != null || _activeContourId != null) {
      _contourStickyUntil = null;
      _activeContourId = null;
      _globalGeneration++;
      Logs().i('[failover] $host снова доступен — основной контур');
      _recordSwitch('to_primary', reason: reason);
      onStateChanged?.call();
    }
  }

  static ({int global, int aux}) generationForHost(String host) {
    final auxGen = isAuxiliaryHost(host)
        ? (_auxStates[host.toLowerCase()]?.generation ?? 0)
        : 0;
    return (global: _globalGeneration, aux: auxGen);
  }

  /// Единая single-flight проба primary-хоста, привязанная к текущему поколению
  /// и хосту (P1-4): сброс при `stick()`/`onNetworkChanged()` гарантирует, что
  /// новый stagger никогда не примет устаревшую in-flight пробу за актуальную.
  static Future<bool> checkPrimaryAlive(String host) {
    final gen = generationForHost(host);
    if (isAuxiliaryHost(host)) {
      final h = host.toLowerCase();
      final state = _auxStates.putIfAbsent(h, _AuxHostFailoverState.new);
      final existing = state.probingPrimary;
      if (existing != null && state.probingGeneration == gen) return existing;
      state.probingGeneration = gen;
      final probe = state.probingPrimary = probePrimary(h)
          .catchError((_) => false);
      probe.whenComplete(() {
        if (identical(state.probingPrimary, probe)) {
          state.probingPrimary = null;
          state.probingGeneration = null;
        }
      });
      return probe;
    }
    final existing = _probingPrimary;
    if (existing != null &&
        _probingPrimaryHost == host &&
        _probingPrimaryGen == gen) {
      return existing;
    }
    _probingPrimaryHost = host;
    _probingPrimaryGen = gen;
    final probe = _probingPrimary = probePrimary(host)
        .catchError((_) => false);
    probe.whenComplete(() {
      if (identical(_probingPrimary, probe)) {
        _probingPrimary = null;
        _probingPrimaryHost = null;
        _probingPrimaryGen = null;
      }
    });
    return probe;
  }

  /// Пока на зеркале (в режиме `auto`) — фоновая проба основного контура,
  /// одна за раз и не чаще [probeEvery]. Успех возвращает запросы на Selectel.
  static void maybeProbePrimary(String host, {bool force = false}) {
    if (_modeOverride != ContourModeOverride.auto ||
        _webLockedContourId != null) {
      return;
    }
    final now = clock();
    if (isAuxiliaryHost(host)) {
      // Если Matrix-контур глобально на зеркале, вспомогательный хост
      // подчиняется глобальному контуру; локально пробуем только если он сам
      // застрял на зеркале при здоровом Matrix.
      if (isOnMirror || !_isAuxOnMirror(host)) return;
      final h = host.toLowerCase();
      final state = _auxStates[h];
      if (state == null) return;
      if (!force && state.probingPrimary != null) return;
      if (!force && now - state.lastProbeAt < probeEvery.inMilliseconds) return;
      state.lastProbeAt = now;
      final gen = generationForHost(h);
      final reason = force ? 'net_change' : 'primary_probe';
      if (force) state.probingPrimary = null;
      final probe = checkPrimaryAlive(h);
      probe.then((ok) {
        if (ok && generationForHost(h) == gen) unstick(h, reason: reason);
      }, onError: (_) {});
      return;
    }

    if (!force && _probingPrimary != null) return;
    if (!force && now - _lastProbeAt < probeEvery.inMilliseconds) return;
    _lastProbeAt = now;
    final target = _lastPrimaryHost ?? host;
    final gen = generationForHost(target);
    final reason = force ? 'net_change' : 'primary_probe';
    if (force) _probingPrimary = null;
    final probe = checkPrimaryAlive(target);
    probe.then((ok) {
      if (ok && generationForHost(target) == gen) {
        unstick(target, reason: reason);
      }
    }, onError: (_) {});
  }

  /// Вызывается при смене сети (Wi-Fi ↔ LTE): инвалидирует устаревшие пробы
  /// (включая in-flight ссылки — P1-3) и немедленно перепроверяет доступность
  /// Selectel, чтобы не залипать на VK.
  static void onNetworkChanged() {
    if (_modeOverride != ContourModeOverride.auto ||
        _webLockedContourId != null) {
      return;
    }
    _globalGeneration++;
    _probingPrimary = null;
    _probingMirrors.clear();
    for (final aux in _auxStates.values) {
      aux.generation++;
      aux.probingPrimary = null;
    }
    if (isOnMirror) {
      final host = _lastPrimaryHost ?? 'synapse.liza.laba.prodamus.tech';
      maybeProbePrimary(host, force: true);
    } else {
      for (final auxHost in List<String>.from(_auxStates.keys)) {
        if (_isAuxOnMirror(auxHost)) {
          maybeProbePrimary(auxHost, force: true);
        }
      }
    }
  }

  /// Single-flight проба одного зеркального хоста (с учётом типа сервиса).
  static Future<bool> checkMirrorAlive(
    String aliasHost, {
    String? canonicalPrimaryHost,
  }) {
    final isAux =
        canonicalPrimaryHost != null && isAuxiliaryHost(canonicalPrimaryHost);
    final key = isAux ? '$aliasHost|aux:$canonicalPrimaryHost' : aliasHost;
    final existing = _probingMirrors[key];
    if (existing != null) return existing;
    final future = _probingMirrors[key] = (isAux &&
                identical(probeMirror, _probeMirror)
            ? _probeAuxHost(
                aliasHost,
                canonicalPrimaryHost: canonicalPrimaryHost,
                timeout: staggerProbeTimeout,
              )
            : probeMirror(aliasHost))
        .catchError((_) => false);
    future.whenComplete(() {
      if (identical(_probingMirrors[key], future)) {
        _probingMirrors.remove(key);
      }
    });
    return future;
  }

  /// Перебирает кандидатов в порядке приоритета и возвращает первый живой.
  static Future<MirrorCandidate?> findAliveCandidate(
    List<MirrorCandidate> candidates, {
    String? canonicalPrimaryHost,
  }) async {
    for (final candidate in candidates) {
      final ok = await checkMirrorAlive(
        candidate.host,
        canonicalPrimaryHost: canonicalPrimaryHost,
      );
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

  /// Валидатор ответа health-пробы вспомогательного API-сервиса (P2-4):
  /// строгий HTTP 200 JSON-контракт сервисов Лизы (`{"status": "ok"|"healthy"}`
  /// или `{"ok": true}` без ключа `error`). Произвольный текст, HTML-заглушки
  /// и JSON с ключом `error` (в т.ч. `null`) отклоняются.
  static bool isValidAuxProbeResponse(http.Response response) {
    if (response.statusCode != 200) return false;
    final contentType =
        (response.headers['content-type'] ?? '').toLowerCase();
    if (contentType.contains('text/html')) return false;
    try {
      final decoded = jsonDecode(response.body);
      if (decoded is! Map<String, dynamic>) return false;
      if (decoded.containsKey('error')) return false;
      if (decoded['ok'] == true) return true;
      final status = decoded['status'];
      if (status is String) {
        return const {'ok', 'healthy'}.contains(status.trim().toLowerCase());
      }
      return false;
    } catch (_) {
      return false;
    }
  }

  static Future<bool> _probeAuxHost(
    String host, {
    required String canonicalPrimaryHost,
    required Duration timeout,
  }) async {
    final uri = EndpointSource.probeUriForHostOrNull(
      host,
      canonicalPrimaryHost: canonicalPrimaryHost,
    );
    if (uri == null) return false;
    final client = CustomHttpClient.probeTransport();
    try {
      final response = await sendBackgroundHttpRequest(
        client: client,
        method: 'GET',
        url: uri,
        timeout: timeout,
      );
      return isValidAuxProbeResponse(response);
    } catch (_) {
      return false;
    } finally {
      client.close();
    }
  }

  static Future<bool> _probePrimary(String host) async {
    if (isAuxiliaryHost(host)) {
      return _probeAuxHost(
        host,
        canonicalPrimaryHost: host,
        timeout: probeTimeout,
      );
    }
    final client = CustomHttpClient.probeTransport();
    try {
      final response = await sendBackgroundHttpRequest(
        client: client,
        method: 'GET',
        url: Uri.https(host, '/_matrix/client/versions'),
        timeout: probeTimeout,
      );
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
      final response = await sendBackgroundHttpRequest(
        client: client,
        method: 'GET',
        url: Uri.https(aliasHost, '/_matrix/client/versions'),
        timeout: staggerProbeTimeout,
      );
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
    _globalGeneration = 0;
    _probingPrimary = null;
    _probingPrimaryHost = null;
    _probingPrimaryGen = null;
    _auxStates.clear();
    _probingMirrors.clear();
    _bothDown.clear();
    _modeOverride = ContourModeOverride.auto;
    _webLockedContourId = null;
    onStateChanged = null;
    staggerDelay = const Duration(seconds: 3);
    reverseStaggerDelay = const Duration(milliseconds: 1500);
    sendHeaderDeadline = const Duration(seconds: 8);
    staggerProbeTimeout = const Duration(seconds: 3);
    clock = () => DateTime.now().millisecondsSinceEpoch;
    probePrimary = _probePrimary;
    probeMirror = _probeMirror;
  }
}

class _AuxHostFailoverState {
  int? stickyUntil;
  String? contourId;
  int lastProbeAt = 0;
  int generation = 0;
  Future<bool>? probingPrimary;
  ({int global, int aux})? probingGeneration;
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
    final startedAt = FailoverState.clock();
    // Единый абсолютный дедлайн на логическую отправку PUT /send (P1-5):
    // первичный + резервные кандидаты делят общий бюджет, не умножая его на N.
    final deadlineAtMs =
        isMatrixSendRequest(request) &&
            FailoverState.sendHeaderDeadline > Duration.zero
        ? startedAt + FailoverState.sendHeaderDeadline.inMilliseconds
        : null;

    final candidates = _isEnabled ? EndpointSource.aliasesFor(host) : const <MirrorCandidate>[];
    if (candidates.isEmpty) {
      return _sendWithOptionalHeaderDeadline(
        request,
        deadlineAtMs: deadlineAtMs,
      );
    }

    final override = FailoverState.modeOverride;
    if (override == ContourModeOverride.forcePrimary) {
      return _sendWithOptionalHeaderDeadline(
        request,
        deadlineAtMs: deadlineAtMs,
      );
    }
    if (override == ContourModeOverride.forceMirror ||
        FailoverState.isWebMirrorActive) {
      final target = EndpointSource.aliasFor(host) ?? candidates.first.host;
      return _sendWithOptionalHeaderDeadline(
        _copy(request, target, request.finalize()),
        deadlineAtMs: deadlineAtMs,
      );
    }

    final body = _ReplayableBody(request.finalize());
    final viaAlias = FailoverState.onAlias(host);
    final routeGen = FailoverState.generationForHost(host);
    if (viaAlias) FailoverState.maybeProbePrimary(host);

    if (!viaAlias && FailoverState.staggerDelay > Duration.zero) {
      return _sendPrimaryWithStagger(
        request,
        host,
        candidates,
        body,
        startedAt,
        routeGen: routeGen,
        deadlineAtMs: deadlineAtMs,
      );
    }

    if (viaAlias) {
      final activeAlias = EndpointSource.aliasFor(host) ?? candidates.first.host;
      if (FailoverState.reverseStaggerDelay > Duration.zero) {
        return _sendMirrorWithReverseStagger(
          request,
          host,
          activeAlias,
          body,
          routeGen: routeGen,
          deadlineAtMs: deadlineAtMs,
        );
      }
      try {
        final response = await _sendWithOptionalHeaderDeadline(
          _copy(request, activeAlias, body.attempt()),
          deadlineAtMs: deadlineAtMs,
        );
        FailoverState.answered(host);
        return response;
      } catch (e) {
        if (!_safeToRetry(e, body)) {
          body.dispose();
          rethrow;
        }
        try {
          final response = await _sendWithOptionalHeaderDeadline(
            _copy(request, host, body.attempt()),
            deadlineAtMs: deadlineAtMs,
          );
          if (_isHealthyResponseForStick(response) &&
              FailoverState.generationForHost(host) == routeGen &&
              FailoverState.modeOverride == ContourModeOverride.auto &&
              !FailoverState.isWebMirrorActive) {
            FailoverState.unstick(host, reason: 'mirror_down');
          }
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
      final response = await _sendWithOptionalHeaderDeadline(
        _copy(request, host, body.attempt()),
        deadlineAtMs: deadlineAtMs,
      );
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
        routeGen: routeGen,
        deadlineAtMs: deadlineAtMs,
      );
    }
  }

  /// Не закрепляем маршрут/контур по ошибочному HTTP-ответу зеркала (5xx или
  /// 404 — сломанный апстрим/прокси не должен прибивать контур на 10 минут).
  static bool _isHealthyResponseForStick(http.StreamedResponse response) =>
      response.statusCode < 500 && response.statusCode != 404;

  static final RegExp _matrixSendPathRe = RegExp(
    r'^/_matrix/client/(?:v3|r0)/rooms/[^/]+/send/[^/]+/[^/]+$',
  );

  /// Является ли запрос отправкой Matrix-события (`PUT /rooms/.../send/.../<txnId>`).
  @visibleForTesting
  static bool isMatrixSendRequest(http.BaseRequest request) =>
      request.method == 'PUT' && _matrixSendPathRe.hasMatch(request.url.path);

  /// Для `PUT /send` ограничивает время ожидания HTTP-заголовков общим
  /// абсолютным дедлайном [deadlineAtMs] через физическую отмену `abortTrigger`,
  /// чтобы зависший сокет не держал очередь комнаты 30+ с.
  Future<http.StreamedResponse> _sendWithOptionalHeaderDeadline(
    http.BaseRequest request, {
    int? deadlineAtMs,
  }) {
    if (deadlineAtMs == null || !isMatrixSendRequest(request)) {
      return _inner.send(request);
    }
    final remainingMs = deadlineAtMs - FailoverState.clock();
    if (remainingMs <= 0) {
      return Future<http.StreamedResponse>.error(
        TimeoutException(
          'Matrix send header deadline exceeded',
          FailoverState.sendHeaderDeadline,
        ),
      );
    }
    final remaining = Duration(milliseconds: remainingMs);

    final abort = Completer<void>();
    final callerAbort = request is http.Abortable ? request.abortTrigger : null;
    if (callerAbort != null) {
      unawaited(
        callerAbort.then((_) {
          if (!abort.isCompleted) abort.complete();
        }, onError: (_) {}),
      );
    }

    final wrapped = _copy(
      request,
      request.url.host,
      request.finalize(),
      abortTrigger: abort.future,
    );
    final result = Completer<http.StreamedResponse>();
    var timedOut = false;
    final timer = Timer(remaining, () {
      timedOut = true;
      if (!abort.isCompleted) abort.complete();
      if (!result.isCompleted) {
        result.completeError(
          TimeoutException('Matrix send header deadline exceeded', remaining),
        );
      }
    });

    unawaited(
      _inner.send(wrapped).then(
        (resp) {
          timer.cancel();
          if (timedOut || result.isCompleted) {
            final sub = resp.stream.listen((_) {}, onError: (_) {});
            unawaited(sub.cancel().catchError((_) {}));
            return;
          }
          result.complete(resp);
        },
        onError: (Object e, StackTrace st) {
          timer.cancel();
          if (!result.isCompleted) {
            result.completeError(e, st);
          }
        },
      ),
    );
    return result.future;
  }

  static bool _routeUnchanged(
    String host,
    ({int global, int aux}) routeGen,
  ) =>
      FailoverState.generationForHost(host) == routeGen &&
      FailoverState.modeOverride == ContourModeOverride.auto &&
      !FailoverState.isWebMirrorActive;

  /// Обратный stagger (`mirror → primary`): пока клиент на зеркале, если
  /// безопасный запрос (GET/HEAD или ещё не начавший передавать тело) висит на
  /// зеркале дольше [FailoverState.reverseStaggerDelay], проверяем primary через
  /// single-flight и при неизменном поколении маршрута возвращаемся на primary.
  Future<http.StreamedResponse> _sendMirrorWithReverseStagger(
    http.BaseRequest request,
    String host,
    String activeAlias,
    _ReplayableBody body, {
    required ({int global, int aux}) routeGen,
    int? deadlineAtMs,
  }) async {
    final mirrorAbort = Completer<void>();
    final callerAbort = request is http.Abortable ? request.abortTrigger : null;
    if (callerAbort != null) {
      unawaited(
        callerAbort.then((_) {
          if (!mirrorAbort.isCompleted) mirrorAbort.complete();
        }, onError: (_) {}),
      );
    }

    final result = Completer<http.StreamedResponse>();
    var mirrorDone = false;
    var switchedBack = false;

    final mirrorFuture = _sendWithOptionalHeaderDeadline(
      _copy(request, activeAlias, body.attempt(), abortTrigger: mirrorAbort.future),
      deadlineAtMs: deadlineAtMs,
    );

    final timer = Timer(FailoverState.reverseStaggerDelay, () async {
      if (mirrorDone || result.isCompleted) return;
      if (FailoverState.modeOverride != ContourModeOverride.auto ||
          FailoverState.isWebMirrorActive) {
        return;
      }
      // Если поколение изменилось из-за того, что фоновая проба УЖЕ вернула
      // маршрут на primary (`!onAlias(host)`), мы не должны бросать зависший
      // запрос на мёртвом зеркале — переотправляем его на primary. Но если
      // поколение изменилось из-за нового `stick()` или смены сети и мы всё
      // ещё на зеркале, устаревший stagger отменяется (P1-4).
      final alreadyBackOnPrimary = !FailoverState.onAlias(host);
      if (!alreadyBackOnPrimary && !_routeUnchanged(host, routeGen)) return;
      if (!_safeForStaggerAbort(request, body)) return;
      // Штатный long-poll `/sync` может законно ждать до 30 с на живом зеркале.
      if (!alreadyBackOnPrimary && isLongPollSyncRequest(request)) {
        final mirrorAlive = await FailoverState.checkMirrorAlive(
          activeAlias,
          canonicalPrimaryHost: host,
        );
        if (mirrorAlive ||
            mirrorDone ||
            result.isCompleted ||
            (!_routeUnchanged(host, routeGen) && FailoverState.onAlias(host))) {
          return;
        }
      }

      if (!alreadyBackOnPrimary) {
        var primaryAlive = false;
        try {
          primaryAlive = await FailoverState.checkPrimaryAlive(host);
        } catch (_) {}
        if (!primaryAlive || mirrorDone || result.isCompleted) return;
        if (FailoverState.modeOverride != ContourModeOverride.auto ||
            FailoverState.isWebMirrorActive) {
          return;
        }
        if (!_routeUnchanged(host, routeGen) && FailoverState.onAlias(host)) {
          return;
        }
      }
      if (!_safeForStaggerAbort(request, body)) return;

      switchedBack = true;
      if (!mirrorAbort.isCompleted) mirrorAbort.complete();
      try {
        final resp = await _sendWithOptionalHeaderDeadline(
          _copy(request, host, body.attempt()),
          deadlineAtMs: deadlineAtMs,
        );
        if (_isHealthyResponseForStick(resp) && _routeUnchanged(host, routeGen)) {
          FailoverState.unstick(host, reason: 'mirror_stagger');
        }
        FailoverState.answered(host);
        if (!result.isCompleted) result.complete(resp);
      } catch (e, st) {
        body.dispose();
        if (isConnectFailure(e)) FailoverState.bothDown(host);
        if (!result.isCompleted) result.completeError(e, st);
      }
    });

    unawaited(
      mirrorFuture.then(
        (resp) {
          mirrorDone = true;
          timer.cancel();
          if (switchedBack || result.isCompleted) {
            final sub = resp.stream.listen((_) {}, onError: (_) {});
            unawaited(sub.cancel().catchError((_) {}));
            return;
          }
          FailoverState.answered(host);
          result.complete(resp);
        },
        onError: (Object e, StackTrace st) async {
          mirrorDone = true;
          timer.cancel();
          if (switchedBack || result.isCompleted) return;
          if (!_safeToRetry(e, body)) {
            body.dispose();
            result.completeError(e, st);
            return;
          }
          try {
            final resp = await _sendWithOptionalHeaderDeadline(
              _copy(request, host, body.attempt()),
              deadlineAtMs: deadlineAtMs,
            );
            if (_isHealthyResponseForStick(resp) &&
                _routeUnchanged(host, routeGen)) {
              FailoverState.unstick(host, reason: 'mirror_down');
            }
            FailoverState.answered(host);
            if (!result.isCompleted) result.complete(resp);
          } catch (e2, st2) {
            body.dispose();
            if (isConnectFailure(e2)) FailoverState.bothDown(host);
            if (!result.isCompleted) result.completeError(e2, st2);
          }
        },
      ),
    );

    return result.future;
  }

  Future<http.StreamedResponse> _tryCandidatesAfterPrimaryFail(
    http.BaseRequest request,
    String host,
    List<MirrorCandidate> candidates,
    _ReplayableBody body,
    int startedAt,
    Object primaryError, {
    required ({int global, int aux}) routeGen,
    int? deadlineAtMs,
  }) async {
    var lastError = primaryError;
    StackTrace? lastStack;
    for (final candidate in candidates) {
      final switchDecisionMs = FailoverState.clock() - startedAt;
      try {
        final resp = await _sendWithOptionalHeaderDeadline(
          _copy(request, candidate.host, body.attempt()),
          deadlineAtMs: deadlineAtMs,
        );
        if (_isHealthyResponseForStick(resp) &&
            _routeUnchanged(host, routeGen)) {
          FailoverState.stick(
            host,
            contourId: candidate.contourId,
            reason: 'connect_fail',
            switchMs: switchDecisionMs,
            errClass: netErrorClass(primaryError),
          );
        }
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
    int startedAt, {
    required ({int global, int aux}) routeGen,
    int? deadlineAtMs,
  }) async {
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

    final primaryFuture = _sendWithOptionalHeaderDeadline(
      _copy(request, host, body.attempt(), abortTrigger: primaryAbort.future),
      deadlineAtMs: deadlineAtMs,
    );

    final timer = Timer(FailoverState.staggerDelay, () async {
      if (primaryDone || result.isCompleted) return;
      if (!_routeUnchanged(host, routeGen)) return;
      if (!_safeForStaggerAbort(request, body)) return;

      // Штатный long-poll `/sync?timeout=30000&since=...` законно ждёт
      // события до 30 с при полностью здоровом primary (LABA-3372). Прежде чем
      // рвать такой запрос и уводить весь клиент на зеркало, проверяем сам
      // primary через single-flight: если отвечает — long-poll жив, не трогаем.
      if (isLongPollSyncRequest(request)) {
        var primaryAlive = false;
        try {
          primaryAlive = await FailoverState.checkPrimaryAlive(host);
        } catch (_) {}
        if (primaryAlive ||
            primaryDone ||
            result.isCompleted ||
            !_routeUnchanged(host, routeGen)) {
          return;
        }
      }

      final alive = await FailoverState.findAliveCandidate(
        candidates,
        canonicalPrimaryHost: host,
      );
      if (alive == null ||
          primaryDone ||
          result.isCompleted ||
          !_routeUnchanged(host, routeGen)) {
        return;
      }
      if (!_safeForStaggerAbort(request, body)) return;

      switchedByStagger = true;
      final switchDecisionMs = FailoverState.clock() - startedAt;
      if (!primaryAbort.isCompleted) primaryAbort.complete();
      try {
        final resp = await _sendWithOptionalHeaderDeadline(
          _copy(request, alive.host, body.attempt()),
          deadlineAtMs: deadlineAtMs,
        );
        if (_isHealthyResponseForStick(resp) &&
            _routeUnchanged(host, routeGen)) {
          FailoverState.stick(
            host,
            contourId: alive.contourId,
            reason: 'staggered_probe',
            switchMs: switchDecisionMs,
            errClass: 'timeout',
          );
        }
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
            final sub = resp.stream.listen((_) {}, onError: (_) {});
            unawaited(sub.cancel().catchError((_) {}));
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
              routeGen: routeGen,
              deadlineAtMs: deadlineAtMs,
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
///
/// Изолирует поколения попыток (`_attemptGen`, P1-5): если старый транспорт
/// поздно подписывается на отозванный `attempt()` после переключения маршрута,
/// его контроллер немедленно закрывается и не вмешивается в новую попытку.
class _ReplayableBody {
  _ReplayableBody(this._source);

  static const replayLimit = 2 * 1024 * 1024;

  final Stream<List<int>> _source;
  final List<List<int>> _read = [];
  int _readBytes = 0;
  bool _overflow = false;
  bool _done = false;
  bool listened = false;
  int _attemptGen = 0;
  StreamSubscription<List<int>>? _sub;
  StreamController<List<int>>? _current;

  bool get replayable => !_overflow;

  Stream<List<int>> attempt() {
    _hold(true);
    final prev = _current;
    _current = null;
    if (prev != null && !prev.isClosed && prev.hasListener) {
      unawaited(prev.close());
    }
    final myGen = ++_attemptGen;
    var paused = false;
    late final StreamController<List<int>> c;
    c = StreamController<List<int>>(
      sync: true,
      onListen: () {
        // Поздняя подписка старого транспорта после переключения маршрута:
        // не трогаем общий источник и завершаем отозванный поток чисто.
        if (myGen != _attemptGen) {
          if (!c.isClosed) unawaited(c.close());
          return;
        }
        final replay = listened;
        listened = true;
        _current = c;
        if (replay) _read.forEach(c.add);
        if (_done) {
          if (!c.isClosed) unawaited(c.close());
        } else if (_sub == null) {
          _sub = _source.listen(
            _onData,
            onError: (Object e, StackTrace st) {
              if (_current != null && !_current!.isClosed) {
                _current!.addError(e, st);
              }
            },
            onDone: () {
              _done = true;
              if (_current != null && !_current!.isClosed) {
                unawaited(_current!.close());
              }
            },
          );
        } else {
          _hold(false);
        }
      },
      onPause: () {
        if (identical(_current, c)) {
          paused = true;
          _sub?.pause();
        }
      },
      onResume: () {
        if (identical(_current, c)) {
          paused = false;
          _sub?.resume();
        }
      },
      onCancel: () {
        if (identical(_current, c)) {
          _current = null;
          _hold(true);
        }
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

  void dispose() {
    _attemptGen++;
    final prev = _current;
    _current = null;
    if (prev != null && !prev.isClosed && prev.hasListener) {
      unawaited(prev.close());
    }
    _sub?.cancel();
  }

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
    final cur = _current;
    if (cur != null && !cur.isClosed) {
      cur.add(chunk);
    }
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

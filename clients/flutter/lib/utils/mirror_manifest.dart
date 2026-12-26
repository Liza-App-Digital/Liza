import 'dart:convert';

import 'package:flutter/foundation.dart';

import 'package:http/http.dart' as http;
import 'package:matrix/matrix.dart' show Logs;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:vodozemac/vodozemac.dart' as vod;

import 'package:liza/config/app_config.dart';
import 'package:liza/utils/custom_http_client.dart';

/// Префикс доменного разделения для Ed25519-подписи `mirrors.json` (LABA-3213).
/// Обязан совпадать с `servers/version-gate/app/mirrors.py`.
const String mirrorSigningPrefix = 'liza-mirrors-v1:';

final RegExp _hostRe = RegExp(
  r'^(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$',
);
final RegExp _suffixRe = RegExp(
  r'^\.(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$',
);
final RegExp _idRe = RegExp(r'^[a-z0-9][a-z0-9_-]{0,63}$');
final RegExp _keyIdRe = RegExp(r'^[a-zA-Z0-9_-]{1,32}$');

/// Проверка Ed25519-подписи манифеста зеркал. Интерфейс — ради `flutter test`,
/// где нативная библиотека vodozemac на хосте не грузится (аналог
/// `TgWidgetSignatureVerifier`).
abstract class MirrorSignatureVerifier {
  bool verify({
    required String publicKey,
    required String message,
    required String signature,
  });
}

class VodozemacMirrorVerifier implements MirrorSignatureVerifier {
  const VodozemacMirrorVerifier();

  @override
  bool verify({
    required String publicKey,
    required String message,
    required String signature,
  }) {
    try {
      vod.Ed25519PublicKey.fromBase64(publicKey).verify(
        message: message,
        signature: vod.Ed25519Signature.fromBase64(signature),
      );
      return true;
    } catch (e) {
      Logs().v('[mirrors] Ed25519 проверка не прошла: ${e.runtimeType}');
      return false;
    }
  }
}

/// Шаблонное правило перевода поддоменов (например `*.liza.ru -> *.w.liza.ru`),
/// чтобы новые корпоративные Synapse начинали работать без перевыпуска клиента.
class MirrorRule {
  const MirrorRule({
    required this.suffix,
    required this.targetSuffix,
    this.singleLabel = true,
  });

  final String suffix;
  final String targetSuffix;
  final bool singleLabel;

  String? apply(String host) {
    final h = host.toLowerCase();
    if (!h.endsWith(suffix) || h.endsWith(targetSuffix)) return null;
    final prefix = h.substring(0, h.length - suffix.length);
    if (prefix.isEmpty) return null;
    if (singleLabel && prefix.contains('.')) return null;
    return '$prefix$targetSuffix';
  }

  String? reverse(String mirrorHost) {
    final h = mirrorHost.toLowerCase();
    if (!h.endsWith(targetSuffix)) return null;
    final prefix = h.substring(0, h.length - targetSuffix.length);
    if (prefix.isEmpty) return null;
    if (singleLabel && prefix.contains('.')) return null;
    return '$prefix$suffix';
  }

  static MirrorRule? tryFromJson(Object? raw) {
    if (raw is! Map) return null;
    final suffix = raw['suffix'];
    final targetSuffix = raw['target_suffix'];
    final singleLabel = raw['single_label'] ?? true;
    if (suffix is! String ||
        targetSuffix is! String ||
        singleLabel is! bool ||
        !_suffixRe.hasMatch(suffix) ||
        !_suffixRe.hasMatch(targetSuffix)) {
      return null;
    }
    return MirrorRule(
      suffix: suffix,
      targetSuffix: targetSuffix,
      singleLabel: singleLabel,
    );
  }
}

/// Один зеркальный контур (например VK Cloud `*.w.liza.ru`).
class MirrorContour {
  const MirrorContour({
    required this.id,
    required this.priority,
    required this.baseDomain,
    required this.probeUrl,
    required this.exact,
    this.rules = const [],
  });

  final String id;
  final int priority;
  final String baseDomain;
  final String probeUrl;
  final Map<String, String> exact;
  final List<MirrorRule> rules;

  String? mirrorFor(String host) {
    final h = host.toLowerCase();
    if (h == baseDomain || h.endsWith('.$baseDomain')) return null;
    final direct = exact[h];
    if (direct != null) return direct;
    for (final rule in rules) {
      final mapped = rule.apply(h);
      if (mapped != null) return mapped;
    }
    return null;
  }

  String? canonicalFor(String mirrorHost) {
    final h = mirrorHost.toLowerCase();
    for (final entry in exact.entries) {
      if (entry.value.toLowerCase() == h) return entry.key;
    }
    for (final rule in rules) {
      final orig = rule.reverse(h);
      if (orig != null) return orig;
    }
    return null;
  }

  bool ownsMirrorHost(String host) {
    final h = host.toLowerCase();
    if (!_hostRe.hasMatch(h)) return false;
    if (h == baseDomain || h.endsWith('.$baseDomain')) return true;
    for (final v in exact.values) {
      if (v.toLowerCase() == h) return true;
    }
    return false;
  }

  /// Плоская карта `канонический хост -> зеркальный хост` для передачи в
  /// нативные расширения (iOS/macOS App Group NSE), чтобы Swift не дублировал
  /// парсер правил.
  Map<String, String> resolvedMapFor([Iterable<String> extraHosts = const []]) {
    final out = <String, String>{...exact};
    for (final raw in extraHosts) {
      final h = raw.trim().toLowerCase();
      if (h.isEmpty || out.containsKey(h)) continue;
      final mapped = mirrorFor(h);
      if (mapped != null) out[h] = mapped;
    }
    return out;
  }

  static MirrorContour? tryFromJson(Object? raw) {
    if (raw is! Map) return null;
    final id = raw['id'];
    final prio = raw['priority'] ?? 0;
    final baseDomain = raw['base_domain'];
    final probeUrl = raw['probe_url'];
    if (id is! String || !_idRe.hasMatch(id)) return null;
    if (prio is! int || prio < 0) return null;
    if (baseDomain is! String || !_hostRe.hasMatch(baseDomain)) return null;
    if (probeUrl is! String || probeUrl.length > 512) return null;
    final probeUri = Uri.tryParse(probeUrl);
    if (probeUri == null ||
        probeUri.scheme != 'https' ||
        !_hostRe.hasMatch(probeUri.host) ||
        (probeUri.hasPort && probeUri.port != 443)) {
      return null;
    }
    final exactRaw = raw['exact'] ?? const <String, Object?>{};
    if (exactRaw is! Map) return null;
    final exact = <String, String>{};
    for (final entry in exactRaw.entries) {
      final k = entry.key;
      final v = entry.value;
      if (k is! String ||
          v is! String ||
          !_hostRe.hasMatch(k) ||
          !_hostRe.hasMatch(v)) {
        return null;
      }
      exact[k.toLowerCase()] = v.toLowerCase();
    }
    final rulesRaw = raw['rules'] ?? const <Object?>[];
    if (rulesRaw is! List) return null;
    final rules = <MirrorRule>[];
    for (final item in rulesRaw) {
      final rule = MirrorRule.tryFromJson(item);
      if (rule == null) return null;
      rules.add(rule);
    }
    return MirrorContour(
      id: id,
      priority: prio,
      baseDomain: baseDomain.toLowerCase(),
      probeUrl: probeUrl,
      exact: Map.unmodifiable(exact),
      rules: List.unmodifiable(rules),
    );
  }
}

/// Проверенный манифест зеркальных контуров.
class MirrorManifest {
  const MirrorManifest({
    required this.schema,
    required this.version,
    required this.enabled,
    required this.contours,
    this.generatedAt,
  });

  final int schema;
  final int version;
  final bool enabled;
  final List<MirrorContour> contours;
  final String? generatedAt;

  /// Встроенный дефолт сборки: работает на холодном старте внутри зоны белых
  /// списков до первого ответа `version-gate` или bootstrap S3.
  static const MirrorManifest builtInDefault = MirrorManifest(
    schema: 1,
    version: 0,
    enabled: true,
    contours: [
      MirrorContour(
        id: 'vk-w-liza-ru',
        priority: 1,
        baseDomain: 'w.liza.ru',
        probeUrl: 'https://prod.w.liza.ru/_matrix/client/versions',
        exact: {
          'synapse.liza.laba.prodamus.tech': 'prod.w.liza.ru',
          'liza.cyber-agro.ru': 'cyber-agro.w.liza.ru',
          'auth.tech.liza.ru': 'auth.w.liza.ru',
          'media.tech.liza.ru': 'media.w.liza.ru',
          'bot.tech.liza.ru': 'bot.w.liza.ru',
          'transcribe.tech.liza.ru': 'transcribe.w.liza.ru',
          'versions.tech.liza.ru': 'versions.w.liza.ru',
          'errors.tech.liza.ru': 'errors.w.liza.ru',
          'web.liza.ru': 'web.w.liza.ru',
          'me.liza.ru': 'me.w.liza.ru',
          'store.app.tech.liza.ru': 'store.w.liza.ru',
          'shell.app.tech.liza.ru': 'shell.w.liza.ru',
          'sdk.tech.liza.ru': 'sdk.w.liza.ru',
          'developer.tech.liza.ru': 'developer.w.liza.ru',
        },
        rules: [
          MirrorRule(
            suffix: '.liza.ru',
            targetSuffix: '.w.liza.ru',
            singleLabel: true,
          ),
          MirrorRule(
            suffix: '.store.app.tech.liza.ru',
            targetSuffix: '.store.w.liza.ru',
            singleLabel: true,
          ),
        ],
      ),
      // Резервный контур приоритета 2 на том же Selectel edge (уже живой):
      // сохраняет защиту от SNI-блокировки synapse.liza.laba.prodamus.tech
      // (инцидент 17.12), даже пока VK Cloud *.w.liza.ru ещё не поднят.
      MirrorContour(
        id: 'selectel-hc-alias',
        priority: 2,
        baseDomain: 'hc.liza.ru',
        probeUrl: 'https://prod.hc.liza.ru/_matrix/client/versions',
        exact: {'synapse.liza.laba.prodamus.tech': 'prod.hc.liza.ru'},
      ),
    ],
  );

  /// Включённые контуры в порядке приоритета (меньше priority = выше приоритет).
  List<MirrorContour> get orderedContours {
    if (!enabled || contours.isEmpty) return const [];
    final list = List<MirrorContour>.from(contours)
      ..sort((a, b) => a.priority.compareTo(b.priority));
    return List.unmodifiable(list);
  }

  MirrorContour? contourById(String id) {
    if (!enabled) return null;
    for (final c in contours) {
      if (c.id == id) return c;
    }
    return null;
  }

  MirrorContour? get primaryContour {
    final ordered = orderedContours;
    return ordered.isEmpty ? null : ordered.first;
  }

  /// Контур, которому принадлежит Web-origin (например `web.w.liza.ru`).
  MirrorContour? contourForWebOrigin(String host) {
    final h = host.toLowerCase();
    for (final c in contours) {
      if (c.exact['web.liza.ru']?.toLowerCase() == h) return c;
    }
    return null;
  }

  static MirrorManifest? tryFromJson(Object? raw) {
    if (raw is! Map) return null;
    final schema = raw['schema'];
    final version = raw['version'];
    final enabled = raw['enabled'];
    final contoursRaw = raw['contours'];
    if (schema != 1 ||
        version is! int ||
        version < 1 ||
        enabled is! bool ||
        contoursRaw is! List) {
      return null;
    }
    final contours = <MirrorContour>[];
    final seen = <String>{};
    for (final item in contoursRaw) {
      final c = MirrorContour.tryFromJson(item);
      if (c == null || !seen.add(c.id)) return null;
      contours.add(c);
    }
    final generatedAt = raw['generated_at'];
    return MirrorManifest(
      schema: schema as int,
      version: version,
      enabled: enabled,
      contours: List.unmodifiable(contours),
      generatedAt: generatedAt is String ? generatedAt : null,
    );
  }
}

/// Хранилище и загрузчик Ed25519-подписанного манифеста зеркал (LABA-3213).
class MirrorManifestStore {
  MirrorManifestStore._();

  static final MirrorManifestStore instance = MirrorManifestStore._();

  static const String cachePrefsKey = 'liza.mirrors.envelope.v1';
  static const Duration fetchTimeout = Duration(seconds: 5);

  MirrorManifest _current = MirrorManifest.builtInDefault;
  MirrorManifest get current => _current;

  /// Колбэк обновления (например, синхронизация в iOS/macOS App Group).
  VoidCallback? onUpdated;

  @visibleForTesting
  MirrorSignatureVerifier verifier = const VodozemacMirrorVerifier();

  @visibleForTesting
  Map<String, String>? publicKeysOverride;

  @visibleForTesting
  List<String>? bootstrapUrlsOverride;

  Map<String, String> get _publicKeys =>
      publicKeysOverride ?? AppConfig.mirrorPublicKeys;

  List<String> get _bootstrapUrls =>
      bootstrapUrlsOverride ?? AppConfig.mirrorBootstrapUrls;

  /// Проверяет Ed25519-подпись конверта и парсит манифест. Fail-closed: без
  /// совпавшего публичного ключа или с битой подписью возвращает `null`.
  static MirrorManifest? verifyAndParseEnvelope(
    String rawJson, {
    required Map<String, String> publicKeys,
    MirrorSignatureVerifier verifier = const VodozemacMirrorVerifier(),
  }) {
    if (publicKeys.isEmpty) return null;
    try {
      final decoded = jsonDecode(rawJson);
      if (decoded is! Map) return null;
      final keyId = decoded['key_id'];
      final payload = decoded['payload'];
      final signature = decoded['signature'];
      if (keyId is! String ||
          !_keyIdRe.hasMatch(keyId) ||
          payload is! String ||
          payload.isEmpty ||
          signature is! String ||
          signature.isEmpty) {
        return null;
      }
      final pubKey = publicKeys[keyId];
      if (pubKey == null || pubKey.isEmpty) return null;
      final ok = verifier.verify(
        publicKey: pubKey,
        message: '$mirrorSigningPrefix$payload',
        signature: signature,
      );
      if (!ok) return null;
      final payloadBytes = base64.decode(base64.normalize(payload));
      final manifestJson = jsonDecode(utf8.decode(payloadBytes));
      return MirrorManifest.tryFromJson(manifestJson);
    } catch (e) {
      Logs().v('[mirrors] не удалось разобрать конверт: ${e.runtimeType}');
      return null;
    }
  }

  /// Загружает закэшированный подписанный конверт с диска, перепроверяя подпись.
  Future<void> load({SharedPreferences? prefs}) async {
    try {
      final p = prefs ?? await SharedPreferences.getInstance();
      final cached = p.getString(cachePrefsKey);
      if (cached == null || cached.isEmpty) return;
      final parsed = verifyAndParseEnvelope(
        cached,
        publicKeys: _publicKeys,
        verifier: verifier,
      );
      if (parsed != null && parsed.version >= _current.version) {
        _current = parsed;
      }
    } catch (e) {
      Logs().w('[mirrors] ошибка загрузки кэша: ${e.runtimeType}');
    }
  }

  /// Проверяет подпись и анти-откат версии (`version >= current.version`),
  /// сохраняет на диск и применяет.
  Future<bool> applySignedEnvelope(
    String rawJson, {
    SharedPreferences? prefs,
  }) async {
    final parsed = verifyAndParseEnvelope(
      rawJson,
      publicKeys: _publicKeys,
      verifier: verifier,
    );
    if (parsed == null) return false;
    if (parsed.version < _current.version) {
      Logs().w(
        '[mirrors] отклонён откат манифеста: v${parsed.version} < v${_current.version}',
      );
      return false;
    }
    final changed =
        parsed.version > _current.version || parsed.enabled != _current.enabled;
    _current = parsed;
    try {
      final p = prefs ?? await SharedPreferences.getInstance();
      await p.setString(cachePrefsKey, rawJson);
    } catch (e) {
      Logs().w('[mirrors] ошибка записи кэша: ${e.runtimeType}');
    }
    if (changed) {
      Logs().i(
        '[mirrors] применён манифест v${parsed.version} '
        '(enabled=${parsed.enabled}, contours=${parsed.contours.length})',
      );
      onUpdated?.call();
    }
    return true;
  }

  /// Порядок источников: primary version-gate → зеркало version-gate →
  /// независимые bootstrap-копии (VK Cloud S3 / Yandex Object Storage).
  List<Uri> candidateFetchUrls() {
    final urls = <Uri>[];
    final seen = <String>{};
    void addUrl(String raw) {
      final uri = Uri.tryParse(raw);
      if (uri != null && uri.scheme == 'https' && seen.add(uri.toString())) {
        urls.add(uri);
      }
    }

    final vgBase = AppConfig.versionGateBaseUrl.replaceAll(RegExp(r'/+$'), '');
    addUrl('$vgBase/mirrors');

    final vgHost = Uri.tryParse(vgBase)?.host;
    if (vgHost != null && vgHost.isNotEmpty) {
      for (final contour in _current.contours) {
        final mirrorHost = contour.mirrorFor(vgHost);
        if (mirrorHost != null) {
          addUrl('https://$mirrorHost/mirrors');
        }
      }
    }

    for (final boot in _bootstrapUrls) {
      addUrl(boot);
    }
    return urls;
  }

  /// Фоновое обновление списка зеркал. Ошибки сети не пробрасывает.
  Future<bool> refresh({http.Client? client, SharedPreferences? prefs}) async {
    if (_publicKeys.isEmpty) return false;
    final ownedClient = client == null;
    final httpClient = client ?? CustomHttpClient.probeTransport();
    try {
      for (final uri in candidateFetchUrls()) {
        try {
          final resp = await httpClient.get(uri).timeout(fetchTimeout);
          if (resp.statusCode != 200) continue;
          final ok = await applySignedEnvelope(resp.body, prefs: prefs);
          if (ok) return true;
        } catch (_) {
          // Источник недоступен — пробуем следующий (зеркало или S3 bootstrap).
        }
      }
      return false;
    } finally {
      if (ownedClient) httpClient.close();
    }
  }

  @visibleForTesting
  void resetForTest() {
    _current = MirrorManifest.builtInDefault;
    verifier = const VodozemacMirrorVerifier();
    publicKeysOverride = null;
    bootstrapUrlsOverride = null;
    onUpdated = null;
  }
}

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:package_info_plus/package_info_plus.dart';

import 'package:liza/utils/release_channel.dart';
import 'package:liza/utils/update_policy.dart';

/// Определяет платформу гостя веб-клиента по User-Agent.
///
/// Порядок проверок значим: iPad/iPhone содержат "Mac OS X" в UA, поэтому
/// Apple-мобильные обязаны проверяться ДО macOS, иначе владельцу iPhone
/// предложат установить macOS-сборку.
String? detectWebPlatformKey(String userAgent) {
  final ua = userAgent.toLowerCase();
  if (ua.contains('android')) return 'android';
  if (ua.contains('iphone') || ua.contains('ipad') || ua.contains('ipod')) {
    return 'ios';
  }
  if (ua.contains('mac os x') || ua.contains('macintosh')) return 'macos';
  if (ua.contains('windows')) return 'windows';
  return null;
}

class VersionGateResult {
  const VersionGateResult({
    required this.needsUpdate,
    this.updateUrl,
    this.latestVersion,
    this.installUrl,
  });

  final bool needsUpdate;
  final String? updateUrl;
  final String? latestVersion;

  /// Ссылка на установку нативного приложения — для веб-плашки. Заполняется
  /// и когда обновление не требуется: плашка установки не про версию.
  final String? installUrl;

  static const none = VersionGateResult(needsUpdate: false);
}

class VersionGateService {
  VersionGateService({
    required this.baseUrl,
    http.Client? httpClient,
    String? platformKeyOverride = _autoDetect,
    int? currentBuildOverride,
    String? webPlatformKey,
    String? packageNameOverride,
    ReleaseChannel? channelOverride,
    String? currentVersionOverride,
  })  : _http = httpClient ?? http.Client(),
        _platformKeyOverride = platformKeyOverride,
        _currentBuildOverride = currentBuildOverride,
        _webPlatformKey = webPlatformKey,
        _packageNameOverride = packageNameOverride,
        _channelOverride = channelOverride,
        _currentVersionOverride = currentVersionOverride;

  // Сентинел для параметра platformKeyOverride: отличает "не задан, определяй
  // платформу сам" (значение по умолчанию) от явного null = "платформа не
  // поддерживается, пропустить проверку" (используется в тестах).
  static const _autoDetect = '__auto__';

  final String baseUrl;
  final http.Client _http;
  final String? _platformKeyOverride;
  final int? _currentBuildOverride;

  /// Bundle id, заданный извне (тесты). null — спросить у [PackageInfo].
  final String? _packageNameOverride;

  /// Канал установки, заданный извне (тесты). null — определить по чеку.
  final ReleaseChannel? _channelOverride;

  /// Маркетинговая версия клиента (2.4.1), заданная извне (тесты).
  final String? _currentVersionOverride;

  /// Платформа гостя в вебе (см. [detectWebPlatformKey]). Передаётся снаружи,
  /// чтобы сервис не зависел от dart:html и оставался тестируемым.
  final String? _webPlatformKey;

  static const _timeout = Duration(seconds: 4);

  String? _resolvePlatformKey() {
    if (_platformKeyOverride != _autoDetect) return _platformKeyOverride;
    if (kIsWeb) return _webPlatformKey;
    if (Platform.isIOS) return 'ios';
    if (Platform.isMacOS) return 'macos';
    if (Platform.isAndroid) return 'android';
    if (Platform.isWindows) return 'windows';
    return null;
  }

  /// Bundle id запущенного приложения. На iOS/macOS строка version-gate
  /// адресуется именно им: там живут два приложения App Store (идёт миграция
  /// Apple-аккаунта) с независимой нумерацией сборок.
  ///
  /// Источник — фактический bundle id сборки, а НЕ dart-define `PUSH_APP_ID`:
  /// у того дефолт указывает на новый аккаунт, и сборка без флага (локальная,
  /// CI) выдала бы себя за новое приложение. Фактический bundle id соврать не
  /// может.
  ///
  /// На android/windows не нужен — там по одному приложению, строка лежит под
  /// именем платформы.
  Future<String?> _bundleId(String platform) async {
    if (!_bundleKeyedPlatforms.contains(platform)) return null;
    if (_packageNameOverride != null) return _packageNameOverride;
    if (kIsWeb) return null;
    try {
      return (await PackageInfo.fromPlatform()).packageName;
    } catch (_) {
      return null;
    }
  }

  static const _bundleKeyedPlatforms = {'ios', 'macos'};

  /// Канал установки; осмысленен только на iOS/macOS. Определение не должно
  /// ронять проверку версии: сбой = [ReleaseChannel.unknown] (прежнее поведение).
  Future<ReleaseChannel> _channel(String platform) async {
    if (!_bundleKeyedPlatforms.contains(platform)) return ReleaseChannel.unknown;
    if (_channelOverride != null) return _channelOverride;
    try {
      return await ReleaseChannelDetector.instance.detect();
    } catch (_) {
      return ReleaseChannel.unknown;
    }
  }

  Future<String?> _currentVersion() async {
    if (_currentVersionOverride != null) return _currentVersionOverride;
    try {
      return (await PackageInfo.fromPlatform()).version;
    } catch (_) {
      return null;
    }
  }

  Future<int?> _currentBuild() async {
    if (_currentBuildOverride != null) return _currentBuildOverride;
    final info = await PackageInfo.fromPlatform();
    return int.tryParse(info.buildNumber);
  }

  Future<VersionGateResult> check() async {
    final platform = _resolvePlatformKey();
    if (platform == null) return VersionGateResult.none;
    try {
      // В вебе своей сборки нет: build не нужен, нас интересует только
      // install_url для плашки установки. На нативных платформах отсутствие
      // build по-прежнему означает «проверять нечего».
      final clientBuild = kIsWeb ? null : await _currentBuild();
      if (!kIsWeb && clientBuild == null) return VersionGateResult.none;
      final bundleId = await _bundleId(platform);
      final channel = await _channel(platform);
      final query = {
        if (bundleId != null) 'bundle': bundleId,
        if (channel.queryValue != null) 'channel': channel.queryValue!,
      };
      // Пустая карта дала бы «…/version/android?» — прежний URL без параметров.
      final uri = Uri.parse('$baseUrl/version/$platform')
          .replace(queryParameters: query.isEmpty ? null : query);
      final resp = await _http.get(uri).timeout(_timeout);
      if (resp.statusCode != 200) return VersionGateResult.none;
      final data = jsonDecode(resp.body) as Map<String, dynamic>;
      if (channel == ReleaseChannel.appstore) {
        return _storeResult(data, await _currentVersion());
      }
      final latestBuild = (data['build'] as num?)?.toInt();
      final installUrl = data['install_url'] as String?;
      if (latestBuild == null) {
        return VersionGateResult(needsUpdate: false, installUrl: installUrl);
      }
      if (clientBuild != null && clientBuild < latestBuild) {
        return VersionGateResult(
          needsUpdate: true,
          updateUrl: data['update_url'] as String?,
          latestVersion: data['version'] as String?,
          installUrl: installUrl,
        );
      }
      return VersionGateResult(needsUpdate: false, installUrl: installUrl);
    } catch (_) {
      return VersionGateResult.none;
    }
  }

  /// Установка из App Store: новая версия — только та, что вышла в магазин, а
  /// сравниваются маркетинговые версии (в магазине новая сборка под тем же
  /// номером версии выйти не может). Нет версии или не разобрали — плашки нет.
  VersionGateResult _storeResult(Map<String, dynamic> data, String? current) {
    final latest = data['version'] as String?;
    final url = data['update_url'] as String?;
    if (latest == null || current == null || url == null) {
      return VersionGateResult.none;
    }
    // Сервер, ещё не знающий про канал, отдаёт TestFlight-строку (itms-beta://).
    // Человеку из магазина эта ссылка бесполезна — без https-ссылки магазина
    // плашки нет, как бы ни сравнились версии.
    final host = Uri.tryParse(url)?.host;
    if (host != 'apps.apple.com' && host != 'itunes.apple.com') {
      return VersionGateResult.none;
    }
    if (compareMarketingVersions(latest, current) <= 0) {
      return VersionGateResult.none;
    }
    return VersionGateResult(
      needsUpdate: true,
      updateUrl: url,
      latestVersion: latest,
    );
  }

  /// Этап обязательного обновления для этой сборки (`GET /policy`).
  ///
  /// `null` — проверять нечего (веб, неизвестная платформа, нет build).
  /// `policy == null` при известном build — сервер недоступен или ответ
  /// битый: вызывающий берёт кэш, а не сбрасывает этап.
  Future<({int build, UpdatePolicy? policy})?> fetchPolicy() async {
    if (kIsWeb) return null;
    final platform = _resolvePlatformKey();
    if (platform == null) return null;
    final int? build;
    try {
      build = await _currentBuild();
    } catch (_) {
      return null;
    }
    if (build == null) return null;
    try {
      final bundleId = await _bundleId(platform);
      final channel = await _channel(platform);
      final uri = Uri.parse('$baseUrl/policy/$platform').replace(
        queryParameters: {
          'build': '$build',
          if (bundleId != null) 'bundle': bundleId,
          if (channel.queryValue != null) 'channel': channel.queryValue!,
        },
      );
      final resp = await _http.get(uri).timeout(_timeout);
      // 404 — сервер явно не знает этот ключ: этапа нет, кэш не держим.
      // 5xx и сеть — временный сбой: вызывающий берёт кэш.
      if (resp.statusCode == 404) {
        return (build: build, policy: UpdatePolicy.none);
      }
      if (resp.statusCode != 200) return (build: build, policy: null);
      final data = jsonDecode(resp.body) as Map<String, dynamic>;
      final policy = UpdatePolicy.fromJson(data);
      // Обязательные этапы ведут в TestFlight, которого у человека из App Store
      // нет: даже если сервер ещё не знает про канал, этап ему не показываем.
      // Остальные поля (например dm_encryption) сохраняются.
      return (
        build: build,
        policy: channel == ReleaseChannel.appstore
            ? policy.withStage(UpdateStage.none)
            : policy,
      );
    } catch (_) {
      return (build: build, policy: null);
    }
  }

  /// Ссылка формы заявки на доступ (кнопка «Оставить заявку» на экране входа).
  /// null — кнопку не показываем.
  Future<String?> fetchRequestAccessUrl() async {
    try {
      final resp =
          await _http.get(Uri.parse('$baseUrl/onboarding')).timeout(_timeout);
      if (resp.statusCode != 200) return null;
      final data = jsonDecode(resp.body) as Map<String, dynamic>;
      final url = data['request_access_url'] as String?;
      return (url == null || url.isEmpty) ? null : url;
    } catch (_) {
      return null;
    }
  }
}

/// Сравнение маркетинговых версий вида `2.4.1` (суффикс `+сборка` и `-метка`
/// отбрасываются). Положительное — [a] новее [b]. Если одну из версий не
/// разобрать, возвращает 0: «не новее» — плашку лучше пропустить, чем показать
/// ложную.
int compareMarketingVersions(String a, String b) {
  List<int>? parse(String v) {
    final core = v.trim().split(RegExp(r'[+\-]')).first;
    final nums = <int>[];
    for (final p in core.split('.')) {
      final n = int.tryParse(p);
      if (n == null) return null;
      nums.add(n);
    }
    return nums;
  }

  final x = parse(a);
  final y = parse(b);
  if (x == null || y == null) return 0;
  final len = x.length > y.length ? x.length : y.length;
  for (var i = 0; i < len; i++) {
    final xi = i < x.length ? x[i] : 0;
    final yi = i < y.length ? y[i] : 0;
    if (xi != yi) return xi.compareTo(yi);
  }
  return 0;
}

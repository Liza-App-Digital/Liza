import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/utils/journey.dart';

/// Поэтапное обязательное обновление. Этап считает version-gate
/// (`GET /policy`), клиент только показывает и помнит, что пользователь уже
/// видел/отложил. Карта — howItWoks/lizaUpdates.md.
enum UpdateStage { none, recommended, announce, soft, hard }

class UpdatePolicy {
  const UpdatePolicy({
    required this.stage,
    this.build,
    this.latestBuild,
    this.latestVersion,
    this.updateUrl,
    this.downloadUrl,
    this.announceAt,
    this.softAt,
    this.deadlineAt,
    this.serverNow,
    this.maxPostpones = 3,
    this.softIntervalH = 24,
    this.bannerIntervalH = 72,
    this.readOnlyEnabled = true,
    this.dmEncryption = false,
  });

  final UpdateStage stage;
  final int? build;
  final int? latestBuild;
  final String? latestVersion;
  final String? updateUrl;

  /// Android/Windows: ссылка, по которой сразу скачивается установщик (LABA-3218).
  final String? downloadUrl;
  final DateTime? announceAt;
  final DateTime? softAt;
  final DateTime? deadlineAt;
  final DateTime? serverNow;
  final int maxPostpones;
  final int softIntervalH;
  final int bannerIntervalH;
  final bool readOnlyEnabled;

  /// Шифровать ли НОВЫЕ личные чаты с людьми (LABA-3049). Решает сервер
  /// (`dm_encryption` в `/policy`), по умолчанию выключено: старый сервер и
  /// пустой кэш не меняют поведение клиента.
  final bool dmEncryption;

  static const none = UpdatePolicy(stage: UpdateStage.none);

  bool get readOnly => stage == UpdateStage.hard && readOnlyEnabled;

  static DateTime? _date(Object? raw) =>
      raw is String ? DateTime.tryParse(raw)?.toUtc() : null;

  static UpdatePolicy fromJson(Map<String, dynamic> json) {
    final stage =
        UpdateStage.values.where((s) => s.name == json['stage']).firstOrNull ??
        UpdateStage.none;
    return UpdatePolicy(
      stage: stage,
      build: (json['build'] as num?)?.toInt(),
      latestBuild: (json['latest_build'] as num?)?.toInt(),
      latestVersion: json['latest_version'] as String?,
      updateUrl: json['update_url'] as String?,
      downloadUrl: json['download_url'] as String?,
      announceAt: _date(json['announce_at']),
      softAt: _date(json['soft_at']),
      deadlineAt: _date(json['deadline_at']),
      serverNow: _date(json['server_now']),
      maxPostpones: (json['max_postpones'] as num?)?.toInt() ?? 3,
      softIntervalH: (json['soft_interval_h'] as num?)?.toInt() ?? 24,
      bannerIntervalH: (json['banner_interval_h'] as num?)?.toInt() ?? 72,
      readOnlyEnabled: json['read_only_enabled'] as bool? ?? true,
      dmEncryption: json['dm_encryption'] as bool? ?? false,
    );
  }

  Map<String, dynamic> toJson() => {
    'stage': stage.name,
    'build': build,
    'latest_build': latestBuild,
    'latest_version': latestVersion,
    'update_url': updateUrl,
    'download_url': downloadUrl,
    'announce_at': announceAt?.toIso8601String(),
    'soft_at': softAt?.toIso8601String(),
    'deadline_at': deadlineAt?.toIso8601String(),
    'server_now': serverNow?.toIso8601String(),
    'max_postpones': maxPostpones,
    'soft_interval_h': softIntervalH,
    'banner_interval_h': bannerIntervalH,
    'read_only_enabled': readOnlyEnabled,
    'dm_encryption': dmEncryption,
  };

  UpdatePolicy withStage(UpdateStage newStage) => UpdatePolicy(
    stage: newStage,
    build: build,
    latestBuild: latestBuild,
    latestVersion: latestVersion,
    updateUrl: updateUrl,
    downloadUrl: downloadUrl,
    announceAt: announceAt,
    softAt: softAt,
    deadlineAt: deadlineAt,
    serverNow: serverNow,
    maxPostpones: maxPostpones,
    softIntervalH: softIntervalH,
    bannerIntervalH: bannerIntervalH,
    readOnlyEnabled: readOnlyEnabled,
    dmEncryption: dmEncryption,
  );
}

/// Состояние политики на устройстве: кэш ответа сервера и отметки
/// «показали/отложили».
///
/// Все отметки времени — в СЕРВЕРНОМ времени (`server_now` из ответа плюс
/// прошедшее с ответа), чтобы подкрученные часы устройства не продлевали
/// «Позже» и не прятали экран.
class UpdatePolicyController {
  UpdatePolicyController(this._prefs, {DateTime Function()? clock})
    : _clock = clock ?? DateTime.now;

  final SharedPreferences _prefs;
  final DateTime Function() _clock;

  /// Глобальный слот, как у `VoiceRecordingGuard`: режим чтения нужен и
  /// экрану чата, и списку чатов, и обработчику шаринга.
  static final ValueNotifier<UpdatePolicy> current = ValueNotifier(
    UpdatePolicy.none,
  );

  static bool get readOnly => current.value.readOnly;

  static bool get dmEncryptionEnabled => current.value.dmEncryption;

  /// Режим чтения для кода, который может бежать в ФОНОВОМ изоляте (пуши,
  /// ответ из шторки): там [current] пуст, источник — флаг в prefs. В фоне
  /// перечитываем prefs с диска — изолят мог жить дольше последней записи
  /// главного. В главном изоляте reload не зовём: он заменил бы кэш ещё не
  /// дописанных значений.
  static Future<bool> readOnlyAnywhere({required bool background}) async {
    if (readOnly) return true;
    if (!background) return false;
    // Сбой prefs не должен ломать показ пуша: кнопка ответа просто остаётся.
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      return prefs.getBool(readOnlyKey) ?? false;
    } catch (_) {
      return false;
    }
  }

  static const cacheKey = 'update_policy.cache.v1';

  /// Флаг для фонового обработчика уведомлений (отдельный изолят не видит
  /// [current]): быстрый ответ из шторки в режиме чтения не отправляется.
  static const readOnlyKey = 'update_policy.read_only';
  static const _softShownKey = 'update_policy.soft_shown_at';
  static const _bannerDismissedKey = 'update_policy.banner_dismissed_at';

  /// Кэшированный «hard» старше этого без подтверждения сервера понижается:
  /// офлайн-кэш не должен запирать человека, до которого не доходит kill.
  static const staleHardAfter = Duration(hours: 72);

  UpdatePolicy _read() {
    final raw = _prefs.getString(cacheKey);
    if (raw == null) return UpdatePolicy.none;
    try {
      return UpdatePolicy.fromJson(jsonDecode(raw) as Map<String, dynamic>);
    } catch (_) {
      return UpdatePolicy.none;
    }
  }

  int? get _fetchedAtLocalMs {
    final raw = _prefs.getString(cacheKey);
    if (raw == null) return null;
    try {
      return (jsonDecode(raw) as Map<String, dynamic>)['fetched_at_local_ms']
          as int?;
    } catch (_) {
      return null;
    }
  }

  Future<void> _publish(UpdatePolicy policy) async {
    current.value = policy;
    await _prefs.setBool(readOnlyKey, policy.readOnly);
    if (policy.readOnly) _journeyBlocked();
  }

  /// Свежий ответ сервера для сборки [build].
  Future<void> applyFetched(UpdatePolicy policy, int build) async {
    _journeyBuild(build);
    await _prefs.setString(
      cacheKey,
      jsonEncode({
        ...policy.toJson(),
        'build': build,
        'fetched_at_local_ms': _clock().millisecondsSinceEpoch,
      }),
    );
    await _publish(policy);
  }

  /// Сервер недоступен: берём кэш ЭТОЙ сборки. Кэш другой сборки (человек
  /// обновился) недействителен; без кэша экраны не показываются.
  Future<void> applyUnavailable(int? build) async {
    _journeyBuild(build);
    var cached = _read();
    if (build == null || cached.build != build) {
      await _publish(UpdatePolicy.none);
      return;
    }
    final fetchedAt = _fetchedAtLocalMs;
    if (cached.stage == UpdateStage.hard &&
        (fetchedAt == null ||
            _clock().millisecondsSinceEpoch - fetchedAt >
                staleHardAfter.inMilliseconds)) {
      cached = cached.withStage(UpdateStage.soft);
    }
    await _publish(cached);
  }

  /// Оценка серверного «сейчас». Часы переведены назад — прошедшее считаем
  /// нулевым, а не отрицательным.
  DateTime serverNow() {
    final policy = current.value;
    final base = policy.serverNow;
    final fetchedAt = _fetchedAtLocalMs;
    if (base == null || fetchedAt == null) return _clock().toUtc();
    final elapsed = _clock().millisecondsSinceEpoch - fetchedAt;
    return base.add(Duration(milliseconds: elapsed < 0 ? 0 : elapsed));
  }

  String get _postponesKey =>
      'update_policy.postpones.${current.value.deadlineAt?.toIso8601String()}';

  /// Счётчик — на кампанию (дедлайн): новая кампания начинает с нуля.
  int get postponesUsed => _prefs.getInt(_postponesKey) ?? 0;

  int get postponesLeft {
    final left = current.value.maxPostpones - postponesUsed;
    return left < 0 ? 0 : left;
  }

  bool _intervalPassed(String key, int hours) {
    final raw = _prefs.getInt(key);
    if (raw == null) return true;
    final last = DateTime.fromMillisecondsSinceEpoch(raw, isUtc: true);
    final now = serverNow();
    // Отметка «из будущего» (сдвиг часов/кэш) — интервал считаем прошедшим.
    if (now.isBefore(last)) return true;
    return now.difference(last) >= Duration(hours: hours);
  }

  /// Мягкий экран: этап soft, «Позже» ещё есть, прошло soft_interval_h.
  /// «Позже» исчерпано — экран больше не показываем (остаётся плашка в
  /// списке чатов): блокировка наступает только с дедлайна.
  bool get shouldShowSoft =>
      current.value.stage == UpdateStage.soft &&
      postponesLeft > 0 &&
      _intervalPassed(_softShownKey, current.value.softIntervalH);

  Future<void> markSoftShown() =>
      _prefs.setInt(_softShownKey, serverNow().millisecondsSinceEpoch);

  Future<void> postpone() => _prefs.setInt(_postponesKey, postponesUsed + 1);

  /// Баннер анонса закрываемый и возвращается через banner_interval_h;
  /// на прочих этапах плашку закрыть нельзя.
  bool get bannerVisible {
    final stage = current.value.stage;
    if (stage == UpdateStage.none) return false;
    if (stage != UpdateStage.announce) return true;
    return _intervalPassed(_bannerDismissedKey, current.value.bannerIntervalH);
  }

  Future<void> dismissBanner() =>
      _prefs.setInt(_bannerDismissedKey, serverNow().millisecondsSinceEpoch);

  // ── «Эталон», тип app_update (record-only: у типа нет abandoned_unknown) ──

  /// Показанное обновление ждёт установки: `{from, to, at}`. Переживает
  /// перезапуск — иначе `updated` не увидеть: он наступает в НОВОЙ сборке.
  static const journeyPendingKey = 'update_policy.etalon_pending.v1';

  int? _build;

  /// Режим чтения и плашка пишутся раз за запуск, а не на каждый опрос.
  static bool _blockedRecorded = false;
  static final _bannerPrompted = <String>{};

  @visibleForTesting
  static void resetJourneyForTest() {
    _blockedRecorded = false;
    _bannerPrompted.clear();
  }

  Map<String, Object> _journeyFields({required bool mandatory}) {
    final to = current.value.latestBuild;
    return {'from_build': ?_build, 'to_build': ?to, 'mandatory': mandatory};
  }

  void _journeyBuild(int? build) {
    try {
      if (build == null) return;
      _build = build;
      final raw = _prefs.getString(journeyPendingKey);
      if (raw == null) return;
      final pending = jsonDecode(raw) as Map<String, dynamic>;
      final to = pending['to'] as int?;
      if (to == null) {
        unawaited(_prefs.remove(journeyPendingKey));
        return;
      }
      if (build < to) return;
      final from = pending['from'] as int?;
      final at = pending['at'] as int?;
      final age = at == null ? null : _clock().millisecondsSinceEpoch - at;
      Journey.record('app_update', 'updated', {
        'from_build': ?from,
        'to_build': to,
        'prompt_age_ms': ?(age == null || age < 0 ? null : age),
      });
      unawaited(_prefs.remove(journeyPendingKey));
    } catch (_) {}
  }

  /// Экран или плашка обновления стали видимы (зовётся один раз на показ).
  void journeyPrompted({required bool mandatory}) {
    try {
      final policy = current.value;
      final since = policy.softAt ?? policy.announceAt;
      final age = since == null
          ? null
          : serverNow().difference(since).inMilliseconds;
      Journey.record('app_update', 'prompted', {
        ..._journeyFields(mandatory: mandatory),
        'prompt_age_ms': ?(age == null || age < 0 ? null : age),
      });
      final to = policy.latestBuild;
      final from = _build;
      if (to == null || (from != null && to <= from)) return;
      final raw = _prefs.getString(journeyPendingKey);
      final old = raw == null
          ? const <String, dynamic>{}
          : jsonDecode(raw) as Map<String, dynamic>;
      final oldTo = old['to'] as int?;
      unawaited(
        _prefs.setString(
          journeyPendingKey,
          jsonEncode({
            'from': old['from'] ?? from,
            'to': oldTo != null && oldTo > to ? oldTo : to,
            // Возраст считаем от ПЕРВОГО показа: повторы его не обнуляют.
            'at': old['at'] ?? _clock().millisecondsSinceEpoch,
          }),
        ),
      );
    } catch (_) {}
  }

  /// Плашка в списке чатов: один `prompted` за запуск на этап и сборку —
  /// список чатов пересоздаёт её при каждой навигации.
  void journeyBannerPrompted() {
    try {
      final policy = current.value;
      if (!_bannerPrompted.add('${policy.stage.name}:${policy.latestBuild}')) {
        return;
      }
      journeyPrompted(mandatory: policy.stage == UpdateStage.hard);
    } catch (_) {}
  }

  void journeyDeferred({required bool mandatory}) {
    try {
      Journey.record(
        'app_update',
        'deferred',
        _journeyFields(mandatory: mandatory),
      );
    } catch (_) {}
  }

  void _journeyBlocked() {
    try {
      if (_blockedRecorded) return;
      _blockedRecorded = true;
      Journey.record('app_update', 'blocked', _journeyFields(mandatory: true));
    } catch (_) {}
  }
}

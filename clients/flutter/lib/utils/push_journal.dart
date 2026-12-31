import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart' show AppLifecycleState;

import 'package:crypto/crypto.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Стадия пути уведомления, которую журнал фиксирует.
///
/// Имя (`name`) уходит в JSON как есть — серверный разбор
/// (`deploy/scripts/push_fleet_report.py`) матчит `apns` по этому имени.
enum PushStage {
  /// APNs-пуш дошёл до живого процесса (`didReceiveRemoteNotification`).
  apns,

  /// Ответ нативному гейту баннера у активного окна (`NativeBannerGate`).
  gate,

  /// Локальное уведомление из /sync: показано или упало.
  local,

  /// Локальное уведомление НЕ показано — причина в [PushReason].
  localSkip,

  /// Записано число на бейдже (значение — `value`). Это факт записи, а НЕ
  /// факт отрисовки: read-back бейджа на macOS тавтологичен.
  badge,

  /// Сигнал `[push-config]` (уведомления выключены настройками).
  config,

  /// Мак засыпает / просыпается (NSWorkspace) — без этого «пуш опоздал» и
  /// «Мак спал» неотличимы.
  sleep,
  wake,

  /// Решение нативного `willPresent` у активного приложения.
  native,

  /// Между двумя /sync прошло больше [PushJournal.syncGapThreshold] —
  /// процесс стоял (сон, заморозка). `value` — секунды.
  syncGap,

  /// Запрос разрешения на уведомления: причина — исход (`authGranted` /
  /// `authRefused` / `authError`), `value` — статус ДО запроса
  /// (`UNAuthorizationStatus`), `state` — lifecycle в момент запроса.
  authRequest,

  /// Смена статуса разрешения: причина — новый статус, `value` — прежний
  /// (`-1` — прежний неизвестен, первое наблюдение на установке).
  authStatus,

  /// Исход снятия показанного системой APNs-оригинала (`retractDelivered`):
  /// причина — `retractFound`/`retractMissed`, `value` — мс до находки.
  /// Пишется по `suppressLocal`/`suppressRead`: без него не отличить «вспышка
  /// ≤0,4 с» от «баннер остался на экране».
  retract,

  /// APNs callback после успешной локальной отправки: риск двойного баннера,
  /// а не доказательство показа. `value` — мс от отправки до callback.
  collision,

  /// Нажатие на уведомление ДО выбора комнаты и итог перехода (LABA-3363 / LABA-3233):
  /// позволяет видеть потерянные нажатия на холодном и тёплом старте Android.
  tap,
}

/// Только наблюдённый тип; отсутствие метаданных не означает `other`.
enum PushMediaKind { voice, audio, other, unknown }

enum PushRelationKind {
  none,
  reply,
  replace,
  thread,
  annotation,
  other,
  unknown,
}

enum PushObservationSource { localEvent, apnsPreview, native, localSubmission }

/// Закрытый перечень причин. Свободного текста журнал не принимает
/// (инвариант `RL-push-health-report`: в телеметрию нельзя протащить текст
/// сообщения даже по ошибке — у API нет такого параметра).
enum PushReason {
  // Вердикт classifyNativeBanner / outcome handleApnsMessage.
  suppressLocal,
  suppressRead,
  show,
  unknownEvent,
  noEvent,
  duplicate,
  clearing,
  // Исход retractDelivered.
  retractFound,
  retractMissed,
  // NativeBannerGate.
  suppress,
  banner,
  silent,
  // Ранние выходы showLocalNotification.
  newsAudience,
  activeRoom,
  hiddenRoom,
  tooOld,
  apnsHandled,
  // Исход показа.
  shown,
  failed,
  // Опции натива.
  bannerSoundList,
  soundList,
  none,
  formatted,
  addFailed,
  // [push-config].
  osDenied,
  defaultRuleDisabled,
  // Сон.
  system,
  screens,
  // Исход запроса разрешения.
  authGranted,
  authRefused,
  authError,
  // Статус разрешения (`UNAuthorizationStatus` 0…4).
  authNotDetermined,
  authDenied,
  authAuthorized,
  authProvisional,
  authEphemeral,
  // Переход по нажатию на уведомление (LABA-3363 / LABA-3233).
  tapCold,
  tapWarm,
  tapLocal,
  tapOpened,
  tapStory,
  tapTestPush,
  tapMissingRoom,
  tapNoClient,
  tapRoomTimeout,
  tapError,
}

/// Одна запись журнала. Поля — только числа, enum, хэши и ID записи.
@immutable
class PushJournalEntry {
  const PushJournalEntry({
    required this.timeMs,
    required this.stage,
    this.reason,
    this.state,
    this.eventHash,
    this.roomHash,
    this.value,
    this.recordId,
    this.eventHash128,
    this.accountHash128,
    this.mediaKind,
    this.relationKind,
    this.relationTargetHash128,
    this.source,
    this.runId,
    this.observedBuild,
  });

  final int timeMs;
  final PushStage stage;
  final PushReason? reason;
  final AppLifecycleState? state;
  final String? eventHash;
  final String? roomHash;
  final int? value;
  final String? recordId;
  final String? eventHash128;
  final String? accountHash128;
  final PushMediaKind? mediaKind;
  final PushRelationKind? relationKind;
  final String? relationTargetHash128;
  final PushObservationSource? source;
  final String? runId;
  final String? observedBuild;

  Map<String, Object> toJson() => {
    't': timeMs,
    's': stage.name,
    if (reason != null) 'r': reason!.name,
    if (state != null) 'st': state!.name,
    if (_valid(eventHash, _hashRe) != null) 'e': eventHash!,
    if (_valid(roomHash, _hashRe) != null) 'rm': roomHash!,
    if (value != null) 'v': value!,
    if (_valid(recordId, _recordIdRe) != null) 'id': recordId!,
    if (_valid(eventHash128, _hash128Re) != null) 'e128': eventHash128!,
    if (_valid(accountHash128, _hash128Re) != null) 'a128': accountHash128!,
    if (mediaKind != null) 'kind': mediaKind!.name,
    if (relationKind != null) 'rel': relationKind!.name,
    if (_valid(relationTargetHash128, _hash128Re) != null)
      'target128': relationTargetHash128!,
    if (source != null) 'src': source!.name,
    if (_valid(runId, _hash128Re) != null) 'run_id': runId!,
    if (_valid(runId, _hash128Re) != null) 'process_role': 'dart',
    if (_valid(observedBuild, _buildRe) != null)
      'observed_build': observedBuild!,
  };

  /// Терпимый разбор: битая или чужая строка → null, а не исключение
  /// (журнал дописывается построчно и может оборваться на kill).
  static PushJournalEntry? tryParse(String line) {
    try {
      final raw = jsonDecode(line);
      if (raw is! Map) return null;
      final t = raw['t'];
      final stage = _byName(PushStage.values, raw['s']);
      if (t is! int || stage == null) return null;
      final e = raw['e'];
      final rm = raw['rm'];
      final v = raw['v'];
      return PushJournalEntry(
        timeMs: t,
        stage: stage,
        reason: _byName(PushReason.values, raw['r']),
        state: _byName(AppLifecycleState.values, raw['st']),
        eventHash: _valid(e, _hashRe),
        roomHash: _valid(rm, _hashRe),
        value: v is int ? v : null,
        recordId: _valid(raw['id'], _recordIdRe),
        eventHash128: _valid(raw['e128'], _hash128Re),
        accountHash128: _valid(raw['a128'], _hash128Re),
        mediaKind:
            _byName(PushMediaKind.values, raw['kind']) ??
            (raw['kind'] is String ? PushMediaKind.unknown : null),
        relationKind:
            _byName(PushRelationKind.values, raw['rel']) ??
            (raw['rel'] is String ? PushRelationKind.unknown : null),
        relationTargetHash128: _valid(raw['target128'], _hash128Re),
        source: _byName(PushObservationSource.values, raw['src']),
        runId: _valid(raw['run_id'], _hash128Re),
        observedBuild: _valid(raw['observed_build'], _buildRe),
      );
    } catch (_) {
      return null;
    }
  }

  static T? _byName<T extends Enum>(List<T> values, Object? name) {
    if (name is! String) return null;
    for (final v in values) {
      if (v.name == name) return v;
    }
    return null;
  }

  static final _hashRe = RegExp(r'^[0-9a-f]{8}$');
  static final _hash128Re = RegExp(r'^[0-9a-f]{32}$');
  static final _recordIdRe = RegExp(r'^[0-9a-f]{32}-[0-9]{1,20}$');
  static final _buildRe = RegExp(r'^[0-9][0-9.]{0,31}$');
  static String? _valid(Object? value, RegExp pattern) =>
      value is String && pattern.hasMatch(value) ? value : null;
}

/// Структурный журнал пути уведомлений на устройстве.
///
/// Зачем (спека `2026-10-16-push-telemetry-cohorts-design.md`): разбор
/// «у пользователя не работают пуши» годами упирался в лог, которого нет. Журнал
/// копится сам у всех и раз в сутки уходит хвостом в `[health] push-report`.
/// Сырые `event_id`/`room_id` не пишутся — только [hash8]: сервер хеширует
/// event_id из лога Sygnal так же и сверяет «отправлено — пришло».
///
/// Наблюдатель: ни один метод не бросает и не ждёт IO на вызывающей стороне.
/// В фоновом изоляте (Android FCM) [init] не зовётся — записи остаются в памяти
/// и никуда не пишутся: второй писатель того же файла рвал бы строки.
class PushJournal {
  PushJournal._();

  @visibleForTesting
  PushJournal.forTest();

  static final PushJournal instance = PushJournal._();

  static const int maxEntries = 2000;
  static const int _maxFileBytes = 512 * 1024;
  static const String _fileName = 'push_journal.jsonl';
  static const Duration syncGapThreshold = Duration(minutes: 2);

  /// Первые 8 hex sha256 — общий вектор с `push_fleet_report.py` (AC-13).
  static String hash8(String value) =>
      sha256.convert(utf8.encode(value)).toString().substring(0, 8);

  /// SHA-256/128 — тот же вектор, что `pushAckHash` и Sygnal.
  static String hash128(String value) =>
      sha256.convert(utf8.encode(value)).toString().substring(0, 32);

  final List<PushJournalEntry> _entries = [];
  final List<String> _pending = [];
  File? _file;
  Future<void>? _initializing;
  Timer? _flushTimer;
  bool _needsCompaction = false;
  int? _lastSyncMs;
  int _sequence = 0;
  int _ringEvictions = 0;
  int _pendingEvictions = 0;
  int _diskEvictions = 0;
  int _persistenceFailures = 0;
  late final String _writerId = _newWriterId();
  String? _observedBuild;
  final Set<void Function(PushJournalEntry)> _observers = {};

  /// Только будущие записи: build при экспорте не подменяет build наблюдения.
  void configureObservedBuild(String? build) {
    _observedBuild = PushJournalEntry._valid(build, PushJournalEntry._buildRe);
  }

  void addObserver(void Function(PushJournalEntry) observer) =>
      _observers.add(observer);
  void removeObserver(void Function(PushJournalEntry) observer) =>
      _observers.remove(observer);

  static String _newWriterId() {
    final random = Random.secure();
    return List.generate(
      16,
      (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
  }

  List<PushJournalEntry> get entries => List.unmodifiable(_entries);

  /// Подключить файл и подтянуть прошлые записи. Вызывается один раз из
  /// главного изолята после `FileLogger.init`.
  Future<void> init() {
    if (kIsWeb || _file != null) return Future.value();
    return _initializing ??= _initFile().whenComplete(
      () => _initializing = null,
    );
  }

  Future<void> _initFile() async {
    try {
      final dir = await getApplicationSupportDirectory();
      final file = File('${dir.path}/$_fileName');
      final loaded = <PushJournalEntry>[];
      if (await file.exists()) {
        final lines = await file.readAsLines();
        final start = lines.length > maxEntries ? lines.length - maxEntries : 0;
        for (final line in lines.skip(start)) {
          final e = PushJournalEntry.tryParse(line);
          if (e != null) loaded.add(e);
        }
      }
      // После последнего await берём ВСЕ текущие записи. record уже положил
      // их в pending, включая поступившие во время чтения файла.
      _needsCompaction = file.existsSync() && file.lengthSync() > _maxFileBytes;
      _entries.insertAll(0, loaded);
      _trim();
      _file = file;
      _flushTimer = Timer.periodic(const Duration(seconds: 5), (_) => flush());
    } catch (e) {
      _persistenceFailures++;
      debugPrint('PushJournal init failed: $e');
    }
  }

  void record(
    PushStage stage, {
    PushReason? reason,
    AppLifecycleState? state,
    String? eventId,
    String? roomId,
    String? accountName,
    PushMediaKind? mediaKind,
    PushRelationKind? relationKind,
    String? relationTargetId,
    PushObservationSource? source,
    int? value,
    DateTime? now,
  }) {
    try {
      final entry = PushJournalEntry(
        timeMs: (now ?? DateTime.now()).millisecondsSinceEpoch,
        stage: stage,
        reason: reason,
        state: state,
        eventHash: eventId == null || eventId.isEmpty ? null : hash8(eventId),
        roomHash: roomId == null || roomId.isEmpty ? null : hash8(roomId),
        value: value,
        recordId: '$_writerId-${++_sequence}',
        eventHash128: eventId == null || eventId.isEmpty
            ? null
            : hash128(eventId),
        accountHash128: accountName == null || accountName.isEmpty
            ? null
            : hash128(accountName),
        mediaKind: mediaKind,
        relationKind: relationKind,
        relationTargetHash128:
            relationTargetId == null || relationTargetId.isEmpty
            ? null
            : hash128(relationTargetId),
        source: source,
        runId: _writerId,
        observedBuild: _observedBuild,
      );
      _entries.add(entry);
      _trim();
      _pending.add(jsonEncode(entry.toJson()));
      if (_pending.length > maxEntries) {
        final lost = _pending.length - maxEntries;
        _pendingEvictions += lost;
        _pending.removeRange(0, lost);
      }
      // Наблюдатель копирует critical record и flush до первого await. Ошибка
      // одного слушателя не меняет решение уведомления и остальных слушателей.
      for (final observer in List.of(_observers)) {
        try {
          observer(entry);
        } catch (_) {}
      }
    } catch (_) {
      // Наблюдатель: сбой записи не должен трогать путь уведомления.
    }
  }

  /// Запись от нативного кода (macOS `MacApnsPushPlugin.journal`). Всё, что не
  /// из закрытых перечней, отбрасывается.
  void recordNative(Object? args) {
    if (args is! Map) return;
    final stage = PushJournalEntry._byName(PushStage.values, args['stage']);
    if (stage == null) return;
    final value = args['value'];
    final eventId = args['eventId'];
    // Время — натива: событие сна Dart получает уже после пробуждения.
    final timeMs = args['timeMs'];
    record(
      stage,
      reason: PushJournalEntry._byName(PushReason.values, args['reason']),
      eventId: eventId is String ? eventId : null,
      source: PushObservationSource.native,
      value: value is int ? value : null,
      now: timeMs is int ? DateTime.fromMillisecondsSinceEpoch(timeMs) : null,
    );
  }

  /// Отметка очередного /sync. Пропасть больше порога = процесс стоял.
  void noteSync({DateTime? now}) {
    final ms = (now ?? DateTime.now()).millisecondsSinceEpoch;
    final last = _lastSyncMs;
    _lastSyncMs = ms;
    if (last == null) return;
    final gap = ms - last;
    if (gap >= syncGapThreshold.inMilliseconds) {
      record(
        PushStage.syncGap,
        value: gap ~/ 1000,
        now: DateTime.fromMillisecondsSinceEpoch(ms),
      );
    }
  }

  void flush() {
    final file = _file;
    if (file == null || (_pending.isEmpty && !_needsCompaction)) return;
    try {
      final data = '${_pending.join('\n')}\n';
      final fileBytes = file.existsSync() ? file.lengthSync() : 0;
      // Без fsync: журнал диагностический, потеря хвоста при kill допустима, а
      // fsync на UI-изоляте раз в 5 с — это микрофризы на медленном диске.
      if (_needsCompaction ||
          fileBytes + utf8.encode(data).length > _maxFileBytes) {
        final retained = tail(_entries, _maxFileBytes);
        final count = retained.isEmpty
            ? 0
            : '\n'.allMatches(retained).length + 1;
        final evicted = _entries.length - count;
        final omittedPending = _entries
            .take(evicted)
            .map((entry) => jsonEncode(entry.toJson()))
            .toSet();
        file.writeAsStringSync(retained.isEmpty ? '' : '$retained\n');
        // Меняем память и счётчики только после успешной записи: failed IO
        // оставляет весь хвост для повтора. Кольцо соответствует файлу, поэтому
        // следующий flush не посчитает то же вытеснение повторно.
        _diskEvictions += evicted;
        _ringEvictions += evicted;
        _pendingEvictions += _pending.where(omittedPending.contains).length;
        _entries.removeRange(0, evicted);
      } else {
        file.writeAsStringSync(data, mode: FileMode.append);
      }
      // IO синхронное: между записью и очисткой record не вклинится.
      // При ошибке сохраняем ограниченную очередь для следующего flush.
      _pending.clear();
      _needsCompaction = false;
    } catch (e) {
      _persistenceFailures++;
      debugPrint('PushJournal flush failed: $e');
    }
  }

  void _trim() {
    if (_entries.length > maxEntries) {
      final lost = _entries.length - maxEntries;
      _ringEvictions += lost;
      _entries.removeRange(0, lost);
    }
  }

  /// Хвост журнала (новейшие записи) JSONL-строкой не длиннее [maxBytes].
  static String tail(List<PushJournalEntry> entries, int maxBytes) {
    final lines = <String>[];
    var bytes = 0;
    for (final e in entries.reversed) {
      final line = jsonEncode(e.toJson());
      final size = utf8.encode(line).length + 1;
      if (bytes + size > maxBytes) break;
      bytes += size;
      lines.add(line);
    }
    return lines.reversed.join('\n');
  }

  /// Покрытие ровно того снимка, из которого построен экспортируемый хвост.
  /// Счётчики относятся к процессу, а не ко всей истории установки.
  Map<String, Object> exportCoverage(
    List<PushJournalEntry> snapshot,
    int maxBytes,
  ) {
    final exported = tail(snapshot, maxBytes);
    final count = exported.isEmpty ? 0 : '\n'.allMatches(exported).length + 1;
    final times = snapshot.skip(snapshot.length - count).map((e) => e.timeMs);
    return {
      'retained_entries': snapshot.length,
      'exported_entries': count,
      'tail_truncated': count < snapshot.length,
      if (count > 0) 'first_exported_ms': times.reduce(min),
      if (count > 0) 'last_exported_ms': times.reduce(max),
      'ring_evictions_since_start': _ringEvictions,
      'pending_evictions_since_start': _pendingEvictions,
      // Подмножество ring_evictions: записи, вытесненные из снимка именно
      // байтовым пределом файла (повторная компакция их не пересчитывает).
      'disk_evictions_since_start': _diskEvictions,
      'persistence_failures_since_start': _persistenceFailures,
      'counter_scope': 'process_lifetime',
      'crash_tail': 'best_effort_5s',
    };
  }

  @visibleForTesting
  void resetForTest() {
    _flushTimer?.cancel();
    _flushTimer = null;
    _file = null;
    _needsCompaction = false;
    _entries.clear();
    _pending.clear();
    _lastSyncMs = null;
    _ringEvictions = 0;
    _pendingEvictions = 0;
    _diskEvictions = 0;
    _persistenceFailures = 0;
    _observedBuild = null;
    _observers.clear();
  }
}

/// Счётчики журнала за окно — плоские числа для `extra` push-report.
///
/// Только факты, которые устройство проверяет само. «Пуш потерян» отсюда НЕ
/// выводится: read-grace, mute и сон делают такой вывод ложным на клиенте —
/// доставку считает сервер по хвосту журнала (`push_fleet_report.py`).
abstract final class PushJournalStats {
  static Map<String, num> compute(
    List<PushJournalEntry> entries, {
    required DateTime since,
  }) {
    final sinceMs = since.millisecondsSinceEpoch;
    // Нативные записи (сон) приходят в Dart уже после пробуждения — порядок в
    // списке не хронологический, пары sleep→wake ищем по времени.
    final window = entries.where((e) => e.timeMs >= sinceMs).toList()
      ..sort((a, b) => a.timeMs.compareTo(b.timeMs));
    final out = <String, num>{
      'journal_entries': window.length,
      'apns_received': 0,
      'local_shown': 0,
      'local_failed': 0,
      'collision_risk': 0,
      'badge_writes': 0,
      'sleep_count': 0,
      'sleep_minutes': 0,
      'sync_gap_count': 0,
      'sync_gap_max_s': 0,
    };
    final latencies = <int>[];
    int? sleptAt;
    for (final e in window) {
      switch (e.stage) {
        case PushStage.apns:
          // Сверяется с отправками Sygnal (alert-пуши с event_id) — clearing и
          // повтор того же пуша туда не входят.
          if (e.eventHash != null &&
              e.reason != PushReason.clearing &&
              e.reason != PushReason.duplicate) {
            out['apns_received'] = out['apns_received']! + 1;
          }
          if (e.value != null) latencies.add(e.value!);
        case PushStage.local:
          final key = e.reason == PushReason.failed
              ? 'local_failed'
              : 'local_shown';
          out[key] = out[key]! + 1;
        case PushStage.badge:
          out['badge_writes'] = out['badge_writes']! + 1;
          if (e.value != null) out['badge_last'] = e.value!;
        case PushStage.collision:
          out['collision_risk'] = out['collision_risk']! + 1;
        // Сон дисплея — отдельный счётчик: процесс при нём живёт, а сон
        // системы останавливает всё, включая доставку APNs в процесс.
        case PushStage.sleep when e.reason == PushReason.screens:
          out['screen_sleep_count'] = (out['screen_sleep_count'] ?? 0) + 1;
        case PushStage.wake when e.reason == PushReason.screens:
          break;
        case PushStage.sleep:
          out['sleep_count'] = out['sleep_count']! + 1;
          sleptAt = e.timeMs;
        case PushStage.wake:
          if (sleptAt != null) {
            out['sleep_minutes'] =
                out['sleep_minutes']! + (e.timeMs - sleptAt) ~/ 60000;
            sleptAt = null;
          }
        case PushStage.syncGap:
          out['sync_gap_count'] = out['sync_gap_count']! + 1;
          final v = e.value ?? 0;
          if (v > out['sync_gap_max_s']!) out['sync_gap_max_s'] = v;
        case PushStage.tap:
          switch (e.reason) {
            case PushReason.tapCold:
              out['tap_received'] = (out['tap_received'] ?? 0) + 1;
              out['tap_cold'] = (out['tap_cold'] ?? 0) + 1;
            case PushReason.tapWarm:
              out['tap_received'] = (out['tap_received'] ?? 0) + 1;
              out['tap_warm'] = (out['tap_warm'] ?? 0) + 1;
            case PushReason.tapLocal:
              out['tap_received'] = (out['tap_received'] ?? 0) + 1;
              out['tap_local'] = (out['tap_local'] ?? 0) + 1;
            case PushReason.tapOpened:
            case PushReason.tapStory:
              out['tap_opened'] = (out['tap_opened'] ?? 0) + 1;
            case PushReason.tapMissingRoom:
            case PushReason.tapNoClient:
            case PushReason.tapRoomTimeout:
            case PushReason.tapError:
              out['tap_lost'] = (out['tap_lost'] ?? 0) + 1;
            default:
              break;
          }
        case PushStage.gate:
        case PushStage.localSkip:
        case PushStage.config:
        case PushStage.native:
        case PushStage.authRequest:
        case PushStage.authStatus:
        case PushStage.retract:
          break;
      }
      if (e.reason != null &&
          (e.stage == PushStage.gate ||
              e.stage == PushStage.localSkip ||
              e.stage == PushStage.native ||
              e.stage == PushStage.apns ||
              e.stage == PushStage.authRequest ||
              e.stage == PushStage.authStatus ||
              e.stage == PushStage.retract ||
              e.stage == PushStage.tap)) {
        final key = '${_snake(e.stage.name)}.${_snake(e.reason!.name)}';
        out[key] = (out[key] ?? 0) + 1;
      }
    }
    if (latencies.isNotEmpty) {
      latencies.sort();
      out['apns_latency_p50_s'] = _pct(latencies, 0.5);
      out['apns_latency_p90_s'] = _pct(latencies, 0.9);
      out['apns_latency_max_s'] = latencies.last;
      out['apns_late_2m'] = latencies.where((l) => l >= 120).length;
    }
    return out;
  }

  static int _pct(List<int> sorted, double p) =>
      sorted[((sorted.length - 1) * p).round()];

  static String _snake(String camel) =>
      camel.replaceAllMapped(RegExp('[A-Z]'), (m) => '_${m[0]!.toLowerCase()}');
}

/// Версия ОС «major.minor» из `Platform.operatingSystemVersion` для тега
/// когорты: на macOS строка вида `Version 13.7.8 (Build 22H730)`.
String osMajorMinor(String raw) {
  final m = RegExp(r'(\d+)\.(\d+)').firstMatch(raw);
  if (m != null) return '${m[1]}.${m[2]}';
  final major = RegExp(r'\d+').firstMatch(raw);
  return major?[0] ?? 'unknown';
}

/// Платформа для title push-report — низкая кардинальность.
String pushReportPlatform() {
  if (kIsWeb) return 'web';
  if (Platform.isMacOS) return 'macos';
  if (Platform.isIOS) return 'ios';
  if (Platform.isAndroid) return 'android';
  if (Platform.isWindows) return 'windows';
  return 'linux';
}

/// Наблюдатель статуса разрешения на уведомления (iOS/macOS) — единственный
/// писатель стадий [PushStage.authStatus] и [PushStage.authRequest].
///
/// Зачем (спека `2026-10-28-push-auth-request-telemetry-design.md`): на 8
/// Мак-установках система отвечала Лизе `denied`, а причину установить было
/// нечем — ответ системы на запрос выбрасывался, момент смены статуса не
/// писался. Теперь по журналу и тегам push-report различимо: запрет был ДО
/// запроса, система отказала НА запросе (мгновенно, без человека) или статус
/// сменился ПОЗЖЕ (и в каком окне).
///
/// Все вызовы идут через одну цепочку: resume, отчёт, часовой таймер и запрос
/// читают статус параллельно, и без неё одна смена записалась бы дважды.
abstract final class NotificationAuthTracker {
  static const String lastKey = 'push.auth_last';
  static const String lastSeenKey = 'push.auth_last_seen_ms';
  static const String firstKey = 'push.auth_first';
  static const String firstSessionKey = 'push.auth_first_session';
  static const String changeKey = 'push.auth_change';
  static const String requestKey = 'push.auth_last_request';
  static const String promptKey = 'push.auth_prompt';

  static Future<void> _chain = Future.value();
  static String? _lastRequestSignature;

  /// Имя статуса для тегов — тот же словарь, что `liza.auth`.
  static String statusName(int status) => switch (status) {
    0 => 'not_determined',
    1 => 'denied',
    2 => 'authorized',
    3 => 'provisional',
    4 => 'ephemeral',
    _ => 'unknown_$status',
  };

  static PushReason? statusReason(int status) => switch (status) {
    0 => PushReason.authNotDetermined,
    1 => PushReason.authDenied,
    2 => PushReason.authAuthorized,
    3 => PushReason.authProvisional,
    4 => PushReason.authEphemeral,
    _ => null,
  };

  /// Наблюдённый статус. Смена относительно прошлого (в том числе через
  /// перезапуск — прошлый хранится в `SharedPreferences`) → одна запись
  /// [PushStage.authStatus] и тег окна смены: время смены = время обнаружения,
  /// а `gap` говорит, сколько статус не проверялся до неё.
  ///
  /// [hasSession] передаёт только самое раннее чтение на старте: первый статус
  /// без входа в аккаунт — это свежая установка, с входом — обновление сборки
  /// (там «первый увиденный» статус ничего не говорит о моменте запрета).
  static Future<void> observe(
    int? status, {
    bool? hasSession,
    PushJournal? journal,
    DateTime? now,
  }) {
    if (status == null) return _chain;
    return _chain = _chain.then((_) async {
      try {
        final prefs = await SharedPreferences.getInstance();
        final nowMs = (now ?? DateTime.now()).millisecondsSinceEpoch;
        final last = prefs.getInt(lastKey);
        final lastSeen = prefs.getInt(lastSeenKey);
        if (last != status) {
          (journal ?? PushJournal.instance).record(
            PushStage.authStatus,
            reason: statusReason(status),
            value: last ?? -1,
            now: DateTime.fromMillisecondsSinceEpoch(nowMs),
          );
          await prefs.setInt(lastKey, status);
          if (last != null) {
            final gapS = lastSeen == null ? -1 : (nowMs - lastSeen) ~/ 1000;
            await prefs.setString(
              changeKey,
              jsonEncode({
                'liza.auth_change': '${statusName(last)}>${statusName(status)}',
                'liza.auth_change_gap_s': '$gapS',
              }),
            );
          }
        }
        await prefs.setInt(lastSeenKey, nowMs);
        if (!prefs.containsKey(firstKey)) {
          await prefs.setInt(firstKey, status);
          await prefs.setString(
            firstSessionKey,
            hasSession == null
                ? 'unknown'
                : (hasSession ? 'logged_in' : 'logged_out'),
          );
        }
      } catch (_) {
        // Наблюдатель: сбой не трогает путь уведомления.
      }
    });
  }

  /// Ответ системы на запрос разрешения. Запись в журнал — только когда
  /// ответ отличается от прошлого в этом процессе: запрос повторяется на
  /// каждом resume и для каждого аккаунта, одинаковые записи вытеснили бы
  /// кольцо. Отдельно и навсегда запоминается первый НАСТОЯЩИЙ запрос (статус
  /// до него — «не спрашивали»): только в нём система показывала диалог.
  static Future<void> noteRequest(
    AuthRequestResult r, {
    required AuthRequestSource source,
    AppLifecycleState? state,
    PushJournal? journal,
  }) {
    final signature = '${r.outcome.name}|${r.before}|${r.errorTag}';
    if (signature != _lastRequestSignature) {
      _lastRequestSignature = signature;
      (journal ?? PushJournal.instance).record(
        PushStage.authRequest,
        reason: r.outcome,
        state: state,
        value: r.before ?? -1,
      );
    }
    final tags = <String, String>{
      'liza.auth_req': r.outcome.name,
      'liza.auth_req_source': source.name,
      'liza.auth_req_before': r.before == null
          ? 'unknown'
          : statusName(r.before!),
      if (r.after != null) 'liza.auth_req_after': statusName(r.after!),
      if (r.errorTag != null) 'liza.auth_req_err': r.errorTag!,
      if (r.active != null) 'liza.auth_req_active': '${r.active}',
      if (r.hasWindow != null) 'liza.auth_req_window': '${r.hasWindow}',
      if (r.elapsedMs != null) 'liza.auth_req_ms': '${r.elapsedMs}',
    };
    unawaited(_saveRequest(tags, prompt: r.before == 0));
    return observe(r.after, journal: journal);
  }

  static Future<void> _saveRequest(
    Map<String, String> tags, {
    required bool prompt,
  }) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(requestKey, jsonEncode(tags));
      if (prompt && !prefs.containsKey(promptKey)) {
        await prefs.setString(
          promptKey,
          jsonEncode({
            'liza.auth_prompt': tags['liza.auth_req']!,
            'liza.auth_prompt_source': tags['liza.auth_req_source']!,
            if (tags['liza.auth_req_ms'] != null)
              'liza.auth_prompt_ms': tags['liza.auth_req_ms']!,
          }),
        );
      }
    } catch (_) {}
  }

  /// Теги push-report: первый статус установки, первый настоящий запрос,
  /// последний запрос и последняя смена статуса.
  static Future<Map<String, String>> reportTags() async {
    final out = <String, String>{};
    try {
      final prefs = await SharedPreferences.getInstance();
      final first = prefs.getInt(firstKey);
      if (first != null) {
        out['liza.auth_first'] = statusName(first);
        out['liza.auth_first_session'] =
            prefs.getString(firstSessionKey) ?? 'unknown';
      }
      for (final key in const [promptKey, requestKey, changeKey]) {
        final raw = prefs.getString(key);
        if (raw == null) continue;
        final decoded = jsonDecode(raw);
        if (decoded is Map) {
          decoded.forEach((k, v) {
            if (k is String && v is String) out[k] = v;
          });
        }
      }
    } catch (_) {}
    return out;
  }

  @visibleForTesting
  static void resetForTest() {
    _chain = Future.value();
    _lastRequestSignature = null;
  }
}

/// Кто запросил разрешение — закрытый перечень (уходит в тег).
enum AuthRequestSource { fln, setupPusher, setupFirebase }

/// Ответ натива `requestPermission`. Старый натив возвращал `bool`, новый —
/// словарь (статус до/после, ошибка, активность приложения).
@immutable
class AuthRequestResult {
  const AuthRequestResult({
    required this.granted,
    this.before,
    this.after,
    this.errorDomain,
    this.errorCode,
    this.active,
    this.hasWindow,
    this.elapsedMs,
  });

  final bool granted;
  final int? before;
  final int? after;
  final String? errorDomain;
  final int? errorCode;
  final bool? active;
  final bool? hasWindow;

  /// Сколько шёл запрос — мгновенный отказ (система) против ответа человека.
  final int? elapsedMs;

  static final _domainRe = RegExp(r'^[A-Za-z.]{1,24}$');

  static AuthRequestResult parse(Object? raw, {int? elapsedMs}) {
    if (raw is Map) {
      int? i(Object? v) => v is int ? v : null;
      bool? b(Object? v) => v is bool ? v : null;
      final domain = raw['errorDomain'];
      return AuthRequestResult(
        granted: raw['granted'] == true,
        before: i(raw['before']),
        after: i(raw['after']),
        // Домен ошибки — системная константа; всё, что на неё не похоже, —
        // `other` (в тег не должен попасть произвольный текст).
        errorDomain: domain is String && domain.isNotEmpty
            ? (_domainRe.hasMatch(domain) ? domain : 'other')
            : null,
        errorCode: i(raw['errorCode']),
        active: b(raw['active']),
        hasWindow: b(raw['hasWindow']),
        elapsedMs: elapsedMs,
      );
    }
    return AuthRequestResult(granted: raw == true, elapsedMs: elapsedMs);
  }

  PushReason get outcome => errorDomain != null
      ? PushReason.authError
      : granted
      ? PushReason.authGranted
      : PushReason.authRefused;

  /// `домен:код` ошибки — без текста (в нём может быть путь пользователя).
  String? get errorTag =>
      errorDomain == null ? null : '$errorDomain:${errorCode ?? 0}';
}

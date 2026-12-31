import 'dart:async';

import 'package:flutter/foundation.dart';

import 'package:liza/utils/net_error_class.dart';

/// Явная роль медиа-загрузки в рамках одного `txid` (LABA-3440 P0-2):
/// позволяет отделить прогресс и подтверждение основного файла от превью без
/// ненадёжных эвристик по размеру.
enum UploadMediaRole { main, thumbnail }

/// Контекст попытки отправки, пробрасываемый через Zone по всему асинхронному
/// пути: `StagedMediaSender` → `UploadProgressHttpClient` → `UploadWatch` →
/// `WebUploadTransport`.
class UploadZoneContext {
  const UploadZoneContext({
    required this.txid,
    this.attemptId,
    this.role,
    this.hasPendingThumbnail = false,
  });

  final String txid;
  final int? attemptId;
  final UploadMediaRole? role;
  final bool hasPendingThumbnail;
}

/// Сторож простоя заливки медиа (LABA-3012, `RL-upload-stall-guard`).
///
/// Ни один слой ниже не ограничивает простой ОТДАЧИ тела: `connectionTimeout`
/// действует только на установку соединения, `idleTimeout` — на пул, таймаут
/// SDK (`FixedTimeoutHttpClient`) — только на тело ОТВЕТА, а срок
/// `sendFileEvent` проверяется лишь в `catch`. Повисший сокет держал пузырь
/// «отправляется» до таймаута TCP в ОС (минуты на Apple, до ~15 мин на Android).
///
/// Сторож рвёт заход по ПРОСТОЮ, а не по скорости: живую медленную заливку
/// (20 КБ/с) он не трогает. Обрыв идёт через `http.Abortable` — `IOClient`
/// делает `abort` и бросает `RequestAbortedException` (`ClientException`), то
/// есть SDK видит обычный транспортный сбой и идёт по штатному пути.
///
/// txid заливки берётся из zone ([runWithTxid]): `uploadContent` вызывается
/// прямо в async-теле `sendFileEvent`, zone наследуется — привязка работает и
/// для голосовых, и для сторис, которые мимо `UploadProgressTracker`.
///
/// На Web сторожа нет: `BrowserClient` буферизует тело, прогресса не видно.
abstract final class UploadStallGuard {
  /// Выключатель отката.
  static const enabled = true;

  /// Фаза тела: столько без принятого сокетом чанка — обрыв.
  static const bodyIdle = Duration(seconds: 30);

  /// После последнего чанка ждём заголовки ответа
  /// `headersBase + min(size, drainCapBytes) / drainBytesPerSecond`: байты ещё
  /// лежат в буфере ядра и уходят со скоростью сети.
  static const headersBase = Duration(seconds: 30);
  static const drainBytesPerSecond = 16 * 1024;
  static const drainCapBytes = 4 * 1024 * 1024;

  /// Пузырь пишет «Ждёт сети», если прогресса нет столько.
  static const waitingAfter = Duration(seconds: 10);

  /// Подпись не снимается раньше: на короткой паузе она бы мигала.
  static const waitingHold = Duration(seconds: 3);

  static const _txidKey = #lizaSendTxid;
  static const _contextKey = #lizaSendContext;
  static const _maxStats = 200;

  @visibleForTesting
  static int Function() clock = () => DateTime.now().millisecondsSinceEpoch;

  /// Текущая метка времени в мс (использует инъектируемый [clock] в тестах).
  static int nowMs() => clock();

  static final _stats = <String, SendNetStats>{};
  static final _watches = <String, UploadWatch>{};
  static final _stallAborts = StreamController<StallAbort>.broadcast();
  static final _syncDownClients = <String>{};

  /// Меняется при каждом изменении «Ждёт сети» (пузырь подписан).
  static final ValueNotifier<int> changes = ValueNotifier(0);

  /// Заливка оборвана сторожем ([StallAbort.manual] false) или тапом
  /// «начать заново» (true).
  static Stream<StallAbort> get onStallAbort => _stallAborts.stream;

  static UploadZoneContext? get currentContext {
    final value = Zone.current[_contextKey];
    return value is UploadZoneContext ? value : null;
  }

  static String? get currentTxid {
    final ctx = currentContext;
    if (ctx != null) return ctx.txid;
    final value = Zone.current[_txidKey];
    return value is String ? value : null;
  }

  static int? get currentAttemptId => currentContext?.attemptId;

  static UploadMediaRole? get currentMediaRole => currentContext?.role;

  static bool get currentHasPendingThumbnail =>
      currentContext?.hasPendingThumbnail ?? false;

  static Future<T> runWithTxid<T>(String txid, Future<T> Function() body) =>
      runWithContext(txid: txid, body: body);

  /// Запустить асинхронную операцию с явным контекстом попытки и роли медиа
  /// (LABA-3440 P0-1/P0-2). Если `attemptId` не задан — наследует его из
  /// родительской zone с тем же `txid`.
  static Future<T> runWithContext<T>({
    required String txid,
    int? attemptId,
    UploadMediaRole? role,
    bool hasPendingThumbnail = false,
    required Future<T> Function() body,
  }) {
    final parent = currentContext;
    final resolvedAttemptId =
        attemptId ?? (parent?.txid == txid ? parent?.attemptId : null);
    final ctx = UploadZoneContext(
      txid: txid,
      attemptId: resolvedAttemptId,
      role: role,
      hasPendingThumbnail: hasPendingThumbnail,
    );
    return runZoned(body, zoneValues: {_txidKey: txid, _contextKey: ctx});
  }

  static SendNetStats? statsFor(String txid) => _stats[txid];

  static SendNetStats statsOrCreate(String txid) {
    final existing = _stats.remove(txid);
    final stats = existing ?? SendNetStats._();
    _stats[txid] = stats;
    while (_stats.length > _maxStats) {
      _stats.remove(_stats.keys.first);
    }
    return stats;
  }

  /// Наблюдение за одной media-заливкой. [txid] null — заливка вне отправки
  /// сообщения (аватар): сторож работает, статистика не копится.
  static UploadWatch watch({
    String? txid,
    int? size,
    int? attemptId,
    UploadMediaRole? role,
    bool hasPendingThumbnail = false,
  }) {
    final stats = txid == null ? null : statsOrCreate(txid);
    final watch = UploadWatch._(
      txid,
      stats,
      size,
      attemptId: attemptId,
      role: role,
      hasPendingThumbnail: hasPendingThumbnail,
    );
    if (txid != null) {
      final previous = _watches[txid];
      if (previous != null && !identical(previous, watch)) {
        // Смена активного наблюдателя (новая попытка или превью) —
        // отменяем таймеры старого, не сбрасывая статус нового.
        previous._cancelTimers();
      }
      _watches[txid] = watch;
    }
    return watch;
  }

  /// Оборвать текущий заход [txid] (тап по «Ждёт сети»). false — заливки нет.
  static bool abortNow(String txid) {
    final watch = _watches[txid];
    if (watch == null) return false;
    watch._fireAbort(stall: false);
    return true;
  }

  /// Sync клиента [clientName] в сетевой ошибке — пузыри в `sending` старше
  /// [waitingAfter] тоже пишут «Ждёт сети».
  static void setSyncDown(String clientName, bool down) {
    final changed = down
        ? _syncDownClients.add(clientName)
        : _syncDownClients.remove(clientName);
    if (changed) _notify();
  }

  static bool get syncDown => _syncDownClients.isNotEmpty;

  /// Заливка [txid] сейчас стоит без прогресса дольше [waitingAfter].
  static bool isStalled(String txid) => _stats[txid]?.waiting ?? false;

  static void _notify() => changes.value++;

  @visibleForTesting
  static void resetForTest() {
    for (final w in _watches.values.toList()) {
      w._cancelTimers();
    }
    _watches.clear();
    _stats.clear();
    _syncDownClients.clear();
    clock = () => DateTime.now().millisecondsSinceEpoch;
  }
}

typedef StallAbort = ({String txid, bool manual});

/// Сетевая статистика отправки по txid — источник полей `msg_send` и статуса
/// «Ждёт сети». Только числа и перечисления.
class SendNetStats {
  SendNetStats._();

  final _attemptsBySize = <int, int>{};

  /// Media-заливок (все заходы, включая превью).
  int requests = 0;
  int errors = 0;
  int? sizeBytes;
  int sentBytesMax = 0;

  /// Сумма времени фазы тела по всем заходам.
  int uploadMs = 0;

  /// Последний заход: от последнего байта тела до заголовков ответа.
  int? serverWaitMs;

  /// Самый долгий простой между чанками.
  int uploadStallMs = 0;
  bool stallAbort = false;
  String? errClass;
  int? httpStatus;

  /// Последний активный attemptId (изоляция поздних колбэков, LABA-3440 P0-1).
  int? activeAttemptId;

  /// Раздельные отметки наблюдаемости стадий (LABA-3440 P1):
  /// завершение передачи тела браузером/сокетом, подтверждение MXC и доставка.
  int? bodyUploadedMs;
  int? mxcConfirmedMs;
  int? sentMs;

  /// Исход сверки/компенсации отменённого `PUT /send` (`redacted` / `failed`,
  /// LABA-3440 AC-45).
  String? cancelReconcileOutcome;

  /// prepare → upload_body → upload_wait → upload_response → upload_thumbnail
  /// → send_event (только после валидного подтверждения MXC).
  String phase = 'prepare';
  bool uploadDone = false;
  bool waiting = false;
  int? _waitingSince;

  /// Заходы основного файла (самого крупного тела).
  int get uploadAttempts =>
      sizeBytes == null ? 0 : _attemptsBySize[sizeBytes] ?? 0;

  bool isAttemptAllowed(int? attemptId) {
    if (attemptId == null || activeAttemptId == null) return true;
    return attemptId >= activeAttemptId!;
  }

  void _startAttempt(int? size, {int? attemptId, UploadMediaRole? role}) {
    if (attemptId != null) {
      if (activeAttemptId != null && attemptId < activeAttemptId!) return;
      activeAttemptId = attemptId;
    }
    requests++;
    if (size != null) {
      _attemptsBySize[size] = (_attemptsBySize[size] ?? 0) + 1;
      // Для явного thumbnail не перетираем размер основного файла.
      if (role != UploadMediaRole.thumbnail &&
          (sizeBytes == null || size > sizeBytes!)) {
        sizeBytes = size;
      }
    }
    phase = role == UploadMediaRole.thumbnail
        ? 'upload_thumbnail'
        : 'upload_body';
  }

  /// Начало upload-попытки в режиме без побайтового стрима (legacy Web).
  void recordUploadAttemptStart(int? size, {int? attemptId}) =>
      _startAttempt(size, attemptId: attemptId);

  /// Ответ upload-попытки в режиме без побайтового стрима (legacy Web).
  /// `uploadDone = true` ставится только при `confirmedMxc == true`
  /// (после валидации `mxc://` — LABA-3440 P0-4 / AC-30).
  void recordUploadResponse({
    required int status,
    required int elapsedMs,
    int? bytesSent,
    bool confirmedMxc = false,
    int? attemptId,
  }) {
    if (!isAttemptAllowed(attemptId)) return;
    if (elapsedMs > 0) uploadMs += elapsedMs;
    if (status >= 200 && status < 300) {
      if (confirmedMxc) {
        if (bytesSent != null && bytesSent > sentBytesMax) {
          sentBytesMax = bytesSent;
        }
        mxcConfirmedMs = UploadStallGuard.clock();
        uploadDone = true;
        phase = 'send_event';
      } else {
        phase = 'upload_response';
      }
    } else if (status >= 400) {
      errors++;
      httpStatus = status;
      errClass = netErrorClass(Object(), httpStatus: status);
      phase = 'upload_wait';
    }
  }

  /// Сетевая ошибка upload-попытки в режиме без побайтового стрима (legacy Web).
  void recordUploadError(
    Object error, {
    required int elapsedMs,
    int? attemptId,
  }) {
    if (!isAttemptAllowed(attemptId)) return;
    if (elapsedMs > 0) uploadMs += elapsedMs;
    errors++;
    errClass = netErrorClass(error);
    phase = 'upload_body';
  }

  /// Фиксация успешной доставки `PUT /send`.
  void recordSendEventConfirmed({int? attemptId}) {
    if (!isAttemptAllowed(attemptId)) return;
    sentMs = UploadStallGuard.clock();
    phase = 'send_event';
  }

  /// Ошибка запроса `PUT /send/…/<txid>` (вне заливки).
  void recordSendEventError(Object error) {
    errors++;
    errClass = netErrorClass(error);
    phase = 'send_event';
  }

  void recordSendEventStatus(int status) {
    if (status < 400) return;
    httpStatus = status;
    errors++;
    errClass = netErrorClass(Object(), httpStatus: status);
    phase = 'send_event';
  }

  /// Поля `msg_send` (контракт `etalon_protocol.py`).
  Map<String, Object> journeyFields() => {
    if (sizeBytes != null) 'size_bytes': sizeBytes!,
    if (requests > 0) ...{
      'sent_bytes_max': sentBytesMax,
      'upload_attempts': uploadAttempts,
      'upload_ms': uploadMs,
      'upload_stall_ms': uploadStallMs,
      'stall_abort': stallAbort,
    },
    if (serverWaitMs != null) 'server_wait_ms': serverWaitMs!,
    if (errClass != null) 'err_class': errClass!,
    if (httpStatus != null) 'http_status': httpStatus!,
  };
}

/// Один заход заливки: таймеры простоя, триггер обрыва, учёт байт.
class UploadWatch {
  UploadWatch._(
    this.txid,
    this.stats,
    this.size, {
    this.attemptId,
    this.role,
    this.hasPendingThumbnail = false,
  }) {
    _startedAt = UploadStallGuard.clock();
    _lastChunkAt = _startedAt;
    stats?._startAttempt(size, attemptId: attemptId, role: role);
    _armBodyIdle();
    _armWaiting();
  }

  final String? txid;
  final SendNetStats? stats;
  final int? size;
  final int? attemptId;
  final UploadMediaRole? role;
  final bool hasPendingThumbnail;
  final _abort = Completer<void>();
  late final int _startedAt;
  late int _lastChunkAt;
  int? _bodyDoneAt;
  int _sent = 0;
  bool _ended = false;
  Timer? _idleTimer;
  Timer? _waitTimer;
  Timer? _clearWaitTimer;

  /// Для `http.Abortable.abortTrigger`.
  Future<void> get abortTrigger => _abort.future;
  bool get aborted => _abort.isCompleted;

  /// Принадлежит ли этот наблюдатель активной попытке [txid].
  /// Поздние колбэки попытки A после старта B возвращают `false` и не могут
  /// мутировать состояние, таймеры или `waiting` попытки B (LABA-3440 P0-1).
  bool get _isCurrentAttempt {
    final id = txid;
    if (id != null && !identical(UploadStallGuard._watches[id], this)) {
      return false;
    }
    final s = stats;
    if (s != null &&
        attemptId != null &&
        s.activeAttemptId != null &&
        s.activeAttemptId != attemptId) {
      return false;
    }
    return true;
  }

  void onChunk(int bytes) {
    if (_ended || !_isCurrentAttempt) return;
    final now = UploadStallGuard.clock();
    final gap = now - _lastChunkAt;
    _lastChunkAt = now;
    _sent += bytes;
    final s = stats;
    if (s != null) {
      if (gap > s.uploadStallMs) s.uploadStallMs = gap;
      if (role != UploadMediaRole.thumbnail && _sent > s.sentBytesMax) {
        s.sentBytesMax = _sent;
      }
    }
    _armBodyIdle();
    _armWaiting();
    _clearWaitingSoon();
  }

  void onBodyDone() {
    if (_ended || _bodyDoneAt != null) return;
    final now = UploadStallGuard.clock();
    _bodyDoneAt = now;
    // Тело передано — отменяем таймер «Ждёт сети» и снимаем waiting, чтобы
    // «Ждёт сети» не конкурировал с фазой «Ожидание сервера» (LABA-3440 P0-4 / AC-19).
    _waitTimer?.cancel();
    _waitTimer = null;
    _clearWaitTimer?.cancel();
    _clearWaitTimer = null;
    if (_isCurrentAttempt) {
      _setWaiting(false);
      stats
        ?..uploadMs += now - _startedAt
        ..bodyUploadedMs = now
        ..phase = 'upload_wait';
    }
    final drain = (size ?? 0).clamp(0, UploadStallGuard.drainCapBytes);
    _idleTimer?.cancel();
    _idleTimer = Timer(
      UploadStallGuard.headersBase +
          Duration(
            milliseconds: drain * 1000 ~/ UploadStallGuard.drainBytesPerSecond,
          ),
      () => _fireAbort(stall: true),
    );
  }

  /// Получены HTTP-заголовки ответа.
  /// На `2xx` НЕ ставит `uploadDone = true` до валидации `content_uri`
  /// ([onMxcConfirmed]) — AC-17 / AC-30. На `>= 400` завершает наблюдение.
  void onResponse(int status) {
    if (_ended) return;
    if (!_isCurrentAttempt) {
      _end();
      return;
    }
    final now = UploadStallGuard.clock();
    final s = stats;
    if (s != null) {
      final bodyDone = _bodyDoneAt;
      if (bodyDone == null) {
        s.uploadMs += now - _startedAt;
      } else {
        s.serverWaitMs = now - bodyDone;
      }
      if (status >= 200 && status < 300) {
        s.phase = 'upload_response';
      } else if (status >= 400) {
        s.errors++;
        s.httpStatus = status;
        s.errClass = netErrorClass(Object(), httpStatus: status);
        _end();
        return;
      }
    }
    if (status < 200 || status >= 300) {
      _end();
    } else {
      // Останавливаем таймеры ожидания ответа, ждём быстрого чтения ~80-байт
      // JSON и подтверждения MXC в `onMxcConfirmed()` / `onError()`.
      _cancelTimers();
      _setWaiting(false);
    }
  }

  /// Вызывается ПОСЛЕ строгого парсинга и валидации `mxc://` из тела 2xx ответа.
  void onMxcConfirmed() {
    if (_ended) return;
    if (_isCurrentAttempt) {
      final s = stats;
      if (s != null) {
        s.mxcConfirmedMs = UploadStallGuard.clock();
        if (role == UploadMediaRole.main && hasPendingThumbnail) {
          // Основной файл подтверждён, но впереди загрузка превью:
          // `uploadDone` и `send_event` наступят после превью (P0-2).
          s.phase = 'upload_thumbnail';
        } else {
          s
            ..uploadDone = true
            ..phase = 'send_event';
        }
      }
    }
    _end();
  }

  void onError(Object error) {
    if (_ended) return;
    if (_isCurrentAttempt) {
      final s = stats;
      if (s != null) {
        if (_bodyDoneAt == null) {
          s.uploadMs += UploadStallGuard.clock() - _startedAt;
        }
        s.errors++;
        s.errClass = netErrorClass(error);
      }
    }
    _end();
  }

  /// Немедленный обрыв по отмене пользователем (не stall и не manual-restart).
  void abortForCancel() {
    if (!_abort.isCompleted) _abort.complete();
    _end();
  }

  void _fireAbort({required bool stall}) {
    if (_abort.isCompleted || _ended) return;
    if (stall && _isCurrentAttempt) stats?.stallAbort = true;
    _abort.complete();
    final id = txid;
    if (id != null && _isCurrentAttempt) {
      UploadStallGuard._stallAborts.add((txid: id, manual: !stall));
    }
  }

  void _armBodyIdle() {
    if (_bodyDoneAt != null) return;
    _idleTimer?.cancel();
    _idleTimer = Timer(
      UploadStallGuard.bodyIdle,
      () => _fireAbort(stall: true),
    );
  }

  void _armWaiting() {
    if (stats == null || _bodyDoneAt != null) return;
    _waitTimer?.cancel();
    _waitTimer = Timer(UploadStallGuard.waitingAfter, () {
      if (_ended || _bodyDoneAt != null || !_isCurrentAttempt) return;
      final s = stats!;
      _clearWaitTimer?.cancel();
      _clearWaitTimer = null;
      if (s.waiting) return;
      s
        ..waiting = true
        .._waitingSince = UploadStallGuard.clock();
      UploadStallGuard._notify();
    });
  }

  /// Прогресс пошёл — подпись снимаем не раньше [UploadStallGuard.waitingHold].
  void _clearWaitingSoon() {
    if (!_isCurrentAttempt) return;
    final s = stats;
    if (s == null || !s.waiting || _clearWaitTimer != null) return;
    final shown = UploadStallGuard.clock() - (s._waitingSince ?? 0);
    final left = UploadStallGuard.waitingHold.inMilliseconds - shown;
    if (left <= 0) {
      _setWaiting(false);
      return;
    }
    _clearWaitTimer = Timer(Duration(milliseconds: left), () {
      _clearWaitTimer = null;
      if (_isCurrentAttempt) _setWaiting(false);
    });
  }

  void _setWaiting(bool value) {
    if (!_isCurrentAttempt) return;
    final s = stats;
    if (s == null || s.waiting == value) return;
    s.waiting = value;
    UploadStallGuard._notify();
  }

  void _end() {
    _ended = true;
    _cancelTimers();
    final isCurrent = _isCurrentAttempt;
    if (isCurrent) {
      _setWaiting(false);
    }
    final id = txid;
    if (id != null && identical(UploadStallGuard._watches[id], this)) {
      UploadStallGuard._watches.remove(id);
    }
  }

  void _cancelTimers() {
    _idleTimer?.cancel();
    _waitTimer?.cancel();
    _clearWaitTimer?.cancel();
    _clearWaitTimer = null;
  }
}

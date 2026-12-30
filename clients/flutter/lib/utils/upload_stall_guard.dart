import 'dart:async';

import 'package:flutter/foundation.dart';

import 'package:liza/utils/net_error_class.dart';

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

  static String? get currentTxid {
    final value = Zone.current[_txidKey];
    return value is String ? value : null;
  }

  static Future<T> runWithTxid<T>(String txid, Future<T> Function() body) =>
      runZoned(body, zoneValues: {_txidKey: txid});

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
  static UploadWatch watch({String? txid, int? size}) {
    final watch = UploadWatch._(
      txid,
      txid == null ? null : statsOrCreate(txid),
      size,
    );
    if (txid != null) _watches[txid] = watch;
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

  /// prepare → upload_body → upload_wait → send_event (после 2xx заливки).
  String phase = 'prepare';
  bool uploadDone = false;
  bool waiting = false;
  int? _waitingSince;

  /// Заходы основного файла (самого крупного тела).
  int get uploadAttempts =>
      sizeBytes == null ? 0 : _attemptsBySize[sizeBytes] ?? 0;

  void _startAttempt(int? size) {
    requests++;
    if (size != null) {
      _attemptsBySize[size] = (_attemptsBySize[size] ?? 0) + 1;
      if (sizeBytes == null || size > sizeBytes!) sizeBytes = size;
    }
    phase = 'upload_body';
  }

  /// Начало upload-попытки в режиме без побайтового стрима (Web — LABA-3374).
  void recordUploadAttemptStart(int? size) => _startAttempt(size);

  /// Ответ upload-попытки в режиме без побайтового стрима (Web — LABA-3374).
  void recordUploadResponse({
    required int status,
    required int elapsedMs,
    int? bytesSent,
  }) {
    if (elapsedMs > 0) uploadMs += elapsedMs;
    if (status >= 200 && status < 300) {
      if (bytesSent != null && bytesSent > sentBytesMax) {
        sentBytesMax = bytesSent;
      }
      uploadDone = true;
      phase = 'send_event';
    } else if (status >= 400) {
      errors++;
      httpStatus = status;
      errClass = netErrorClass(Object(), httpStatus: status);
      phase = 'upload_wait';
    }
  }

  /// Сетевая ошибка upload-попытки в режиме без побайтового стрима (Web).
  void recordUploadError(Object error, {required int elapsedMs}) {
    if (elapsedMs > 0) uploadMs += elapsedMs;
    errors++;
    errClass = netErrorClass(error);
    phase = 'upload_body';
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
  UploadWatch._(this.txid, this.stats, this.size) {
    _startedAt = UploadStallGuard.clock();
    _lastChunkAt = _startedAt;
    stats?._startAttempt(size);
    _armBodyIdle();
    _armWaiting();
  }

  final String? txid;
  final SendNetStats? stats;
  final int? size;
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

  void onChunk(int bytes) {
    if (_ended) return;
    final now = UploadStallGuard.clock();
    final gap = now - _lastChunkAt;
    _lastChunkAt = now;
    _sent += bytes;
    final s = stats;
    if (s != null) {
      if (gap > s.uploadStallMs) s.uploadStallMs = gap;
      if (_sent > s.sentBytesMax) s.sentBytesMax = _sent;
    }
    _armBodyIdle();
    _armWaiting();
    _clearWaitingSoon();
  }

  void onBodyDone() {
    if (_ended || _bodyDoneAt != null) return;
    final now = UploadStallGuard.clock();
    _bodyDoneAt = now;
    stats
      ?..uploadMs += now - _startedAt
      ..phase = 'upload_wait';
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

  void onResponse(int status) {
    if (_ended) return;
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
        s
          ..uploadDone = true
          ..phase = 'send_event';
      } else if (status >= 400) {
        s.errors++;
        s.httpStatus = status;
        s.errClass = netErrorClass(Object(), httpStatus: status);
      }
    }
    _end();
  }

  void onError(Object error) {
    if (_ended) return;
    final s = stats;
    if (s != null) {
      if (_bodyDoneAt == null) {
        s.uploadMs += UploadStallGuard.clock() - _startedAt;
      }
      s.errors++;
      s.errClass = netErrorClass(error);
    }
    _end();
  }

  void _fireAbort({required bool stall}) {
    if (_abort.isCompleted || _ended) return;
    if (stall) stats?.stallAbort = true;
    _abort.complete();
    final id = txid;
    if (id != null) {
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
    if (stats == null) return;
    _waitTimer?.cancel();
    _waitTimer = Timer(UploadStallGuard.waitingAfter, () {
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
      _setWaiting(false);
    });
  }

  void _setWaiting(bool value) {
    final s = stats;
    if (s == null || s.waiting == value) return;
    s.waiting = value;
    UploadStallGuard._notify();
  }

  void _end() {
    _ended = true;
    _cancelTimers();
    _setWaiting(false);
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

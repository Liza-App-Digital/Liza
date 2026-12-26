import 'dart:async';

import 'dart:io' show HandshakeException, SocketException, TlsException;

import 'package:http/http.dart' show ClientException;
import 'package:matrix/matrix.dart';

import 'package:liza/utils/file_description.dart';
import 'package:liza/utils/journey.dart';
import 'package:liza/utils/media_qoe_session.dart';
import 'package:liza/utils/pending_send_echo.dart';

/// Что видно из подготовки файла (скачать → расшифровать): без этого отказ
/// «network» за 30 с не отличить от медленного соединения, обрыва тела или
/// двух подряд таймаутов подключения (разбор 04.12: два отказа ровно по 30,0 с).
class AudioPrepareStats {
  /// Сколько раз стартовала загрузка (1 или 2: единственный повтор обрыва).
  int attempts = 0;

  /// От начала подготовки до первого принятого байта; null — байт так и не пришёл.
  int? firstByteMs;

  /// Сколько байт принято в последней попытке.
  int bytesRecv = 0;

  /// Размер вложения по `info.size` события.
  int? fileBytes;

  /// Заполнено true при попадании в in-memory кэш Web (`WebAudioCache`).
  bool fromMemoryCache = false;

  final Stopwatch _clock = Stopwatch()..start();

  void startAttempt() {
    attempts++;
    bytesRecv = 0;
  }

  void onReceived(int received) {
    if (received > 0 && firstByteMs == null) {
      firstByteMs = _clock.elapsedMilliseconds;
    }
    bytesRecv = received;
  }
}

/// Класс транспортной ошибки для `err_class` (закрытое перечисление сервера).
String audioPlayErrorClass(Object error) {
  final text = error.toString().toLowerCase();
  if (error is TimeoutException || text.contains('timed out')) return 'timeout';
  if (error is HandshakeException ||
      error is TlsException ||
      text.contains('handshake') ||
      text.contains('certificate')) {
    return 'tls';
  }
  if (text.contains('failed host lookup') || text.contains('nodename')) {
    return 'dns';
  }
  if (error is SocketException ||
      error is ClientException ||
      text.contains('connection') ||
      text.contains('broken pipe')) {
    return 'closed';
  }
  return 'other';
}

/// Попытки «Эталона» `audio_play`: тап play (или авто-переход цепочки) →
/// позиция плеера > 0. Возврат `play()` сигналом не годится: just_audio
/// резолвит его в конце трека, а при отказе аудиосессии — никогда.
///
/// Живёт в [AudioAutoPlayService]: плеер глобальный и переживает пузырь,
/// значит и открытая попытка тоже. Активная попытка одна — новая закрывает
/// прежнюю как `canceled`.
class AudioPlayJourney {
  AudioPlayJourney({this.noProgressTimeout = const Duration(seconds: 10)});

  final Duration noProgressTimeout;

  AudioPlayAttempt? _current;

  AudioPlayAttempt? get current => _current;

  /// [tapAtMs] — момент тапа по часам [Journey.clock] (тап мог ждать отмену
  /// чужой подготовки до старта попытки).
  AudioPlayAttempt begin(
    Event event, {
    required String surface,
    required bool autoplayNext,
    int? tapAtMs,
  }) {
    _current?.cancel();
    final attempt = AudioPlayAttempt._(
      this,
      surface: surface,
      autoplayNext: autoplayNext,
      tapAtMs: tapAtMs ?? Journey.clock(),
      fields: audioPlayEventFields(event),
    );
    _current = attempt;
    attempt._probeCached(event);
    return attempt;
  }

  /// Снять ожидающую попытку: плеер погашен пользователем или teardown'ом.
  void cancel() => _current?.cancel();

  /// Ошибка плеера [player] ([AudioPlayer.errorStream]) до первого звука.
  /// Чужой плеер (прежний трек, пока готовится следующий) попытку не валит.
  void failFor(Object player, String errorKind) {
    final c = _current;
    if (c != null && identical(c._player, player)) c.fail(errorKind);
  }
}

/// Поля из самого события: длительность, шифрование и хэш-метки чата и
/// сообщения ([MediaQoe.tags]). Сырых идентификаторов нет.
Map<String, Object> audioPlayEventFields(Event event) {
  final fields = <String, Object>{};
  try {
    final ms = event.content
        .tryGetMap<String, Object?>('info')
        ?.tryGet<int>('duration');
    if (ms != null && ms >= 0) fields['audio_ms'] = ms;
    fields['e2ee'] = event.isAttachmentEncrypted;
    fields.addAll(MediaQoe.tags(roomId: event.roomId, eventId: event.eventId));
  } catch (_) {}
  return fields;
}

class AudioPlayAttempt {
  AudioPlayAttempt._(
    this._owner, {
    required String surface,
    required bool autoplayNext,
    required int tapAtMs,
    required Map<String, Object> fields,
  }) : _tapAtMs = tapAtMs,
       _attempt = Journey.start('audio_play', stage: 'prepare'),
       _fields = {...fields, 'surface': surface, 'autoplay_next': autoplayNext};

  final AudioPlayJourney _owner;
  final JourneyAttempt _attempt;
  final int _tapAtMs;
  final Map<String, Object> _fields;
  StreamSubscription<Duration>? _positionSub;
  Timer? _noProgress;
  Object? _player;

  bool get done => _attempt.done;

  /// `play()` уже вызван и идёт наблюдение за позицией.
  bool get watching => _watching;
  bool _watching = false;

  void _probeCached(Event event) {
    try {
      event
          .isAttachmentInLocalStore()
          .then((v) {
            if (!done) _fields['cached'] = v;
          })
          .catchError((_) {});
    } catch (_) {}
  }

  /// Файл готов: [downloadMs] — время подготовки (скачать, расшифровать,
  /// переупаковать).
  void prepared(int downloadMs, {AudioPrepareStats? stats}) {
    if (done) return;
    _fields['download_ms'] = downloadMs < 0 ? 0 : downloadMs;
    if (stats != null) _applyStats(stats);
    _stageStartedMs = Journey.clock();
    _attempt.stage('source');
  }

  int? _stageStartedMs;
  int? _playCalledMs;

  void _applyStats(AudioPrepareStats stats) {
    if (stats.fromMemoryCache) _fields['cached'] = true;
    if (stats.attempts > 0) _fields['dl_attempts'] = stats.attempts;
    final first = stats.firstByteMs;
    if (first != null) _fields['first_byte_ms'] = first;
    _fields['bytes_recv'] = stats.bytesRecv;
    final size = stats.fileBytes;
    if (size != null && size > 0) _fields['file_bytes'] = size;
  }

  /// Источник поставлен в плеер ([AudioPlayer.setFilePath] вернулся).
  void sourceReady() {
    final started = _stageStartedMs;
    if (done || started == null) return;
    _fields['source_ms'] = (Journey.clock() - started).clamp(0, 86400000);
  }

  /// `play()` вызван — ждём первую ненулевую позицию не дольше таймаута.
  /// Свой независимый наблюдатель: основной путь позицию не ждёт.
  void watch(Stream<Duration> position, {Object? player}) {
    if (done) return;
    _player = player;
    _playCalledMs = Journey.clock();
    _attempt.stage('play');
    _watching = true;
    try {
      _positionSub = position.listen(
        (p) {
          if (p > Duration.zero) _finish('playing');
        },
        onError: (_) {},
        cancelOnError: false,
      );
      _noProgress = Timer(
        _owner.noProgressTimeout,
        () => _finish('failed', 'no_progress'),
      );
    } catch (_) {}
  }

  /// [error] и [stats] — для разбора причины: класс ошибки и на чём оборвалось.
  void fail(String errorKind, {Object? error, AudioPrepareStats? stats}) {
    if (done) return;
    if (stats != null) {
      _applyStats(stats);
      _fields['fail_phase'] = stats.bytesRecv > 0 ? 'body' : 'connect';
    }
    if (error != null) _fields['err_class'] = audioPlayErrorClass(error);
    _finish('failed', errorKind);
  }

  void cancel() => _finish('canceled');

  void _finish(String outcome, [String? errorKind]) {
    if (done) return;
    _positionSub?.cancel();
    _positionSub = null;
    _noProgress?.cancel();
    _noProgress = null;
    if (identical(_owner._current, this)) _owner._current = null;
    final fields = {..._fields};
    if (outcome == 'playing') {
      fields['tap_to_sound_ms'] = (Journey.clock() - _tapAtMs).clamp(
        0,
        86400000,
      );
      final played = _playCalledMs;
      if (played != null) {
        fields['play_ms'] = (Journey.clock() - played).clamp(0, 86400000);
      }
    }
    if (errorKind != null) fields['error_kind'] = errorKind;
    _attempt.finish(outcome, fields);
  }
}

/// Ошибка подготовки/плеера → короткий `error_kind` ([a-z0-9_]).
/// Сбой подготовки неотправленного медиа без байтов — не авария плеера:
/// ни алёрта, ни `failed` в Эталоне (#2080, #2371). По типу исключения, а не
/// только по памяти `pendingSendFiles`: после перезапуска память пуста, а
/// исход «байтов нет» решает `pendingSendFile` (память + кэш SDK).
bool isPendingMediaFailure(Event event, Object error) =>
    error is PendingMediaBytesMissingException ||
    event.isPendingMediaWithoutBytes;

/// Вид сбоя play — один для пузыря и автозапуска.
String audioFailKind(Event event, Object error) =>
    isPendingMediaFailure(event, error)
    ? 'pending_media'
    : audioPlayErrorKind(error);

String audioPlayErrorKind(Object error) {
  if (error is TimeoutException) return 'timeout';
  final name = error.runtimeType.toString().toLowerCase();
  if (name.contains('player')) return 'player_error';
  if (name.contains('socket') || name.contains('client')) return 'network';
  if (name.contains('matrixexception') || name.contains('http')) return 'http';
  return 'other';
}

import 'dart:async';

import 'package:matrix/matrix.dart';

import 'package:liza/utils/journey.dart';
import 'package:liza/utils/media_qoe_session.dart';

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
  void prepared(int downloadMs) {
    if (done) return;
    _fields['download_ms'] = downloadMs < 0 ? 0 : downloadMs;
    _attempt.stage('source');
  }

  /// `play()` вызван — ждём первую ненулевую позицию не дольше таймаута.
  /// Свой независимый наблюдатель: основной путь позицию не ждёт.
  void watch(Stream<Duration> position, {Object? player}) {
    if (done) return;
    _player = player;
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

  void fail(String errorKind) => _finish('failed', errorKind);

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
    }
    if (errorKind != null) fields['error_kind'] = errorKind;
    _attempt.finish(outcome, fields);
  }
}

/// Ошибка подготовки/плеера → короткий `error_kind` ([a-z0-9_]).
String audioPlayErrorKind(Object error) {
  if (error is TimeoutException) return 'timeout';
  final name = error.runtimeType.toString().toLowerCase();
  if (name.contains('player')) return 'player_error';
  if (name.contains('socket') || name.contains('client')) return 'network';
  if (name.contains('matrixexception') || name.contains('http')) return 'http';
  return 'other';
}

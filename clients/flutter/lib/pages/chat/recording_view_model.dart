import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'package:device_info_plus/device_info_plus.dart';
import 'package:matrix/matrix.dart';
import 'package:path/path.dart' as path_lib;
import 'package:path_provider/path_provider.dart';
import 'package:record/record.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import 'package:liza/config/setting_keys.dart';
import 'package:liza/l10n/l10n.dart';
import 'package:liza/utils/monitoring.dart';
import 'package:liza/utils/object_url.dart';
import 'package:liza/utils/platform_infos.dart';
import 'package:liza/utils/journey.dart';
import 'package:liza/utils/voice_file_probe.dart';
import 'package:liza/utils/voice_recording_codec.dart';
import 'package:liza/utils/voice_recording_guard.dart';
import 'package:liza/widgets/adaptive_dialogs/show_ok_cancel_alert_dialog.dart';
import 'events/audio_player.dart';
import 'package:liza/widgets/app_toast.dart';

class RecordingViewModel extends StatefulWidget {
  final Widget Function(BuildContext, RecordingViewModelState) builder;

  /// Подмена рекордера в тестах.
  final AudioRecorder Function()? createRecorder;

  /// Подмена платформы в тестах (на VM `Platform.isWindows` не подделать).
  final bool? isWindows;

  /// Подмена проверки записанного файла в тестах.
  final VoiceFileProbe? probeFile;

  const RecordingViewModel({
    required this.builder,
    this.createRecorder,
    this.isWindows,
    this.probeFile,
    super.key,
  });

  @override
  RecordingViewModelState createState() => RecordingViewModelState();
}

class RecordingViewModelState extends State<RecordingViewModel>
    with WidgetsBindingObserver {
  // Синхронизировано с backend max_audio_duration_seconds
  // (servers/transcribe/app/config.py) — дольше сервис всё равно откажется
  // транскрибировать файл, поэтому запись авто-завершается на том же пороге,
  // как это делает Liza: сообщение отправляется, а не обрывается молча.
  static const Duration maxRecordingDuration = Duration(seconds: 300);

  Timer? _recorderSubscription;
  Duration duration = Duration.zero;

  // Настоящее время записи без пауз. [duration] — счётчик тиков: он отстаёт
  // (фоновая вкладка Web), и по нему одному запись выбрасывать нельзя.
  final Stopwatch _recorded = Stopwatch();

  bool isSending = false;
  String? _stoppedPath;
  Future<void> Function(String, int, List<int>, String?)? _pendingOnSend;

  /// Сохранённый файл после ошибки отправки: повтор не останавливает рекордер
  /// второй раз и вызывает ту же операцию (включая ID scheduled сообщения).
  bool get hasPendingSend => _stoppedPath != null;

  bool get isRecording => _audioRecorder != null;

  AudioRecorder? _audioRecorder;
  final List<double> amplitudeTimeline = [];

  String? fileName;

  bool isPaused = false;

  bool get _isWindows => widget.isWindows ?? PlatformInfos.isWindows;

  // Дескриптор для VoiceRecordingGuard — чтобы точки навигации (PopScope чата,
  // тап по другому чату в списке) могли предупредить об обрыве записи.
  ActiveVoiceRecording? _guard;

  Future<void> Function(String, int, List<int>, String?)? _onAutoStopSend;

  // «Эталон» VOICE-RECORD: одна попытка = от старта записи до итога.
  JourneyAttempt? _journey;

  VoiceLevelStats _levels = VoiceLevelStats();

  // Уходы приложения в фон посреди записи: iOS/Android могут отнять микрофон,
  // и «пшик» без этого счётчика не отличить от дефекта рекордера.
  int _interruptions = 0;

  Map<String, Object> get _recordFields => {
    ..._levels.fields,
    'interruptions': _interruptions,
  };

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final journey = _journey;
    if (state == AppLifecycleState.paused &&
        journey != null &&
        !journey.done &&
        !isSending) {
      _interruptions++;
    }
  }

  /// Комната записи не нужна: экран «Новый запрос» диктует ещё до чата.
  Future<void> startRecording(
    Client client, {
    Future<void> Function(String, int, List<int>, String?)?
    onMaxDurationReached,
  }) async {
    _onAutoStopSend = onMaxDurationReached;
    client.getConfig(); // Preload server file configuration.
    if (PlatformInfos.isAndroid) {
      final info = await DeviceInfoPlugin().androidInfo;
      if (info.version.sdkInt < 19) {
        showOkAlertDialog(
          context: context,
          title: L10n.of(context).unsupportedAndroidVersion,
          message: L10n.of(context).unsupportedAndroidVersionLong,
          okLabel: L10n.of(context).close,
        );
        return;
      }
    }

    final audioRecorder = _audioRecorder ??=
        (widget.createRecorder ?? AudioRecorder.new)();

    final hasPermission = await audioRecorder.hasPermission();
    // Системный диалог разрешения может висеть секундами — за это время
    // пользователь успевает уйти из чата, и State уже размонтирован.
    if (!mounted) return;
    if (hasPermission != true) {
      Journey.record('voice_record', 'canceled', {
        'error_kind': 'no_permission',
      });
      // isRecording = «рекордер есть»: без сброса композер при следующей
      // перерисовке показал бы панель записи, которая ничего не пишет.
      setState(_reset);
      showOkAlertDialog(
        context: context,
        title: L10n.of(context).oopsSomethingWentWrong,
        message: L10n.of(context).noPermission,
      );
      return;
    }

    setState(() {});

    _journey?.finish('canceled', _recordFields);
    _levels = VoiceLevelStats();
    _interruptions = 0;
    _journey = Journey.start('voice_record');
    try {
      // Параллельно определяем кодек и путь для записи
      final codecFuture = resolveVoiceCodec(
        isWeb: kIsWeb,
        isIOS: PlatformInfos.isIOS,
        isWindows: _isWindows,
        supports: audioRecorder.isEncoderSupported,
      );
      final pathFuture = kIsWeb
          ? Future.value(null)
          : getTemporaryDirectory().then((dir) => dir.path);

      final results = await Future.wait([codecFuture, pathFuture]);
      if (!mounted) return;
      final voiceCodec = results[0] as VoiceCodec;
      final codec = voiceCodec.encoder;
      final tempDirPath = results[1] as String?;

      fileName =
          'recording${DateTime.now().microsecondsSinceEpoch}.${codec.fileExtension}';
      final path = tempDirPath != null
          ? path_lib.join(tempDirPath, fileName)
          : '';

      await WakelockPlus.enable();
      if (!mounted) {
        WakelockPlus.disable();
        return;
      }

      HapticFeedback.mediumImpact();

      await audioRecorder.start(
        RecordConfig(
          bitRate: AppSettings.audioRecordingBitRate.value,
          sampleRate:
              voiceCodec.sampleRate ??
              AppSettings.audioRecordingSamplingRate.value,
          numChannels: AppSettings.audioRecordingNumChannels.value,
          autoGain: AppSettings.audioRecordingAutoGain.value,
          echoCancel: AppSettings.audioRecordingEchoCancel.value,
          noiseSuppress: AppSettings.audioRecordingNoiseSuppress.value,
          encoder: codec,
        ),
        path: path,
      );
      // dispose посреди старта: рекордер освободит dispose из _reset — record
      // выполняет вызовы по очереди, он дождётся конца start. Guard не
      // регистрируем: протухший дескриптор держал бы canPop=false во всех чатах.
      if (!mounted) return;
      _recorded
        ..reset()
        ..start();
      _journey?.stage('recording');
      setState(() => duration = Duration.zero);
      _subscribe();
      _registerGuard();
    } catch (e, s) {
      Logs().w('Unable to start voice message recording', e, s);
      _journey?.finish('start_failed', {'error_kind': 'start'});
      if (!mounted) return;
      // На Windows `hasPermission` всегда true: микрофон, запрещённый в
      // параметрах конфиденциальности, всплывает только здесь — HRESULT
      // пользователю ничего не скажет.
      showOkAlertDialog(
        context: context,
        title: L10n.of(context).oopsSomethingWentWrong,
        message: _isWindows
            ? L10n.of(context).voiceRecordingFailedWindows
            : e.toString(),
      );
      setState(_reset);
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _reset();
    super.dispose();
  }

  void _subscribe() {
    _recorderSubscription?.cancel();
    _recorderSubscription = Timer.periodic(const Duration(milliseconds: 100), (
      timer,
    ) async {
      final recorder = _audioRecorder;
      if (recorder == null) {
        timer.cancel();
        return;
      }
      final amplitude = await recorder.getAmplitude();
      // Тик, начавшийся до dispose, доходит сюда уже без State.
      if (!mounted || _audioRecorder == null) {
        timer.cancel();
        return;
      }
      _levels.add(amplitude.current, _recorded.elapsedMilliseconds);
      var value = 100 + amplitude.current * 2;
      value = value < 1 ? 1 : value;
      amplitudeTimeline.add(value);
      setState(() {
        duration += const Duration(milliseconds: 100);
      });
      if (duration >= maxRecordingDuration && !isSending) {
        timer.cancel();
        final onAutoStopSend = _onAutoStopSend;
        if (onAutoStopSend != null) {
          stopAndSend(onAutoStopSend);
        } else {
          cancel();
        }
      }
    });
  }

  void _reset() {
    final stoppedPath = _stoppedPath;
    _stoppedPath = null;
    _pendingOnSend = null;
    if (kIsWeb && stoppedPath != null) revokeObjectUrl(stoppedPath);
    // Итог уже записан (отправлено/битое) — finish идемпотентен; иначе это
    // отмена человеком или уход с экрана посреди записи.
    _journey?.finish('canceled', _recordFields);
    _journey = null;
    _unregisterGuard();
    WakelockPlus.disable();
    _recorderSubscription?.cancel();
    // dispose сам останавливает запись; без него рекордер (на Web — ещё и
    // MediaRecorder/AudioContext вкладки) жил до конца процесса. На Web
    // сначала cancel: он освобождает blob URL прерванной записи.
    final recorder = _audioRecorder;
    _audioRecorder = null;
    if (recorder != null) {
      (kIsWeb ? recorder.cancel() : Future<void>.value()).whenComplete(
        recorder.dispose,
      );
    }
    isSending = false;
    fileName = null;
    duration = Duration.zero;
    amplitudeTimeline.clear();
    isPaused = false;
    _onAutoStopSend = null;
  }

  void _registerGuard() {
    _guard = ActiveVoiceRecording(durationOf: () => duration, cancel: cancel);
    VoiceRecordingGuard.register(_guard!);
  }

  void _unregisterGuard() {
    final guard = _guard;
    if (guard != null) {
      VoiceRecordingGuard.unregister(guard);
      _guard = null;
    }
  }

  void cancel() {
    setState(() {
      _reset();
    });
  }

  void pause() {
    _audioRecorder?.pause();
    _recorded.stop();
    _recorderSubscription?.cancel();
    setState(() {
      isPaused = true;
    });
  }

  void resume() {
    if (hasPendingSend) return;
    _audioRecorder?.resume();
    _recorded.start();
    _subscribe();
    setState(() {
      isPaused = false;
    });
  }

  Future<void> stopAndSend(
    Future<void> Function(
      String path,
      int duration,
      List<int> waveform,
      String? fileName,
    )
    onSend,
  ) async {
    if (isSending) return;
    setState(() => isSending = true);
    _recorderSubscription?.cancel();
    _recorded.stop();
    final recorded = _recorded.elapsed;
    final path = _stoppedPath ?? await _audioRecorder?.stop();
    if (!mounted) return;

    if (path == null) {
      // На Web MediaRecorder глотает ошибку старта (record_web), и провал
      // всплывает только здесь. Раньше тут был throw — панель записи зависала.
      Logs().w('Voice message recording produced no file');
      _journey?.finish('broken_probe', {
        'timer_ms': duration.inMilliseconds,
        'error_kind': 'no_file',
        ..._recordFields,
      });
      showAppToast(
        context,
        L10n.of(context).voiceRecordingFailed,
        tone: AppToastTone.error,
      );
      cancel();
      return;
    }
    _stoppedPath = path;
    _pendingOnSend ??= onSend;
    // Таймер снимаем после stop(): уже начатый тик амплитуды мог дописать +100 мс.
    // isSending — до проверки: кнопка отправки гаснет, второй тап не отправит
    // дважды, пока читаются заголовки файла.
    final timer = duration;
    setState(() => isSending = true);
    _journey?.stage('probe');
    final info = await (widget.probeFile ?? probeVoiceFile)(path);
    final measured = <String, Object>{
      'timer_ms': timer.inMilliseconds,
      if (info != null) ...{
        'file_ms': info.duration.inMilliseconds,
        'size_bytes': info.sizeBytes,
        'codec': journeyVoiceCodec(info.codec),
      },
      ..._recordFields,
    };
    if (!mounted) return;
    if (info != null && isBrokenVoiceRecording(info, timer)) {
      _journey?.finish('broken_probe', measured);
      // Рекордер ОС отдал путь к пустому файлу (macOS 24.11: сырой PCM 0,044 с
      // при таймере 48,9 с) — отправить значит отдать собеседнику «пшик».
      Logs().w(
        '${Monitoring.voiceRecordBrokenPrefix} $info timer=${timer.inMilliseconds}ms',
      );
      Monitoring.reportAudioIssue(
        prefix: Monitoring.voiceRecordBrokenPrefix,
        reason: 'codec-${info.codec}',
        context: {
          'sr': '${info.sampleRate}',
          'ch': '${info.channels}',
          'file_ms': '${info.duration.inMilliseconds}',
          'timer_ms': '${timer.inMilliseconds}',
        },
      );
      showAppToast(
        context,
        L10n.of(context).voiceRecordingBroken,
        tone: AppToastTone.error,
      );
      cancel();
      return;
    }
    // Случайный тап по микрофону и сразу «отправить» (#2358: 0,1 с по таймеру) —
    // тот же порог, что и при уходе из чата. Файл длиннее порога при отставшем
    // таймере всё равно отправляем.
    const minDuration = VoiceRecordingGuard.minPromptDuration;
    if (timer < minDuration &&
        recorded < minDuration &&
        (info == null || info.duration < minDuration)) {
      _journey?.finish('discarded_short', measured);
      showAppToast(
        context,
        L10n.of(context).voiceRecordingTooShort,
        tone: AppToastTone.info,
      );
      if (kIsWeb) revokeObjectUrl(path);
      cancel();
      return;
    }
    const waveCount = AudioPlayerWidget.wavesCount;
    final step = amplitudeTimeline.length < waveCount
        ? 1
        : (amplitudeTimeline.length / waveCount).round();
    final waveform = <int>[];
    for (var i = 0; i < amplitudeTimeline.length; i += step) {
      waveform.add((amplitudeTimeline[i] / 100 * 1024).round());
    }

    // Отправка началась — отменять уже нечего, снимаем guard, чтобы навигация
    // во время досыла не показывала диалог «сбросить запись?».
    _unregisterGuard();
    _journey?.stage('send');
    try {
      await _pendingOnSend!(path, duration.inMilliseconds, waveform, fileName);
      _journey?.finish('sent', measured);
    } catch (e, s) {
      Logs().e('Unable to send voice message', e, s);
      // Запись целая, не ушла отправка — это MSG-SEND, а не VOICE-RECORD.
      _journey?.finish('abandoned_unknown', measured);
      if (!mounted) return;
      // Корзину нажали, пока шла отправка: записи уже нет.
      if (_audioRecorder == null) return;
      // Запись не ушла и осталась в панели — уход с экрана снова спрашивает.
      _registerGuard();
      setState(() {
        isSending = false;
        isPaused = true;
      });
      return;
    }
    if (!mounted) return;

    cancel();
  }

  @override
  Widget build(BuildContext context) => widget.builder(context, this);
}

/// Уровень микрофона за попытку записи для «Эталона» VOICE-RECORD — из тех же
/// тиков амплитуды, что рисуют волну (dBFS, тишина плагина = -160).
@visibleForTesting
class VoiceLevelStats {
  /// Выше этого уровня микрофон отдаёт реальный сигнал: шум тихой комнаты на
  /// телефоне -70…-50 dBFS, мёртвый вход — -160 или около -90.
  static const double levelDbfs = -60;

  /// Меньше секунды тиков — вывод о тишине делать не из чего.
  static const int minTicksForSilence = 10;

  int ticks = 0;
  int? firstLevelMs;

  void add(double dbfs, int atMs) {
    ticks++;
    if (firstLevelMs == null && dbfs.isFinite && dbfs > levelDbfs) {
      firstLevelMs = atMs < 0 ? 0 : atMs;
    }
  }

  Map<String, Object> get fields => {
    if (firstLevelMs != null) 'first_level_ms': firstLevelMs!,
    if (ticks >= minTicksForSilence) 'rms_silent': firstLevelMs == null,
  };
}

extension on AudioEncoder {
  String get fileExtension {
    switch (this) {
      case AudioEncoder.aacLc:
      case AudioEncoder.aacEld:
      case AudioEncoder.aacHe:
        return 'm4a';
      case AudioEncoder.opus:
        return 'ogg';
      case AudioEncoder.wav:
        return 'wav';
      case AudioEncoder.amrNb:
      case AudioEncoder.amrWb:
      case AudioEncoder.flac:
      case AudioEncoder.pcm16bits:
        throw UnsupportedError('Not yet used');
    }
  }
}

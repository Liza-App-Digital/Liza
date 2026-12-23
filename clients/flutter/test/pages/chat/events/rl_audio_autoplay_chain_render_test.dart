// ignore_for_file: depend_on_referenced_packages, experimental_member_use
// ledger:RL-audio-autoplay-chain
// guard.render:real-widget — настоящие пузыри AudioPlayerWidget и настоящий
// AudioAutoPlayService; подменены платформа just_audio, скачивание вложения и
// temp-каталог. Резолвер повторяет `ChatController._resolveNextAudioEvent`.
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';
import 'package:matrix/matrix.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/config/setting_keys.dart';
import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat/events/audio_autoplay_service.dart';
import 'package:liza/pages/chat/events/audio_player.dart';
import 'package:liza/utils/matrix_sdk_extensions/filtered_timeline_extension.dart';
import 'package:liza/widgets/matrix.dart';

import '../../../utils/test_client.dart';

/// Платформенный плеер: «играет», пока тест не скажет, что трек кончился.
class _FakePlayer extends AudioPlayerPlatform {
  _FakePlayer(super.id);

  final _events = StreamController<PlaybackEventMessage>.broadcast();
  Completer<PlayResponse>? _playing;
  String source = '';
  bool disposed = false;
  double speed = 1.0;

  /// Битый трек: платформа не знает длительности.
  static final brokenSources = <String>{};

  Duration? get _duration =>
      brokenSources.any(source.contains) ? null : const Duration(seconds: 30);

  @override
  Stream<PlaybackEventMessage> get playbackEventMessageStream => _events.stream;

  void _emit(ProcessingStateMessage state, Duration position) => _events.add(
    PlaybackEventMessage(
      processingState: state,
      updateTime: DateTime.now(),
      updatePosition: position,
      bufferedPosition: position,
      duration: _duration,
      icyMetadata: null,
      currentIndex: 0,
      androidAudioSessionId: null,
    ),
  );

  void complete() {
    _emit(ProcessingStateMessage.completed, _duration ?? Duration.zero);
    _finishPlay();
  }

  void _finishPlay() {
    if (_playing?.isCompleted == false) _playing!.complete(PlayResponse());
  }

  @override
  Future<LoadResponse> load(LoadRequest request) async {
    source = request.audioSourceMessage.toMap().toString();
    _emit(ProcessingStateMessage.ready, Duration.zero);
    return LoadResponse(duration: _duration);
  }

  // Как на устройстве: play() резолвится только в КОНЦЕ трека или на паузе.
  @override
  Future<PlayResponse> play(PlayRequest request) =>
      (_playing = Completer<PlayResponse>()).future;

  @override
  Future<PauseResponse> pause(PauseRequest request) async {
    _finishPlay();
    return PauseResponse();
  }

  @override
  Future<SetSpeedResponse> setSpeed(SetSpeedRequest request) async {
    speed = request.speed;
    return SetSpeedResponse();
  }

  @override
  Future<SetVolumeResponse> setVolume(SetVolumeRequest r) async =>
      SetVolumeResponse();
  @override
  Future<SetPitchResponse> setPitch(SetPitchRequest r) async =>
      SetPitchResponse();
  @override
  Future<SetSkipSilenceResponse> setSkipSilence(
    SetSkipSilenceRequest r,
  ) async => SetSkipSilenceResponse();
  @override
  Future<SetLoopModeResponse> setLoopMode(SetLoopModeRequest r) async =>
      SetLoopModeResponse();
  @override
  Future<SetShuffleModeResponse> setShuffleMode(
    SetShuffleModeRequest r,
  ) async => SetShuffleModeResponse();
  @override
  Future<SetShuffleOrderResponse> setShuffleOrder(
    SetShuffleOrderRequest r,
  ) async => SetShuffleOrderResponse();
  @override
  Future<SetAndroidAudioAttributesResponse> setAndroidAudioAttributes(
    SetAndroidAudioAttributesRequest r,
  ) async => SetAndroidAudioAttributesResponse();
  @override
  Future<SeekResponse> seek(SeekRequest r) async => SeekResponse();
}

class _FakeJustAudio extends JustAudioPlatform {
  final players = <_FakePlayer>[];

  /// Последний заведённый и не освобождённый плеер — тот, что сейчас звучит.
  _FakePlayer get current => players.lastWhere((p) => !p.disposed);

  @override
  Future<AudioPlayerPlatform> init(InitRequest request) async {
    final player = _FakePlayer(request.id);
    players.add(player);
    return player;
  }

  @override
  Future<DisposePlayerResponse> disposePlayer(DisposePlayerRequest r) async {
    // Нативное освобождение не мгновенно: между ним и новым плеером проходят
    // кадры — в них и прятался «значок второго не оживает».
    await Future<void>.delayed(const Duration(milliseconds: 60));
    for (final p in players.where((p) => p.id == r.id)) {
      p.disposed = true;
      p._finishPlay();
    }
    return DisposePlayerResponse();
  }

  @override
  Future<DisposeAllPlayersResponse> disposeAllPlayers(
    DisposeAllPlayersRequest r,
  ) async => DisposeAllPlayersResponse();
}

class _TempPath extends PathProviderPlatform {
  _TempPath(this.path);
  final String path;
  @override
  Future<String?> getTemporaryPath() async => path;
}

/// Событие с локальным вложением; [gate] держит «скачивание» открытым.
class _AudioEvent extends Event {
  _AudioEvent({
    required super.eventId,
    required super.content,
    required super.room,
  }) : super(
         senderId: '@a:example.invalid',
         originServerTs: DateTime.now(),
         type: EventTypes.Message,
         status: EventStatus.synced,
       );

  Completer<void>? gate;

  @override
  Future<MatrixFile> downloadAndDecryptAttachment({
    bool getThumbnail = false,
    Future<Uint8List> Function(Uri)? downloadCallback,
    bool fromLocalStoreOnly = false,
    bool skipScanner = false,
    void Function(int)? onDownloadProgress,
  }) async {
    await gate?.future;
    return MatrixFile(
      bytes: Uint8List.fromList([1, 2, 3]),
      name: '${eventId.substring(1)}.mp3',
      mimeType: 'audio/mpeg',
    );
  }
}

void main() {
  final binding = LiveTestWidgetsFlutterBinding.ensureInitialized();
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;

  late Client client;
  late Room room;
  late SharedPreferences store;
  late _FakeJustAudio audio;
  late Directory temp;
  late VoidCallback restoreOnError;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    store = await AppSettings.init(loadWebConfigFile: false);
    await AppSettings.audioPlaybackSpeed.setItem(1.0);
    client = await prepareTestClient(loggedIn: true);
    client.backgroundSync = false;
    client.rooms.clear();
    room = Room(id: '!chain:example.invalid', client: client);
    audio = _FakeJustAudio();
    JustAudioPlatform.instance = audio;
    _FakePlayer.brokenSources.clear();
    temp = Directory.systemTemp.createTempSync('rl_chain');
    PathProviderPlatform.instance = _TempPath(temp.path);
  });

  tearDown(() async {
    await client.dispose(closeDatabase: true);
    temp.deleteSync(recursive: true);
  });

  _AudioEvent audioEvent(String id, {bool voice = true}) => _AudioEvent(
    eventId: '\$$id',
    room: room,
    content: {
      'msgtype': MessageTypes.Audio,
      'body': id,
      'url': 'mxc://x/$id',
      if (voice) 'org.matrix.msc3245.voice': <String, dynamic>{},
      'info': {'duration': 30000, 'size': 3, 'mimetype': 'audio/mpeg'},
    },
  );

  Event other(
    String type,
    Map<String, dynamic> content, {
    String id = 'break',
  }) => Event(
    eventId: '\$$id',
    senderId: '@a:example.invalid',
    originServerTs: DateTime.now(),
    type: type,
    content: content,
    room: room,
    status: EventStatus.synced,
  );

  /// Настоящие часы: файл пишется реальным IO, а `AudioPlayer.dispose` под
  /// FakeAsync падает в rxdart («close while addStream»).
  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 20; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
      await tester.pump();
    }
  }

  /// [chronological] — порядок на экране сверху вниз (старые сверху).
  Future<MatrixState> pumpChat(
    WidgetTester tester,
    List<Event> chronological,
  ) async {
    const channel = MethodChannel('com.ryanheise.audio_session');
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      channel,
      (_) async => null,
    );
    // Смена значков микрофон → скорость (AnimatedCrossFade) даёт в debug
    // переполнение на 24px на время анимации — к цепочке отношения не имеет.
    final report = FlutterError.onError!;
    FlutterError.onError = (details) {
      if ('${details.exception}'.contains('overflowed by 24 pixels')) return;
      report(details);
    };
    restoreOnError = () => FlutterError.onError = report;
    late MatrixState matrix;
    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('ru'),
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        home: Matrix(
          clients: [client],
          store: store,
          child: Builder(
            builder: (context) {
              matrix = Matrix.of(context);
              return Scaffold(
                body: ListView(
                  children: [
                    for (final event in chronological.whereType<_AudioEvent>())
                      SizedBox(
                        key: ValueKey(event.eventId),
                        width: 360,
                        child: AudioPlayerWidget(
                          event,
                          color: Colors.black,
                          linkColor: Colors.blue,
                          fontSize: 14,
                        ),
                      ),
                  ],
                ),
              );
            },
          ),
        ),
      ),
    );
    await settle(tester);
    final newestFirst = chronological.reversed.toList();
    matrix.audioAutoPlayService.registerResolver(
      room.id,
      (id) => nextAudioEventInChain(newestFirst.filterByVisibleInGui(), id),
    );
    await settle(tester);
    return matrix;
  }

  Finder bubble(Event e) => find.byKey(ValueKey(e.eventId));

  Finder icon(Event e, IconData data) =>
      find.descendant(of: bubble(e), matching: find.byIcon(data));

  /// Значок каждого пузыря: ▮▮ только у [playing], у остальных ▶.
  void expectPlaying(List<Event> bubbles, Event? playing, String step) {
    for (final e in bubbles) {
      final isPlaying = identical(e, playing);
      expect(
        icon(e, Icons.pause_outlined),
        isPlaying ? findsOneWidget : findsNothing,
        reason: '$step: значок паузы у ${e.eventId}',
      );
      expect(
        icon(e, Icons.play_arrow_outlined),
        isPlaying ? findsNothing : findsOneWidget,
        reason: '$step: значок play у ${e.eventId}',
      );
    }
  }

  Future<void> tapPlay(WidgetTester tester, Event e) async {
    await tester.tap(icon(e, Icons.play_arrow_outlined));
    await settle(tester);
  }

  Future<void> finishTrack(WidgetTester tester) async {
    audio.current.complete();
    await settle(tester);
  }

  /// Гасим плеер и его таймеры позиции до конца теста.
  Future<void> shutdown(WidgetTester tester, MatrixState matrix) async {
    matrix.audioAutoPlayService.detach();
    final player = matrix.audioPlayer;
    matrix.audioPlayer = null;
    matrix.voiceMessageEventId.value = null;
    unawaited(player?.dispose());
    await settle(tester);
    await tester.pumpWidget(const SizedBox());
    await settle(tester);
    restoreOnError();
  }

  testWidgets('четыре голосовых подряд: значок переходит по пузырям до конца '
      '— AC:RL-audio-autoplay-chain/1', (tester) async {
    final all = [for (var i = 1; i <= 4; i++) audioEvent('v$i')];
    final matrix = await pumpChat(tester, all);
    expectPlaying(all, null, 'до тапа');

    await tapPlay(tester, all.first);
    expectPlaying(all, all[0], 'тап по первому');
    for (var i = 1; i < all.length; i++) {
      await finishTrack(tester);
      expectPlaying(all, all[i], 'после окончания трека $i');
    }
    final started = audio.players.length;
    await finishTrack(tester);
    expectPlaying(all, null, 'после последнего');
    expect(audio.players.length, started, reason: 'новый плеер не заводится');
    await shutdown(tester, matrix);
  });

  testWidgets(
    'вступление участника не рвёт цепочку — AC:RL-audio-autoplay-chain/3',
    (tester) async {
      final v1 = audioEvent('v1'), v2 = audioEvent('v2');
      final matrix = await pumpChat(tester, [
        v1,
        other(EventTypes.RoomMember, {'membership': 'join'}),
        v2,
      ]);
      await tapPlay(tester, v1);
      await finishTrack(tester);
      expectPlaying([v1, v2], v2, 'через вступление');
      await shutdown(tester, matrix);
    },
  );

  testWidgets('голосовое → музыка → голосовое играет целиком '
      '— AC:RL-audio-autoplay-chain/4', (tester) async {
    final all = [
      audioEvent('v1'),
      audioEvent('song', voice: false),
      audioEvent('v2'),
    ];
    final matrix = await pumpChat(tester, all);
    await tapPlay(tester, all[0]);
    await finishTrack(tester);
    expectPlaying(all, all[1], 'музыка');
    await finishTrack(tester);
    expectPlaying(all, all[2], 'голосовое после музыки');
    await shutdown(tester, matrix);
  });

  for (final (name, type, content) in [
    ('текст', EventTypes.Message, {'msgtype': MessageTypes.Text, 'body': 'a'}),
    (
      'картинка',
      EventTypes.Message,
      {'msgtype': MessageTypes.Image, 'body': 'a', 'url': 'mxc://x/i'},
    ),
    (
      'видео',
      EventTypes.Message,
      {'msgtype': MessageTypes.Video, 'body': 'a', 'url': 'mxc://x/m'},
    ),
    (
      'файл',
      EventTypes.Message,
      {'msgtype': MessageTypes.File, 'body': 'a', 'url': 'mxc://x/f'},
    ),
    ('стикер', EventTypes.Sticker, {'body': 'a', 'url': 'mxc://x/s'}),
  ]) {
    testWidgets(
      'не-аудио ($name) рвёт цепочку — AC:RL-audio-autoplay-chain/2',
      (tester) async {
        final v1 = audioEvent('v1'), v2 = audioEvent('v2');
        final matrix = await pumpChat(tester, [v1, other(type, content), v2]);
        await tapPlay(tester, v1);
        await finishTrack(tester);
        expectPlaying([v1, v2], null, 'разрыв: $name');
        await shutdown(tester, matrix);
      },
    );
  }

  testWidgets('пауза на треке цепочки: следующий не стартует '
      '— AC:RL-audio-autoplay-chain/9', (tester) async {
    final all = [for (var i = 1; i <= 3; i++) audioEvent('v$i')];
    final matrix = await pumpChat(tester, all);
    await tapPlay(tester, all[0]);
    await finishTrack(tester);
    await tester.tap(icon(all[1], Icons.pause_outlined));
    await settle(tester);
    expectPlaying(all, null, 'после паузы');
    await shutdown(tester, matrix);
  });

  testWidgets(
    'тап по другому, пока цепочка готовит следующий: автопереход не перебивает '
    '— AC:RL-audio-autoplay-chain/9',
    (tester) async {
      final v1 = audioEvent('v1'), v2 = audioEvent('v2');
      final v3 = audioEvent('v3');
      final all = [v1, v2, v3];
      final matrix = await pumpChat(tester, all);
      await tapPlay(tester, v1);
      final gate = v2.gate = Completer<void>();
      await finishTrack(tester);
      expect(
        find.descendant(
          of: bubble(v2),
          matching: find.byType(CircularProgressIndicator),
        ),
        findsOneWidget,
        reason: 'второй готовится',
      );
      await tester.tap(icon(v3, Icons.play_arrow_outlined));
      await tester.pump();
      gate.complete();
      await settle(tester);
      expectPlaying(all, v3, 'выбор человека');
      expect(
        audio.players.where((p) => p.source.contains('v2_v2')),
        isEmpty,
        reason: 'отменённый трек не должен зазвучать ни на миг',
      );
      await shutdown(tester, matrix);
    },
  );

  testWidgets('битый трек без длительности не уводит цепочку дальше '
      '— AC:RL-audio-autoplay-chain/11', (tester) async {
    final all = [for (var i = 1; i <= 3; i++) audioEvent('v$i')];
    _FakePlayer.brokenSources.add('v2_v2');
    final matrix = await pumpChat(tester, all);
    await tapPlay(tester, all[0]);
    await finishTrack(tester);
    final started = audio.players.length;
    await finishTrack(tester);
    expect(audio.players.length, started, reason: 'следующий не заводится');
    expect(icon(all[2], Icons.play_arrow_outlined), findsOneWidget);
    expect(icon(all[2], Icons.pause_outlined), findsNothing);
    await shutdown(tester, matrix);
  });

  testWidgets('скорость 1.5× переносится на следующий пузырь '
      '— AC:RL-audio-autoplay-chain/7', (tester) async {
    await AppSettings.audioPlaybackSpeed.setItem(1.5);
    final all = [audioEvent('v1'), audioEvent('v2')];
    final matrix = await pumpChat(tester, all);
    await tapPlay(tester, all[0]);
    await finishTrack(tester);
    expect(
      find.descendant(of: bubble(all[1]), matching: find.text('1.5x')),
      findsOneWidget,
    );
    expect(audio.current.speed, 1.5);
    await shutdown(tester, matrix);
  });
}

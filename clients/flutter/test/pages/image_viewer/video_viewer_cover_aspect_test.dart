// ledger:RL-video-preview-aspect-ratio
// guard.render:real-widget
// ignore_for_file: depend_on_referenced_packages

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';
import 'package:media_kit/media_kit.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/image_viewer/video_player.dart';
import 'package:liza/utils/media_dimensions.dart';
import 'package:liza/widgets/blur_hash.dart';
import 'package:liza/widgets/mxc_image.dart';
import '../../utils/test_client.dart';

class _StubPlatformPlayer extends PlatformPlayer {
  _StubPlatformPlayer() : super(configuration: const PlayerConfiguration());

  @override
  Future<void> open(Playable playable, {bool play = true}) async {}

  @override
  Future<void> stop() async {}

  @override
  Future<void> play() async {}

  @override
  Future<void> pause() async {}

  @override
  Future<void> setVolume(double volume) async {}

  @override
  // ignore: must_call_super
  Future<void> dispose() async {}

  Future<void> closeStreams() => super.dispose();
}

Event _viewerVideoEvent(
  Room room, {
  required String id,
  required Map<String, Object?> info,
}) => Event(
  type: EventTypes.Message,
  eventId: id,
  senderId: '@alice:example.invalid',
  originServerTs: DateTime(2026, 12, 24, 3, 30),
  room: room,
  content: {
    'msgtype': MessageTypes.Video,
    'body': 'clip.mp4',
    'url': 'mxc://example.invalid/$id',
    'info': info,
  },
);

Future<void> _drainMxcTimers(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump(const Duration(seconds: 65));
}

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  late Directory temporary;
  late Client client;
  late Room room;
  final backends = <_StubPlatformPlayer>[];

  setUpAll(() async {
    temporary = await Directory.systemTemp.createTemp('video-viewer-cover-');
    binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (_) async => temporary.path,
    );
  });

  tearDownAll(() async {
    binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      null,
    );
    await temporary.delete(recursive: true);
  });

  setUp(() async {
    MxcImage.clearImageCache();
    clearCachedVideoDimensions();
    backends.clear();
    client = await prepareTestClient(loggedIn: true);
    client.backgroundSync = false;
    await client.abortSync();
    room = Room(id: '!viewer-cover:example.invalid', client: client);
  });

  tearDown(() async {
    for (final b in backends) {
      await b.closeStreams();
    }
    backends.clear();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    await client.dispose(closeDatabase: true);
  });

  void setViewport(WidgetTester tester, Size viewport) {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = viewport;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });
  }

  Widget wrapViewer(Widget child, {required Size viewport}) => MaterialApp(
    localizationsDelegates: L10n.localizationsDelegates,
    supportedLocales: L10n.supportedLocales,
    locale: const Locale('ru'),
    home: Scaffold(
      body: Center(
        child: SizedBox(
          width: viewport.width,
          height: viewport.height,
          child: child,
        ),
      ),
    ),
  );

  EventVideoPlayer buildPlayer(
    Event event, {
    bool storyMode = false,
    BoxFit fit = BoxFit.contain,
  }) => EventVideoPlayer(
    event,
    storyMode: storyMode,
    fit: fit,
    playerFactory: () {
      final b = _StubPlatformPlayer();
      backends.add(b);
      return Player(platformPlayer: b);
    },
    videoSurfaceBuilder: (_, _) => const SizedBox.expand(),
  );

  group('AC:RL-video-preview-aspect-ratio/4 — расчёт videoViewerBox и LRU-кэш', () {
    test('videoViewerBox вписывает 9:16, 16:9, 1:1 и fallback без выхода за экран', () {
      // Вертикальное 9:16 на широком десктопе 1920×900 → по высоте 900.
      final p = videoViewerBox(w: 1080, h: 1920, maxWidth: 1920, maxHeight: 900);
      expect(p.width, closeTo(506.25, 0.01));
      expect(p.height, closeTo(900.0, 0.01));

      // Горизонтальное 16:9 на узком телефоне 390×792 → по ширине 390 (НЕ 1408!).
      final l = videoViewerBox(w: 1920, h: 1080, maxWidth: 390, maxHeight: 792);
      expect(l.width, closeTo(390.0, 0.01));
      expect(l.height, closeTo(219.375, 0.01));

      // Квадрат 1:1 на 1280×748 → 748×748.
      final sq = videoViewerBox(w: 720, h: 720, maxWidth: 1280, maxHeight: 748);
      expect(sq.width, closeTo(748.0, 0.01));
      expect(sq.height, closeTo(748.0, 0.01));

      // Без метаданных на узком телефоне 390×792 → 4:3 вписано в 390×292.5.
      final fb = videoViewerBox(w: null, h: null, maxWidth: 390, maxHeight: 792);
      expect(fb.width, closeTo(390.0, 0.01));
      expect(fb.height, closeTo(292.5, 0.01));
    });

    test('rememberVideoDimensions держит до 256 записей с LRU-вытеснением', () {
      for (var i = 0; i < 260; i++) {
        rememberVideoDimensions('\$ev-$i', (width: 360 + i, height: 640));
      }
      expect(cachedVideoDimensions('\$ev-0'), isNull);
      expect(cachedVideoDimensions('\$ev-3'), isNull);
      expect(cachedVideoDimensions('\$ev-4'), (width: 364, height: 640));
      expect(cachedVideoDimensions('\$ev-259'), (width: 619, height: 640));
    });
  });

  group(
    'AC:RL-video-preview-aspect-ratio/4 — обложка в полноэкранном просмотрщике',
    () {
      testWidgets(
        'старое вертикальное видео без info.w/h использует BoxFit.contain (не растягивается в 4:3) на всех платформах',
        (tester) async {
          const eventId = '\$legacy-portrait-viewer';
          // Имитируем, что лента чата уже декодировала вертикальный постер 9:16.
          rememberVideoDimensions(eventId, (width: 576, height: 1024));
          final event = _viewerVideoEvent(
            room,
            id: eventId,
            info: {
              'mimetype': 'video/mp4',
              'thumbnail_url': 'mxc://example.invalid/thumb-legacy-p',
            },
          );

          setViewport(tester, const Size(1280, 748));
          await tester.pumpWidget(
            wrapViewer(buildPlayer(event), viewport: const Size(1280, 748)),
          );
          await tester.pump(const Duration(milliseconds: 200));

          final mxc = tester.widget<MxcImage>(
            find.byKey(const Key('video-viewer-poster-mxc')),
          );
          expect(mxc.fit, BoxFit.contain);
          expect(mxc.width, closeTo(1280.0, 0.5));
          expect(mxc.height, closeTo(748.0, 0.5));
          expect(mxc.onImageDimensions, isNotNull);

          // BlurHash-заглушка до прихода байт тоже держит точный 9:16 бокс.
          final blurSize = tester.getSize(
            find.byKey(const Key('video-viewer-poster-blurhash')),
          );
          expect(blurSize.width, closeTo(420.75, 0.5));
          expect(blurSize.height, closeTo(748.0, 0.5));
          expect(tester.takeException(), isNull);
          await _drainMxcTimers(tester);
        },
        variant: TargetPlatformVariant(const {
          TargetPlatform.iOS,
          TargetPlatform.android,
          TargetPlatform.macOS,
          TargetPlatform.windows,
        }),
      );

      testWidgets(
        'альбомное 16:9 видео на узком экране (390×792) не переполняет ширину и использует BoxFit.contain',
        (tester) async {
          final event = _viewerVideoEvent(
            room,
            id: '\$landscape-mobile-viewer',
            info: {
              'w': 1920,
              'h': 1080,
              'mimetype': 'video/mp4',
              'thumbnail_url': 'mxc://example.invalid/thumb-land-m',
            },
          );

          setViewport(tester, const Size(390, 792));
          await tester.pumpWidget(
            wrapViewer(buildPlayer(event), viewport: const Size(390, 792)),
          );
          await tester.pump(const Duration(milliseconds: 200));

          final mxc = tester.widget<MxcImage>(
            find.byKey(const Key('video-viewer-poster-mxc')),
          );
          expect(mxc.fit, BoxFit.contain);
          expect(mxc.width, closeTo(390.0, 0.5));
          expect(mxc.height, closeTo(792.0, 0.5));

          final blur = tester.widget<BlurHash>(
            find.byKey(const Key('video-viewer-poster-blurhash')),
          );
          expect(blur.width, closeTo(390.0, 0.5));
          expect(blur.height, closeTo(219.375, 0.5));
          expect(tester.takeException(), isNull);
          await _drainMxcTimers(tester);
        },
      );

      testWidgets(
        'storyMode сохраняет BoxFit.cover на весь кадр сторис',
        (tester) async {
          final event = _viewerVideoEvent(
            room,
            id: '\$story-video',
            info: {
              'w': 1080,
              'h': 1920,
              'mimetype': 'video/mp4',
              'thumbnail_url': 'mxc://example.invalid/thumb-story',
            },
          );

          setViewport(tester, const Size(390, 693));
          await tester.pumpWidget(
            wrapViewer(
              buildPlayer(event, storyMode: true, fit: BoxFit.cover),
              viewport: const Size(390, 693),
            ),
          );
          await tester.pump(const Duration(milliseconds: 200));

          final mxc = tester.widget<MxcImage>(
            find.byKey(const Key('video-viewer-poster-mxc')),
          );
          expect(mxc.fit, BoxFit.cover);
          expect(mxc.width, closeTo(390.0, 0.5));
          expect(mxc.height, closeTo(693.0, 0.5));
          expect(tester.takeException(), isNull);
          await _drainMxcTimers(tester);
        },
      );

      test('Video-поверхность в просмотрщике прозрачна (без чёрных полос), в storyMode чёрная', () {
        final src = File('lib/pages/image_viewer/video_player.dart')
            .readAsStringSync();
        expect(
          src,
          contains('fill: widget.storyMode ? Colors.black : Colors.transparent,'),
        );
      });
    },
  );
}

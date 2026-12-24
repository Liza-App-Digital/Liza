// Страж адаптивного превью видео в ленте чата: реальное соотношение сторон
// вместо обрезания в квадрат 300×300, приоритет геометрии (info → thumbnail_info
// → локальный/декодированный постер), компактный бейдж длительности/размера,
// совместимость с плотной сеткой поиска и корректные метаданные при отправке.
//
// ledger:RL-video-preview-aspect-ratio

library;

import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat/events/inline_bot_video.dart';
import 'package:liza/pages/chat/events/video_player.dart';
import 'package:liza/utils/media_dimensions.dart';
import 'package:liza/utils/pending_send_echo.dart';
import 'package:liza/utils/resize_video.dart';
import 'package:liza/widgets/mxc_image.dart';

import '../../../utils/test_client.dart';

Future<Uint8List> _makePng(int w, int h, Color color) async {
  final recorder = ui.PictureRecorder();
  Canvas(recorder).drawRect(
    Rect.fromLTWH(0, 0, w.toDouble(), h.toDouble()),
    Paint()..color = color,
  );
  final image = await recorder.endRecording().toImage(w, h);
  final data = await image.toByteData(format: ui.ImageByteFormat.png);
  image.dispose();
  return data!.buffer.asUint8List();
}

/// Минимальный JPEG SOF0 с опциональной EXIF-ориентацией.
Uint8List _makeMinimalJpeg(int w, int h, {int? exifOrientation}) {
  final out = BytesBuilder();
  // SOI
  out.add([0xFF, 0xD8]);
  if (exifOrientation != null) {
    // APP1 Exif\0\0 + little-endian TIFF header + 1 IFD entry (tag 0x0112).
    final exif = <int>[
      0x45, 0x78, 0x69, 0x66, 0x00, 0x00, // Exif\0\0
      0x49, 0x49, 0x2A, 0x00, // II, 42
      0x08, 0x00, 0x00, 0x00, // IFD0 offset = 8
      0x01, 0x00, // 1 entry
      0x12, 0x01, // tag 0x0112 (Orientation)
      0x03, 0x00, // SHORT
      0x01, 0x00, 0x00, 0x00, // count = 1
      exifOrientation & 0xFF, (exifOrientation >> 8) & 0xFF, 0x00, 0x00,
    ];
    final segLen = exif.length + 2;
    out.add([0xFF, 0xE1, (segLen >> 8) & 0xFF, segLen & 0xFF]);
    out.add(exif);
  }
  // SOF0: len=11, precision=8, h(2), w(2), components=1, comp spec(3)
  out.add([
    0xFF,
    0xC0,
    0x00,
    0x0B,
    0x08,
    (h >> 8) & 0xFF,
    h & 0xFF,
    (w >> 8) & 0xFF,
    w & 0xFF,
    0x01,
    0x01,
    0x11,
    0x00,
  ]);
  out.add([0xFF, 0xD9]);
  return out.toBytes();
}

Uint8List _makeMinimalGif(int w, int h) => Uint8List.fromList([
  0x47, 0x49, 0x46, 0x38, 0x39, 0x61, // GIF89a
  w & 0xFF, (w >> 8) & 0xFF,
  h & 0xFF, (h >> 8) & 0xFF,
  0x00, 0x00, 0x00,
]);

Uint8List _makeMinimalWebpVp8x(int w, int h) {
  final wm1 = w - 1;
  final hm1 = h - 1;
  return Uint8List.fromList([
    0x52, 0x49, 0x46, 0x46, // RIFF
    0x16, 0x00, 0x00, 0x00,
    0x57, 0x45, 0x42, 0x50, // WEBP
    0x56, 0x50, 0x38, 0x58, // VP8X
    0x0A, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00,
    wm1 & 0xFF, (wm1 >> 8) & 0xFF, (wm1 >> 16) & 0xFF,
    hm1 & 0xFF, (hm1 >> 8) & 0xFF, (hm1 >> 16) & 0xFF,
  ]);
}

Event _videoEvent(
  Room room, {
  required String id,
  Map<String, Object?> info = const {},
  EventStatus status = EventStatus.sent,
}) => Event(
  type: EventTypes.Message,
  eventId: id,
  senderId: '@sender:example.invalid',
  originServerTs: DateTime(2026, 12, 23, 17, 0),
  room: room,
  status: status,
  content: {
    'msgtype': MessageTypes.Video,
    'body': 'clip.mp4',
    'url': 'mxc://example.invalid/$id',
    'info': info,
  },
);

Widget _host(Widget child, {Size? maxBox}) => MaterialApp(
  locale: const Locale('ru'),
  localizationsDelegates: L10n.localizationsDelegates,
  supportedLocales: L10n.supportedLocales,
  home: Scaffold(
    body: Center(
      child: maxBox == null
          ? child
          : SizedBox(width: maxBox.width, height: maxBox.height, child: child),
    ),
  ),
);

Future<void> _drainMxcTimers(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox());
  await tester.pump(const Duration(seconds: 65));
}

void main() {
  group('AC:RL-video-preview-aspect-ratio/1 — чистая геометрия и парсер', () {
    test('videoBubbleBox сохраняет пропорции 9:16, 16:9, 3:4, 1:1', () {
      final portrait = videoBubbleBox(w: 1080, h: 1920);
      expect(portrait.height, closeTo(340.0, 0.1));
      expect(portrait.width, closeTo(191.25, 0.2));
      expect(portrait.width, lessThan(portrait.height));

      final landscape = videoBubbleBox(w: 1920, h: 1080);
      expect(landscape.width, closeTo(288.0, 0.1));
      expect(landscape.height, closeTo(162.0, 0.2));
      expect(landscape.width, greaterThan(landscape.height));

      final square = videoBubbleBox(w: 720, h: 720);
      expect(square.width, closeTo(288.0, 0.1));
      expect(square.height, closeTo(288.0, 0.1));

      final ratio34 = videoBubbleBox(w: 720, h: 960);
      expect(ratio34.height, closeTo(340.0, 0.1));
      expect(ratio34.width, closeTo(255.0, 0.2));
    });

    test('videoBubbleBox мягко ограничивает экстремальные пропорции и узкий экран', () {
      final ultraTall = videoBubbleBox(w: 400, h: 1600);
      expect(ultraTall.width, 160.0);
      expect(ultraTall.height, 340.0);

      final ultraWide = videoBubbleBox(w: 2400, h: 400);
      expect(ultraWide.width, 288.0);
      expect(ultraWide.height, 120.0);

      final narrowScreen = videoBubbleBox(w: 1920, h: 1080, maxWidth: 220.0);
      expect(narrowScreen.width, closeTo(220.0, 0.1));
      expect(narrowScreen.height, closeTo(123.75, 0.2));

      final unknown = videoBubbleBox(w: null, h: null);
      expect(unknown.width, closeTo(264.0, 0.1));
      expect(unknown.height, closeTo(198.0, 0.1));
    });

    test('extractVideoDimensionsFromContent: приоритет info.w/h → thumbnail_info', () {
      expect(
        extractVideoDimensionsFromContent({
          'info': {
            'w': 720,
            'h': 1280,
            'thumbnail_info': {'w': 300, 'h': 300},
          },
        }),
        (width: 720, height: 1280),
      );
      expect(
        extractVideoDimensionsFromContent({
          'info': {
            'mimetype': 'video/mp4',
            'thumbnail_info': {'w': 540, 'h': 960},
          },
        }),
        (width: 540, height: 960),
      );
      expect(
        extractVideoDimensionsFromContent({'info': {'w': 0, 'h': -5}}),
        isNull,
      );
    });

    test('parseImageDimensions читает PNG, JPEG (+EXIF поворот), GIF, WebP и не падает на мусоре', () async {
      final png = await _makePng(90, 160, const Color(0xFF1E5AA8));
      expect(parseImageDimensions(png), (width: 90, height: 160));

      final jpegNormal = _makeMinimalJpeg(1280, 720);
      expect(parseImageDimensions(jpegNormal), (width: 1280, height: 720));

      final jpegRotated = _makeMinimalJpeg(1280, 720, exifOrientation: 6);
      expect(parseImageDimensions(jpegRotated), (width: 720, height: 1280));

      expect(
        parseImageDimensions(_makeMinimalGif(320, 480)),
        (width: 320, height: 480),
      );
      expect(
        parseImageDimensions(_makeMinimalWebpVp8x(640, 360)),
        (width: 640, height: 360),
      );
      expect(parseImageDimensions(Uint8List.fromList([1, 2, 3, 4])), isNull);
    });

    test('formatVideoDuration форматирует секунды, минуты и часы', () {
      expect(formatVideoDuration(const Duration(seconds: 7)), '0:07');
      expect(formatVideoDuration(const Duration(minutes: 2, seconds: 5)), '2:05');
      expect(
        formatVideoDuration(const Duration(hours: 1, minutes: 4, seconds: 9)),
        '1:04:09',
      );
    });

    test('resolveAndroidVideoDimensions не переворачивает горизонтальное Android-видео', () {
      // Android portrait (orientation=90) → меняем w и h местами.
      expect(
        resolveAndroidVideoDimensions(
          width: 1280,
          height: 720,
          orientation: 90,
          isAndroid: true,
        ),
        (width: 720, height: 1280),
      );
      // Android landscape (orientation=0) → сохраняем 1280×720.
      expect(
        resolveAndroidVideoDimensions(
          width: 1280,
          height: 720,
          orientation: 0,
          isAndroid: true,
        ),
        (width: 1280, height: 720),
      );
      // iOS → никогда не меняем.
      expect(
        resolveAndroidVideoDimensions(
          width: 1280,
          height: 720,
          orientation: 90,
          isAndroid: false,
        ),
        (width: 1280, height: 720),
      );
    });
  });

  group('AC:RL-video-preview-aspect-ratio/2 — виджет EventVideoPlayer по платформам', () {
    late Client client;
    late Room room;
    late Uint8List portraitPng;

    setUpAll(() async {
      TestWidgetsFlutterBinding.ensureInitialized();
      portraitPng = await _makePng(90, 160, const Color(0xFF2B6CB0));
    });

    setUp(() async {
      MxcImage.clearImageCache();
      client = await prepareTestClient(loggedIn: true);
      room = Room(id: '!video-preview:example.invalid', client: client);
    });

    tearDown(() async {
      await Future<void>.delayed(const Duration(milliseconds: 80));
      await client.dispose(closeDatabase: true);
    });

    testWidgets(
      'вертикальное 9:16 и альбомное 16:9 рендерятся по формату (iOS/Android/macOS/Windows)',
      (tester) async {
        final portraitEvent = _videoEvent(
          room,
          id: '\$vid-portrait',
          info: {
            'w': 1080,
            'h': 1920,
            'duration': 15000,
            'size': 2516582,
            'mimetype': 'video/mp4',
            'thumbnail_url': 'mxc://example.invalid/thumb-p',
          },
        );
        await tester.pumpWidget(
          _host(
            EventVideoPlayer(
              portraitEvent,
              borderRadius: BorderRadius.circular(14),
              timeOverlay: const Text('17:00'),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 300));

        final portraitSize = tester.getSize(
          find.byKey(const Key('video-preview-frame')),
        );
        expect(portraitSize.width, closeTo(191.25, 0.5));
        expect(portraitSize.height, closeTo(340.0, 0.5));
        expect(find.byKey(const Key('video-preview-play-button')), findsOneWidget);
        expect(find.byKey(const Key('video-preview-info-badge')), findsOneWidget);
        expect(find.textContaining('0:15'), findsOneWidget);
        expect(find.text('17:00'), findsOneWidget);
        expect(tester.takeException(), isNull);

        final landscapeEvent = _videoEvent(
          room,
          id: '\$vid-landscape',
          info: {
            'w': 1920,
            'h': 1080,
            'duration': 73000,
            'mimetype': 'video/mp4',
            'thumbnail_url': 'mxc://example.invalid/thumb-l',
          },
        );
        await tester.pumpWidget(_host(EventVideoPlayer(landscapeEvent)));
        await tester.pump(const Duration(milliseconds: 300));

        final landscapeSize = tester.getSize(
          find.byKey(const Key('video-preview-frame')),
        );
        expect(landscapeSize.width, closeTo(288.0, 0.5));
        expect(landscapeSize.height, closeTo(162.0, 0.5));
        expect(find.text('1:13'), findsOneWidget);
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
      'старое видео без info.w/h берёт пропорции из thumbnail_info и из pending-постера',
      (tester) async {
        final viaThumbInfo = _videoEvent(
          room,
          id: '\$vid-thumb-info',
          info: {
            'mimetype': 'video/mp4',
            'thumbnail_url': 'mxc://example.invalid/thumb-ti',
            'thumbnail_info': {'w': 540, 'h': 960, 'mimetype': 'image/jpeg'},
          },
        );
        await tester.pumpWidget(_host(EventVideoPlayer(viaThumbInfo)));
        await tester.pump(const Duration(milliseconds: 300));

        final tiSize = tester.getSize(
          find.byKey(const Key('video-preview-frame')),
        );
        expect(tiSize.width, closeTo(191.25, 0.5));
        expect(tiSize.height, closeTo(340.0, 0.5));

        final sendingEvent = _videoEvent(
          room,
          id: '\$vid-sending-portrait',
          status: EventStatus.sending,
          info: {'mimetype': 'video/mp4'},
        );
        room.pendingSendThumbnails[sendingEvent.eventId] = MatrixImageFile(
          bytes: portraitPng,
          name: 'thumbnail.jpg',
        );
        await tester.pumpWidget(_host(EventVideoPlayer(sendingEvent)));
        await tester.pump(const Duration(milliseconds: 300));

        final pendingSize = tester.getSize(
          find.byKey(const Key('video-preview-frame')),
        );
        expect(pendingSize.width, closeTo(191.25, 0.5));
        expect(pendingSize.height, closeTo(340.0, 0.5));
        expect(tester.takeException(), isNull);
        await _drainMxcTimers(tester);
      },
    );

    testWidgets(
      'в плотной ячейке поиска (100×100) заполняет ячейку без переполнения',
      (tester) async {
        final ev = _videoEvent(
          room,
          id: '\$vid-grid',
          info: {
            'w': 1080,
            'h': 1920,
            'duration': 9000,
            'mimetype': 'video/mp4',
            'thumbnail_url': 'mxc://example.invalid/thumb-grid',
          },
        );
        await tester.pumpWidget(
          _host(EventVideoPlayer(ev), maxBox: const Size(100, 100)),
        );
        await tester.pump(const Duration(milliseconds: 300));

        final gridSize = tester.getSize(
          find.byKey(const Key('video-preview-frame')),
        );
        expect(gridSize, const Size(100, 100));
        expect(tester.takeException(), isNull);
        await _drainMxcTimers(tester);
      },
    );

    testWidgets(
      'не-круглый InlineBotVideo получает пропорциональные width/height',
      (tester) async {
        final ev = _videoEvent(
          room,
          id: '\$vid-inline-loop',
          info: {
            'w': 1280,
            'h': 720,
            'mimetype': 'video/mp4',
            'fi.mau.loop': true,
            'thumbnail_url': 'mxc://example.invalid/thumb-loop',
          },
        );
        await tester.pumpWidget(
          _host(TickerMode(enabled: false, child: EventVideoPlayer(ev))),
        );
        await tester.pump(const Duration(milliseconds: 250));

        final inline = tester.widget<InlineBotVideo>(
          find.byType(InlineBotVideo),
        );
        expect(inline.width, closeTo(288.0, 0.5));
        expect(inline.height, closeTo(162.0, 0.5));
        await _drainMxcTimers(tester);
      },
    );

    testWidgets(
      'MxcImage сообщает реальные размеры загруженного постера через onImageDimensions',
      (tester) async {
        const key = 'test-poster-portrait-key';
        MxcImage.seedImageCache(key, portraitPng);
        MediaDimensions? reported;
        await tester.pumpWidget(
          _host(
            MxcImage(
              uri: Uri.parse('mxc://example.invalid/poster-p'),
              cacheKey: key,
              client: client,
              width: 200,
              height: 200,
              fit: BoxFit.cover,
              onImageDimensions: (dims) => reported = dims,
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        expect(reported, (width: 90, height: 160));
      },
    );
  });

  group('AC:RL-video-preview-aspect-ratio/3 — контракты отправки метаданных', () {
    test('send_file_dialog сохраняет width/height/duration и после Mp4Faststart', () {
      final code = File(
        'lib/pages/chat/send_file_dialog.dart',
      ).readAsStringSync();
      expect(code, contains('extractWebVideoMetadata'));
      expect(code, contains('_applyVideoMeta'));
      expect(code, contains('width: file.width,'));
      expect(code, contains('height: file.height,'));
      expect(code, contains('duration: file.duration,'));
    });

    test('MessageContent передаёт borderRadius в EventVideoPlayer', () {
      final code = File(
        'lib/pages/chat/events/message_content.dart',
      ).readAsStringSync();
      expect(code, contains('EventVideoPlayer('));
      expect(code, contains('borderRadius: borderRadius,'));
    });
  });
}

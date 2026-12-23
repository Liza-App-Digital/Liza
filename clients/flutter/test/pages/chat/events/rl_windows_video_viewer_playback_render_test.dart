// ledger:RL-windows-video-viewer-playback
//
// Прод-EventVideoPlayer (пузырь) и ImageViewer: тап по видео открывает плеер,
// а не скачивание и не чужую картинку. Windows-гейт (`Platform.isWindows`) на
// host не подменить — он проверен чистой функцией в windows_video_viewer_test.

// ignore_for_file: depend_on_referenced_packages

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';
import 'package:matrix/src/models/timeline_chunk.dart';
import 'package:provider/provider.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat/events/video_player.dart';
import 'package:liza/pages/image_viewer/image_viewer.dart';
import 'package:liza/pages/image_viewer/video_player.dart' as viewer;
import 'package:liza/widgets/matrix.dart' as liza_matrix;

import '../../../utils/test_client.dart';

class _State extends liza_matrix.MatrixState {
  _State(this._client);
  final Client _client;
  @override
  Client get client => _client;
}

// id события на странице-плеере; любая другая страница — имя её виджета.
String _playerEventId(Widget? page) {
  var widget = page;
  while (widget != null) {
    if (widget is viewer.EventVideoPlayer) return widget.event.eventId;
    widget = switch (widget) {
      final Padding p => p.child,
      final GestureDetector g => g.child,
      _ => null,
    };
  }
  return '${page?.runtimeType}';
}

void main() {
  late Client client;
  late Room room;

  setUp(() async {
    client = await prepareTestClient(loggedIn: true);
    client.backgroundSync = false;
    room = Room(id: '!video:example.invalid', client: client);
  });

  tearDown(() async {
    await Future<void>.delayed(const Duration(milliseconds: 100));
    await client.dispose(closeDatabase: true);
  });

  Event media(String id, String msgtype) => Event(
    type: EventTypes.Message,
    eventId: id,
    senderId: '@bob:example.invalid',
    originServerTs: DateTime(2026, 10, 26, 20, 34),
    room: room,
    content: {
      'msgtype': msgtype,
      'body': 'clip.webm',
      'url': 'mxc://example.invalid/$id',
      'info': {
        'mimetype': msgtype == MessageTypes.Video ? 'video/webm' : 'image/png',
        'thumbnail_url': 'mxc://example.invalid/thumb',
        'w': 320,
        'h': 240,
      },
    },
  );

  Widget app(Widget child) => MaterialApp(
    locale: const Locale('ru'),
    localizationsDelegates: L10n.localizationsDelegates,
    supportedLocales: L10n.supportedLocales,
    builder: (context, navigator) => Provider<liza_matrix.MatrixState>.value(
      value: _State(client),
      child: navigator!,
    ),
    home: Scaffold(body: Center(child: child)),
  );

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 4; i++) {
      // Запросы к базе клиента идут вне FakeAsync.
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pump(const Duration(milliseconds: 300));
    }
  }

  // Что строит прод-PageView просмотрщика на каждой странице. Сам плеер здесь
  // не монтируется: libmpv в host-тесте не инициализирован, а шва для подмены
  // у ImageViewer нет, поэтому берём виджет из его же itemBuilder.
  List<String> viewerPages(WidgetTester tester) {
    // Терпим только отказ создать нативный плеер, всё прочее — провал.
    expect(
      '${tester.takeException()}',
      anyOf('null', contains('MediaKit.ensureInitialized')),
    );
    final finder = find.byType(PageView);
    final delegate =
        tester.widget<PageView>(finder).childrenDelegate
            as SliverChildBuilderDelegate;
    final context = tester.element(finder);
    return [
      for (var i = 0; i < delegate.estimatedChildCount!; i++)
        _playerEventId(delegate.builder(context, i)),
    ];
  }

  testWidgets(
    'AC:RL-windows-video-viewer-playback/5 — одиночное видео: значок play, тап '
    'открывает ImageViewer с этим видео',
    (tester) async {
      final video = media(r'$video', MessageTypes.Video);
      await tester.pumpWidget(app(EventVideoPlayer(video)));
      await settle(tester);

      expect(find.byIcon(Icons.play_arrow_outlined), findsOneWidget);
      expect(find.byIcon(Icons.file_download_outlined), findsNothing);

      await tester.tap(find.byType(EventVideoPlayer));
      await settle(tester);

      expect(find.byType(ImageViewer), findsOneWidget);
      expect(viewerPages(tester), [r'$video']);
      // Таймауты загрузки превью MxcImage (10 и 20 с).
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 25));
      await settle(tester);
    },
  );

  testWidgets(
    'AC:RL-windows-video-viewer-playback/4 — видео нет в ленте из картинок: '
    'на экране плеер этого видео, а не чужая картинка',
    (tester) async {
      final video = media(r'$video', MessageTypes.Video);
      final timeline = Timeline(
        room: room,
        chunk: TimelineChunk(
          events: [
            media(r'$pic2', MessageTypes.Image),
            media(r'$pic1', MessageTypes.Image),
          ],
        ),
      );
      late BuildContext outer;
      await tester.pumpWidget(
        app(
          Builder(
            builder: (context) {
              outer = context;
              return const SizedBox.shrink();
            },
          ),
        ),
      );
      await settle(tester);
      showDialog<void>(
        context: outer,
        builder: (_) =>
            ImageViewer(video, timeline: timeline, outerContext: outer),
      );
      await settle(tester);

      expect(viewerPages(tester), [r'$video']);
      // Картинки чата в просмотрщике не показаны.
      expect(find.byType(InteractiveViewer), findsNothing);
    },
  );
}

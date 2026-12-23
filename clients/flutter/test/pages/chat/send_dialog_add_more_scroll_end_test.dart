// Страж наглядной мозаики и всегда видимой кнопки «+ Добавить» (заменяет
// горизонтальную ленту из LABA-2631): пользователь видит все фото сразу в
// коллаже и может добирать ещё 3 раза подряд без листания и без создания
// нового диалогового окна.
//
// ledger:RL-share-recipient-and-file-upload

library;

import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:cross_file/cross_file.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat/send_file_dialog.dart';

import '../../utils/test_client.dart';

const _roomId = '!addmorescroll:example.invalid';
const _tileKey = Key('add-more-tile');

late Uint8List _png;

Future<Uint8List> _makePng(int w, int h) async {
  final recorder = ui.PictureRecorder();
  Canvas(recorder).drawRect(
    Rect.fromLTWH(0, 0, w.toDouble(), h.toDouble()),
    Paint()..color = const Color(0xFF3366CC),
  );
  final image = await recorder.endRecording().toImage(w, h);
  final data = await image.toByteData(format: ui.ImageByteFormat.png);
  return data!.buffer.asUint8List();
}

XFile _img(String name) =>
    XFile.fromData(_png, mimeType: 'image/png', path: name, name: name);

var _picked = 0;
Future<List<XFile>> _fakePicker(BuildContext _, int _) async => [
  _img('picked${_picked++}.png'),
];

Future<void> _decode(WidgetTester tester) async {
  for (var k = 0; k < 3; k++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 80)),
    );
    await tester.pump();
  }
}

Future<void> _openDialog(
  WidgetTester tester,
  Room room,
  List<XFile> files, {
  required TargetPlatform platform,
}) async {
  BuildContext? outer;
  await tester.pumpWidget(
    MaterialApp(
      locale: const Locale('ru'),
      localizationsDelegates: L10n.localizationsDelegates,
      supportedLocales: L10n.supportedLocales,
      theme: ThemeData(platform: platform),
      home: Scaffold(
        body: Builder(
          builder: (context) {
            outer = context;
            return const SizedBox.shrink();
          },
        ),
      ),
    ),
  );
  await tester.pump(const Duration(milliseconds: 500));
  await tester.pump(const Duration(milliseconds: 500));

  showDialog<void>(
    context: outer!,
    builder: (_) => SendFileDialog(
      room: room,
      files: files,
      outerContext: outer!,
      threadLastEventId: null,
      threadRootEventId: null,
      moreImagesPicker: _fakePicker,
    ),
  );
  await tester.pump();
}

void main() {
  late Client client;
  late Room room;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    _png = await _makePng(120, 90);
  });

  setUp(() async {
    client = await prepareTestClient(loggedIn: true);
    room = Room(id: _roomId, client: client);
  });

  tearDown(() async {
    await client.dispose(closeDatabase: true);
  });

  void setScreen(WidgetTester tester) {
    tester.view.devicePixelRatio = 2.0;
    tester.view.physicalSize = const Size(390, 844) * 2.0;
    addTearDown(tester.view.reset);
  }

  List<XFile> five() => [for (var i = 0; i < 5; i++) _img('p$i.png')];

  for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
    group(platform.name, () {
      testWidgets(
        'мозаика показывает все 5 превью сразу, кнопка «+ Добавить» видна без '
        'листания и добирает 3 раза подряд в том же окне',
        (tester) async {
          setScreen(tester);
          await _openDialog(tester, room, five(), platform: platform);
          await _decode(tester);

          expect(find.byKey(const Key('media-mosaic-grid')), findsOneWidget);
          for (var i = 0; i < 5; i++) {
            expect(find.byKey(ValueKey('attachment-tile-$i')), findsOneWidget);
          }

          final initialState = tester.state<SendFileDialogState>(
            find.byType(SendFileDialog),
          );

          for (var round = 1; round <= 3; round++) {
            final addBtn = find.byKey(_tileKey);
            expect(addBtn, findsOneWidget);
            final ink = tester.widget<InkWell>(
              find.descendant(of: addBtn, matching: find.byType(InkWell)),
            );
            ink.onTap!();
            await tester.pump();
            await _decode(tester);

            final currentState = tester.state<SendFileDialogState>(
              find.byType(SendFileDialog),
            );
            expect(identical(initialState, currentState), isTrue);
            expect(currentState.files.length, 5 + round);
            expect(
              find.byKey(ValueKey('attachment-tile-${4 + round}')),
              findsOneWidget,
            );
          }
        },
      );
    });
  }
}

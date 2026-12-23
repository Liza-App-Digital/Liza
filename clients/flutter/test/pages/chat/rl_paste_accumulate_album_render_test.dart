// ledger:RL-paste-accumulate-album
// Живой `SendFileDialog`: несколько скриншотов, вставленных подряд Cmd+V, видны
// лентой в порядке вставки и уходят одним альбомом. Буфер — фейк, по одной
// пачке на вставку, как ОС.
//
// ignore_for_file: depend_on_referenced_packages

library;

import 'dart:ui' as ui;

import 'package:cross_file/cross_file.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat/send_file_dialog.dart';
import 'package:liza/utils/clipboard_paste.dart';
import 'package:liza/widgets/adaptive_dialogs/adaptive_dialog_action.dart';

import '../../utils/test_client.dart';

/// Картинки разного цвета — по байтам видно, что и в каком порядке нарисовано.
final _png = <String, Uint8List>{};

Future<Uint8List> _makePng(Color color) async {
  final recorder = ui.PictureRecorder();
  Canvas(
    recorder,
  ).drawRect(const Rect.fromLTWH(0, 0, 8, 100), Paint()..color = color);
  final image = await recorder.endRecording().toImage(8, 100);
  final data = await image.toByteData(format: ui.ImageByteFormat.png);
  return data!.buffer.asUint8List();
}

/// Буфер ОС: каждая вставка отдаёт следующую пачку.
class _Clipboard implements PasteboardReader {
  _Clipboard(this.batches);
  final List<List<String>> batches;
  var _next = 0;
  List<String> _batch = const [];

  @override
  Future<String?> text() async {
    _batch = batches[_next++];
    return null;
  }

  @override
  Future<List<XFile>> files() async => [];
  @override
  Future<List<Uint8List>> images() async =>
      _batch.length > 1 ? [for (final k in _batch) _png[k]!] : [];
  @override
  Future<Uint8List?> image() async =>
      _batch.length == 1 ? _png[_batch.single] : null;
}

/// Комната, запоминающая, что ушло на сервер.
class _Room extends Room {
  _Room({required super.client}) : super(id: '!paste:example.invalid');
  final sent = <(String, Map<String, dynamic>?)>[];

  @override
  Future<String?> sendFileEvent(
    MatrixFile file, {
    String? txid,
    Event? inReplyTo,
    String? editEventId,
    int? shrinkImageMaxDimension,
    MatrixImageFile? thumbnail,
    Map<String, dynamic>? extraContent,
    String? threadRootEventId,
    String? threadLastEventId,
    bool displayPendingEvent = true,
  }) async {
    sent.add((file.name, extraContent));
    return '\$sent${sent.length}';
  }
}

/// Первый скриншот уже в диалоге (его вставили в композере).
XFile _first() => XFile.fromData(
  _png['A']!,
  mimeType: 'image/png',
  path: 'clipboard_image.png',
  name: 'clipboard_image.png',
);

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 4; i++) {
    await tester.pump(const Duration(milliseconds: 300));
  }
}

Future<void> _open(
  WidgetTester tester,
  Room room,
  PasteboardReader reader, {
  String? caption,
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(800, 900);
  addTearDown(tester.view.reset);
  BuildContext? outer;
  await tester.pumpWidget(
    MaterialApp(
      locale: const Locale('ru'),
      localizationsDelegates: L10n.localizationsDelegates,
      supportedLocales: L10n.supportedLocales,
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
  await _settle(tester);
  showDialog<void>(
    context: outer!,
    builder: (_) => SendFileDialog(
      room: room,
      files: [_first()],
      outerContext: outer!,
      threadLastEventId: null,
      threadRootEventId: null,
      compress: false,
      initialCaption: caption,
      pasteboardReader: reader,
    ),
  );
  await _settle(tester);
}

Future<void> _paste(WidgetTester tester) async {
  await tester.sendKeyDownEvent(LogicalKeyboardKey.meta);
  await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
  await tester.sendKeyUpEvent(LogicalKeyboardKey.meta);
  await _settle(tester);
}

/// Что видит человек в мозаике превью: построчно, в строке слева направо.
List<String> _previews(WidgetTester tester) {
  final shown =
      find
          .descendant(
            of: find.byType(SendFileDialog),
            matching: find.byType(Image),
          )
          .evaluate()
          .map((e) {
            final image = (e.widget as Image).image as MemoryImage;
            final name = _png.entries
                .firstWhere((p) => _equals(p.value, image.bytes))
                .key;
            final box = e.renderObject! as RenderBox;
            return (box.localToGlobal(Offset.zero), name);
          })
          .toList()
        ..sort(
          (a, b) => a.$1.dy != b.$1.dy
              ? a.$1.dy.compareTo(b.$1.dy)
              : a.$1.dx.compareTo(b.$1.dx),
        );
  return [for (final s in shown) s.$2];
}

bool _equals(Uint8List a, Uint8List b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

void main() {
  late Client client;
  late _Room room;
  late L10n ru;

  setUpAll(() async {
    ru = await lookupL10n(const Locale('ru'));
    TestWidgetsFlutterBinding.ensureInitialized();
    _png['A'] = await _makePng(Colors.red);
    _png['B'] = await _makePng(Colors.green);
    _png['C'] = await _makePng(Colors.blue);
    _png['D'] = await _makePng(Colors.yellow);
  });

  setUp(() async {
    client = await prepareTestClient(loggedIn: true);
    room = _Room(client: client);
  });

  tearDown(() async {
    await Future<void>.delayed(const Duration(milliseconds: 100));
    await client.dispose(closeDatabase: true);
  });

  final macOS = TargetPlatformVariant.only(TargetPlatform.macOS);

  testWidgets(
    'AC:RL-paste-accumulate-album/1 — ещё один скриншот встаёт вторым '
    'превью',
    (tester) async {
      await _open(
        tester,
        room,
        _Clipboard([
          ['B'],
        ]),
      );
      expect(_previews(tester), ['A']);
      await _paste(tester);
      expect(find.byType(SendFileDialog), findsOneWidget);
      expect(_previews(tester), ['A', 'B']);
      expect(find.text(ru.sendImages(2)), findsOneWidget);
    },
    variant: macOS,
  );

  testWidgets('AC:RL-paste-accumulate-album/2 — три подряд: три превью по '
      'порядку', (tester) async {
    await _open(
      tester,
      room,
      _Clipboard([
        ['B'],
        ['C'],
      ]),
    );
    await _paste(tester);
    await _paste(tester);
    expect(_previews(tester), ['A', 'B', 'C']);
    expect(find.text(ru.sendImages(3)), findsOneWidget);
  }, variant: macOS);

  testWidgets(
    'AC:RL-paste-accumulate-album/3 — пачками: одна, затем две сразу',
    (tester) async {
      await _open(
        tester,
        room,
        _Clipboard([
          ['B'],
          ['C', 'D'],
        ]),
      );
      await _paste(tester);
      await _paste(tester);
      expect(_previews(tester), ['A', 'B', 'C', 'D']);
      expect(find.text(ru.sendImages(4)), findsOneWidget);
    },
    variant: macOS,
  );

  testWidgets('AC:RL-paste-accumulate-album/4 — «Прислать» после вставок: один '
      'альбом, n=3, подпись одна, имена разные', (tester) async {
    await _open(
      tester,
      room,
      _Clipboard([
        ['B'],
        ['C'],
      ]),
      caption: 'смотри',
    );
    await _paste(tester);
    await _paste(tester);
    tester
        .widget<AdaptiveDialogAction>(
          find.ancestor(
            of: find.text(ru.send),
            matching: find.byType(AdaptiveDialogAction),
          ),
        )
        .onPressed!();
    for (var i = 0; i < 20; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump(const Duration(seconds: 1));
    }
    expect(room.sent, hasLength(3));
    expect(room.sent.map((s) => s.$1).toSet(), hasLength(3));
    final gallery = [
      for (final s in room.sent) s.$2!['com.liza.gallery'] as Map,
    ];
    expect(gallery.map((g) => g['id']).toSet(), hasLength(1));
    expect([for (final g in gallery) g['i']], [0, 1, 2]);
    expect([for (final g in gallery) g['n']], [3, 3, 3]);
    expect([for (final g in gallery) g['caption']], ['смотри', null, null]);
  }, variant: macOS);
}

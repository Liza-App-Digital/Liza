// Страж двухшагового сценария «Поделиться» (выбор чата → проверка и отправка)
// и наглядной загрузки любых файлов в `SendFileDialog` / `ShareScaffoldDialog`.
//
// Гоняются РЕАЛЬНЫЕ `ShareScaffoldDialog` и `SendFileDialog` в `MaterialApp`.
//
// ledger:RL-share-recipient-and-file-upload

library;

import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:cross_file/cross_file.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';
import 'package:provider/provider.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat/attachment_composer.dart';
import 'package:liza/pages/chat/send_file_dialog.dart';
import 'package:liza/widgets/adaptive_dialogs/adaptive_dialog_action.dart';
import 'package:liza/widgets/matrix.dart' as liza_matrix;
import 'package:liza/widgets/share_scaffold_dialog.dart';

import '../../utils/test_client.dart';

late Uint8List _png;

Future<Uint8List> _makePng(int w, int h, Color color) async {
  final recorder = ui.PictureRecorder();
  Canvas(recorder).drawRect(
    Rect.fromLTWH(0, 0, w.toDouble(), h.toDouble()),
    Paint()..color = color,
  );
  final image = await recorder.endRecording().toImage(w, h);
  final data = await image.toByteData(format: ui.ImageByteFormat.png);
  return data!.buffer.asUint8List();
}

XFile _img(String name) =>
    XFile.fromData(_png, mimeType: 'image/png', path: name, name: name);

XFile _file(String name, String mime, [int size = 2048]) => XFile.fromData(
  Uint8List.fromList(List<int>.filled(size, 42)),
  mimeType: mime,
  path: name,
  name: name,
);

class _TestMatrixState extends liza_matrix.MatrixState {
  _TestMatrixState(this._client);
  final Client _client;
  @override
  Client get client => _client;
}

Room _addGroupRoom(
  Client client, {
  required String roomId,
  required String name,
  required DateTime lastTs,
  int memberCount = 5,
  bool hidden = false,
  String? canonicalAlias,
}) {
  final room = Room(id: roomId, client: client);
  room.membership = Membership.join;
  room.summary.mJoinedMemberCount = memberCount;
  room.setState(
    Event(
      type: EventTypes.RoomName,
      eventId: '\$name_$roomId',
      senderId: client.userID!,
      originServerTs: lastTs,
      room: room,
      content: {'name': name},
      stateKey: '',
    ),
  );
  if (canonicalAlias != null) {
    room.setState(
      Event(
        type: EventTypes.RoomCanonicalAlias,
        eventId: '\$alias_$roomId',
        senderId: client.userID!,
        originServerTs: lastTs,
        room: room,
        content: {'alias': canonicalAlias},
        stateKey: '',
      ),
    );
  }
  if (hidden) {
    room.setState(
      Event(
        type: 'com.liza.chat.topology',
        eventId: '\$topo_$roomId',
        senderId: client.userID!,
        originServerTs: lastTs,
        room: room,
        content: {'hidden': true},
        stateKey: '',
      ),
    );
  }
  room.lastEvent = Event(
    type: EventTypes.Message,
    eventId: '\$last_$roomId',
    senderId: client.userID!,
    originServerTs: lastTs,
    room: room,
    content: {'msgtype': MessageTypes.Text, 'body': 'msg'},
  );
  client.rooms.add(room);
  return room;
}

Room _addDmRoom(
  Client client, {
  required String roomId,
  required String partnerMxid,
  required String displayName,
  required DateTime lastTs,
}) {
  final room = Room(id: roomId, client: client);
  room.membership = Membership.join;
  room.setState(
    Event(
      type: EventTypes.RoomMember,
      eventId: '\$mem_${roomId}_peer',
      senderId: partnerMxid,
      originServerTs: lastTs,
      room: room,
      content: {'membership': 'join', 'displayname': displayName},
      stateKey: partnerMxid,
    ),
  );
  room.lastEvent = Event(
    type: EventTypes.Message,
    eventId: '\$last_$roomId',
    senderId: partnerMxid,
    originServerTs: lastTs,
    room: room,
    content: {'msgtype': MessageTypes.Text, 'body': 'hi'},
  );
  client.rooms.add(room);

  final current = Map<String, dynamic>.from(
    (client.accountData['m.direct']?.content ?? {}).cast<String, dynamic>(),
  );
  final existing = List<String>.from((current[partnerMxid] as List?) ?? []);
  if (!existing.contains(roomId)) existing.add(roomId);
  current[partnerMxid] = existing;
  client.accountData['m.direct'] = BasicEvent(
    type: 'm.direct',
    content: current,
  );
  return room;
}

void _setScreen(WidgetTester tester, Size logical) {
  tester.view.devicePixelRatio = 2.0;
  tester.view.physicalSize = logical * 2.0;
  addTearDown(tester.view.reset);
}

Future<void> _pumpDeferred(WidgetTester tester) async {
  for (var i = 0; i < 3; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 100)),
    );
    await tester.pump(const Duration(milliseconds: 250));
  }
}

void main() {
  late Client client;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    _png = await _makePng(120, 120, const Color(0xFF2B6CB0));
  });

  setUp(() async {
    client = await prepareTestClient(loggedIn: true);
    client.rooms.clear();
  });

  tearDown(() async {
    await Future<void>.delayed(const Duration(milliseconds: 80));
    await client.dispose(closeDatabase: true);
  });

  group('AC:RL-share-recipient-and-file-upload/1 — iOS Share Extension', () {
    test('ShareViewController не использует RSIShareViewController/Опубликовать '
        'и поддерживает 30 файлов любых типов', () {
      final swift = File('ios/Liza Share/ShareViewController.swift')
          .readAsStringSync()
          .replaceAll(RegExp(r'^\s*//.*$', multiLine: true), '');
      final plist = File('ios/Liza Share/Info.plist').readAsStringSync();

      expect(swift, contains('class ShareViewController: UIViewController'));
      expect(swift, isNot(contains('RSIShareViewController')));
      expect(swift, isNot(contains('SLComposeServiceViewController')));
      expect(swift, isNot(contains('Опубликовать')));
      expect(swift, contains('DispatchGroup'));
      expect(swift, contains('Выбрать чат'));
      expect(swift, contains('file://'));
      expect(swift, contains('kUserDefaultsKey'));
      expect(swift, contains('kSchemePrefix'));

      expect(
        RegExp(
          r'NSExtensionActivationSupportsFileWithMaxCount</key>\s*<integer>30</integer>',
        ).hasMatch(plist),
        isTrue,
      );
      expect(
        RegExp(
          r'NSExtensionActivationSupportsImageWithMaxCount</key>\s*<integer>30</integer>',
        ).hasMatch(plist),
        isTrue,
      );
      expect(
        RegExp(
          r'NSExtensionActivationSupportsMovieWithMaxCount</key>\s*<integer>30</integer>',
        ).hasMatch(plist),
        isTrue,
      );
    });
  });

  group('AC:RL-share-recipient-and-file-upload/2-5 — ShareScaffoldDialog', () {
    testWidgets('AC:RL-share-recipient-and-file-upload/3 '
        'Шаг 1: недавние, поиск, тёзки, затем Шаг 2: смена чата без потери '
        'файлов, подписи и режима сжатия + однократная отправка', (
      tester,
    ) async {
      _setScreen(tester, const Size(390, 844));
      final now = DateTime(2026, 12, 22, 18, 0);
      _addDmRoom(
        client,
        roomId: '!anna1:example.invalid',
        partnerMxid: '@anna.k:synapse.liza.ru',
        displayName: 'Анна Крылова',
        lastTs: now.subtract(const Duration(minutes: 5)),
      );
      _addDmRoom(
        client,
        roomId: '!anna2:example.invalid',
        partnerMxid: '@anna.petrova:synapse.liza.ru',
        displayName: 'Анна Крылова',
        lastTs: now.subtract(const Duration(minutes: 20)),
      );
      _addGroupRoom(
        client,
        roomId: '!work:example.invalid',
        name: 'Liza 2.0 Рабочая группа',
        lastTs: now.subtract(const Duration(minutes: 2)),
        memberCount: 12,
      );
      _addGroupRoom(
        client,
        roomId: '!hidden:example.invalid',
        name: 'Скрытое обсуждение',
        lastTs: now,
        hidden: true,
      );

      final submissions = <(String, ConfirmedShareSubmission)>[];

      await tester.pumpWidget(
        MaterialApp(
          locale: const Locale('ru'),
          localizationsDelegates: L10n.localizationsDelegates,
          supportedLocales: L10n.supportedLocales,
          home: Provider<liza_matrix.MatrixState>.value(
            value: _TestMatrixState(client),
            child: ShareScaffoldDialog(
              items: [
                FileShareItem(_img('slide.png')),
                FileShareItem(_file('brief.pdf', 'application/pdf', 4096)),
                FileShareItem(_file('demo.mp4', 'video/mp4', 8192)),
              ],
              onSubmit: (room, submission) async {
                submissions.add((room.id, submission));
              },
            ),
          ),
        ),
      );
      await _pumpDeferred(tester);

      // Скрытый чат отфильтрован, видимые отсортированы по свежести.
      expect(find.text('Скрытое обсуждение'), findsNothing);
      expect(find.text('Liza 2.0 Рабочая группа'), findsOneWidget);
      expect(find.text('Анна Крылова'), findsNWidgets(2));
      expect(find.text('@anna.k'), findsOneWidget);
      expect(find.text('@anna.petrova'), findsOneWidget);

      // Поиск по ID находит конкретную тёзку.
      await tester.enterText(
        find.byKey(const Key('share-search-field')),
        'anna.petrova',
      );
      await tester.pump();
      expect(find.text('@anna.petrova'), findsOneWidget);
      expect(find.text('@anna.k'), findsNothing);

      // Выбираем личный чат с Анной Петровой → попадаем на Шаг 2.
      await tester.tap(
        find.byKey(const ValueKey('share-room-tile-!anna2:example.invalid')),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      expect(find.byKey(const Key('share-recipient-card')), findsOneWidget);
      expect(find.text('Кому'), findsOneWidget);
      expect(find.text('Анна Крылова'), findsOneWidget);
      expect(
        find.byKey(const Key('share-recipient-disambiguation')),
        findsOneWidget,
      );
      expect(find.text('brief.pdf'), findsOneWidget);

      // Вводим подпись, снимаем сжатие и удаляем один файл (brief.pdf, idx 1).
      await tester.enterText(
        find.byKey(const Key('share-caption-field')),
        'Материалы встречи',
      );
      await tester.pump();
      await tester.tap(find.byKey(const Key('compress-media-toggle')));
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('remove-file-1')));
      await tester.pump();
      expect(find.text('brief.pdf'), findsNothing);

      // Нажимаем «Изменить» и меняем получателя на рабочую группу.
      await tester.tap(find.byKey(const Key('share-change-recipient')));
      await tester.pump();
      await tester.enterText(find.byKey(const Key('share-search-field')), '');
      await tester.pump();
      await tester.tap(
        find.byKey(const ValueKey('share-room-tile-!work:example.invalid')),
      );
      await tester.pump();

      // Шапка «Кому» обновилась, а оставшиеся файлы, подпись и сжатие целы.
      expect(find.text('Liza 2.0 Рабочая группа'), findsOneWidget);
      expect(find.text('brief.pdf'), findsNothing);
      final captionField = tester.widget<TextField>(
        find.byKey(const Key('share-caption-field')),
      );
      expect(captionField.controller?.text, 'Материалы встречи');

      // Подтверждаем отправку — ровно один вызов в выбранную группу.
      await tester.tap(find.byKey(const Key('share-send-button')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      expect(submissions.length, 1);
      expect(submissions.single.$1, '!work:example.invalid');
      expect(submissions.single.$2.files.map((f) => f.name).toList(), [
        'slide.png',
        'demo.mp4',
      ]);
      expect(submissions.single.$2.caption, 'Материалы встречи');
      expect(submissions.single.$2.compress, isFalse);
    });

    testWidgets('AC:RL-share-recipient-and-file-upload/4 '
        'Шаг 2 на 375×667 с открытой клавиатурой 336 dp: «Кому», подпись и '
        '«Отправить» видны без overflow', (tester) async {
      _setScreen(tester, const Size(375, 667));
      _addGroupRoom(
        client,
        roomId: '!work:example.invalid',
        name: 'Liza 2.0 Рабочая группа',
        lastTs: DateTime(2026, 12, 22, 18, 0),
      );

      await tester.pumpWidget(
        MaterialApp(
          locale: const Locale('ru'),
          localizationsDelegates: L10n.localizationsDelegates,
          supportedLocales: L10n.supportedLocales,
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(
              context,
            ).copyWith(viewInsets: const EdgeInsets.only(bottom: 336)),
            child: child!,
          ),
          home: Provider<liza_matrix.MatrixState>.value(
            value: _TestMatrixState(client),
            child: ShareScaffoldDialog(
              initialSelectedRoomId: '!work:example.invalid',
              items: [
                FileShareItem(_img('photo.png')),
                FileShareItem(_file('doc.pdf', 'application/pdf')),
              ],
            ),
          ),
        ),
      );
      await _pumpDeferred(tester);

      const available = 667.0 - 336.0;
      final recipientRect = tester.getRect(
        find.byKey(const Key('share-recipient-card')),
      );
      final captionRect = tester.getRect(
        find.byKey(const Key('share-caption-field')),
      );
      final sendRect = tester.getRect(
        find.byKey(const Key('share-send-button')),
      );

      expect(recipientRect.top, greaterThanOrEqualTo(0));
      expect(recipientRect.bottom, lessThanOrEqualTo(available));
      expect(captionRect.bottom, lessThanOrEqualTo(available));
      expect(sendRect.bottom, lessThanOrEqualTo(available));
      expect(tester.takeException(), isNull);
    });

    testWidgets(
      'AC:RL-share-recipient-and-file-upload/5 '
      'Удаление последнего файла блокирует «Отправить»; «Отменить» ничего не шлёт',
      (tester) async {
        _setScreen(tester, const Size(390, 844));
        _addGroupRoom(
          client,
          roomId: '!work:example.invalid',
          name: 'Рабочая группа',
          lastTs: DateTime(2026, 12, 22, 18, 0),
        );
        var sentCount = 0;

        await tester.pumpWidget(
          MaterialApp(
            locale: const Locale('ru'),
            localizationsDelegates: L10n.localizationsDelegates,
            supportedLocales: L10n.supportedLocales,
            home: Provider<liza_matrix.MatrixState>.value(
              value: _TestMatrixState(client),
              child: ShareScaffoldDialog(
                initialSelectedRoomId: '!work:example.invalid',
                items: [FileShareItem(_file('only.pdf', 'application/pdf'))],
                onSubmit: (_, _) async => sentCount++,
              ),
            ),
          ),
        );
        await _pumpDeferred(tester);

        // Удаляем единственный файл.
        await tester.tap(find.byKey(const ValueKey('remove-file-0')));
        await tester.pump();

        expect(find.byKey(const Key('empty-attachments-card')), findsOneWidget);
        final sendBtn = tester.widget<FilledButton>(
          find.byKey(const Key('share-send-button')),
        );
        expect(sendBtn.onPressed, isNull);

        await tester.tap(find.byKey(const Key('share-cancel-button')));
        await tester.pump();
        expect(sentCount, 0);
      },
    );
  });

  group('AC:RL-share-recipient-and-file-upload/6-9 — SendFileDialog', () {
    testWidgets(
      'Много разнородных документов и аудио: видны все имена, бейджи, '
      'удаление ×, добор любых файлов и поле подписи',
      (tester) async {
        _setScreen(tester, const Size(390, 844));
        final room = Room(id: '!docs:example.invalid', client: client);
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
        await _pumpDeferred(tester);

        showDialog<void>(
          context: outer!,
          builder: (_) => SendFileDialog(
            room: room,
            files: [
              _file('Договор_2026.pdf', 'application/pdf', 12000),
              _file('Смета.xlsx', 'application/vnd.ms-excel', 8400),
              _file('Запись_встречи.mp3', 'audio/mpeg', 24000),
            ],
            outerContext: outer!,
            threadLastEventId: null,
            threadRootEventId: null,
            compress: false,
            moreFilesPicker: (_, _) async => [
              _file('Презентация.pptx', 'application/octet-stream', 6400),
            ],
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));

        // Все 3 файла видны поимённо, сжатие скрыто (нет фото/видео).
        expect(find.text('Договор_2026.pdf'), findsOneWidget);
        expect(find.text('Смета.xlsx'), findsOneWidget);
        expect(find.text('Запись_встречи.mp3'), findsOneWidget);
        expect(find.byKey(const Key('compress-media-toggle')), findsNothing);

        // Поле подписи доступно и для набора документов.
        final l10n = (await tester.runAsync(
          () => L10n.delegate.load(const Locale('ru')),
        ))!;
        expect(find.text(l10n.optionalMessage), findsOneWidget);
        await tester.enterText(find.byType(TextField), 'Документы по проекту');
        await tester.pump();

        // Убираем средний файл («Смета.xlsx»).
        await tester.tap(find.byKey(const ValueKey('remove-file-1')));
        await tester.pump();
        expect(find.text('Смета.xlsx'), findsNothing);
        expect(find.text('Договор_2026.pdf'), findsOneWidget);
        expect(find.text('Запись_встречи.mp3'), findsOneWidget);

        // Добираем ещё один произвольный файл — подпись сохраняется.
        await tester.tap(find.byKey(const Key('add-more-files-button')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.text('Презентация.pptx'), findsOneWidget);
        expect(
          tester
              .widget<EditableText>(find.byType(EditableText))
              .controller
              .text,
          'Документы по проекту',
        );
        // По-прежнему ровно два действия в диалоге.
        expect(find.byType(AdaptiveDialogAction), findsNWidgets(2));
      },
    );

    testWidgets(
      'Смешанный набор (фото + видео + PDF): видны оба блока и переключатель сжатия',
      (tester) async {
        _setScreen(tester, const Size(420, 844));
        final room = Room(id: '!mixed:example.invalid', client: client);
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
        await _pumpDeferred(tester);

        showDialog<void>(
          context: outer!,
          builder: (_) => SendFileDialog(
            room: room,
            files: [
              _img('cover.png'),
              _file('screen_record.mp4', 'video/mp4', 50000),
              _file('spec.pdf', 'application/pdf', 9200),
            ],
            outerContext: outer!,
            threadLastEventId: null,
            threadRootEventId: null,
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));

        expect(find.byKey(const ValueKey('attachment-tile-0')), findsOneWidget);
        expect(find.byKey(const ValueKey('attachment-tile-1')), findsOneWidget);
        expect(
          find.byKey(const ValueKey('attachment-file-row-2')),
          findsOneWidget,
        );
        expect(find.text('spec.pdf'), findsOneWidget);
        expect(find.byKey(const Key('group-media-toggle')), findsOneWidget);
        expect(find.byKey(const Key('compress-media-toggle')), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'Мозаика 3 фото (1 крупное сверху + 2 снизу), опции Группировать / '
      'Отправить как файлы и добор через tryAppendToActive в то же окно',
      (tester) async {
        _setScreen(tester, const Size(420, 844));
        expect(buildMosaicRows([0]), [
          [0],
        ]);
        expect(buildMosaicRows([0, 1]), [
          [0, 1],
        ]);
        expect(buildMosaicRows([0, 1, 2]), [
          [0],
          [1, 2],
        ]);
        expect(buildMosaicRows([0, 1, 2, 3]), [
          [0, 1],
          [2, 3],
        ]);
        expect(buildMosaicRows([0, 1, 2, 3, 4]), [
          [0, 1],
          [2, 3, 4],
        ]);

        final room = Room(id: '!mosaic:example.invalid', client: client);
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
        await _pumpDeferred(tester);

        showDialog<void>(
          context: outer!,
          builder: (_) => SendFileDialog(
            room: room,
            files: [_img('top.png'), _img('left.png'), _img('right.png')],
            outerContext: outer!,
            threadLastEventId: null,
            threadRootEventId: null,
            initialCaption: 'Подпись альбома',
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));

        final r0 = tester.getRect(find.byKey(const ValueKey('attachment-tile-0')));
        final r1 = tester.getRect(find.byKey(const ValueKey('attachment-tile-1')));
        final r2 = tester.getRect(find.byKey(const ValueKey('attachment-tile-2')));
        // Первое фото на всю ширину сверху, 2-е и 3-е рядом снизу.
        expect(r0.width, greaterThan(r1.width * 1.8));
        expect(r1.top, greaterThan(r0.bottom - 1));
        expect(r2.top, moreOrLessEquals(r1.top, epsilon: 1.0));
        expect(r2.left, greaterThan(r1.right));

        final stateBefore = tester.state<SendFileDialogState>(
          find.byType(SendFileDialog),
        );
        expect(stateBefore.groupMedia, isTrue);
        expect(stateBefore.compress, isTrue);

        // Переключаем обе опции.
        await tester.tap(find.byKey(const Key('group-media-toggle')));
        await tester.pump();
        await tester.tap(find.byKey(const Key('compress-media-toggle')));
        await tester.pump();
        expect(stateBefore.groupMedia, isFalse);
        expect(stateBefore.compress, isFalse);

        // Докидываем 4-е фото через активный реестр (как при drag-and-drop) —
        // второе окно не создаётся, подпись и опции сохранены.
        final appended = await SendFileDialog.tryAppendToActive(room.id, [
          _img('dropped.png'),
        ]);
        await tester.pump();
        expect(appended, isTrue);
        expect(find.byType(SendFileDialog), findsOneWidget);
        final stateAfter = tester.state<SendFileDialogState>(
          find.byType(SendFileDialog),
        );
        expect(identical(stateBefore, stateAfter), isTrue);
        expect(stateAfter.files.length, 4);
        expect(
          tester.widget<EditableText>(find.byType(EditableText)).controller.text,
          'Подпись альбома',
        );
        expect(tester.takeException(), isNull);
      },
    );
  });
}

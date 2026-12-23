// ledger:RL-group-content-protection
// Живой рендер запрета сохранения контента в ГРУППЕ (не канале): прод-меню
// сообщения, карточка файла и просмотрщик картинки под участником разных PL.
//
// ignore_for_file: depend_on_referenced_packages

import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';
import 'package:matrix/src/models/timeline_chunk.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/config/setting_keys.dart';
import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat/chat.dart';
import 'package:liza/pages/chat/events/message_context_menu.dart';
import 'package:liza/pages/chat/events/message_download_content.dart';
import 'package:liza/pages/image_viewer/image_viewer.dart';
import 'package:liza/utils/emoji_history_store.dart';
import 'package:liza/widgets/matrix.dart';

import '../../utils/test_client.dart';

class _Matrix extends MatrixState {
  _Matrix(this.testClient);
  final Client testClient;
  @override
  Client get client => testClient;
  @override
  bool get isCurrentUserDeveloper => false;
}

class _Controller extends ChatController {
  _Controller(this.testRoom) {
    inputFocus = FocusNode();
    sendingClient = testRoom.client;
  }
  final Room testRoom;
  late BuildContext testContext;
  @override
  Room get room => testRoom;
  @override
  BuildContext get context => testContext;
  @override
  List<Client?> get currentRoomBundle => [testRoom.client];
  @override
  EmojiHistoryStore emojiHistoryFor(EmojiUsage usage) =>
      EmojiHistoryStore(_prefs, testRoom.client.userID!, usage);
}

const _bob = '@bob:example.invalid';
late SharedPreferences _prefs;

void main() {
  late Client client;

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await AppSettings.init(loadWebConfigFile: false);
    _prefs = await SharedPreferences.getInstance();
  });

  Future<Room> group(
    WidgetTester tester, {
    required int powerLevel,
    required bool noForwards,
  }) async {
    await tester.runAsync(() async {
      client = await prepareTestClient(loggedIn: true);
    });
    client.backgroundSync = false;
    addTearDown(
      () => tester.runAsync(() => client.dispose(closeDatabase: true)),
    );
    final room = Room(id: '!group:example.invalid', client: client);
    void state(String type, Map<String, Object?> content) => room.setState(
      StrippedStateEvent(
        senderId: _bob,
        type: type,
        stateKey: '',
        content: content,
      ),
    );
    state(EventTypes.RoomName, {'name': 'Рабочая группа'});
    state(EventTypes.RoomPowerLevels, {
      'users': {client.userID!: powerLevel, _bob: 100},
      'state_default': 50,
    });
    state('com.liza.channel.no_forwards', {'enabled': noForwards});
    return room;
  }

  Event event(Room room, Map<String, Object?> content) => Event(
    type: EventTypes.Message,
    eventId: '\$e:example.invalid',
    senderId: _bob,
    originServerTs: DateTime(2026, 12, 1, 10),
    room: room,
    status: EventStatus.synced,
    content: content,
  );

  Map<String, Object?> text() => {
    'msgtype': 'm.text',
    'body': 'Секретный план',
  };
  Map<String, Object?> image() => {
    'msgtype': 'm.image',
    'body': 'photo.png',
    'filename': 'photo.png',
    'url': 'mxc://example.invalid/photo',
    'info': {'mimetype': 'image/png', 'size': 10, 'w': 40, 'h': 30},
  };
  Map<String, Object?> file() => {
    'msgtype': 'm.file',
    'body': 'отчёт.pdf',
    'filename': 'отчёт.pdf',
    'url': 'mxc://example.invalid/file',
    'info': {'mimetype': 'application/pdf', 'size': 2048},
  };

  Future<void> pumpApp(WidgetTester tester, Widget home) async {
    await tester.pumpWidget(
      Provider<MatrixState>.value(
        value: _Matrix(client),
        child: MaterialApp(
          locale: const Locale('ru'),
          localizationsDelegates: L10n.localizationsDelegates,
          supportedLocales: L10n.supportedLocales,
          home: Scaffold(body: home),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump(const Duration(milliseconds: 500));
  }

  Future<void> openMenu(WidgetTester tester, Event e) async {
    final controller = _Controller(e.room);
    addTearDown(controller.inputFocus.dispose);
    addTearDown(controller.scrollController.dispose);
    addTearDown(controller.sendController.dispose);
    late ui.Image snapshot;
    await tester.runAsync(() async {
      final recorder = ui.PictureRecorder();
      Canvas(recorder).drawColor(Colors.blue, BlendMode.src);
      snapshot = await recorder.endRecording().toImage(200, 60);
    });
    await pumpApp(
      tester,
      Builder(
        builder: (context) {
          controller.testContext = context;
          return const SizedBox.expand();
        },
      ),
    );
    showMessageContextMenu(
      controller: controller,
      event: e,
      timeline: Timeline(
        room: e.room,
        chunk: TimelineChunk(events: [e]),
      ),
      snapshot: snapshot,
      bubbleRect: const Rect.fromLTWH(20, 200, 200, 60),
      ownMessage: false,
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text('Выбрать'), findsOneWidget, reason: 'меню не открылось');
  }

  // (PL, флаг, закрыт ли вынос)
  const cases = [
    (0, true, true),
    (49, true, true),
    (50, true, false),
    (100, true, false),
    (0, false, false),
  ];

  for (final (pl, flag, closed) in cases) {
    final name = 'группа, PL $pl, запрет ${flag ? 'включён' : 'выключен'}';
    final expected = closed ? findsNothing : findsOneWidget;

    testWidgets('AC:RL-group-content-protection/5 — меню текста: $name', (
      tester,
    ) async {
      final room = await group(tester, powerLevel: pl, noForwards: flag);
      await openMenu(tester, event(room, text()));
      expect(find.text('Скопировать текст'), expected);
      expect(find.text('Переслать'), expected);
      // Живой выделяемый слой поверх снимка — тот же вынос текста.
      expect(find.byType(SelectionArea), expected);
    });

    testWidgets('AC:RL-group-content-protection/5 — меню картинки: $name', (
      tester,
    ) async {
      final room = await group(tester, powerLevel: pl, noForwards: flag);
      await openMenu(tester, event(room, image()));
      expect(find.text('Скопировать изображение'), expected);
      expect(find.text('Сохранить файл'), expected);
      expect(find.text('Переслать'), expected);
    });

    testWidgets('AC:RL-group-content-protection/5 — карточка файла: $name', (
      tester,
    ) async {
      final room = await group(tester, powerLevel: pl, noForwards: flag);
      await pumpApp(
        tester,
        MessageDownloadContent(
          event(room, file()),
          textColor: Colors.black,
          linkColor: Colors.blue,
        ),
      );
      expect(find.text('отчёт.pdf'), findsOneWidget);
      expect(find.byIcon(Icons.file_download_outlined), expected);
      // Тап по самой карточке открывает файл наружу — тоже закрыт.
      final card = tester.widget<InkWell>(
        find
            .ancestor(
              of: find.text('отчёт.pdf'),
              matching: find.byType(InkWell),
            )
            .first,
      );
      expect(card.onTap == null, closed);
    });

    testWidgets('AC:RL-group-content-protection/5 — просмотрщик: $name', (
      tester,
    ) async {
      final room = await group(tester, powerLevel: pl, noForwards: flag);
      final e = event(room, image());
      await pumpApp(
        tester,
        Builder(builder: (context) => ImageViewer(e, outerContext: context)),
      );
      expect(find.byIcon(Icons.close), findsOneWidget);
      expect(find.byTooltip('Поделиться'), expected);
      expect(find.byIcon(Icons.download_outlined), expected);
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(minutes: 2));
    });
  }
}

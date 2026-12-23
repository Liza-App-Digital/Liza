// ledger:RL-composer-emoji-picker-toggle
// Живой `ChatInputRow`: кнопка-смайлик есть на ПК, нет на телефоне, тап
// переключает панель и значок, набор текста её не прячет.
//
// ignore_for_file: depend_on_referenced_packages

import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:matrix/matrix.dart';
import 'package:matrix/src/models/timeline_chunk.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/config/setting_keys.dart';
import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat/chat.dart';
import 'package:liza/pages/chat/chat_input_row.dart';
import 'package:liza/utils/bot_interactive_api.dart';
import 'package:liza/utils/platform_infos.dart';
import 'package:liza/widgets/matrix.dart';

import '../../utils/test_client.dart';

class _Matrix extends MatrixState {
  _Matrix(this.testClient);
  final Client testClient;
  @override
  Client get client => testClient;
  @override
  bool get isMultiAccount => false;
}

class _Controller extends ChatController {
  _Controller(this.testRoom) {
    inputFocus = FocusNode();
    sendingClient = testRoom.client;
  }
  final Room testRoom;
  final rebuild = ValueNotifier(0);
  @override
  Room get room => testRoom;
  @override
  void onInputBarChanged(String text) {}
  // Контроллер не смонтирован как экран: перерисовываем строку сами.
  @override
  void setState(VoidCallback fn) {
    fn();
    rebuild.value++;
  }
}

void main() {
  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await AppSettings.init(loadWebConfigFile: false);
  });
  setUp(() {
    // Строка ввода при разборке гасит wakelock — нативного плагина на host нет.
    TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger
        .setMockMessageHandler(
          'dev.flutter.pigeon.wakelock_plus_platform_interface.'
          'WakelockPlusApi.toggle',
          (_) async =>
              const StandardMessageCodec().encodeMessage(<Object?>[null]),
        );
    BotInteractiveApi.transportFactory = () =>
        MockClient((_) async => http.Response(jsonEncode({'bots': []}), 200));
  });
  tearDown(() {
    PlatformInfos.debugIsMobileOverride = null;
    BotInteractiveApi.transportFactory = http.Client.new;
  });

  Future<_Controller> mount(WidgetTester tester, {required bool mobile}) async {
    PlatformInfos.debugIsMobileOverride = mobile;
    late Client client;
    await tester.runAsync(() async {
      client = await prepareTestClient(loggedIn: true);
    });
    client.backgroundSync = false;
    addTearDown(
      () => tester.runAsync(() => client.dispose(closeDatabase: true)),
    );
    client.rooms.clear();
    final room = Room(id: '!c:example.invalid', client: client);
    client.rooms.add(room);
    final controller = _Controller(room);
    addTearDown(controller.sendController.dispose);
    addTearDown(controller.inputFocus.dispose);
    addTearDown(controller.scrollController.dispose);
    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('ru'),
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        home: Provider<MatrixState>.value(
          value: _Matrix(client),
          child: Scaffold(
            body: Align(
              alignment: Alignment.bottomCenter,
              child: ListenableBuilder(
                listenable: Listenable.merge([
                  controller.rebuild,
                  controller.sendController,
                ]),
                builder: (context, _) => ChatInputRow(controller),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.byIcon(Icons.add_circle_outline), findsOneWidget);
    return controller;
  }

  final smile = find.byIcon(Icons.emoji_emotions_outlined);
  final keyboard = find.byIcon(Icons.keyboard_outlined);
  final button = find.byTooltip('Эмодзи');

  testWidgets('AC:RL-composer-emoji-picker-toggle/1 — на ПК смайлик есть', (
    tester,
  ) async {
    await mount(tester, mobile: false);
    expect(smile, findsOneWidget);
    expect(button, findsOneWidget);
  });

  testWidgets('AC:RL-composer-emoji-picker-toggle/1 — на телефоне кнопки нет, '
      'и при наборе тоже', (tester) async {
    await mount(tester, mobile: true);
    expect(smile, findsNothing);
    expect(keyboard, findsNothing);
    expect(button, findsNothing);
    await tester.enterText(find.byType(TextField), 'привет');
    await tester.pump(const Duration(milliseconds: 500));
    expect(button, findsNothing);
  });

  testWidgets('AC:RL-composer-emoji-picker-toggle/2 — тап открывает панель, '
      'значок становится клавиатурой, повторный тап возвращает', (
    tester,
  ) async {
    final controller = await mount(tester, mobile: false);
    await tester.tap(button);
    await tester.pump(const Duration(milliseconds: 500));
    expect(controller.showEmojiPicker, isTrue);
    expect(keyboard, findsOneWidget);
    expect(smile, findsNothing);

    await tester.tap(button);
    await tester.pump(const Duration(milliseconds: 500));
    expect(controller.showEmojiPicker, isFalse);
    expect(smile, findsOneWidget);
    expect(keyboard, findsNothing);
  });

  testWidgets('AC:RL-composer-emoji-picker-toggle/4 — при наборе смайлик на '
      'месте, стоит перед «+»', (tester) async {
    await mount(tester, mobile: false);
    await tester.enterText(find.byType(TextField), 'привет');
    await tester.pump(const Duration(seconds: 1));
    expect(smile, findsOneWidget);
    expect(tester.getSize(button).width, greaterThan(0));
    expect(
      tester.getCenter(smile).dx,
      lessThan(tester.getTopLeft(find.byType(TextField)).dx),
    );
    await tester.enterText(find.byType(TextField), '');
    await tester.pump(const Duration(seconds: 1));
    expect(
      tester.getCenter(smile).dx,
      lessThan(tester.getCenter(find.byIcon(Icons.add_circle_outline)).dx),
    );
  });

  testWidgets('AC:RL-composer-emoji-picker-toggle/4 — в режиме выделения '
      'смайлика нет', (tester) async {
    final controller = await mount(tester, mobile: false);
    final event = Event(
      type: EventTypes.Message,
      eventId: '\$e',
      senderId: '@bob:example.invalid',
      originServerTs: DateTime(2026),
      room: controller.room,
      status: EventStatus.synced,
      content: {'msgtype': 'm.text', 'body': 'x'},
    );
    controller.timeline = Timeline(
      room: controller.room,
      chunk: TimelineChunk(events: [event]),
    );
    controller.setState(() => controller.selectedEvents.add(event));
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text('Переслать'), findsOneWidget);
    expect(button, findsNothing);
  });
}

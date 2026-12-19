// ignore_for_file: depend_on_referenced_packages
// ledger:RL-composer-text-padding
// guard.render:real-widget — настоящий ChatInputRow, подменены только зависимости.
import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:matrix/matrix.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/config/setting_keys.dart';
import 'package:liza/utils/platform_infos.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat/chat.dart';
import 'package:liza/pages/chat/chat_input_row.dart';
import 'package:liza/utils/bot_interactive_api.dart';
import 'package:liza/widgets/matrix.dart';
import 'utils/test_client.dart';

class _MatrixHarness extends MatrixState {
  _MatrixHarness(this.testClient);
  final Client testClient;
  @override
  Client get client => testClient;
  @override
  bool get isMultiAccount => false;
}

class _ControllerHarness extends ChatController {
  _ControllerHarness(this.currentRoom) {
    inputFocus = FocusNode();
    sendingClient = currentRoom.client;
  }
  Room currentRoom;
  @override
  Room get room => currentRoom;
  @override
  void onInputBarChanged(String text) {}
}

class _SendRoom extends Room {
  _SendRoom({required super.id, required super.client})
    : super(membership: Membership.join);
  final sends = <Map<String, Object?>>[];
  Completer<String?>? result;
  @override
  Future<String?> sendTextEvent(
    String message, {
    String? txid,
    Event? inReplyTo,
    String? editEventId,
    bool parseMarkdown = true,
    bool parseCommands = true,
    String msgtype = MessageTypes.Text,
    String? threadRootEventId,
    String? threadLastEventId,
    StringBuffer? commandStdout,
    bool addMentions = true,
    bool displayPendingEvent = true,
  }) async {
    sends.add({
      'message': message,
      'parseCommands': parseCommands,
      'reply': inReplyTo,
      'edit': editEventId,
      'thread': threadRootEventId,
    });
    return result == null ? r'$menu' : await result!.future;
  }
}

Future<(_SendRoom, _ControllerHarness)> _setup(
  WidgetTester tester, {
  String host = 'synapse.liza.laba.prodamus.tech',
  String? peer = '@support:bots.liza.ru',
  // false — m.direct знает собеседника, а состава комнаты в памяти нет вовсе.
  bool peerMemberState = true,
}) async {
  late Client client;
  await tester.runAsync(() async {
    client = await prepareTestClient(
      loggedIn: true,
      homeserver: Uri.https(host),
    );
  });
  client.backgroundSync = false;
  addTearDown(() => tester.runAsync(() => client.dispose(closeDatabase: true)));
  client.rooms.clear();
  final room = _SendRoom(id: '!support:$host', client: client);
  client.rooms.add(room);
  if (peer != null && peerMemberState) {
    room.setState(
      StrippedStateEvent(
        senderId: peer,
        type: EventTypes.RoomMember,
        stateKey: peer,
        content: {'membership': 'join', 'displayname': peer},
      ),
    );
  }
  client.accountData['m.direct'] = BasicEvent(
    type: 'm.direct',
    content: {
      if (peer != null) peer: [room.id],
    },
  );
  final controller = _ControllerHarness(room);
  addTearDown(controller.sendController.dispose);
  addTearDown(controller.inputFocus.dispose);
  addTearDown(controller.scrollController.dispose);
  return (room, controller);
}

Future<void> _mount(
  WidgetTester tester,
  _ControllerHarness controller, {
  String locale = 'ru',
  double scale = 1,
  String? fontFamily,
  double width = 390,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      locale: Locale(locale),
      theme: ThemeData(fontFamily: fontFamily),
      localizationsDelegates: L10n.localizationsDelegates,
      supportedLocales: L10n.supportedLocales,
      home: Provider<MatrixState>.value(
        value: _MatrixHarness(controller.room.client),
        child: RepaintBoundary(
          key: const Key("support-composer-image"),
          child: Scaffold(
            body: MediaQuery(
              data: MediaQueryData(textScaler: TextScaler.linear(scale)),
              child: Align(
                alignment: Alignment.bottomCenter,
                child: SizedBox(
                  width: width,
                  child: ValueListenableBuilder<TextEditingValue>(
                    valueListenable: controller.sendController,
                    builder: (context, _, _) => ChatInputRow(controller),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.pump(const Duration(milliseconds: 500));
  await tester.pump(const Duration(milliseconds: 500));
}

const _platforms = {
  'android': true,
  'iOS': true,
  'macOS': false,
  'windows': false,
};
const _lineHeight =
    24.0; // bodyLarge 16 × 1.5 — стиль TextField из input_bar.dart

String _lines(int n) => List.generate(n, (i) => 'строка ${i + 1}').join('\n');

Rect _rowRect(WidgetTester t) => t.getRect(find.byType(ChatInputRow));
Rect _editRect(WidgetTester t) => t.getRect(find.byType(EditableText));
Finder get _plus => find.byIcon(Icons.add_circle_outline);
double _plusWidth(WidgetTester t) => t
    .getSize(
      find.byWidgetPredicate(
        (w) =>
            w is AnimatedContainer &&
            w.child is PopupMenuButton<AddPopupMenuActions>,
      ),
    )
    .width;

void main() {
  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await AppSettings.init();
    await L10n.delegate.load(const Locale('ru'));
  });
  setUp(() {
    BotInteractiveApi.transportFactory = () =>
        MockClient((_) async => http.Response(jsonEncode({'bots': []}), 200));
  });
  tearDown(() {
    BotInteractiveApi.transportFactory = http.Client.new;
    PlatformInfos.debugIsMobileOverride = null;
  });

  for (final entry in _platforms.entries) {
    final mobile = entry.value;
    for (final lines in [1, 3, 8]) {
      {
        for (final width in [320.0, 390.0]) {
          testWidgets('${entry.key} $lines стр w=$width', (tester) async {
            PlatformInfos.debugIsMobileOverride = mobile;
            final (_, controller) = await _setup(tester);
            await _mount(tester, controller, width: width);
            controller.sendController.text = _lines(lines);
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 600));
            final row = _rowRect(tester);
            final edit = _editRect(tester);

            // AC:RL-composer-text-padding/1 — телефон: «+» виден, текст ≥48 от края.
            if (mobile) {
              expect(_plusWidth(tester), 48, reason: 'AC-1 «+» не свёрнут');
              expect(
                edit.left - row.left,
                greaterThanOrEqualTo(48),
                reason: 'AC-1 левый край текста',
              );
            } else {
              // AC:RL-composer-text-padding/4 — ПК: «+» скрыт, эмодзи на месте, левый край 54.
              expect(_plusWidth(tester), 0, reason: 'AC-4 «+» скрыт на ПК');
              expect(
                find.byIcon(Icons.emoji_emotions_outlined),
                findsOneWidget,
              );
              expect(edit.left - row.left, closeTo(54, 1), reason: 'AC-4');
            }

            // AC:RL-composer-text-padding/2 — 3/8 строк симметрично; AC:RL-composer-text-padding/3 — 1 строка 48 и центр.
            expect(
              edit.height,
              closeTo(lines * _lineHeight, 1),
              reason: 'строка текста = 24: от неё считается padding 12',
            );
            final top = edit.top - row.top;
            final bottom = row.bottom - edit.bottom;
            if (lines == 1) {
              expect(row.height, closeTo(48, 1), reason: 'AC-3 высота строки');
              final send = tester.getRect(
                find
                        .byIcon(Icons.send_outlined)
                        .hitTestable()
                        .first
                        .evaluate()
                        .isEmpty
                    ? find.byType(IconButton).last
                    : find.byIcon(Icons.send_outlined).first,
              );
              expect(
                edit.center.dy,
                closeTo(send.center.dy, 2),
                reason: 'AC-3 центры совпадают',
              );
            } else {
              expect(
                top,
                closeTo(bottom, 2),
                reason: 'AC-2 top=$top bottom=$bottom',
              );
              expect(top, greaterThanOrEqualTo(10), reason: 'AC-2 ≥10');
            }

            // AC:RL-composer-text-padding/7 — узкий экран: поле не сжато.
            if (width == 320) {
              expect(edit.width, greaterThanOrEqualTo(180), reason: 'AC-7');
            }
            expect(tester.takeException(), isNull);
          });
        }
      }
    }
  }

  // AC:RL-composer-text-padding/5 — тап по «+» при наборе открывает меню, текст цел.
  testWidgets('телефон: тап по «+» при тексте открывает меню', (tester) async {
    PlatformInfos.debugIsMobileOverride = true;
    final (_, controller) = await _setup(tester);
    await _mount(tester, controller);
    controller.sendController.text = 'набранный текст';
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    await tester.tap(_plus);
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byType(PopupMenuItem<AddPopupMenuActions>), findsWidgets);
    expect(controller.sendController.text, 'набранный текст');
  });
}

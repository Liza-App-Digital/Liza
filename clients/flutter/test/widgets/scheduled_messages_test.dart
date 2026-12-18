// ledger:RL-scheduled-messages
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat/scheduled_messages.dart';
import 'package:liza/pages/chat/scheduled_messages_page.dart';
import 'package:liza/utils/formatting_text_controller.dart';
import 'package:liza/utils/scheduled_message_content.dart';
import 'package:liza/utils/scheduled_messages.dart';
import '../utils/test_client.dart';

class _Queue extends ScheduledMessages {
  List<ScheduledMessage> items;
  final actions = <String>[];
  _Queue(super.room, this.items);

  @override
  Future<List<ScheduledMessage>> list() async => List.of(items);

  @override
  Future<int> count() async => items.length;

  @override
  Future<void> act(ScheduledMessage item, String action) async {
    actions.add(action);
    items = items.where((entry) => entry.id != item.id).toList();
  }
}

Widget _app(Widget child, {String locale = 'en'}) => MaterialApp(
  theme: ThemeData(fontFamily: 'ScheduledTestRoboto'),
  locale: Locale(locale),
  localizationsDelegates: L10n.localizationsDelegates,
  supportedLocales: L10n.supportedLocales,
  home: RepaintBoundary(key: const ValueKey('scheduled-capture'), child: child),
);

Future<void> _capture(WidgetTester tester, String name) async {
  final output = Platform.environment['SCHEDULED_SCREENSHOT_DIR'];
  if (output == null) return;
  Directory(output).createSync(recursive: true);
  final boundary = tester.renderObject<RenderRepaintBoundary>(
    find.byKey(const ValueKey('scheduled-capture')),
  );
  final image = (await tester.runAsync(boundary.toImage))!;
  final bytes = await tester.runAsync(
    () => image.toByteData(format: ui.ImageByteFormat.png),
  );
  File('$output/$name.png').writeAsBytesSync(bytes!.buffer.asUint8List());
  image.dispose();
}

void main() {
  setUpAll(() async {
    await L10n.delegate.load(const Locale('ru'));
    await L10n.delegate.load(const Locale('en'));
    await (FontLoader(
      'MaterialIcons',
    )..addFont(rootBundle.load('fonts/MaterialIcons-Regular.otf'))).load();
    await (FontLoader('ScheduledTestRoboto')..addFont(
          rootBundle.load(
            'packages/alchemist/assets/fonts/Roboto/Roboto-Regular.ttf',
          ),
        ))
        .load();
  });
  final now = DateTime(2026, 12, 15, 12);
  late Client client;
  late Room room;
  setUp(() async {
    client = await prepareTestClient();
    room = Room(id: '!room:example.invalid', client: client);
  });
  tearDown(() async => client.dispose(closeDatabase: true));

  ScheduledMessage item({
    Map<String, dynamic>? content,
    String status = 'queued',
  }) => ScheduledMessage(
    id: 'operation',
    version: 1,
    status: status,
    type: EventTypes.Message,
    content: content ?? {'msgtype': MessageTypes.Text, 'body': 'Draft'},
    sendAt: DateTime.now().add(const Duration(days: 1)).millisecondsSinceEpoch,
  );

  testWidgets('прошлое время нельзя подтвердить в реальном picker', (
    tester,
  ) async {
    await tester.pumpWidget(
      _app(
        ScheduleMessageDialog(
          now: () => now,
          initialSendAt: now
              .subtract(const Duration(minutes: 1))
              .millisecondsSinceEpoch,
        ),
      ),
    );
    await tester.pumpAndSettle();
    // AC:RL-scheduled-messages/1
    expect(
      tester
          .widget<FilledButton>(find.byKey(const ValueKey('confirm-schedule')))
          .onPressed,
      isNull,
    );
    expect(find.text('Choose a time in the future'), findsOneWidget);
    expect(find.text('When the recipient is online'), findsNothing);
  });

  testWidgets('проверка срока повторяется непосредственно при подтверждении', (
    tester,
  ) async {
    var clock = now;
    await tester.pumpWidget(
      _app(
        ScheduleMessageDialog(
          now: () => clock,
          initialSendAt: now
              .add(const Duration(minutes: 1))
              .millisecondsSinceEpoch,
        ),
      ),
    );
    await tester.pumpAndSettle();
    clock = now.add(const Duration(minutes: 2));
    await tester.tap(find.byKey(const ValueKey('confirm-schedule')));
    await tester.pumpAndSettle();
    expect(find.text('Choose a time in the future'), findsOneWidget);
    expect(find.byType(ScheduleMessageDialog), findsOneWidget);
  });

  testWidgets('онлайн-триггер возвращает адресата без времени', (tester) async {
    ScheduleTrigger? result;
    await tester.pumpWidget(
      _app(
        Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () async {
                result = await showDialog<ScheduleTrigger>(
                  context: context,
                  builder: (_) => ScheduleMessageDialog(
                    now: () => now,
                    onlineUserId: '@bob:example.invalid',
                  ),
                );
              },
              child: const Text('Open'),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    await tester.tap(find.byType(SwitchListTile));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('confirm-schedule')));
    await tester.pumpAndSettle();
    // AC:RL-scheduled-messages/2
    expect(result?.onlineUserId, '@bob:example.invalid');
    expect(result?.sendAt, isNull);
  });

  testWidgets('отправка сейчас вызывает очередь, исчезновение анимировано', (
    tester,
  ) async {
    final service = _Queue(room, [item()]);
    await tester.pumpWidget(
      _app(ScheduledMessagesPage(room: room, service: service)),
    );
    await tester.pumpAndSettle();
    expect(find.text('Draft'), findsOneWidget);
    await tester.tap(find.byType(PopupMenuButton<String>));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Send now'));
    await tester.pumpAndSettle();
    // AC:RL-scheduled-messages/3
    expect(service.actions, ['send']);
    expect(find.text('No scheduled messages'), findsOneWidget);
    expect(find.text('Draft'), findsNothing);
    expect(find.byType(AnimatedSwitcher), findsWidgets);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('ошибка сохранения оставляет отредактированный черновик', (
    tester,
  ) async {
    var calls = 0;
    await tester.pumpWidget(
      _app(
        ScheduledMessageEditDialog(
          room: room,
          item: item(),
          save: (content, trigger) async {
            calls++;
            throw StateError('network');
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'Keep this draft');
    await tester.tap(find.text('Save changes'));
    await tester.pumpAndSettle();
    // AC:RL-scheduled-messages/4
    expect(calls, 1);
    expect(find.text('Keep this draft'), findsOneWidget);
    expect(find.byType(ScheduledMessageEditDialog), findsOneWidget);
    expect(find.textContaining('Could not save'), findsOneWidget);
  });

  testWidgets('без ключа редактор не затирает шифрованное содержимое', (
    tester,
  ) async {
    Map<String, dynamic>? saved = {'unexpected': true};
    await tester.pumpWidget(
      _app(
        Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () => showDialog<void>(
                context: context,
                builder: (_) => ScheduledMessageEditDialog(
                  room: room,
                  item: item(content: {}),
                  save: (content, trigger) async => saved = content,
                ),
              ),
              child: const Text('Open'),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    expect(find.byType(TextField), findsNothing);
    await tester.tap(find.text('Save changes'));
    await tester.pumpAndSettle();
    // AC:RL-scheduled-messages/5
    expect(saved, isNull);
  });

  test('снимок ответа сохраняет формат, thread, цитату и файл при правке', () {
    final reply = Event(
      eventId: r'$reply',
      senderId: '@bob:example.invalid',
      room: room,
      type: EventTypes.Message,
      content: {'body': 'Earlier @room', 'msgtype': MessageTypes.Text},
      originServerTs: now,
    );
    final content = scheduledReplyContent(
      {
        'msgtype': MessageTypes.Text,
        'body': 'Draft',
        'format': 'org.matrix.custom.html',
        'formatted_body': '<strong>Draft</strong>',
        'url': 'mxc://example.invalid/file',
      },
      inReplyTo: reply,
      threadRootEventId: r'$thread',
    );
    expect(content['body'], contains('@\u200broom'));
    expect(content['formatted_body'], contains('<strong>Draft</strong>'));
    expect(content['m.relates_to'], {
      'event_id': r'$thread',
      'rel_type': RelationshipTypes.thread,
      'is_falling_back': false,
      'm.in_reply_to': {'event_id': r'$reply'},
    });
    final prefill = scheduledMessagePrefill(content);
    expect(prefill.text, 'Draft');
    expect(prefill.spans.single.format, MessageFormat.bold);
    final controller = FormattingTextEditingController(text: prefill.text)
      ..setSpans(prefill.spans, prefill.text.length);
    controller.text = 'Draft changed';
    final edited = editScheduledMessageContent(content, controller, room);
    // AC:RL-scheduled-messages/6
    expect(edited['url'], content['url']);
    expect(edited['m.relates_to'], content['m.relates_to']);
    expect(scheduledMessageBody(edited), 'Draft changed');
    expect(edited['formatted_body'], contains('<strong>'));
    expect(edited['m.mentions'], {
      'user_ids': ['@bob:example.invalid'],
    });
    expect(scheduledMessageBody(content), 'Draft');
    controller.dispose();
  });

  testWidgets('кнопка композера различает tap, hold и правую кнопку мыши', (
    tester,
  ) async {
    var immediate = 0;
    var scheduled = 0;
    await tester.pumpWidget(
      _app(
        Scaffold(
          body: ScheduledSendButton(
            onSend: () => immediate++,
            onSchedule: () => scheduled++,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final button = find.byType(IconButton);
    await tester.tap(button);
    await tester.pumpAndSettle();
    expect(immediate, 1);
    expect(scheduled, 0);
    await tester.longPress(button);
    await tester.pumpAndSettle();
    expect(scheduled, 0, reason: 'сначала меню, а не сразу выбор срока');
    await tester.tap(find.byKey(const ValueKey('schedule-menu-item')));
    await tester.pumpAndSettle();
    expect(immediate, 1);
    expect(scheduled, 1);
    final mouse = await tester.startGesture(
      tester.getCenter(button),
      kind: PointerDeviceKind.mouse,
      buttons: kSecondaryMouseButton,
    );
    await mouse.up();
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('schedule-menu-item')));
    await tester.pumpAndSettle();
    // AC:RL-scheduled-messages/7
    expect(immediate, 1);
    expect(scheduled, 2);
  });

  testWidgets('значок очереди виден только пока есть отложенные сообщения', (
    tester,
  ) async {
    final service = _Queue(room, []);
    await tester.pumpWidget(
      _app(
        Scaffold(
          body: ScheduledQueueButton(room: room, service: service),
        ),
      ),
    );
    await tester.pump();
    final button = find.byKey(const ValueKey('scheduled-queue-button'));
    expect(button, findsNothing);

    service.items = [item()];
    ScheduledMessages.changes.value++;
    await tester.pump(const Duration(milliseconds: 50));
    await tester.pump(const Duration(milliseconds: 50));
    expect(button, findsOneWidget);

    await tester.tap(button);
    await tester.pumpAndSettle();
    expect(find.byType(ScheduledMessagesPage), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'нижняя панель на 320px показывает колёса и местное время на CTA',
    (tester) async {
      tester.view.physicalSize = const Size(320, 640);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(
        _app(
          Scaffold(
            body: Align(
              alignment: Alignment.bottomCenter,
              child: ScheduleMessageDialog(now: () => now, bottomSheet: true),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(CupertinoDatePicker), findsOneWidget);
      final label = tester.widget<Text>(
        find.descendant(
          of: find.byKey(const ValueKey('confirm-schedule')),
          matching: find.byType(Text),
        ),
      );
      // AC:RL-scheduled-messages/8
      expect(label.data, isNot(contains('Dec 15')));
      expect(label.data, isNot(contains('1:00 PM')));
      expect(tester.takeException(), isNull);
    },
  );
  for (final locale in ['ru', 'en']) {
    testWidgets('очередь и picker: визуальный кадр $locale на 320px', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(320, 640);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        _app(
          Scaffold(
            body: Align(
              alignment: Alignment.bottomCenter,
              child: ScheduleMessageDialog(now: () => now, bottomSheet: true),
            ),
          ),
          locale: locale,
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(CupertinoDatePicker), findsOneWidget);
      expect(tester.takeException(), isNull);
      await _capture(tester, 'picker-$locale-320');
      final blocked = ScheduledMessage(
        id: 'blocked',
        version: 1,
        status: 'failed',
        error: 'blocked_needs_reencrypt',
        type: EventTypes.Message,
        content: {
          'msgtype': MessageTypes.Text,
          'body': locale == 'ru'
              ? 'Сообщение коллеге'
              : 'Message to a colleague',
        },
        sendAt: now.add(const Duration(hours: 1)).millisecondsSinceEpoch,
      );
      final queue = _Queue(room, [blocked]);
      await tester.pumpWidget(
        _app(
          ScheduledMessagesPage(room: room, service: queue),
          locale: locale,
        ),
      );
      await tester.pumpAndSettle();
      expect(
        find.text(
          locale == 'ru'
              ? 'Шифрование изменилось. Откройте правку и сохраните с доверенного устройства.'
              : 'Encryption changed. Edit and save from a trusted device.',
        ),
        findsOneWidget,
      );
      await _capture(tester, 'queue-$locale-320');
      await tester.tap(find.byType(PopupMenuButton<String>));
      await tester.pumpAndSettle();
      expect(
        find.text(locale == 'ru' ? 'Отправить сейчас' : 'Send now'),
        findsNothing,
      );
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets(
    'выбор срока, открытие очереди и доставка имеют промежуточные кадры',
    (tester) async {
      final service = _Queue(room, [item()]);
      await tester.pumpWidget(
        _app(
          Builder(
            builder: (context) {
              return Scaffold(
                body: TextButton(
                  onPressed: () async {
                    final result = await showScheduleMessagePicker(
                      context,
                      room,
                    );
                    if (result != null && context.mounted) {
                      await openScheduledMessagesForRoom(
                        context,
                        room,
                        service: service,
                      );
                    }
                  },
                  child: const Text('Open picker'),
                ),
              );
            },
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Open picker'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 70));
      double routeProgress(Type type) =>
          ModalRoute.of(tester.element(find.byType(type)))!.animation!.value;
      expect(routeProgress(ScheduleMessageDialog), inExclusiveRange(0, 1));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('confirm-schedule')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 70));
      expect(routeProgress(ScheduledMessagesPage), inExclusiveRange(0, 1));
      await tester.pumpAndSettle();
      service.items.clear();
      await tester.tap(find.byIcon(Icons.refresh));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 90));
      final outgoing = find.ancestor(
        of: find.text('Draft'),
        matching: find.byType(FadeTransition),
      );
      expect(
        tester
            .widgetList<FadeTransition>(outgoing)
            .any((fade) => fade.opacity.value > 0 && fade.opacity.value < 1),
        isTrue,
      );
      await tester.pumpAndSettle();
      expect(find.text('Draft'), findsNothing);
      expect(find.text('No scheduled messages'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    },
    variant: TargetPlatformVariant({
      TargetPlatform.android,
      TargetPlatform.iOS,
      TargetPlatform.macOS,
      TargetPlatform.windows,
    }),
  );

  testWidgets('переход в очередь использует только активный экран', (
    tester,
  ) async {
    late BuildContext chatContext;
    await tester.pumpWidget(
      _app(
        Builder(
          builder: (context) {
            chatContext = context;
            return Scaffold(
              body: TextButton(
                onPressed: () => openScheduledMessagesForRoom(
                  context,
                  room,
                  service: _Queue(room, []),
                ),
                child: const Text('Queue'),
              ),
            );
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Queue'));
    await tester.pumpAndSettle();
    expect(find.byType(ScheduledMessagesPage), findsOneWidget);
    await openScheduledMessagesForRoom(
      chatContext,
      room,
      service: _Queue(room, []),
    );
    await tester.pumpAndSettle();
    expect(
      find.byType(ScheduledMessagesPage, skipOffstage: false),
      findsOneWidget,
    );
    await tester.pumpWidget(const SizedBox.shrink());
  });
}

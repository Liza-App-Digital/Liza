// ledger:RL-chat-audit-december
// ignore_for_file: depend_on_referenced_packages

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';
import 'package:matrix/src/models/timeline_chunk.dart';
import 'package:provider/provider.dart';

import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/config/setting_keys.dart';
import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat/events/message.dart';
import 'package:liza/pages/chat/events/html_message.dart';
import 'package:liza/pages/chat/events/linkified_span.dart';
import 'package:liza/utils/chat_topology.dart';
import 'package:liza/widgets/matrix.dart' as liza_matrix;

import '../../utils/test_client.dart';

class _TestMatrixState extends liza_matrix.MatrixState {
  _TestMatrixState(this._client);
  final Client _client;
  @override
  Client get client => _client;
}

Widget _wrap(Widget child, Client client) => MaterialApp(
  locale: const Locale('ru'),
  localizationsDelegates: L10n.localizationsDelegates,
  supportedLocales: L10n.supportedLocales,
  home: Provider<liza_matrix.MatrixState>.value(
    value: _TestMatrixState(client),
    child: Scaffold(body: child),
  ),
);

void main() {
  late Client client;
  late Room room;
  late List<Event> opened;
  String? copied;
  var swipes = 0;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await AppSettings.init(loadWebConfigFile: false);
    client = await prepareTestClient(loggedIn: true);
    room = Room(id: '!room:example.invalid', client: client);
    copied = null;
    swipes = 0;
    opened = [];
  });

  tearDown(() async {
    await client.dispose(closeDatabase: true);
  });

  Future<void> pumpMessage(
    WidgetTester tester,
    String body, {
    bool own = false,
    bool multiple = false,
    bool protected = false,
    String? formatted,
  }) async {
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          copied = (call.arguments as Map)['text'] as String?;
        }
        return null;
      },
    );
    if (protected) {
      room.setState(
        Event(
          type: channelNoForwardsState,
          eventId: r'$protected',
          stateKey: '',
          senderId: '@owner:example.invalid',
          originServerTs: DateTime(2026),
          room: room,
          content: {'enabled': true},
        ),
      );
    }
    final event = Event(
      type: EventTypes.Message,
      eventId: r'$text',
      senderId: own ? client.userID! : '@user:example.invalid',
      originServerTs: DateTime(2026),
      room: room,
      content: {
        'msgtype': 'm.text',
        'body': body,
        if (formatted != null) ...{
          'format': 'org.matrix.custom.html',
          'formatted_body': formatted,
        },
      },
    );
    final timeline = Timeline(
      room: room,
      chunk: TimelineChunk(events: [event]),
    );
    final scroll = ScrollController();
    addTearDown(scroll.dispose);
    await tester.pumpWidget(
      _wrap(
        ListView(
          controller: scroll,
          padding: const EdgeInsets.only(top: 80),
          children: [
            Message(
              event,
              timeline: timeline,
              scrollController: scroll,
              colors: const [Colors.grey, Colors.blue],
              onContextMenu: opened.add,
              longPressSelect: multiple,
              onSelect: (_) {},
              onInfoTab: (_) {},
              scrollToEventId: (_) {},
              onSwipe: () => swipes++,
              onMention: () {},
              onEdit: () {},
              enterThread: null,
            ),
          ],
        ),
        client,
      ),
    );
    await tester.pumpAndSettle();
  }

  Offset letter(WidgetTester tester, int index) {
    final text = tester.renderObject<RenderParagraph>(
      find
          .descendant(
            of: find.byType(HtmlMessage),
            matching: find.byType(RichText),
          )
          .first,
    );
    final box = text
        .getBoxesForSelection(
          TextSelection(baseOffset: index, extentOffset: index + 1),
        )
        .first;
    return text.localToGlobal(box.toRect().center);
  }

  Future<void> select(WidgetTester tester, int index, {int? end}) async {
    final at = letter(tester, index);
    await tester.tapAt(at);
    await tester.pump(const Duration(milliseconds: 80));
    final gesture = await tester.startGesture(at);
    if (end != null) {
      await tester.pump(const Duration(milliseconds: 120));
      await gesture.moveTo(letter(tester, end));
      await tester.pump();
      await gesture.moveTo(letter(tester, end));
    }
    await gesture.up();
    await tester.pumpAndSettle();
  }

  // ledger:RL-chat-markdown-links
  const url = 'https://blog.example.org/code-mode-mcp/';
  final platforms = TargetPlatformVariant(<TargetPlatform>{
    TargetPlatform.iOS,
    TargetPlatform.android,
    TargetPlatform.macOS,
    TargetPlatform.windows,
  });
  for (final link in [
    '[пример ссылки]($url)',
    r'[пример ссылки]\(https\://blog.example.org/code-mode-mcp/)',
  ]) {
    testWidgets('LABA-3444, нажатие по подписи $link', (tester) async {
      await pumpMessage(tester, 'Вот $link, в тексте.');
      // AC:RL-chat-markdown-links/1
      expect(
        find.text('Вот пример ссылки, в тексте.', findRichText: true),
        findsOneWidget,
      );

      await tester.tapAt(letter(tester, 5));
      await tester.pump(kDoubleTapTimeout);
      await tester.pumpAndSettle();
      // AC:RL-chat-markdown-links/2
      expect(find.text('Открыть ссылку в браузере'), findsOneWidget);
      expect(find.text(url, findRichText: true), findsOneWidget);
    }, variant: platforms);
  }

  testWidgets('LABA-3444, копируется адрес именно второй ссылки', (
    tester,
  ) async {
    const target = 'https://example.org/a_(b)?n=1&x=2#part';
    await pumpMessage(tester, '[раз]($url), [два]($target)!', own: true);
    expect(find.text('раз, два!', findRichText: true), findsOneWidget);
    final click = await tester.startGesture(
      letter(tester, 6),
      kind: PointerDeviceKind.mouse,
      buttons: kSecondaryMouseButton,
    );
    await click.up();
    await tester.pumpAndSettle();
    await tester.tap(find.text('Копировать ссылку'));
    await tester.pumpAndSettle();
    expect(copied, target);
    expect(opened, isEmpty);
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  // AC:RL-chat-markdown-links/3
  testWidgets('LABA-3444, ссылки из редактора и текста видны одинаково', (
    tester,
  ) async {
    await pumpMessage(
      tester,
      'Вот [пример ссылки]($url) и [ссылка]($url).',
      formatted: 'Вот <a href="$url">пример ссылки</a> и [ссылка]($url).',
      own: true,
    );
    final message = find.byType(HtmlMessage);
    final linkStyle = tester.widget<HtmlMessage>(message).linkStyle;
    final labels = <String, TextStyle>{};

    // У готовой ссылки на десктопе стиль наследуется от родителя.
    void collect(InlineSpan span, TextStyle parent) {
      if (span is! TextSpan) return;
      final style = parent.merge(span.style);
      if (span.text != null) labels[span.text!] = style;
      for (final child in span.children ?? const <InlineSpan>[]) {
        collect(child, style);
      }
    }

    for (final text in tester.widgetList<RichText>(
      find.descendant(of: message, matching: find.byType(RichText)),
    )) {
      collect(text.text, const TextStyle());
    }
    for (final label in ['пример ссылки', 'ссылка']) {
      expect(
        labels[label]?.decoration,
        TextDecoration.underline,
        reason: label,
      );
      expect(labels[label]?.color, linkStyle.color, reason: label);
    }
  }, variant: platforms);

  testWidgets('LABA-3444, разметка внутри готовой ссылки не меняет адрес', (
    tester,
  ) async {
    const literal = '[пример](https://example.org)';
    await pumpMessage(
      tester,
      literal,
      formatted: '<a href="$url"><strong>$literal</strong></a>',
    );
    expect(find.text(literal, findRichText: true), findsOneWidget);
    final link = find.descendant(
      of: find.byType(HtmlMessage),
      matching: find.byType(InkWell),
    );
    await tester.tap(link);
    await tester.pumpAndSettle();
    expect(find.text(url, findRichText: true), findsOneWidget);
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('LABA-3444, простой адрес и символы рядом с подписью', (
    tester,
  ) async {
    const text = '**текст** _код_ https://example.org и ';
    await pumpMessage(tester, '$text[ссылка]($url).');
    expect(find.text('$textссылка.', findRichText: true), findsOneWidget);
    await tester.longPressAt(letter(tester, text.length + 2));
    await tester.pumpAndSettle();
    expect(find.text(url), findsOneWidget);
    expect(opened, isEmpty);
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  // AC:RL-chat-audit-december/12
  testWidgets(
    'В длинной ленте меню адресовано нужному сообщению, позиция сохраняется',
    (tester) async {
      final entries = List.generate(
        60,
        (i) => Event(
          type: EventTypes.Message,
          eventId: 'message-$i',
          senderId: '@user:example.invalid',
          originServerTs: DateTime(2026, 1, 1, 0, i),
          room: room,
          content: {'msgtype': 'm.text', 'body': 'Строка $i'},
        ),
      );
      final timeline = Timeline(
        room: room,
        chunk: TimelineChunk(events: entries),
      );
      final scroll = ScrollController();
      addTearDown(scroll.dispose);
      await tester.pumpWidget(
        _wrap(
          ListView.builder(
            controller: scroll,
            itemCount: entries.length,
            itemExtent: 130,
            itemBuilder: (context, index) => Message(
              entries[index],
              timeline: timeline,
              scrollController: scroll,
              colors: const [Colors.grey, Colors.blue],
              onContextMenu: (event) {
                opened.add(event);
                showMenu<int>(
                  context: context,
                  position: const RelativeRect.fromLTRB(5, 5, 0, 0),
                  items: [
                    const PopupMenuItem(value: 1, child: Text('Действие')),
                  ],
                ).then((value) => expect(value, isNull));
              },
              onSelect: (_) {},
              onInfoTab: (_) {},
              scrollToEventId: (_) {},
              onSwipe: () {},
              onMention: () {},
              onEdit: () {},
              enterThread: null,
            ),
          ),
          client,
        ),
      );
      await tester.pumpAndSettle();
      for (final i in [0, entries.length - 1]) {
        scroll.jumpTo(i == 0 ? 0 : scroll.position.maxScrollExtent);
        await tester.pumpAndSettle();
        final offset = scroll.offset;
        final target = find.byWidgetPredicate(
          (w) => w is HtmlMessage && w.eventId == entries[i].eventId,
        );
        final pos = tester.getCenter(target);
        await tester.longPressAt(pos);
        await tester.pumpAndSettle();
        expect(find.text('Действие'), findsOneWidget);
        await tester.tapAt(const Offset(700, 500));
        await tester.pumpAndSettle();
        final click = await tester.startGesture(
          pos,
          kind: PointerDeviceKind.mouse,
          buttons: kSecondaryMouseButton,
        );
        await click.up();
        await tester.pumpAndSettle();
        expect(find.text('Действие'), findsOneWidget);
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();
        expect(opened.map((e) => e.eventId), [
          entries[i].eventId,
          entries[i].eventId,
        ]);
        expect(find.text('Действие'), findsNothing);
        expect(scroll.offset, offset);
        opened.clear();
      }
    },
    variant: TargetPlatformVariant.only(TargetPlatform.windows),
  );

  for (final platform in [TargetPlatform.iOS, TargetPlatform.android]) {
    final variant = TargetPlatformVariant.only(platform);
    // AC:RL-chat-audit-december/39
    for (final own in [false, true]) {
      testWidgets('$platform, своё = $own, копируется только номер из текста', (
        tester,
      ) async {
        const body = 'Телефон 1234567 для связи';
        await pumpMessage(
          tester,
          own ? '$body\n${'длинный текст ' * 14}' : body,
          own: own,
        );
        await select(tester, 10);
        expect(opened, isEmpty);
        expect(find.byType(AdaptiveTextSelectionToolbar), findsOneWidget);
        await tester.tap(find.text('Копировать'));
        await tester.pumpAndSettle();
        expect(copied, '1234567');
      }, variant: variant);
    }

    testWidgets('$platform, одиночный свайп по тексту сохраняет ответ', (
      tester,
    ) async {
      await tester.binding.setSurfaceSize(const Size(390, 750));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await pumpMessage(tester, 'Длинное сообщение для ответа, свайп влево');
      await tester.dragFrom(letter(tester, 18), const Offset(-240, 0));
      await tester.pumpAndSettle();
      expect(swipes, 1);
      expect(opened, isEmpty);
    }, variant: variant);

    testWidgets('$platform, свайп в защищённом чате', (tester) async {
      await tester.binding.setSurfaceSize(const Size(390, 750));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await pumpMessage(
        tester,
        'Длинное сообщение для ответа, свайп влево',
        protected: true,
      );
      await tester.dragFrom(letter(tester, 18), const Offset(-240, 0));
      await tester.pumpAndSettle();
      expect(swipes, 1);
    }, variant: variant);

    testWidgets('$platform, растяжение выделения на два слова', (tester) async {
      await pumpMessage(tester, 'До два слова после');
      await select(tester, 4, end: 9);
      await tester.tap(find.text('Копировать'));
      await tester.pumpAndSettle();
      expect(copied, 'два слова');
      expect(swipes, 0);
      expect(opened, isEmpty);
    }, variant: variant);

    testWidgets('$platform, телефонная ссылка выделяется как текст', (
      tester,
    ) async {
      await pumpMessage(
        tester,
        'Номер 1234567 для связи',
        formatted: 'Номер <a href="tel:1234567">1234567</a> для связи',
      );
      await select(tester, 9);
      await tester.pump(const Duration(milliseconds: 500));
      await tester.tap(find.text('Копировать'));
      await tester.pumpAndSettle();
      expect(copied, '1234567');
      expect(opened, isEmpty);
    }, variant: variant);

    testWidgets('$platform, фрагмент с пробелами и дефисами', (tester) async {
      const body = 'До 8 (900) 123-45-67 после';
      await pumpMessage(tester, body);
      await select(tester, 3, end: 19);
      await tester.tap(find.text('Копировать'));
      await tester.pumpAndSettle();
      expect(copied, '8 (900) 123-45-67');
      expect(opened, isEmpty);
    }, variant: variant);

    testWidgets(
      '$platform, двойной тап не открывает ссылку, одинарный открывает',
      (tester) async {
        final urls = <String>[];
        await tester.pumpWidget(
          _wrap(
            Center(
              child: SelectableMessageText(
                child: Builder(
                  builder: (context) => SelectableMessageText.body(
                    context,
                    HtmlMessage(
                      html: 'До https://example.org после',
                      room: room,
                      fontSize: 15,
                      linkStyle: const TextStyle(color: Colors.blue),
                      onOpen: (item) => urls.add(item.url),
                    ),
                  ),
                ),
              ),
            ),
            client,
          ),
        );
        await tester.pumpAndSettle();
        await tester.tapAt(letter(tester, 13));
        await tester.pump(const Duration(milliseconds: 500));
        expect(urls, [
          'https://example.org',
        ], reason: 'Обычное одиночное нажатие');
        urls.clear();
        await select(tester, 13);
        await tester.pump(const Duration(milliseconds: 500));
        expect(urls, isEmpty);
        expect(find.byType(AdaptiveTextSelectionToolbar), findsOneWidget);
        await tester.tapAt(letter(tester, 0));
        await tester.pumpAndSettle();
        await tester.pump(const Duration(milliseconds: 500));
        await tester.tapAt(letter(tester, 13));
        await tester.pump(const Duration(milliseconds: 500));
        expect(urls, ['https://example.org'], reason: 'После снятия выделения');
      },
      variant: variant,
    );

    testWidgets('$platform, удержание вызывает меню сообщения один раз', (
      tester,
    ) async {
      await pumpMessage(tester, 'Меню сообщения');
      await tester.longPressAt(letter(tester, 2));
      await tester.pumpAndSettle();
      expect(opened.single.eventId, r'$text');
      expect(find.byType(AdaptiveTextSelectionToolbar), findsNothing);
    }, variant: variant);

    for (final protected in [false, true]) {
      testWidgets(
        '$platform, без выделения при защите = $protected или множественном выборе',
        (tester) async {
          await pumpMessage(
            tester,
            'Текст сообщения',
            protected: protected,
            multiple: !protected,
          );
          expect(find.byType(SelectionArea), findsNothing);
          await select(tester, 2);
          expect(find.byType(AdaptiveTextSelectionToolbar), findsNothing);
          expect(copied, isNull);
        },
        variant: variant,
      );
    }
  }
}

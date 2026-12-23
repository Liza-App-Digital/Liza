// ledger:RL-media-caption-reply-fallback
// Живой пузырь `Message`: у медиа, отправленного ответом, под ним нет имени
// файла и строки-цитаты, а настоящая подпись остаётся.
//
// ignore_for_file: depend_on_referenced_packages

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';
import 'package:matrix/src/models/timeline_chunk.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/config/setting_keys.dart';
import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat/events/message.dart';
import 'package:liza/widgets/matrix.dart' as liza_matrix;

import '../../utils/test_client.dart';

class _TestMatrixState extends liza_matrix.MatrixState {
  _TestMatrixState(this._client);
  final Client _client;
  @override
  Client get client => _client;
}

const _bob = '@bob:example.invalid';
const _origin = 'Где отчёт?';
const _quote = 'ЦИТАТА-ФОЛБЭК';
const _caption = 'Подпись к вложению';

const _kinds = <String, (String, String, Map<String, Object?>)>{
  'голосовое': (
    'm.audio',
    'recording1785329047882163.ogg',
    {
      'org.matrix.msc3245.voice': <String, Object?>{},
      'info': {'mimetype': 'audio/ogg', 'duration': 4000},
    },
  ),
  'фото': (
    'm.image',
    'photo-17.png',
    {
      'info': {'mimetype': 'image/png', 'size': 4, 'w': 200, 'h': 150},
    },
  ),
  'файл': (
    'm.file',
    'report-17.pdf',
    {
      'info': {'mimetype': 'application/pdf', 'size': 4},
    },
  ),
};

void main() {
  late Client client;
  late Room room;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await AppSettings.init(loadWebConfigFile: false);
    client = await prepareTestClient(loggedIn: true);
    client.backgroundSync = false;
    room = Room(id: '!c:example.invalid', client: client);
    TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger
        .setMockMessageHandler(
          'dev.flutter.pigeon.wakelock_plus_platform_interface.'
          'WakelockPlusApi.toggle',
          (_) async =>
              const StandardMessageCodec().encodeMessage(<Object?>[null]),
        );
  });

  tearDown(() async {
    await Future<void>.delayed(const Duration(milliseconds: 100));
    await client.dispose(closeDatabase: true);
  });

  Event event(String id, Map<String, Object?> content) => Event(
    type: EventTypes.Message,
    eventId: id,
    senderId: _bob,
    originServerTs: DateTime(2026, 8, 4, 10),
    room: room,
    status: EventStatus.synced,
    content: content,
  );

  /// Медиа в той форме, в какой его шлёт SDK (reply — с фолбэком в body и
  /// formatted_body).
  Event media(String kind, {required bool reply, String? caption}) {
    final (msgtype, file, extra) = _kinds[kind]!;
    final body = caption ?? file;
    return event('\$media', {
      'msgtype': msgtype,
      'filename': file,
      'url': 'mxc://example.invalid/m',
      'body': reply ? '> <$_bob> $_quote\n\n$body' : body,
      if (reply) ...{
        'format': 'org.matrix.custom.html',
        'formatted_body':
            '<mx-reply><blockquote>$_quote</blockquote></mx-reply>$body',
        'm.relates_to': {
          'm.in_reply_to': {'event_id': '\$origin'},
        },
      },
      ...extra,
    });
  }

  Future<void> pumpMessage(WidgetTester tester, Event target) async {
    final timeline = Timeline(
      room: room,
      chunk: TimelineChunk(
        events: [
          target,
          event('\$origin', {'msgtype': 'm.text', 'body': _origin}),
        ],
      ),
    );
    final scrollController = ScrollController();
    addTearDown(scrollController.dispose);
    await tester.runAsync(() async {
      await tester.pumpWidget(
        MaterialApp(
          locale: const Locale('ru'),
          localizationsDelegates: L10n.localizationsDelegates,
          supportedLocales: L10n.supportedLocales,
          home: Provider<liza_matrix.MatrixState>.value(
            value: _TestMatrixState(client),
            child: Scaffold(
              body: ListView(
                controller: scrollController,
                children: [
                  Message(
                    target,
                    timeline: timeline,
                    scrollController: scrollController,
                    colors: const [Colors.grey, Colors.blue],
                    onSelect: (_) {},
                    onInfoTab: (_) {},
                    scrollToEventId: (_) {},
                    onSwipe: () {},
                    onMention: () {},
                    onEdit: () {},
                    enterThread: null,
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump(const Duration(milliseconds: 500));
    });
  }

  Finder text(String s) => find.textContaining(s, findRichText: true);

  Future<void> unmount(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(minutes: 2));
  }

  /// Имя файла на экране: у карточки файла — один раз (сама карточка), у
  /// голосового и фото — нигде.
  void expectNoCaption(String kind) {
    expect(
      text(_kinds[kind]!.$2),
      kind == 'файл' ? findsOneWidget : findsNothing,
    );
    expect(text(_quote), findsNothing);
  }

  const acNoCaption = {
    'голосовое': (
      'AC:RL-media-caption-reply-fallback/1',
      'AC:RL-media-caption-reply-fallback/2',
    ),
    'фото': (
      'AC:RL-media-caption-reply-fallback/4',
      'ledger:RL-media-caption-reply-fallback',
    ),
    'файл': (
      'ledger:RL-media-caption-reply-fallback',
      'ledger:RL-media-caption-reply-fallback',
    ),
  };

  for (final kind in _kinds.keys) {
    testWidgets(
      '${acNoCaption[kind]!.$1} — $kind ответом без подписи: ни имени '
      'файла, ни цитаты под ним',
      (tester) async {
        await pumpMessage(tester, media(kind, reply: true));
        // Это действительно ответ: настоящая цитата над вложением есть.
        expect(text(_origin), findsOneWidget);
        expectNoCaption(kind);
        await unmount(tester);
      },
    );

    testWidgets('${acNoCaption[kind]!.$2} — $kind не ответом: подписи нет', (
      tester,
    ) async {
      await pumpMessage(tester, media(kind, reply: false));
      expect(text(_origin), findsNothing);
      expectNoCaption(kind);
      await unmount(tester);
    });
  }

  for (final (reply, ac) in [(true, 3), (false, 5)]) {
    for (final kind in ['фото', 'файл']) {
      testWidgets('AC:RL-media-caption-reply-fallback/$ac — $kind с настоящей '
          'подписью, reply=$reply: подпись видна, цитаты-фолбэка нет', (
        tester,
      ) async {
        await pumpMessage(tester, media(kind, reply: reply, caption: _caption));
        expect(text(_caption), findsOneWidget);
        expect(text(_quote), findsNothing);
        await unmount(tester);
      });
    }
  }
}

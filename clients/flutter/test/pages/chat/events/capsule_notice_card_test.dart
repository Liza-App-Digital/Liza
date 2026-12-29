// ledger:RL-capsule-ready-card
// ignore_for_file: depend_on_referenced_packages

import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:matrix/matrix.dart';
import 'package:matrix/src/models/timeline_chunk.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/config/setting_keys.dart';
import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat/events/capsule_notice_card.dart';
import 'package:liza/pages/chat/events/message.dart';
import 'package:liza/pages/chat/events/message_time.dart';
import 'package:liza/pages/chat/events/mini_app_launch_content.dart';
import 'package:liza/widgets/matrix.dart' as liza_matrix;

import '../../../utils/test_client.dart';

class _TestMatrixState extends liza_matrix.MatrixState {
  _TestMatrixState(this._client);
  final Client _client;
  @override
  Client get client => _client;
}

Widget _wrap(Widget child, {Brightness brightness = Brightness.light}) =>
    MaterialApp(
      locale: const Locale('ru'),
      localizationsDelegates: L10n.localizationsDelegates,
      supportedLocales: L10n.supportedLocales,
      theme: ThemeData(brightness: brightness, useMaterial3: true),
      home: Scaffold(
        body: SingleChildScrollView(child: Center(child: child)),
      ),
    );

Event _launchEvent(
  Room room, {
  String eventId = '\$ev_cap',
  DateTime? originServerTs,
  String appId = 'capsules',
  String appUrl = 'https://platform.capsule.laba.pro/',
  String appName = 'Обсуждение виджетов и памяти',
  String body = '17.12 · 39 мин · 4 уч. — Зафиксировать стандарты',
  String buttonText = 'Открыть капсулу',
  String? startPath = '?capsule=c42',
  String? description,
  Map<String, Object?>? capsulePreview,
}) => Event(
  eventId: eventId,
  type: EventTypes.Message,
  senderId: '@liza:bots.liza.ru',
  originServerTs: originServerTs ?? DateTime(2026, 12, 17, 22, 37),
  room: room,
  content: {
    'msgtype': MiniAppLaunchContent.msgType,
    'body': body,
    'app_id': appId,
    'app_url': appUrl,
    'app_name': appName,
    'button_text': buttonText,
    if (startPath != null) 'app_start_path': startPath,
    if (description != null) 'description': description,
    if (capsulePreview != null) CapsulePreviewData.contentKey: capsulePreview,
  },
);

void main() {
  late Client client;
  late Room room;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await AppSettings.init(loadWebConfigFile: false);
    client = await prepareTestClient(loggedIn: true);
    client.httpClient = MockClient(
      (req) async => http.Response('{"previews":[]}', 200),
    );
    client.backgroundSync = false;
    room = Room(id: '!room:example.invalid', client: client);
    client.rooms.add(room);
  });

  tearDown(() async {
    await Future<void>.delayed(const Duration(milliseconds: 100));
    await client.dispose(closeDatabase: true);
  });

  final fullSummary =
      'Обсудили, как приглашать участников в рабочие чаты. ' * 14 +
      'Последний пункт итогов виден целиком.';
  final excerpt = '${fullSummary.substring(0, 299)}…';

  Widget notice({String id = 'c42', String? text}) => _wrap(
    MiniAppLaunchContent(
      event: _launchEvent(
        room,
        eventId: '\$event-$id',
        startPath: '?capsule=$id&room=1',
        capsulePreview: {
          'event': 'capsule.ready',
          'annotation': text ?? excerpt,
        },
      ),
      textColor: Colors.black,
    ),
  );

  http.Response summaryResponse() => http.Response.bytes(
    utf8.encode(
      jsonEncode({
        'previews': [
          {
            'id': 'c42',
            'summary': {'annotation': fullSummary},
          },
        ],
      }),
    ),
    200,
  );

  testWidgets(
    'Ещё загружает весь абзац после сбоя, Свернуть возвращает две строки '
    '[AC:RL-capsule-ready-card/11]',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(280, 1000));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      var requests = 0;
      client.httpClient = MockClient((req) async {
        expect(req.url.queryParameters['room_id'], room.id);
        expect(req.url.queryParametersAll['ids'], ['c42']);
        return ++requests == 1 ? http.Response('', 503) : summaryResponse();
      });
      await tester.pumpWidget(notice());
      await tester.pumpAndSettle();
      expect(tester.widget<Text>(find.text(excerpt)).maxLines, 2);
      await tester.tap(find.text('Ещё'));
      await tester.pumpAndSettle();
      expect(find.text(excerpt), findsNothing);
      final full = find.text(fullSummary);
      expect(tester.widget<Text>(full).maxLines, isNull);
      expect(tester.widget<Text>(full).overflow, TextOverflow.visible);
      await tester.ensureVisible(find.text('Свернуть'));
      await tester.tap(find.text('Свернуть'));
      await tester.pumpAndSettle();
      expect(tester.widget<Text>(full).maxLines, 2);
      await tester.tap(find.text('Ещё'));
      await tester.pumpAndSettle();
      expect(tester.widget<Text>(full).maxLines, isNull);
      expect(requests, 2);
      expect(tester.takeException(), isNull);
    },
    variant: const TargetPlatformVariant({
      TargetPlatform.android,
      TargetPlatform.iOS,
      TargetPlatform.macOS,
      TargetPlatform.windows,
    }),
  );

  testWidgets('Ещё дожидается загрузки итогов без второго запроса', (
    tester,
  ) async {
    final pending = Completer<http.Response>();
    var requests = 0;
    client.httpClient = MockClient((_) {
      requests++;
      return pending.future;
    });
    await tester.pumpWidget(notice());
    await tester.pumpAndSettle();
    await tester.tap(find.text('Ещё'));
    await tester.pump();
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    expect(tester.widget<Text>(find.text(excerpt)).maxLines, 2);
    pending.complete(summaryResponse());
    await tester.pumpAndSettle();
    expect(tester.widget<Text>(find.text(fullSummary)).maxLines, isNull);
    expect(requests, 1);
  });

  testWidgets('Недоступная аннотация не раскрывается обрывком, можно повторить '
      '[AC:RL-capsule-ready-card/12]', (tester) async {
    var available = false;
    client.httpClient = MockClient(
      (_) async =>
          available ? summaryResponse() : http.Response('{"previews":[]}', 200),
    );
    await tester.pumpWidget(notice());
    await tester.pumpAndSettle();
    await tester.tap(find.text('Ещё'));
    await tester.pumpAndSettle();
    expect(find.text('Свернуть'), findsNothing);
    expect(tester.widget<Text>(find.text(excerpt)).maxLines, 2);
    expect(find.text('Не удалось загрузить итоги полностью'), findsOneWidget);
    available = true;
    await tester.tap(find.text('Повторить'));
    await tester.pumpAndSettle();
    expect(find.text('Повторить'), findsNothing);
    expect(tester.widget<Text>(find.text(fullSummary)).maxLines, isNull);
  });

  testWidgets('Поздний ответ не заменяет текст другой встречи', (tester) async {
    final pending = Completer<http.Response>();
    var requests = 0;
    client.httpClient = MockClient(
      (_) async => ++requests == 2 ? pending.future : http.Response('', 503),
    );
    await tester.pumpWidget(notice());
    await tester.pumpAndSettle();
    await tester.tap(find.text('Ещё'));
    await tester.pump();
    await tester.pumpWidget(notice(id: 'c43', text: 'Другой созвон'));
    pending.complete(summaryResponse());
    await tester.pumpAndSettle();
    expect(find.text(fullSummary), findsNothing);
    expect(find.text('Другой созвон'), findsOneWidget);
    expect(find.text('Повторить'), findsNothing);
    expect(find.text('Свернуть'), findsNothing);
  });

  testWidgets('Итоги из чата дополняют старое сообщение без автопоказа '
      '[AC:RL-capsule-ready-card/13]', (tester) async {
    const path = '?capsule=c42&room=1&t=2';
    const annotation =
        'Аннотация встречи с подробным разбором задач, '
        'списком ответственных и договорённостями о следующем этапе. '
        'Команда проверит результат на следующей неделе.';
    Uri? request;
    client.httpClient = MockClient((req) async {
      request = req.url;
      return http.Response.bytes(
        utf8.encode(
          jsonEncode({
            'previews': [
              {
                'id': 'c42',
                'summary': {
                  'annotation': annotation,
                  'decisions': [
                    {'text': 'Уточнить сроки', 'ts': 97},
                  ],
                },
                'materials': [
                  {'text': 'Доска Редактор — [Тест] План', 'ts': 467},
                ],
                'files': ['План.pdf'],
              },
            ],
          }),
        ),
        200,
      );
    });
    int? position;
    var opens = 0;
    await tester.pumpWidget(
      _wrap(
        CapsuleNoticeCard(
          event: _launchEvent(room, startPath: path),
          appName: 'Встреча',
          buttonText: 'Открыть капсулу',
          loading: false,
          onOpen: () => opens++,
          onSeek: (seconds) => position = seconds,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(request?.queryParameters['room_id'], room.id);
    expect(request?.queryParametersAll['ids'], ['c42']);
    expect(find.text('Уточнить сроки'), findsNothing);
    expect(find.text('План.pdf'), findsNothing);
    expect(tester.widget<Text>(find.text(annotation)).maxLines, 2);
    await tester.tap(find.text('Ещё'));
    await tester.pumpAndSettle();
    expect(tester.widget<Text>(find.text(annotation)).maxLines, isNull);
    await tester.tap(find.byTooltip('Решения (1)'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('00:01:37'));
    await tester.pumpAndSettle();
    expect(position, 97);
    expect(Uri.parse(capsuleStartAt(path, position!)).queryParameters, {
      'capsule': 'c42',
      'room': '1',
      't': '97',
    });
    await tester.tap(find.byTooltip('Артефакты (1)'));
    await tester.pumpAndSettle();
    expect(find.text('Доска Редактор — [Тест] План'), findsOneWidget);
    await tester.tap(find.text('00:07:47'));
    await tester.pumpAndSettle();
    expect(position, 467);
    await tester.tap(find.byTooltip('Файлы (1)'));
    await tester.pumpAndSettle();
    expect(find.text('План.pdf'), findsOneWidget);
    expect(find.text('Уточнить сроки'), findsNothing);
    expect(opens, 0);
    await tester.tap(find.text('Открыть'));
    expect(opens, 1);
  });

  for (final brightness in [Brightness.light, Brightness.dark]) {
    testWidgets(
      'Решения и задачи свёрнуты, переключаются и показывают таймкоды при ширине ≤400 px ($brightness) [AC:RL-capsule-ready-card/1]',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(1024, 720));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final event = _launchEvent(
          room,
          capsulePreview: {
            'event': 'capsule.ready',
            'started_at': '2026-12-17T18:28:00+00:00',
            'duration_sec': 2340,
            'participants_count': 4,
            'annotation': 'Краткое описание встречи',
            'decisions': [
              'Зафиксировать стандарты и форматы виджетов',
              'Убрать дубль заголовка в карточке',
              'Передать капсулы на поддержку',
              'Четвёртое решение',
            ],
            'actions': [
              {
                'text': 'Сделать карточку капсулы',
                'who': 'Роман Б.',
                'timecode': '00:16:40',
              },
              {
                'text': 'Проверить выкат на проде',
                'who': 'Даниэль Ф.',
                'timecode': '00:35:48',
              },
            ],
          },
        );

        await tester.pumpWidget(
          _wrap(
            MiniAppLaunchContent(
              event: event,
              textColor: Colors.black,
              trailingTime: const Text('22:37'),
            ),
            brightness: brightness,
          ),
        );
        await tester.pumpAndSettle();

        final card = find.byKey(const ValueKey('capsule-notice-card'));
        expect(card, findsOneWidget);
        expect(tester.getSize(card).width, lessThanOrEqualTo(400));
        expect(find.textContaining('39 мин'), findsOneWidget);
        expect(find.byTooltip('4 уч.'), findsOneWidget);
        expect(find.text('Обсуждение виджетов и памяти'), findsOneWidget);
        expect(find.text('Краткое описание встречи'), findsOneWidget);
        expect(find.text('Открыть'), findsOneWidget);
        expect(find.text('22:37'), findsNothing);
        expect(find.byIcon(Icons.north_east), findsNothing);
        expect(
          find.text('Зафиксировать стандарты и форматы виджетов'),
          findsNothing,
        );
        expect(find.text('Сделать карточку капсулы'), findsNothing);
        await tester.tap(find.byTooltip('Решения (4)'));
        await tester.pumpAndSettle();
        expect(
          find.text('Зафиксировать стандарты и форматы виджетов'),
          findsOneWidget,
        );
        expect(find.text('Четвёртое решение'), findsOneWidget);
        await tester.tap(find.byTooltip('Задачи (2)'));
        await tester.pumpAndSettle();
        expect(find.text('Четвёртое решение'), findsNothing);
        expect(find.text('Сделать карточку капсулы'), findsOneWidget);
        expect(find.text('Роман Б.'), findsOneWidget);
        expect(find.text('00:16:40'), findsOneWidget);
        expect(find.text('00:35:48'), findsOneWidget);
        await tester.tap(find.byTooltip('Свернуть'));
        await tester.pumpAndSettle();
        expect(find.text('Сделать карточку капсулы'), findsNothing);
      },
    );
  }

  testWidgets(
    'В карточке только время встречи, выровненные значки и одна кнопка открытия '
    '[AC:RL-capsule-ready-card/9] [AC:RL-capsule-ready-card/10] [AC:RL-capsule-ready-card/14]',
    (tester) async {
      const title = 'Расшифровка от 24.12.2026 19:01';
      final event = _launchEvent(
        room,
        appName: title,
        capsulePreview: {
          'event': 'capsule.ready',
          'started_at': '2026-12-24T19:01:00',
          'duration_sec': 240,
          'participants_count': 2,
        },
      );
      addTearDown(() => tester.binding.setSurfaceSize(null));
      for (final width in [280.0, 400.0]) {
        await tester.binding.setSurfaceSize(Size(width, 720));
        await tester.pumpWidget(
          _wrap(
            MiniAppLaunchContent(
              event: event,
              textColor: Colors.black,
              trailingTime: const Text('01:14'),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.text('01:14'), findsNothing);
        expect(find.text('24.12, 19:01'), findsOneWidget);
        expect(find.text('4 мин'), findsOneWidget);
        final calendar = find.byIcon(Icons.calendar_today_outlined);
        final center = tester.getCenter(calendar).dy;
        // Поля Material Icons оставляют под рисунок 22, 20 и 16 единиц из 24.
        for (final (glyph, ink, label) in [
          (calendar, 22, '24.12, 19:01'),
          (find.byIcon(Icons.access_time), 20, '4 мин'),
          (find.byIcon(Icons.people_alt_outlined), 16, '2'),
        ]) {
          final y = tester.getCenter(glyph).dy;
          expect(y, closeTo(tester.getCenter(find.text(label)).dy, 0.1));
          if (width == 400) expect(y, closeTo(center, 0.1));
          expect(tester.getSize(glyph).height * ink / 24, closeTo(12, 0.5));
        }
        expect(find.byIcon(Icons.north_east), findsNothing);
        expect(find.byTooltip('Открыть капсулу'), findsNothing);
        expect(find.text('Открыть'), findsOneWidget);
        final card = tester.getRect(
          find.byKey(const ValueKey('capsule-notice-card')),
        );
        final button = tester.getRect(
          find.byKey(const ValueKey('capsule-notice-open-button')),
        );
        expect(tester.getRect(find.text(title)).right, card.right - 16);
        expect(button.bottomRight, card.bottomRight - const Offset(16, 16));
      }
    },
    variant: const TargetPlatformVariant({
      TargetPlatform.android,
      TargetPlatform.iOS,
      TargetPlatform.windows,
      TargetPlatform.macOS,
    }),
  );

  testWidgets(
    'Без решений карточка показывает аннотацию для capsule.bound [AC:RL-capsule-ready-card/2]',
    (tester) async {
      final event = _launchEvent(
        room,
        appName: 'Обзорный синк',
        capsulePreview: {
          'event': 'capsule.bound',
          'duration_sec': 900,
          'participants_count': 2,
          'annotation': 'Обсудили планы недели и распределили задачи.',
          'decisions': <String>[],
          'actions': <Map<String, Object?>>[],
        },
      );

      await tester.pumpWidget(
        _wrap(MiniAppLaunchContent(event: event, textColor: Colors.black)),
      );
      await tester.pumpAndSettle();

      expect(find.text('Обзорный синк'), findsOneWidget);
      expect(
        find.text('Обсудили планы недели и распределили задачи.'),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('capsule-notice-actions-toggle')),
        findsNothing,
      );
    },
  );

  testWidgets(
    'Старая карточка капсулы из истории не дублирует заголовок и не показывает URL [AC:RL-capsule-ready-card/3]',
    (tester) async {
      final event = _launchEvent(
        room,
        appName: 'Капсула готова: Laba RILA, 17.12.2026 21:28 МСК',
        body:
            'Капсула готова: Laba RILA, 17.12.2026 21:28 МСК\nhttps://platform.capsule.laba.pro/',
        startPath: '?capsule=legacy1',
      );

      await tester.pumpWidget(
        _wrap(MiniAppLaunchContent(event: event, textColor: Colors.black)),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('capsule-notice-card')), findsOneWidget);
      expect(find.text('Laba RILA'), findsOneWidget);
      expect(find.text('17.12.2026 21:28 МСК'), findsOneWidget);
      expect(find.textContaining('https://platform.capsule'), findsNothing);
      expect(find.textContaining('Капсула готова:'), findsNothing);
    },
  );

  testWidgets(
    'Узкий экран 280 px рендерит карточку без переполнения [AC:RL-capsule-ready-card/4]',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(280, 640));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final event = _launchEvent(
        room,
        appName: 'Очень длинное название важного созвона команды разработки',
        capsulePreview: {
          'event': 'capsule.ready',
          'started_at': '2026-12-17T18:28:00+00:00',
          'duration_sec': 3600,
          'participants_count': 12,
          'decisions': ['Короткое решение'],
          'actions': [
            {'text': 'Проверить адаптивность', 'timecode': '00:12:34'},
          ],
        },
      );

      await tester.pumpWidget(
        _wrap(
          MiniAppLaunchContent(
            event: event,
            textColor: Colors.black,
            trailingTime: const Text('22:37'),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Не-капсульная launch-карточка остаётся обычной и не дублирует заголовок [AC:RL-capsule-ready-card/5]',
    (tester) async {
      final event = _launchEvent(
        room,
        appId: 'memory',
        appUrl: 'https://memory.example.org/',
        appName: 'Что Лиза помнит о вас',
        body: 'Что Лиза помнит о вас\nhttps://memory.example.org/',
        buttonText: 'Открыть',
        startPath: '?section=me',
      );

      await tester.pumpWidget(
        _wrap(MiniAppLaunchContent(event: event, textColor: Colors.black)),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('capsule-notice-card')), findsNothing);
      expect(find.text('Что Лиза помнит о вас'), findsOneWidget);
      expect(find.textContaining('https://'), findsNothing);
    },
  );

  for (final brightness in [Brightness.light, Brightness.dark]) {
    testWidgets(
      'Карточка /capsules (?room=1) рендерится в стиле Studio 2 с бейджем «Капсулы» ($brightness) [AC:RL-capsule-ready-card/6]',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(1024, 720));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final event = _launchEvent(
          room,
          eventId: '\$ev_list',
          appName: 'Записи созвонов этого чата',
          body: 'Записи созвонов этого чата',
          buttonText: 'Капсулы чата',
          startPath: '?room=1',
        );

        await tester.pumpWidget(
          _wrap(
            MiniAppLaunchContent(
              event: event,
              textColor: Colors.black,
              trailingTime: const Text('02:05'),
            ),
            brightness: brightness,
          ),
        );
        await tester.pumpAndSettle();

        final card = find.byKey(const ValueKey('capsule-notice-card'));
        expect(card, findsOneWidget);
        expect(tester.getSize(card).width, lessThanOrEqualTo(400));
        expect(find.text('Капсулы'), findsOneWidget);
        expect(find.text('Записи созвонов этого чата'), findsOneWidget);
        expect(find.text('Капсулы чата'), findsOneWidget);
        expect(find.text('02:05'), findsOneWidget);
        expect(
          find.byKey(const ValueKey('capsule-notice-expand-corner')),
          findsNothing,
        );
        expect(
          find.byKey(const ValueKey('capsule-notice-actions-toggle')),
          findsNothing,
        );
      },
    );
  }

  testWidgets(
    'Подряд идущие карточки капсул от одного отправителя разделены зазором >= 10 px [AC:RL-capsule-ready-card/7]',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1024, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final olderListCard = _launchEvent(
        room,
        eventId: '\$ev_older_list',
        originServerTs: DateTime(2026, 12, 19, 2, 5),
        appName: 'Записи созвонов этого чата',
        body: 'Записи созвонов этого чата',
        buttonText: 'Капсулы чата',
        startPath: '?room=1',
      );
      final newerReadyCard = _launchEvent(
        room,
        eventId: '\$ev_newer_ready',
        originServerTs: DateTime(2026, 12, 19, 2, 13),
        appName: 'Расшифровка от 19.12.2026 02:00',
        body: '19.12 · 10 мин — Оставлять до трёх итогов',
        buttonText: 'Открыть капсулу',
        startPath: '?capsule=c99',
        capsulePreview: {
          'event': 'capsule.ready',
          'started_at': '2026-12-18T23:00:00+00:00',
          'duration_sec': 600,
          'decisions': ['Оставлять до трёх итогов на карточке'],
        },
      );

      // В Matrix timeline новые события имеют меньший индекс (reverse: true).
      final events = [newerReadyCard, olderListCard];
      final timeline = Timeline(
        room: room,
        chunk: TimelineChunk(events: events),
      );
      final scrollController = ScrollController();
      addTearDown(scrollController.dispose);

      await tester.runAsync(() async {
        await tester.pumpWidget(
          MaterialApp(
            locale: const Locale('ru'),
            localizationsDelegates: L10n.localizationsDelegates,
            supportedLocales: L10n.supportedLocales,
            theme: ThemeData(brightness: Brightness.light, useMaterial3: true),
            home: Provider<liza_matrix.MatrixState>.value(
              value: _TestMatrixState(client),
              child: Scaffold(
                body: ListView.builder(
                  reverse: true,
                  controller: scrollController,
                  itemCount: events.length,
                  itemBuilder: (context, i) => Message(
                    events[i],
                    previousEvent: i > 0 ? events[i - 1] : null,
                    nextEvent: i + 1 < events.length ? events[i + 1] : null,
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
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        await Future<void>.delayed(const Duration(milliseconds: 100));
        await tester.pump();
      });

      final cards = find.byKey(const ValueKey('capsule-notice-card'));
      expect(cards, findsNWidgets(2));
      final time = find.byType(MessageTime);
      expect(time, findsOneWidget);
      expect(tester.widget<MessageTime>(time).time, '02:05');
      final rects = [tester.getRect(cards.at(0)), tester.getRect(cards.at(1))];
      rects.sort((a, b) => a.top.compareTo(b.top));
      final gap = rects[1].top - rects[0].bottom;
      expect(gap, greaterThanOrEqualTo(10.0));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('Задачи без решений скрывают тезисы, материалы и файлы остаются '
      '[AC:RL-capsule-ready-card/8]', (tester) async {
    final event = _launchEvent(
      room,
      capsulePreview: {
        'event': 'capsule.ready',
        'actions': [
          {'text': 'Обновить план'},
        ],
        'theses': ['Старый тезис'],
        'materials': ['Доска проекта'],
        'files': ['Смета.pdf'],
      },
    );
    await tester.pumpWidget(
      _wrap(MiniAppLaunchContent(event: event, textColor: Colors.black)),
    );
    await tester.pumpAndSettle();
    expect(find.byTooltip('Тезисы (1)'), findsNothing);
    expect(find.byTooltip('Задачи (1)'), findsOneWidget);
    expect(find.byTooltip('Артефакты (1)'), findsOneWidget);
    expect(find.byTooltip('Файлы (1)'), findsOneWidget);
  });

  for (final brightness in [Brightness.light, Brightness.dark]) {
    testWidgets(
      'Без решений и действий показывает блок «Тезисы» и раскрывает все тезисы ($brightness) [AC:RL-capsule-ready-card/8]',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(1024, 720));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final shortEvent = _launchEvent(
          room,
          eventId: '\$ev_theses_short',
          appName: 'Обзор памяти Лизы',
          capsulePreview: {
            'event': 'capsule.ready',
            'started_at': '2026-12-24T16:50:00+00:00',
            'duration_sec': 1800,
            'participants_count': 3,
            'annotation': 'Аннотация встречи',
            'theses': [
              'Память группирует факты по общим папкам',
              'Блок тезисов нужен для обзорных созвонов',
            ],
          },
        );

        await tester.pumpWidget(
          _wrap(
            MiniAppLaunchContent(
              event: shortEvent,
              textColor: Colors.black,
              trailingTime: const Text('19:50'),
            ),
            brightness: brightness,
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('Аннотация встречи'), findsOneWidget);
        expect(
          find.text('Память группирует факты по общим папкам'),
          findsNothing,
        );
        await tester.tap(find.byTooltip('Тезисы (2)'));
        await tester.pumpAndSettle();
        expect(
          find.text('Память группирует факты по общим папкам'),
          findsOneWidget,
        );
        expect(
          find.text('Блок тезисов нужен для обзорных созвонов'),
          findsOneWidget,
        );

        final longEvent = _launchEvent(
          room,
          eventId: '\$ev_theses_long',
          appName: 'Архитектурный разбор',
          capsulePreview: {
            'event': 'capsule.ready',
            'duration_sec': 2700,
            'participants_count': 5,
            'theses': [
              'Первый ключевой тезис',
              'Второй ключевой тезис',
              'Третий ключевой тезис',
              'Четвёртый ключевой тезис',
              'Пятый ключевой тезис',
            ],
          },
        );

        await tester.pumpWidget(
          _wrap(
            MiniAppLaunchContent(
              event: longEvent,
              textColor: Colors.black,
              trailingTime: const Text('19:55'),
            ),
            brightness: brightness,
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('Первый ключевой тезис'), findsNothing);
        await tester.tap(find.byTooltip('Тезисы (5)'));
        await tester.pumpAndSettle();
        expect(find.text('Первый ключевой тезис'), findsOneWidget);
        expect(find.text('Четвёртый ключевой тезис'), findsOneWidget);
        expect(find.text('Пятый ключевой тезис'), findsNothing);
        await tester.tap(find.text('Показать ещё 1'));
        await tester.pumpAndSettle();
        expect(find.text('Пятый ключевой тезис'), findsOneWidget);
        await tester.tap(find.byTooltip('Тезисы (5)'));
        await tester.pumpAndSettle();
        expect(find.text('Четвёртый ключевой тезис'), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets(
    'Карточка с тезисами без overflow на 280 px на всех платформах [AC:RL-capsule-ready-card/8]',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(280, 640));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final event = _launchEvent(
        room,
        eventId: '\$ev_theses_narrow',
        appName: 'Обзорный созвон команды памяти Лизы без решений и действий',
        capsulePreview: {
          'event': 'capsule.ready',
          'started_at': '2026-12-24T16:50:00+00:00',
          'duration_sec': 2400,
          'participants_count': 6,
          'theses': [
            'Первый развёрнутый тезис для проверки узкой ширины экрана',
            'Второй тезис с контекстом встречи',
            'Третий тезис о развитии продукта',
            'Четвёртый тезис для раскрываемого списка',
          ],
        },
      );

      await tester.pumpWidget(
        _wrap(
          MiniAppLaunchContent(
            event: event,
            textColor: Colors.black,
            trailingTime: const Text('19:50'),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(
        find.byKey(const ValueKey('capsule-notice-theses-toggle')),
      );
      await tester.pumpAndSettle();

      expect(
        find.text('Четвёртый тезис для раскрываемого списка'),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.iOS),
  );

  testWidgets(
    'Карточка с тезисами корректна на Android, macOS и Windows [AC:RL-capsule-ready-card/8]',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(420, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final event = _launchEvent(
        room,
        eventId: '\$ev_theses_platforms',
        appName: 'Синк без формальных решений',
        capsulePreview: {
          'event': 'capsule.ready',
          'theses': ['Тезис 1', 'Тезис 2', 'Тезис 3', 'Тезис 4'],
        },
      );

      await tester.pumpWidget(
        _wrap(
          MiniAppLaunchContent(
            event: event,
            textColor: Colors.black,
            trailingTime: const Text('19:50'),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Тезис 1'), findsNothing);
      expect(find.byTooltip('Тезисы (4)'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
    variant: const TargetPlatformVariant({
      TargetPlatform.android,
      TargetPlatform.macOS,
      TargetPlatform.windows,
    }),
  );
}

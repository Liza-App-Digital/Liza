// ledger:RL-capsule-ready-card
// ignore_for_file: depend_on_referenced_packages

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';
import 'package:matrix/src/models/timeline_chunk.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/config/setting_keys.dart';
import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat/events/capsule_notice_card.dart';
import 'package:liza/pages/chat/events/message.dart';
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
    client.backgroundSync = false;
    room = Room(id: '!room:example.invalid', client: client);
    client.rooms.add(room);
  });

  tearDown(() async {
    await Future<void>.delayed(const Duration(milliseconds: 100));
    await client.dispose(closeDatabase: true);
  });

  for (final brightness in [Brightness.light, Brightness.dark]) {
    testWidgets(
      'Эталон №10: бейдж, мета, до 3 решений, раскрытие задач с таймкодами и ≤400 px ($brightness) [AC:RL-capsule-ready-card/1]',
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
            'annotation': 'Аннотация, которая скрыта при наличии решений',
            'decisions': [
              'Зафиксировать стандарты и форматы виджетов',
              'Убрать дубль заголовка в карточке',
              'Передать капсулы на поддержку',
              'Четвёртое решение не должно перегружать карточку',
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
        expect(find.text('Капсула созвона'), findsOneWidget);
        expect(find.textContaining('39 мин'), findsOneWidget);
        expect(find.textContaining('4 уч.'), findsOneWidget);
        expect(find.text('Обсуждение виджетов и памяти'), findsOneWidget);
        expect(
          find.text('Зафиксировать стандарты и форматы виджетов'),
          findsOneWidget,
        );
        expect(find.text('Передать капсулы на поддержку'), findsOneWidget);
        expect(
          find.text('Четвёртое решение не должно перегружать карточку'),
          findsNothing,
        );
        expect(find.text('Открыть капсулу'), findsOneWidget);
        expect(find.text('22:37'), findsOneWidget);

        // Задачи скрыты до раскрытия
        expect(
          find.byKey(const ValueKey('capsule-notice-actions-section')),
          findsNothing,
        );
        expect(find.text('Задачи (2)'), findsOneWidget);

        await tester.tap(
          find.byKey(const ValueKey('capsule-notice-actions-toggle')),
        );
        await tester.pumpAndSettle();

        expect(
          find.byKey(const ValueKey('capsule-notice-actions-section')),
          findsOneWidget,
        );
        expect(find.text('Сделать карточку капсулы'), findsOneWidget);
        expect(find.text('Роман Б.'), findsOneWidget);
        expect(find.text('00:16:40'), findsOneWidget);
        expect(find.text('00:35:48'), findsOneWidget);

        // Свернуть через уголок
        await tester.tap(
          find.byKey(const ValueKey('capsule-notice-expand-corner')),
        );
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('capsule-notice-actions-section')),
          findsNothing,
        );
      },
    );
  }

  testWidgets(
    'Без решений карточка показывает аннотацию и бейдж для capsule.bound [AC:RL-capsule-ready-card/2]',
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

      expect(find.text('Капсула в чате'), findsOneWidget);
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
      final rects = [tester.getRect(cards.at(0)), tester.getRect(cards.at(1))];
      rects.sort((a, b) => a.top.compareTo(b.top));
      final gap = rects[1].top - rects[0].bottom;
      expect(gap, greaterThanOrEqualTo(10.0));
      expect(tester.takeException(), isNull);
    },
  );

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
            'annotation': 'Аннотация скрыта при наличии тезисов',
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

        expect(
          find.byKey(const ValueKey('capsule-notice-theses-section')),
          findsOneWidget,
        );
        expect(find.text('ТЕЗИСЫ'), findsOneWidget);
        expect(
          find.text('Память группирует факты по общим папкам'),
          findsOneWidget,
        );
        expect(
          find.text('Блок тезисов нужен для обзорных созвонов'),
          findsOneWidget,
        );
        expect(
          find.text('Аннотация скрыта при наличии тезисов'),
          findsNothing,
        );
        expect(
          find.byKey(const ValueKey('capsule-notice-theses-toggle')),
          findsNothing,
        );
        expect(
          find.byKey(const ValueKey('capsule-notice-expand-corner')),
          findsNothing,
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

        expect(find.text('Первый ключевой тезис'), findsOneWidget);
        expect(find.text('Третий ключевой тезис'), findsOneWidget);
        expect(find.text('Четвёртый ключевой тезис'), findsNothing);
        expect(find.text('Все тезисы (5)'), findsOneWidget);
        expect(
          find.byKey(const ValueKey('capsule-notice-expand-corner')),
          findsOneWidget,
        );

        await tester.tap(
          find.byKey(const ValueKey('capsule-notice-theses-toggle')),
        );
        await tester.pumpAndSettle();

        expect(find.text('Четвёртый ключевой тезис'), findsOneWidget);
        expect(find.text('Пятый ключевой тезис'), findsOneWidget);
        expect(find.text('Свернуть'), findsOneWidget);

        await tester.tap(
          find.byKey(const ValueKey('capsule-notice-expand-corner')),
        );
        await tester.pumpAndSettle();

        expect(find.text('Четвёртый ключевой тезис'), findsNothing);
        expect(find.text('Все тезисы (5)'), findsOneWidget);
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
          'theses': [
            'Тезис 1',
            'Тезис 2',
            'Тезис 3',
            'Тезис 4',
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

      expect(find.text('ТЕЗИСЫ'), findsOneWidget);
      expect(find.text('Все тезисы (4)'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
    variant: const TargetPlatformVariant({
      TargetPlatform.android,
      TargetPlatform.macOS,
      TargetPlatform.windows,
    }),
  );
}

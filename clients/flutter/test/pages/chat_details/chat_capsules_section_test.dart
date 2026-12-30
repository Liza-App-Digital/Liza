// ledger:RL-chat-details-capsules
import 'dart:async';
import 'dart:convert';

import 'package:flutter/gestures.dart' show kSecondaryMouseButton;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:matrix/matrix.dart';

import 'package:liza/config/app_config.dart';
import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat_details/chat_capsules_section.dart';

import '../../utils/test_client.dart';

void main() {
  late Room room;
  setUpAll(() async {
    final client = await prepareTestClient(loggedIn: true);
    room = Room(id: '!group:example.org', client: client);
  });

  setUp(() {
    room.client.httpClient = MockClient(
      (_) async => http.Response('{"previews":[]}', 200),
    );
  });

  test(
    'список Капсул использует клиент комнаты для чата и обеих сторон импорта',
    () async {
      final server = Uri.parse('https://test.liza.local');
      final api = FakeMatrixApi();
      api.servers.add(AppConfig.lizaBotApiBaseForHomeserver(server.host));
      final requests = <Map<String, String>>[];
      api.api['GET']!['/liza/chat-capsules'] = (query) {
        requests.add(Map<String, String>.from(query as Map));
        return {'app_id': 'capsules', 'capsules': []};
      };
      final client = await prepareTestClient(
        loggedIn: true,
        homeserver: server,
        httpClient: api,
      );
      addTearDown(() => client.dispose(closeDatabase: true));
      final target = Room(id: '!project:test.liza.local', client: client);
      for (final side in [null, ...CapsuleImportSide.values, null]) {
        final data = await loadChatCapsules(target, importSide: side);
        expect(data?.appId, 'capsules');
      }
      expect(requests, [
        {'room_id': target.id},
        {'room_id': target.id, 'import_side': 'source'},
        {'room_id': target.id, 'import_side': 'target'},
        {'room_id': target.id},
      ]);
    },
  );

  Widget wrap(
    ChatCapsulesLoader loader, {
    ChatCapsulesOpener open = openChatCapsules,
    Room? target,
    ChatCapsuleActionRunner runAction = postChatCapsuleAction,
  }) => MaterialApp(
    localizationsDelegates: L10n.localizationsDelegates,
    supportedLocales: L10n.supportedLocales,
    locale: const Locale('ru'),
    home: Scaffold(
      body: SingleChildScrollView(
        child: ChatCapsulesSection(
          room: target ?? room,
          loader: loader,
          open: open,
          runAction: runAction,
        ),
      ),
    ),
  );

  Map<String, dynamic> row(
    String id, [
    Map<String, bool>? actions,
    bool published = false,
  ]) => {
    'id': id,
    'title': 'Капсула $id',
    'published': published,
    'actions': ?actions,
  };

  ChatCapsules capsules(List<Map<String, dynamic>> rows) =>
      parseChatCapsules({'app_id': 'capsules', 'capsules': rows})!;

  /// Реальный [postChatCapsuleAction] поверх MockClient: проверяем и путь, и
  /// разбор статуса, а не подменённый результат.
  ChatCapsuleActionRunner mockRunner(
    List<http.Request> sent,
    http.Response Function() respond,
  ) =>
      (room, id, action) => postChatCapsuleAction(
        room,
        id,
        action,
        httpClient: MockClient((req) async {
          sent.add(req);
          return respond();
        }),
      );

  Future<void> openMenu(WidgetTester tester, String title) async {
    await tester.longPress(find.text(title));
    await tester.pumpAndSettle();
  }

  testWidgets(
    'капсулы чата показаны списком со ссылкой на все [AC:RL-chat-details-capsules/1]',
    (tester) async {
      final items = [
        for (var i = 1; i <= 7; i++)
          ChatCapsule(
            id: 'c$i',
            title: 'Планёрка $i',
            startedAt: DateTime.utc(2026, 10, 28, 7),
            durationSec: 2110,
          ),
      ];
      await tester.pumpWidget(
        wrap((_) async => ChatCapsules('capsules', items)),
      );
      await tester.pumpAndSettle();
      expect(find.text('Капсулы созвонов'), findsOneWidget);
      expect(find.text('Планёрка 1'), findsOneWidget);
      expect(find.text('Планёрка 3'), findsOneWidget);
      expect(find.text('Планёрка 4'), findsNothing);
      expect(find.text('Все капсулы чата (7)'), findsOneWidget);
      expect(find.textContaining('36 мин'), findsNWidgets(3));
    },
  );

  testWidgets(
    'список и счётчики появляются вместе, обновление сохраняет предыдущие '
    'строки до готовности новых [AC:RL-chat-details-capsules/21]',
    (tester) async {
      final first = Completer<http.Response>();
      final next = Completer<http.Response>();
      final requested = <List<String>>[];
      room.client.httpClient = MockClient((req) {
        requested.add(req.url.queryParametersAll['ids']!);
        return requested.length == 1 ? first.future : next.future;
      });
      var count = 10;
      String? opened;
      await tester.pumpWidget(
        wrap(
          (_) async => capsules([for (var i = count; i > 0; i--) row('$i')]),
          open: (_, _, data, path) async {
            opened = path;
            count = data.items.length + 1;
          },
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Капсулы созвонов'), findsNothing);
      expect(find.text('Загрузить капсулу'), findsNothing);
      expect(find.text('Капсула 10'), findsNothing);
      expect(find.text('Все капсулы чата (10)'), findsNothing);
      expect(requested.single, ['10', '9', '8']);

      first.complete(
        http.Response('{"previews":[{"id":"10","files":["a.pdf"]}]}', 200),
      );
      await tester.pumpAndSettle();
      expect(find.text('Капсула 10'), findsOneWidget);
      expect(find.byTooltip('Файлы (1)'), findsOneWidget);
      await tester.tap(find.text('Все капсулы чата (10)'));
      await tester.pumpAndSettle();
      expect(opened, '?room=1');
      expect(requested.last, ['11', '10', '9']);
      expect(find.text('Капсула 11'), findsNothing);
      expect(find.text('Капсула 8'), findsOneWidget);
      expect(find.text('Все капсулы чата (10)'), findsOneWidget);
      expect(find.byTooltip('Файлы (1)'), findsOneWidget);

      next.complete(
        http.Response(
          '{"previews":[{"id":"11","files":["a.pdf","b.pdf"]}]}',
          200,
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Капсула 11'), findsOneWidget);
      expect(find.text('Капсула 8'), findsNothing);
      expect(find.text('Все капсулы чата (11)'), findsOneWidget);
      expect(find.byTooltip('Файлы (1)'), findsNothing);
      expect(find.byTooltip('Файлы (2)'), findsOneWidget);
    },
    variant: const TargetPlatformVariant({
      TargetPlatform.android,
      TargetPlatform.iOS,
      TargetPlatform.windows,
      TargetPlatform.macOS,
    }),
  );

  testWidgets('поздние итоги прошлого чата не меняют список, при сбое доступны '
      'записи и меню [AC:RL-chat-details-capsules/21]', (tester) async {
    final delayed = Completer<http.Response>();
    final other = Room(id: '!other:example.org', client: room.client);
    room.client.httpClient = MockClient((req) async {
      if (req.url.queryParameters['room_id'] == room.id) return delayed.future;
      return http.Response('', 503);
    });
    await tester.pumpWidget(wrap((_) async => capsules([row('a')])));
    await tester.pumpAndSettle();
    await tester.pumpWidget(
      wrap(
        (_) async => capsules([
          row('b', {'archive': true}),
        ]),
        target: other,
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Капсула b'), findsOneWidget);
    expect(find.byIcon(Icons.more_horiz), findsNothing);
    delayed.complete(
      http.Response('{"previews":[{"id":"a","files":["a.pdf"]}]}', 200),
    );
    await tester.pumpAndSettle();
    expect(find.text('Капсула a'), findsNothing);
    expect(find.text('Капсула b'), findsOneWidget);
    expect(find.byTooltip('Файлы (1)'), findsNothing);
  });

  testWidgets(
    'пустой список без пояснения и строки с нулём [AC:RL-chat-details-capsules/2]',
    (tester) async {
      await tester.pumpWidget(
        wrap((_) async => const ChatCapsules('capsules', [])),
      );
      await tester.pumpAndSettle();
      expect(find.text('Капсулы созвонов'), findsOneWidget);
      expect(find.text('Капсул в этом чате пока нет.'), findsNothing);
      expect(find.text('Все капсулы чата (0)'), findsNothing);
      expect(find.byTooltip('Все капсулы чата (0)'), findsOneWidget);
      expect(find.text('Загрузить капсулу'), findsOneWidget);
    },
  );

  testWidgets(
    'капсулы выключены или нет почты — раздела нет [AC:RL-chat-details-capsules/3]',
    (tester) async {
      await tester.pumpWidget(wrap((_) async => null));
      await tester.pumpAndSettle();
      expect(find.text('Капсулы созвонов'), findsNothing);
      expect(find.text('Загрузить капсулу'), findsNothing);
    },
  );

  testWidgets(
    'отступ после кнопки загрузки отделяет только непустой список '
    '[AC:RL-chat-details-capsules/23]',
    (tester) async {
      for (final status in [null, 'ready', 'processing', 'error']) {
        final data = capsules([
          if (status != null) {...row('1'), 'status': status},
        ]);
        await tester.pumpWidget(wrap((_) async => data));
        await tester.pumpAndSettle();
        final button = tester.getRect(find.bySubtype<FilledButton>());
        if (status == null) {
          final panel = tester.getRect(find.byType(ChatCapsulesSection));
          expect(panel.bottom - button.bottom, 4);
        } else {
          final first = find.widgetWithText(ListTile, 'Капсула 1');
          expect(tester.getRect(first).top - button.bottom, 16, reason: status);
        }
        await tester.pumpWidget(const SizedBox());
      }
    },
    variant: const TargetPlatformVariant({
      TargetPlatform.android,
      TargetPlatform.iOS,
      TargetPlatform.windows,
      TargetPlatform.macOS,
    }),
  );

  for (final direct in [false, true]) {
    for (final empty in [true, false]) {
      testWidgets(
        'Загрузить капсулу — ${direct ? 'личный чат' : 'группа'}, '
        '${empty ? 'без записей' : 'с записями'} [AC:RL-chat-details-capsules/16]',
        (tester) async {
          final client = room.client;
          final target = direct
              ? Room(id: '!dm:example.org', client: client)
              : room;
          if (direct) {
            final previous = client.accountData['m.direct'];
            client.accountData['m.direct'] = BasicEvent(
              type: 'm.direct',
              content: {
                '@friend:example.invalid': [target.id],
              },
            );
            addTearDown(() {
              if (previous == null) {
                client.accountData.remove('m.direct');
              } else {
                client.accountData['m.direct'] = previous;
              }
            });
          }
          expect(target.isDirectChat, direct);
          await tester.binding.setSurfaceSize(const Size(320, 760));
          addTearDown(() => tester.binding.setSurfaceSize(null));
          tester.platformDispatcher.textScaleFactorTestValue = 1.5;
          addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
          final data = capsules([if (!empty) row('1')]);
          final paths = <String>[];
          await tester.pumpWidget(
            wrap(
              (_) async => data,
              target: target,
              open: (_, current, loaded, path) async {
                expect(current, same(target));
                expect(loaded, same(data));
                paths.add(path);
              },
            ),
          );
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull);
          final upload = find.text('Загрузить капсулу');
          expect(upload, findsOneWidget);
          if (!empty) {
            expect(
              tester.getRect(upload).bottom,
              lessThan(tester.getRect(find.text('Капсула 1')).top),
            );
            expect(find.text('Все капсулы чата (1)'), findsOneWidget);
          }
          // AC:RL-chat-details-capsules/17
          for (var i = 0; i < 2; i++) {
            await tester.tap(upload);
            await tester.pumpAndSettle();
          }
          await tester.tap(
            empty
                ? find.byTooltip('Все капсулы чата (0)')
                : find.text('Все капсулы чата (1)'),
          );
          await tester.pumpAndSettle();
          expect(paths, ['?room=1&upload=1', '?room=1&upload=1', '?room=1']);
          expect(tester.takeException(), isNull);
        },
      );
    }
  }

  test('разбор ответа liza-bot-api [AC:RL-chat-details-capsules/3]', () {
    final ok = parseChatCapsules({
      'app_id': 'capsules',
      'capsules': [
        {
          'id': 'c1',
          'title': 'Планёрка',
          'started_at': '2026-10-28T07:00:00Z',
          'duration_sec': 2110,
        },
        {'title': 'без id'},
        'мусор',
      ],
    })!;
    expect(ok.items.map((c) => c.id), ['c1']);
    expect(ok.items.single.startedAt, DateTime.utc(2026, 10, 28, 7));
    expect(
      parseChatCapsules({
        'app_id': 'capsules',
        'capsules': [],
        'reason': 'no_email',
      }),
      isNull,
    );
    expect(parseChatCapsules({'capsules': []}), isNull);
  });

  test(
    'разбор actions: только true, без поля — пусто [AC:RL-chat-details-capsules/5]',
    () {
      final data = capsules([
        row('a', {
          'publish': true,
          'unpublish': false,
          'archive': true,
          'restore': false,
        }),
        row('b'),
      ]);
      expect(data.items[0].actions, {
        ChatCapsuleAction.publish,
        ChatCapsuleAction.archive,
      });
      expect(data.items[1].actions, isEmpty);
    },
  );

  test('разбор зеркала и статуса', () {
    final data = capsules([
      {
        'id': 'm1',
        'title': 'Из папки',
        'status': 'ready',
        'mirror': true,
        'origin': {'type': 'folder', 'name': 'Prodamus ID'},
        'published': true,
        'actions': <String, bool>{},
      },
      {'id': 'p1', 'title': 'В обработке', 'status': 'processing'},
    ]);
    expect(data.items[0].mirror, isTrue);
    expect(data.items[0].originType, 'folder');
    expect(data.items[0].originName, 'Prodamus ID');
    expect(data.items[1].mirror, isFalse);
    expect(data.items[1].ready, isFalse);
    expect(data.items[1].actions, isEmpty);
  });

  testWidgets('зеркало без подписи и меню, капсула в обработке не открывается '
      '[AC:RL-chat-details-capsules/12]', (tester) async {
    final data = ChatCapsules('capsules', [
      const ChatCapsule(
        id: 'm1',
        title: 'Из папки',
        mirror: true,
        originType: 'folder',
        originName: 'Prodamus ID',
        published: true,
      ),
      const ChatCapsule(id: 'p1', title: 'В обработке', status: 'processing'),
    ]);
    await tester.pumpWidget(wrap((_) async => data));
    await tester.pumpAndSettle();
    expect(find.text('Prodamus ID'), findsNothing);
    expect(find.byIcon(Icons.folder_outlined), findsNothing);
    expect(find.byIcon(Icons.more_horiz), findsNothing);
    expect(find.text('Обрабатывается'), findsOneWidget);
    final processing = tester.widget<ListTile>(
      find.widgetWithText(ListTile, 'В обработке'),
    );
    expect(processing.onTap, isNull);
  });

  testWidgets(
    'части и время повтора видны, причина раскрывается по нажатию '
    '[AC:RL-chat-details-capsules/14] [AC:RL-chat-details-capsules/18]',
    (tester) async {
      var state = 'transcribing';
      ChatCapsules roomRows() => capsules([
        {
          ...row('c1'),
          'status': state == 'failed' ? 'error' : 'processing',
          'processing': {
            'stage': state,
            'parts_done': 2,
            'parts_total': 5,
            'retry_at': '2026-12-07T16:24:00',
            'error_code': 'transcription_unavailable',
            'last_error': 'WriteTimeout',
          },
        },
      ]);
      await tester.pumpWidget(wrap((_) async => roomRows()));
      await tester.pumpAndSettle();
      expect(find.textContaining('2 из 5 частей'), findsOneWidget);
      expect(find.byIcon(Icons.record_voice_over_outlined), findsOneWidget);

      state = 'retry_wait';
      await tester.pump(const Duration(seconds: 15));
      await tester.pumpAndSettle();
      final retryTime = find.text('Повторим в 16:24');
      final reason = find.textContaining('Распознавание временно недоступно');
      expect(retryTime, findsOneWidget);
      expect(reason, findsNothing);
      await tester.tap(retryTime);
      await tester.pumpAndSettle();
      expect(reason, findsOneWidget);

      await tester.pumpWidget(const SizedBox());
      state = 'failed';
      await tester.pumpWidget(wrap((_) async => roomRows()));
      await tester.pumpAndSettle();
      final indicator = find.byTooltip('Ошибка обработки');
      final advice = find.textContaining('Попросите загрузившего');
      expect(indicator, findsOneWidget);
      expect(find.text('Ошибка обработки'), findsNothing);
      expect(reason, findsNothing);
      expect(advice, findsNothing);
      await tester.tap(indicator);
      await tester.pumpAndSettle();
      expect(reason, findsOneWidget);
      expect(advice, findsOneWidget);
      expect(find.textContaining('WriteTimeout'), findsNothing);
      expect(find.widgetWithText(TextButton, 'Повторить'), findsNothing);
      await tester.tap(indicator);
      await tester.pumpAndSettle();
      expect(reason, findsNothing);
      expect(advice, findsNothing);
    },
    variant: const TargetPlatformVariant({
      TargetPlatform.android,
      TargetPlatform.iOS,
      TargetPlatform.windows,
      TargetPlatform.macOS,
    }),
  );

  testWidgets(
    'повтор по разрешению API отправляет запрос и обновляет строку [AC:RL-chat-details-capsules/15]',
    (tester) async {
      final sent = <http.Request>[];
      await tester.pumpWidget(
        wrap(
          (_) async => capsules([
            {
              ...row('denied', {'retry': false}),
              'status': 'error',
            },
            {
              ...row('c1', {'retry': sent.isEmpty}),
              'status': sent.isEmpty ? 'error' : 'queued',
            },
          ]),
          runAction: mockRunner(sent, () => http.Response('{}', 202)),
        ),
      );
      await tester.pumpAndSettle();
      final retry = find.widgetWithText(TextButton, 'Повторить');
      expect(retry, findsNothing);
      await tester.tap(find.text('Капсула denied'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Попросите загрузившего'), findsOneWidget);
      expect(retry, findsNothing);
      await tester.tap(find.text('Капсула c1'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Попросите загрузившего'), findsNothing);
      expect(retry, findsOneWidget);
      await tester.tap(retry);
      await tester.pumpAndSettle();
      expect(sent.single.method, 'POST');
      expect(sent.single.url.path, '/liza/chat-capsules/c1/retry');
      expect(sent.single.url.queryParameters['room_id'], room.id);
      expect(find.text('В очереди'), findsOneWidget);
      expect(retry, findsNothing);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('Одинаковые отступы с меню, без меню и без счётчиков '
      '[AC:RL-chat-details-capsules/20]', (tester) async {
    final data = ChatCapsules('capsules', [
      for (final id in ['owner', 'viewer', 'plain'])
        ChatCapsule(
          id: id,
          title: 'Встреча $id',
          startedAt: DateTime(2026, 12, 19, 0, 16),
          actions: id == 'owner' ? {ChatCapsuleAction.archive} : {},
        ),
    ]);
    room.client.httpClient = MockClient(
      (_) async => http.Response.bytes(
        utf8.encode(
          jsonEncode({
            'previews': [
              for (final id in ['owner', 'viewer'])
                {
                  'id': id,
                  'files': ['План.pdf'],
                },
            ],
          }),
        ),
        200,
      ),
    );
    addTearDown(() => tester.binding.setSurfaceSize(null));
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    for (final (width, scale) in [(379.0, 1.0), (280.0, 1.4)]) {
      tester.platformDispatcher.textScaleFactorTestValue = scale;
      await tester.binding.setSurfaceSize(Size(width, 800));
      await tester.pumpWidget(wrap((_) async => data));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.byIcon(Icons.more_horiz), findsNothing);
      expect(find.byTooltip('Файлы (1)'), findsNWidgets(2));
      final positions = <(double, double, double)>{};
      for (final id in ['owner', 'viewer', 'plain']) {
        final tile = find.byKey(ValueKey(id));
        final bounds = tester.getRect(tile);
        final title = tester.getRect(find.text('Встреча $id'));
        final date = tester.getRect(
          find.descendant(of: tile, matching: find.textContaining('19.12')),
        );
        final above = title.center.dy - bounds.top;
        final below = bounds.bottom - date.center.dy;
        expect(above, closeTo(below, 1));
        positions.add((bounds.height, above, below));
      }
      expect(positions, hasLength(1));
    }
  });

  testWidgets(
    'правый клик и удержание открывают меню, короткое нажатие — капсулу или раздел [AC:RL-chat-details-capsules/22]',
    (tester) async {
      final opened = <String>[];
      room.client.httpClient = MockClient(
        (_) async =>
            http.Response('{"previews":[{"id":"a","files":["a.pdf"]}]}', 200),
      );
      await tester.pumpWidget(
        wrap(
          (_) async => capsules([
            row('a', {'publish': true, 'archive': true}),
            row('b'),
          ]),
          open: (_, _, _, path) async {
            opened.add(path);
          },
        ),
      );
      await tester.pumpAndSettle();
      final title = find.text('Капсула a');
      final files = find.byTooltip('Файлы (1)');
      expect(find.byIcon(Icons.more_horiz), findsNothing);
      await tester.tap(find.text('Капсула b'), buttons: kSecondaryMouseButton);
      await tester.pumpAndSettle();
      expect(find.text('В архив'), findsNothing);
      for (final target in [title, files]) {
        await tester.longPress(target);
        await tester.pumpAndSettle();
        expect(find.text('В архив'), findsOneWidget);
        expect(find.text('a.pdf'), findsNothing);
        expect(opened, isEmpty);
        await tester.tapAt(Offset.zero);
        await tester.pumpAndSettle();
      }
      await tester.tap(files);
      await tester.pumpAndSettle();
      expect(find.text('a.pdf'), findsOneWidget);
      await tester.tap(title, buttons: kSecondaryMouseButton);
      await tester.pumpAndSettle();
      expect(opened, isEmpty);
      await tester.tap(find.text('Опубликовать'));
      await tester.pumpAndSettle();
      expect(opened.single, startsWith('?capsule=a&publish=1&room='));
      await tester.tap(title);
      await tester.pumpAndSettle();
      expect(opened.last, startsWith('?capsule=a&room='));
      expect(opened, hasLength(2));
    },
  );

  testWidgets(
    'меню по клавиатуре и на строке с ошибкой не меняет состояние строки [AC:RL-chat-details-capsules/22]',
    (tester) async {
      final data = capsules([
        row('a', {'archive': true}),
        {
          ...row('b', {'archive': true, 'retry': true}),
          'status': 'error',
          'processing': {
            'stage': 'failed',
            'error_code': 'transcription_unavailable',
          },
        },
      ]);
      await tester.pumpWidget(wrap((_) async => data));
      await tester.pumpAndSettle();
      final title = find.text('Капсула a');
      Focus.of(tester.element(title)).requestFocus();
      await tester.pump();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.f10);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.pumpAndSettle();
      expect(find.text('В архив'), findsOneWidget);
      await tester.tapAt(Offset.zero);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Капсула b'), buttons: kSecondaryMouseButton);
      await tester.pumpAndSettle();
      expect(find.text('В архив'), findsOneWidget);
      expect(find.text('Повторить'), findsNothing);
      expect(
        find.textContaining('Распознавание временно недоступно'),
        findsNothing,
      );
      await tester.tapAt(Offset.zero);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Капсула b'));
      await tester.pumpAndSettle();
      expect(find.text('Повторить'), findsOneWidget);
    },
  );

  testWidgets(
    'выбор из старого меню не применяется к другому чату [AC:RL-chat-details-capsules/22]',
    (tester) async {
      final opened = <String>[];
      Widget panel(Room target) => wrap(
        (_) async => capsules([
          row('a', {'publish': true}),
        ]),
        target: target,
        open: (_, _, _, path) async {
          opened.add(path);
        },
      );
      await tester.pumpWidget(panel(room));
      await tester.pumpAndSettle();
      await openMenu(tester, 'Капсула a');
      expect(find.text('Опубликовать'), findsOneWidget);
      await tester.pumpWidget(
        panel(Room(id: '!another:example.org', client: room.client)),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Опубликовать'));
      await tester.pumpAndSettle();
      expect(opened, isEmpty);
    },
  );

  testWidgets(
    'меню капсулы показывает ровно разрешённые действия [AC:RL-chat-details-capsules/5]',
    (tester) async {
      final data = capsules([
        row('a', {
          'publish': true,
          'unpublish': false,
          'archive': true,
          'restore': false,
        }),
        row('b', {
          'publish': false,
          'unpublish': true,
          'archive': false,
          'restore': true,
        }),
        row('c', {
          'publish': false,
          'unpublish': false,
          'archive': false,
          'restore': false,
        }),
      ]);
      await tester.pumpWidget(wrap((_) async => data));
      await tester.pumpAndSettle();
      expect(find.byIcon(Icons.more_horiz), findsNothing);
      await openMenu(tester, 'Капсула c');
      expect(find.byType(PopupMenuItem<ChatCapsuleAction>), findsNothing);

      await openMenu(tester, 'Капсула a');
      expect(find.text('Опубликовать'), findsOneWidget);
      expect(find.text('В архив'), findsOneWidget);
      expect(find.text('Снять с публикации'), findsNothing);
      expect(find.text('Вернуть из архива'), findsNothing);
      await tester.tapAt(Offset.zero);
      await tester.pumpAndSettle();

      await openMenu(tester, 'Капсула b');
      expect(find.text('Снять с публикации'), findsOneWidget);
      expect(find.text('Вернуть из архива'), findsOneWidget);
      expect(find.text('Опубликовать'), findsNothing);
      expect(find.text('В архив'), findsNothing);
    },
  );

  testWidgets(
    'действие шлёт POST на путь с room_id, после 2xx список перезапрошен [AC:RL-chat-details-capsules/6]',
    (tester) async {
      for (final (label, action, status) in [
        ('Вернуть из архива', 'restore', 204),
      ]) {
        var loads = 0;
        final sent = <http.Request>[];
        await tester.pumpWidget(
          wrap((_) async {
            loads++;
            return capsules([
              row('c 1', {
                'publish': true,
                'unpublish': true,
                'archive': false,
                'restore': true,
              }),
            ]);
          }, runAction: mockRunner(sent, () => http.Response('', status))),
        );
        await tester.pumpAndSettle();
        expect(loads, 1);

        await openMenu(tester, 'Капсула c 1');
        await tester.tap(find.text(label));
        await tester.pumpAndSettle();

        expect(sent, hasLength(1), reason: action);
        final req = sent.single;
        expect(req.method, 'POST');
        expect(req.url.path, '/liza/chat-capsules/c%201/$action');
        expect(req.url.queryParameters, {'room_id': room.id});
        expect(req.headers['Authorization'], startsWith('Bearer '));
        expect(loads, 2, reason: 'после $status список перезапрошен');
        expect(find.byType(SnackBar), findsNothing);
        await tester.pumpWidget(const SizedBox());
      }
    },
  );

  testWidgets(
    'Панель показывает читаемые счётчики и открывает запись на выбранной секунде '
    '[AC:RL-chat-details-capsules/19]',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(320, 840));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final response = {
        'previews': [
          {
            'id': 'a',
            'summary': {
              'decisions': [
                for (var i = 1; i <= 13; i++)
                  {'text': 'Решение $i', 'ts': i + 96},
              ],
              'actions': [
                {'text': 'Задача'},
              ],
            },
            'materials': [
              {'text': 'Документ'},
            ],
            'files': ['Отчёт.pdf'],
          },
          {
            'id': 'b',
            'summary': {
              'theses': [
                {'text': 'Короткий тезис'},
              ],
            },
          },
        ],
      };
      room.client.httpClient = MockClient((req) async {
        expect(req.url.path, '/liza/chat-capsules/previews');
        expect(req.url.queryParametersAll['ids'], ['a', 'b']);
        expect(req.url.queryParameters['room_id'], room.id);
        return http.Response.bytes(utf8.encode(jsonEncode(response)), 200);
      });
      final target = room;
      String? opened;
      await tester.pumpWidget(
        wrap(
          (_) async => capsules([
            {
              ...row('a', {'archive': true}),
              'started_at': '2026-12-14T17:58:00',
              'duration_sec': 2640,
            },
            row('b'),
          ]),
          target: target,
          open: (_, _, _, path) async {
            opened = path;
          },
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Решение 1'), findsNothing);
      expect(find.text('Отчёт.pdf'), findsNothing);
      expect(find.byTooltip('Файлы (1)'), findsOneWidget);
      BoxDecoration counterDecoration(Finder button) {
        final box = find.descendant(
          of: button,
          matching: find.byType(DecoratedBox),
        );
        return tester.widget<DecoratedBox>(box).decoration as BoxDecoration;
      }

      for (final (section, glyph) in [
        ('decisions', Icons.check_circle_outline),
        ('actions', Icons.checklist_outlined),
        ('materials', Icons.link_outlined),
        ('files', Icons.attach_file),
        ('theses', Icons.notes_outlined),
      ]) {
        final button = find.byKey(ValueKey('capsule-notice-$section-toggle'));
        final icon = find.descendant(of: button, matching: find.byType(Icon));
        final count = find.descendant(of: button, matching: find.byType(Text));
        expect(tester.getRect(button).height, greaterThanOrEqualTo(34));
        expect(tester.getRect(icon).height, 15);
        expect(tester.widget<Icon>(icon).icon, glyph);
        expect(tester.widget<Text>(count).style!.fontSize, 12);
        expect(counterDecoration(button).color, isNull);
        expect(
          find.ancestor(of: icon, matching: find.byType(FittedBox)),
          findsNothing,
        );
      }
      tester.platformDispatcher.textScaleFactorTestValue = 1.4;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await tester.binding.setSurfaceSize(const Size(300, 840));
      await tester.pumpAndSettle();
      final decisions = tester.getRect(find.byTooltip('Решения (13)'));
      final files = tester.getRect(find.byTooltip('Файлы (1)'));
      expect(files.top, greaterThanOrEqualTo(decisions.bottom));
      expect(files.right, lessThanOrEqualTo(300));
      expect(tester.takeException(), isNull);
      tester.platformDispatcher.clearTextScaleFactorTestValue();
      await tester.binding.setSurfaceSize(const Size(320, 840));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Решения (13)'));
      await tester.pumpAndSettle();
      final selected = counterDecoration(
        find.byKey(const ValueKey('capsule-notice-decisions-toggle')),
      );
      expect(selected.color, isNull);
      expect((selected.border as Border).bottom.width, 2);
      expect(find.text('Решение 4'), findsOneWidget);
      expect(find.text('Решение 5'), findsNothing);
      await tester.tap(find.text('Показать ещё 9'));
      await tester.pumpAndSettle();
      expect(find.text('Решение 13'), findsOneWidget);
      await tester.tap(find.text('00:01:37'));
      await tester.pumpAndSettle();
      expect(Uri.parse(opened!).queryParameters, {
        'capsule': 'a',
        'room': target.id,
        't': '97',
      });
      await tester.tap(find.byTooltip('Артефакты (1)'));
      await tester.pumpAndSettle();
      expect(find.text('Документ'), findsOneWidget);
      await tester.tap(find.byTooltip('Файлы (1)'));
      await tester.pumpAndSettle();
      expect(find.text('Отчёт.pdf'), findsOneWidget);
      await tester.tap(find.byTooltip('Тезисы (1)'));
      await tester.pumpAndSettle();
      expect(find.text('Отчёт.pdf'), findsNothing);
      expect(find.text('Короткий тезис'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
    variant: const TargetPlatformVariant({
      TargetPlatform.android,
      TargetPlatform.iOS,
      TargetPlatform.windows,
      TargetPlatform.macOS,
    }),
  );

  test(
    'разбор published: отметка только при настоящем true [AC:RL-chat-details-capsules/12]',
    () {
      final data = capsules([
        {'id': 'a', 'title': 'A', 'published': true},
        {'id': 'b', 'title': 'B', 'published': false},
        {'id': 'c', 'title': 'C'},
        {'id': 'd', 'title': 'D', 'published': 'true'},
      ]);
      expect(data.items.map((c) => c.published), [true, false, false, false]);
    },
  );

  testWidgets(
    'свои записи и зеркала без подписей источников и лишних разделителей '
    '[AC:RL-chat-details-capsules/12]',
    (tester) async {
      Future<void> showRows(List<Map<String, dynamic>> rows) async {
        await tester.pumpWidget(const SizedBox());
        await tester.pumpWidget(wrap((_) async => capsules(rows)));
        await tester.pumpAndSettle();
        for (final row in rows) {
          expect(find.text(row['title'] as String), findsOneWidget);
        }
        for (final source in [
          'публиковано',
          'В чате',
          'В папке',
          'Другой чат',
          'Чужая папка',
        ]) {
          expect(find.textContaining(source), findsNothing);
          expect(find.byTooltip(RegExp(source)), findsNothing);
        }
        expect(find.byIcon(Icons.folder_outlined), findsNothing);
        expect(find.byIcon(Icons.chat_bubble_outline), findsNothing);
      }

      await showRows([
        {
          ...row('a', null, true),
          'started_at': '2026-12-23T12:30:00',
          'duration_sec': 900,
        },
        row('b'),
        {
          ...row('c', null, true),
          'mirror': true,
          'origin': {'type': 'folder'},
          'duration_sec': 1800,
        },
      ]);
      expect(find.text('23.12, 12:30 · 15 мин'), findsOneWidget);
      expect(find.text('30 мин'), findsOneWidget);
      expect(find.byIcon(Icons.more_horiz), findsNothing);
      expect(
        tester
            .widget<ListTile>(find.widgetWithText(ListTile, 'Капсула b'))
            .subtitle,
        isNull,
      );

      await showRows([
        {
          ...row('d'),
          'mirror': true,
          'origin': {'type': 'room', 'name': 'Другой чат'},
          'started_at': '2026-12-14T11:10:00',
        },
        {
          ...row('e'),
          'mirror': true,
          'origin': {'type': 'folder', 'name': 'Чужая папка'},
          'duration_sec': 0,
        },
      ]);
      expect(find.text('14.12, 11:10'), findsOneWidget);
      expect(
        tester
            .widget<ListTile>(find.widgetWithText(ListTile, 'Капсула e'))
            .subtitle,
        isNull,
      );
    },
    variant: const TargetPlatformVariant({
      TargetPlatform.android,
      TargetPlatform.iOS,
      TargetPlatform.windows,
      TargetPlatform.macOS,
    }),
  );

  testWidgets(
    'публикация и снятие с публикации различаются цветом [AC:RL-chat-details-capsules/13]',
    (tester) async {
      final data = capsules([
        row('a', {'publish': true, 'unpublish': true}),
      ]);
      await tester.pumpWidget(wrap((_) async => data));
      await tester.pumpAndSettle();
      await openMenu(tester, 'Капсула a');
      final scheme = Theme.of(
        tester.element(find.text('Опубликовать')),
      ).colorScheme;
      Color? colorOf(String label) =>
          tester.widget<Text>(find.text(label)).style?.color;
      expect(colorOf('Опубликовать'), scheme.primary);
      expect(colorOf('Снять с публикации'), scheme.error);
      expect(colorOf('Опубликовать'), isNot(colorOf('Снять с публикации')));
    },
  );

  testWidgets(
    '«В архив» — только после подтверждения [AC:RL-chat-details-capsules/7]',
    (tester) async {
      final sent = <http.Request>[];
      await tester.pumpWidget(
        wrap(
          (_) async => capsules([
            row('a', {
              'publish': false,
              'unpublish': false,
              'archive': true,
              'restore': false,
            }),
          ]),
          runAction: mockRunner(sent, () => http.Response('', 204)),
        ),
      );
      await tester.pumpAndSettle();

      await openMenu(tester, 'Капсула a');
      await tester.tap(find.text('В архив'));
      await tester.pumpAndSettle();
      expect(find.text('Переместить капсулу в архив?'), findsOneWidget);
      await tester.tap(find.text('Отмена'));
      await tester.pumpAndSettle();
      expect(sent, isEmpty);

      await openMenu(tester, 'Капсула a');
      await tester.tap(find.text('В архив'));
      await tester.pumpAndSettle();
      expect(find.text('Переместить капсулу в архив?'), findsOneWidget);
      await tester.tap(find.text('В архив').last);
      await tester.pumpAndSettle();
      expect(sent.single.url.path, '/liza/chat-capsules/a/archive');
    },
  );

  testWidgets(
    'пока запрос идёт, меню заблокировано [AC:RL-chat-details-capsules/7]',
    (tester) async {
      var calls = 0;
      final gate = Completer<ChatCapsuleActionResult>();
      await tester.pumpWidget(
        wrap(
          (_) async => capsules([
            row('a', {
              'publish': false,
              'unpublish': false,
              'archive': false,
              'restore': true,
            }),
          ]),
          runAction: (_, _, _) {
            calls++;
            return gate.future;
          },
        ),
      );
      await tester.pumpAndSettle();
      await openMenu(tester, 'Капсула a');
      await tester.tap(find.text('Вернуть из архива'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byIcon(Icons.more_horiz), findsNothing);
      await tester.longPress(find.text('Капсула a'));
      await tester.pump();
      expect(find.text('Вернуть из архива'), findsNothing);
      expect(calls, 1);
      gate.complete(const ChatCapsuleActionResult(ChatCapsuleActionStatus.ok));
      await tester.pumpAndSettle();
      await openMenu(tester, 'Капсула a');
      expect(find.text('Вернуть из архива'), findsOneWidget);
    },
  );

  testWidgets(
    'ошибки — SnackBar: 403 «нет прав», 503 «недоступен», 409 detail [AC:RL-chat-details-capsules/8]',
    (tester) async {
      for (final (status, body, text) in [
        (403, '{"code":"forbidden","detail":"x"}', 'Недостаточно прав'),
        (503, '', 'Сервис капсул недоступен'),
        (502, 'Bad Gateway', 'Сервис капсул недоступен'),
        (
          409,
          '{"detail":"Капсула уже опубликована"}',
          'Капсула уже опубликована',
        ),
        (404, 'not json', 'Ой, что-то пошло не так…'),
      ]) {
        var loads = 0;
        await tester.pumpWidget(
          wrap(
            (_) async {
              loads++;
              return capsules([
                row('a', {
                  'publish': false,
                  'unpublish': false,
                  'archive': false,
                  'restore': true,
                }),
              ]);
            },
            runAction: mockRunner(
              [],
              () => http.Response.bytes(utf8.encode(body), status),
            ),
          ),
        );
        await tester.pumpAndSettle();
        await openMenu(tester, 'Капсула a');
        await tester.tap(find.text('Вернуть из архива'));
        await tester.pumpAndSettle();
        expect(find.text(text), findsOneWidget, reason: '$status');
        expect(loads, 1, reason: 'на ошибке список не перезапрашиваем');
        await tester.pumpWidget(const SizedBox());
        await tester.pumpAndSettle();
      }
    },
  );

  testWidgets(
    '409 с detail-объектом: no_folder — про папку, иной code — message, без message — общий [AC:RL-chat-details-capsules/10]',
    (tester) async {
      for (final (body, text) in [
        ('{"detail":{"code":"no_folder"}}', 'У чата нет папки для публикации'),
        (
          '{"detail":{"code":"no_folder","message":"No main folder"}}',
          'У чата нет папки для публикации',
        ),
        (
          '{"detail":{"code":"already_published","message":"Уже в папке"}}',
          'Уже в папке',
        ),
        ('{"detail":{"code":"other"}}', 'Ой, что-то пошло не так…'),
        ('{"detail":{"message":42}}', 'Ой, что-то пошло не так…'),
      ]) {
        var loads = 0;
        await tester.pumpWidget(
          wrap(
            (_) async {
              loads++;
              return capsules([
                row('a', {
                  'publish': false,
                  'unpublish': false,
                  'archive': false,
                  'restore': true,
                }),
              ]);
            },
            runAction: mockRunner(
              [],
              () => http.Response.bytes(utf8.encode(body), 409),
            ),
          ),
        );
        await tester.pumpAndSettle();
        await openMenu(tester, 'Капсула a');
        await tester.tap(find.text('Вернуть из архива'));
        await tester.pumpAndSettle();
        expect(find.text(text), findsOneWidget, reason: body);
        expect(loads, 1, reason: 'на ошибке список не перезапрашиваем');
        await tester.pumpWidget(const SizedBox());
        await tester.pumpAndSettle();
      }
    },
  );

  testWidgets(
    'новые тела 2xx не разбираются — список перезапрошен; лишние ключи строки не мешают [AC:RL-chat-details-capsules/11]',
    (tester) async {
      Map<String, dynamic> richRow() => {
        'id': 'a',
        'title': 'Капсула a',
        'published': true,
        'folders': [
          {'id': 'f1', 'title': 'Основная'},
        ],
        'actions': {
          'publish': true,
          'unpublish': true,
          'archive': true,
          'restore': true,
          'unbind': true,
        },
      };
      final parsed = capsules([richRow()]);
      expect(parsed.items.single.actions, {
        ChatCapsuleAction.publish,
        ChatCapsuleAction.unpublish,
        ChatCapsuleAction.archive,
        ChatCapsuleAction.restore,
      });

      for (final (label, body) in [
        // «Опубликовать»/«Снять с публикации» открывают мини-апп, не POST.
        (
          'В архив',
          '{"id":"a","archived":true,"archived_at":"2026-11-13T10:00:00Z","purge_at":"2026-12-13T10:00:00Z"}',
        ),
        (
          'Вернуть из архива',
          '{"id":"a","archived":false,"archived_at":null,"purge_at":null}',
        ),
      ]) {
        var loads = 0;
        final sent = <http.Request>[];
        await tester.pumpWidget(
          wrap(
            (_) async {
              loads++;
              return capsules([richRow()]);
            },
            runAction: mockRunner(
              sent,
              () => http.Response.bytes(utf8.encode(body), 200),
            ),
          ),
        );
        await tester.pumpAndSettle();
        await openMenu(tester, 'Капсула a');
        // Ровно четыре пункта: unbind клиент не показывает.
        expect(find.byType(PopupMenuItem<ChatCapsuleAction>), findsNWidgets(4));
        await tester.tap(find.text(label));
        await tester.pumpAndSettle();
        if (label == 'В архив') {
          await tester.tap(find.text('В архив').last);
          await tester.pumpAndSettle();
        }
        expect(sent, hasLength(1), reason: label);
        expect(loads, 2, reason: '$label: после 2xx список перезапрошен');
        expect(find.byType(SnackBar), findsNothing, reason: label);
        await tester.pumpWidget(const SizedBox());
        await tester.pumpAndSettle();
      }
    },
  );
}

// ledger:RL-chat-details-capsules
import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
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
    await tester.tap(
      find.descendant(
        of: find.widgetWithText(ListTile, title),
        matching: find.byIcon(Icons.more_horiz),
      ),
    );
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
      expect(find.text('Планёрка 5'), findsOneWidget);
      // Больше пяти не показываем — остальные в мини-аппе.
      expect(find.text('Планёрка 6'), findsNothing);
      expect(find.text('Все капсулы чата (7)'), findsOneWidget);
      expect(find.textContaining('36 мин'), findsNWidgets(5));
    },
  );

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

  testWidgets(
    'зеркало подписано источником и без меню; капсула в обработке не открывается',
    (tester) async {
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
      expect(find.text('Prodamus ID'), findsOneWidget);
      expect(find.byIcon(Icons.folder_outlined), findsOneWidget);
      expect(find.byIcon(Icons.more_horiz), findsNothing);
      expect(find.text('Обрабатывается'), findsOneWidget);
      final processing = tester.widget<ListTile>(
        find.widgetWithText(ListTile, 'В обработке'),
      );
      expect(processing.onTap, isNull);
    },
  );

  testWidgets(
    'показывает части, срок повтора и свежую ошибку при открытии [AC:RL-chat-details-capsules/14]',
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
      expect(find.textContaining('Повторим в 16:24'), findsOneWidget);

      await tester.pumpWidget(const SizedBox());
      state = 'failed';
      await tester.pumpWidget(wrap((_) async => roomRows()));
      await tester.pumpAndSettle();
      expect(find.text('Ошибка обработки'), findsOneWidget);
      expect(
        find.textContaining('Распознавание временно недоступно'),
        findsOneWidget,
      );
      expect(find.textContaining('WriteTimeout'), findsNothing);
      expect(find.widgetWithText(TextButton, 'Повторить'), findsNothing);
    },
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
        row('d'),
      ]);
      await tester.pumpWidget(wrap((_) async => data));
      await tester.pumpAndSettle();
      // Меню только у капсул, где есть хоть одно действие; старый сервер — без меню.
      expect(find.byIcon(Icons.more_horiz), findsNWidgets(2));
      for (final t in ['Капсула c', 'Капсула d']) {
        expect(
          find.descendant(
            of: find.widgetWithText(ListTile, t),
            matching: find.byIcon(Icons.more_horiz),
          ),
          findsNothing,
        );
      }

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
    'отметка публикации есть у каждой капсулы [AC:RL-chat-details-capsules/12]',
    (tester) async {
      await tester.pumpWidget(
        wrap((_) async => capsules([row('a', null, true), row('b')])),
      );
      await tester.pumpAndSettle();
      // Слово в обоих состояниях: цвет только дублирует его.
      expect(find.text('Опубликовано'), findsOneWidget);
      expect(find.text('Не опубликовано'), findsOneWidget);
    },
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
      expect(calls, 1);
      gate.complete(const ChatCapsuleActionResult(ChatCapsuleActionStatus.ok));
      await tester.pumpAndSettle();
      expect(find.byIcon(Icons.more_horiz), findsOneWidget);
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

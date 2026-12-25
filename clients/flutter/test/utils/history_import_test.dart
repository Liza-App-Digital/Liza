import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

import 'package:flutter_test/flutter_test.dart';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:matrix/encryption.dart';
import 'package:matrix/encryption/utils/session_key.dart';
import 'package:matrix/matrix.dart';
import 'package:matrix/src/models/timeline_chunk.dart';
import 'package:vodozemac/vodozemac.dart' as vod;

import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/history_import/history_import_capsules.dart';
import 'package:liza/pages/history_import/history_import_dialog.dart';
import 'package:liza/pages/history_import/history_import_options.dart';
import 'package:liza/pages/history_import/history_import_review.dart';
import 'package:liza/utils/history_import.dart';
import 'package:liza/utils/matrix_sdk_extensions/history_import_event.dart';

const _sourceId = '!source:example.test';
const _targetId = '!target:example.test';
const _local = '@anna:example.test';
const _absent = '@boris:example.test';
const _otherAbsent = '@clara:example.test';
const _operationId = 'c801d499-b32d-4125-aaaa-57527db6a756';
const _digest =
    'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad';
const _cryptoLibrary = String.fromEnvironment('LIZA_VODOZEMAC_TEST_LIBRARY');

final _day = DateTime(2026, 9, 12);
final _yesterday = DateTime(2026, 9, 11, 23, 59, 59, 999);
final _lastMillisecond = DateTime(2026, 9, 12, 23, 59, 59, 999);
final _tomorrow = DateTime(2026, 9, 13);

void main() {
  setUpAll(() async {
    if (_cryptoLibrary.isNotEmpty && !vod.isInitialized()) {
      await vod.init(libraryPath: _cryptoLibrary, wasmPath: _cryptoLibrary);
    }
  });

  test('готовит шифрованную копию для обычной федеративной группы', () async {
    final api = _Fixture(
      userId: _local,
      encryption: _ImportEncryption(),
      checkOverrides: const {
        'target_encrypted': true,
        'federated_copy': true,
        'audience': [
          {'user_id': _local, 'display_name': 'Анна'},
          {'user_id': '@guest:other.test', 'display_name': 'Гость'},
        ],
      },
    );
    api.addPickerRoom(_targetId, 'Обычная группа');
    api.pages[null] = _page('start', [_text(r'$first', _day)]);

    final plan = await api.preflight();

    expect(api.client.getRoomById(_targetId)!.encrypted, isFalse);
    expect(plan.check.targetEncrypted, isTrue);
    expect(plan.check.audience.map((member) => member.userId), [
      _local,
      '@guest:other.test',
    ]);
    expect(plan.canStart, isTrue);
  });

  test('расшифровывает старую копию в контексте обычной группы', () async {
    final encryption = _ImportEncryption();
    final api = _Fixture(userId: _local, encryption: encryption);
    final imported = Event(
      eventId: r'$copy',
      room: api.target,
      senderId: '@guest:other.test',
      originServerTs: _day,
      type: EventTypes.Encrypted,
      content: {
        historyImportEventKey: {
          'operation_id': _operationId,
          'kind': 'event',
          'mode': 'timeline',
        },
      },
    );
    final ordinary = Event(
      eventId: r'$ordinary',
      room: api.target,
      senderId: _local,
      originServerTs: _day,
      type: EventTypes.Message,
      content: {'msgtype': 'm.text', 'body': 'обычная переписка'},
    );
    final timeline = Timeline(
      room: api.target,
      chunk: TimelineChunk(events: [ordinary, imported], nextBatch: 'context'),
    );
    addTearDown(timeline.cancelSubscriptions);

    expect(await timeline.decryptHistoryCopies(), isTrue);
    expect(timeline.events.first, same(ordinary));
    expect(timeline.events.last.body, 'расшифрованная копия');
    expect(timeline.events.last.historyImport?.operationId, _operationId);
    expect(encryption.decodedIds, [imported.eventId]);
    expect(await timeline.decryptHistoryCopies(), isFalse);
  });

  Future<void> pumpImport(WidgetTester tester, _Fixture api, Size size) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(platform: TargetPlatform.macOS),
        locale: const Locale('ru'),
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => HistoryImportDialog.open(context, api.target),
              child: const Text('Проверить импорт'),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> tapAndWait(
    WidgetTester tester,
    Finder finder, {
    Duration timeout = const Duration(seconds: 3),
    Future<void> Function()? afterTap,
  }) async {
    await tester.runAsync(() async {
      await tester.tap(finder);
      await afterTap?.call();
      final deadline = DateTime.now().add(timeout);
      do {
        await tester.pump(const Duration(milliseconds: 16));
        if (find.byType(LinearProgressIndicator).evaluate().isEmpty &&
            find.byType(CircularProgressIndicator).evaluate().isEmpty) {
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 10));
      } while (DateTime.now().isBefore(deadline));
    });
    await tester.pumpAndSettle();
  }

  // AC:RL-private-history-import/57
  for (final width in [320.0, 960.0]) {
    testWidgets(
      'Память Лизы — импорт в один клик и дозагрузка на ширине $width',
      (tester) async {
        final api = _Fixture(userId: _local);
        final message = _text(r'$first', _day);
        await tester.runAsync(() async {
          api.addPickerRoom(_sourceId, 'Архив');
          api.addPickerRoom(_targetId, 'Цель');
        });
        api.pages[null] = _page('end', [message]);
        api.forwardPages[null] = _page('start', [message]);
        api.events[r'$first'] = message;
        final statements = <String>[];
        api.memoryRequest = (request) async {
          final last = request.url.pathSegments.last;
          if (last == 'memory') {
            expect(request.method, 'GET');
            return api._json({
              'operations': [
                if (api.operation?['completed'] == true)
                  api.operation!['operation_id'],
              ],
              'excluded': 0,
            });
          }
          statements.add(request.method);
          expect(api.operation?['completed'], true);
          if (request.method == 'GET') {
            return api._json({
              'total': 1,
              'events': [
                {...message, 'room_id': _targetId, 'event_id': r'$copied'},
              ],
            });
          }
          expect(jsonDecode(request.body), {
            'confirmed': true,
            'messages': [
              {'event_id': r'$copied', 'kind': 'text', 'text': 'сообщение'},
            ],
          });
          return api._json(
            statements.length == 2
                ? {'added': 1, 'existing': 0}
                : {'added': 0, 'existing': 1},
          );
        };
        await pumpImport(tester, api, Size(width, 630));
        await tapAndWait(tester, find.text('Проверить импорт'));
        await tapAndWait(tester, find.text('Выбрать чат'));
        await tapAndWait(tester, find.text('Архив'));
        await tapAndWait(tester, find.text('Далее'));
        // AC:RL-private-history-import/60
        expect(find.byType(SwitchListTile), findsNothing);
        expect(find.text('Разрешить доступ'), findsNothing);
        expect(
          find.textContaining('в память Лизы').hitTestable(),
          findsOneWidget,
        );
        expect(statements, isEmpty);
        await tapAndWait(
          tester,
          find.bySemanticsIdentifier('history-import-confirm'),
        );
        // AC:RL-private-history-import/61
        expect(statements, ['GET', 'POST']);
        expect(find.byType(AlertDialog), findsNothing);
        expect(find.textContaining('Добавлено в поиск — 1'), findsOneWidget);
        final writes = List.of(api.writeCalls);
        final again = find.byKey(const ValueKey('history-memory-load'));
        expect(again, findsNothing);
        await tapAndWait(tester, find.byIcon(Icons.close));
        await tapAndWait(tester, find.text('Проверить импорт'));
        expect(statements, ['GET', 'POST']);
        await tester.ensureVisible(again);
        await tapAndWait(tester, again);
        expect(find.text('Разрешить доступ'), findsOneWidget);
        await tapAndWait(tester, find.text('Отмена'));
        expect(statements.length, 2);
        await tapAndWait(tester, again);
        await tapAndWait(tester, find.text('Разрешить доступ'));
        expect(statements.length, 4);
        expect(api.writeCalls, writes);
        expect(find.textContaining('Уже было — 1'), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );
  }

  _Fixture interruptedImport() {
    final api = _Fixture(userId: _local);
    api.operation = api.descriptor({
      'operation_id': _operationId,
      'source_room_id': _sourceId,
      'mode': 'timeline',
      'target_encrypted': true,
      'federated_copy': true,
      'audience': [_local],
      'copied_event_ids': [r'$copied'],
      'items': [
        {
          'event_id': r'$first',
          'type': 'm.room.message',
          'media': <String, Object?>{},
        },
      ],
    })..['next_index'] = 1;
    return api;
  }

  // AC:RL-private-history-import/62
  testWidgets(
    'Память Лизы — продолжение ждёт проверки и передаёт только текущую копию',
    (tester) async {
      final api = interruptedImport();
      late final Completer<http.Response> index;
      final requests = <String>[];
      api.memoryRequest = (request) async {
        final id = request.url.pathSegments.last;
        if (id == 'memory') {
          index = Completer<http.Response>();
          return index.future;
        }
        requests.add('${request.method} $id');
        expect(api.operation?['completed'], true);
        if (request.method == 'GET') {
          return api._json({
            'total': 1,
            'events': [
              {..._text(r'$copied', _day), 'room_id': _targetId},
            ],
          });
        }
        return api._json({'added': 1, 'existing': 0});
      };
      await pumpImport(tester, api, const Size(390, 630));
      await tapAndWait(
        tester,
        find.text('Проверить импорт'),
        afterTap: () async {
          await tester.pump();
          await Future<void>.delayed(Duration.zero);
          await tester.pump(const Duration(milliseconds: 400));
          expect(api.operationStatusQueries, [true]);
          expect(find.text('Продолжить импорт').hitTestable(), findsNothing);
          index.complete(
            api._json({
              'operations': ['previous'],
              'excluded': 0,
            }),
          );
        },
      );
      expect(requests, isEmpty);
      expect(
        find.textContaining('в память Лизы').hitTestable(),
        findsOneWidget,
      );
      await tapAndWait(tester, find.text('Продолжить импорт'));
      expect(requests, ['GET $_operationId', 'POST $_operationId']);
      expect(find.textContaining('Добавлено в поиск — 1'), findsOneWidget);
      expect(api.writeCalls.single, endsWith('/finish'));
      expect(tester.takeException(), isNull);
    },
  );

  // AC:RL-private-history-import/63
  for (final encrypted in [true, false]) {
    testWidgets(
      'Память Лизы — обычный импорт без доступа, шифрование группы $encrypted',
      (tester) async {
        final api = interruptedImport();
        if (encrypted) {
          await tester.runAsync(() async {
            api.target.setState(
              StrippedStateEvent(
                type: EventTypes.Encryption,
                stateKey: '',
                senderId: _local,
                content: {'algorithm': AlgorithmTypes.megolmV1AesSha2},
              ),
              notifyRoomState: false,
            );
          });
        }
        final paths = <String>[];
        api.memoryRequest = (request) async {
          paths.add(request.url.pathSegments.last);
          return api._json({'errcode': 'LIZA_IMPORT_UNAVAILABLE'}, status: 403);
        };
        await pumpImport(tester, api, const Size(320, 570));
        await tapAndWait(tester, find.text('Проверить импорт'));
        expect(find.textContaining('в память Лизы'), findsNothing);
        await tapAndWait(tester, find.text('Продолжить импорт'));
        expect(find.text('История импортирована'), findsOneWidget);
        expect(paths, encrypted ? <String>[] : ['memory']);
        expect(find.byKey(const ValueKey('history-memory-load')), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets(
    'Память Лизы — сбой после импорта допускает повтор без записи в чат',
    (tester) async {
      final api = interruptedImport();
      var attempts = 0;
      api.memoryRequest = (request) async {
        if (request.url.pathSegments.last == 'memory') {
          return api._json({'operations': <String>[], 'excluded': 0});
        }
        if (request.method == 'GET') {
          return api._json({
            'total': 1,
            'events': [
              {..._text(r'$copied', _day), 'room_id': _targetId},
            ],
          });
        }
        attempts++;
        if (attempts == 1) {
          return api._json({'errcode': 'LIZA_IMPORT_UNAVAILABLE'}, status: 403);
        }
        return api._json({'added': 0, 'existing': 1});
      };
      await pumpImport(tester, api, const Size(390, 730));
      await tapAndWait(tester, find.text('Проверить импорт'));
      await tapAndWait(tester, find.text('Продолжить импорт'));
      expect(find.text('История импортирована'), findsOneWidget);
      expect(
        find.textContaining('Загрузка в память не завершена'),
        findsOneWidget,
      );
      expect(attempts, 1);
      await tapAndWait(
        tester,
        find.byKey(const ValueKey('history-memory-load')),
      );
      await tapAndWait(tester, find.text('Разрешить доступ'));
      expect(attempts, 2);
      expect(find.textContaining('Уже было — 1'), findsOneWidget);
      expect(api.writeCalls.single, endsWith('/finish'));
      expect(tester.takeException(), isNull);
    },
  );

  test(
    'Память Лизы — три импорта, страницы, правки и пропавшие ключи',
    () async {
      final api = _Fixture();
      final ids = [
        _operationId,
        '${_operationId.substring(0, 35)}1',
        '${_operationId.substring(0, 35)}2',
      ];
      final received = <Map<String, dynamic>>[];
      final pages = <String>[];
      api.memoryRequest = (request) async {
        final op = request.url.pathSegments.last;
        if (op == 'memory') {
          return api._json({'operations': ids, 'excluded': 0});
        }
        if (request.method == 'POST') {
          final data = jsonDecode(request.body) as Map<String, dynamic>;
          final batch = (data['messages'] as List).cast<Map<String, dynamic>>();
          expect(batch.length, lessThanOrEqualTo(30));
          received.addAll(batch);
          return api._json({'added': batch.length, 'existing': 0});
        }
        final start = int.parse(request.url.queryParameters['from']!);
        pages.add('$op/$start');
        final events = op == ids.first
            ? [
                for (var i = 0; i < 100; i++) _text('\$row$i', _day),
                _text(
                  r'$edit',
                  _day,
                  extra: {
                    'm.relates_to': {
                      'rel_type': 'm.replace',
                      'event_id': r'$row0',
                    },
                    'm.new_content': {
                      'msgtype': 'm.text',
                      'body': 'Новая версия',
                    },
                  },
                ),
                _reaction(r'$like', _local, '🔥'),
                _encrypted(r'$lost', 'no-key', 'opaque'),
              ]
            : [
                _text(
                  '\$$op',
                  _day,
                  extra: {
                    'msgtype': 'm.image',
                    'body': 'Подпись',
                    'file': {'key': 'private'},
                  },
                ),
              ];
        return api._json({
          'total': events.length,
          'next': events.length - start > 100 ? 100 : null,
          'events': [
            for (final e in events.skip(start).take(100))
              {...e, 'room_id': _targetId},
          ],
        });
      };
      final index = await api.service.memoryIndex(api.target);
      await expectLater(
        api.service.shareWithMemory(
          api.target,
          operations: index.operations,
          confirmed: false,
        ),
        throwsA(_failure('LIZA_IMPORT_NOT_ALLOWED')),
      );
      expect(pages, isEmpty);
      final result = await api.service.shareWithMemory(
        api.target,
        operations: [...index.operations, ids.first],
        confirmed: true,
      );
      expect((result.added, result.existing, result.skipped), (102, 0, 1));
      expect(pages.length, 4);
      expect(received.first, {
        'event_id': r'$row0',
        'edit_id': r'$edit',
        'text': 'Новая версия',
        'kind': 'text',
      });
      expect(received.last['kind'], 'photo');
      expect(jsonEncode(received), isNot(contains('private')));
      expect(api.writeCalls, isEmpty);
    },
  );

  test(
    'Память Лизы — расшифровка копии в обычной группе с настоящим Megolm',
    () async {
      final keys = _DeviceKeyManager();
      final api = _Fixture(encryption: _ImportEncryption(keys));
      final session = vod.GroupSession();
      keys.sessions['$_targetId|${session.sessionId}'] = _storedKey(
        session.toInbound(),
      );
      final cipher = session.encrypt(
        jsonEncode({
          'room_id': _targetId,
          'type': EventTypes.Message,
          'content': {
            'msgtype': 'm.text',
            'body': 'Проверка ключа',
            'secret': 'не передавать',
          },
        }),
      );
      final encrypted = _encrypted(r'$cipher', session.sessionId, cipher)
        ..['room_id'] = _targetId;
      api.memoryRequest = (request) async {
        if (request.method == 'GET') {
          return api._json({
            'total': 1,
            'events': [encrypted],
          });
        }
        expect(jsonDecode(request.body), {
          'confirmed': true,
          'messages': [
            {'event_id': r'$cipher', 'text': 'Проверка ключа', 'kind': 'text'},
          ],
        });
        return api._json({'added': 1, 'existing': 0});
      };
      final result = await api.service.shareWithMemory(
        api.target,
        operations: [_operationId],
        confirmed: true,
      );
      expect(result.added, 1);
      expect(api.eventReads, isEmpty);
    },
    skip: _cryptoLibrary.isEmpty
        ? 'Укажите LIZA_VODOZEMAC_TEST_LIBRARY'
        : false,
  );

  test(
    'Память Лизы — повтор истории из 4907 зашифрованных событий за три импорта',
    () async {
      final keys = _DeviceKeyManager();
      final api = _Fixture(encryption: _ImportEncryption(keys));
      final operations = <String, List<Map<String, Object?>>>{};
      final archived = <String, String>{};
      var sessions = 0;
      for (final (n, count) in [4860, 40, 7].indexed) {
        final events = <Map<String, Object?>>[];
        operations['${_operationId.substring(0, 35)}$n'] = events;
        late vod.GroupSession session;
        for (var i = 0; i < count; i++) {
          if (i % 100 == 0) {
            session = vod.GroupSession();
            keys.sessions['$_targetId|${session.sessionId}'] = _storedKey(
              session.toInbound(),
            );
            sessions++;
          }
          final edit = n == 0 && i >= 4411 && i < 4542;
          final reaction = n == 0 && i >= 4542;
          final id = '\$event-$n-$i';
          final encrypted = _encrypted(
            id,
            session.sessionId,
            session.encrypt(
              jsonEncode({
                'room_id': _targetId,
                'type': reaction ? EventTypes.Reaction : EventTypes.Message,
                'content': reaction
                    ? {
                        'm.relates_to': {
                          'rel_type': 'm.annotation',
                          'event_id': r'$event-0-0',
                          'key': '👍',
                        },
                      }
                    : {
                        'msgtype': 'm.text',
                        'body': 'Текст $id',
                        if (edit)
                          'm.new_content': {
                            'msgtype': 'm.text',
                            'body': 'Правка $i',
                          },
                      },
              }),
            ),
          )..['room_id'] = _targetId;
          if (edit) {
            (encrypted['content'] as Map<String, Object?>)['m.relates_to'] = {
              'rel_type': 'm.replace',
              'event_id': '\$event-0-${i - 4411}',
            };
          }
          events.add(encrypted);
        }
      }
      expect(sessions, 51);
      api.memoryRequest = (req) async {
        if (req.method == 'GET') {
          final events = operations[req.url.pathSegments.last]!;
          final start = int.parse(req.url.queryParameters['from']!);
          return api._json({
            'total': events.length,
            'events': events.skip(start).take(100).toList(),
            if (start + 100 < events.length) 'next': start + 100,
          });
        }
        final batch = (jsonDecode(req.body)['messages'] as List)
            .cast<Map<String, dynamic>>();
        final before = archived.length;
        for (final row in batch) {
          archived[row['event_id'] as String] = row['text'] as String;
        }
        final added = archived.length - before;
        return api._json({'added': added, 'existing': batch.length - added});
      };
      Future<HistoryMemoryResult> load() => api.service.shareWithMemory(
        api.target,
        operations: operations.keys.toList(),
        confirmed: true,
      );
      expect(await load(), (added: 4458, existing: 0, skipped: 0));
      expect(await load(), (added: 0, existing: 4458, skipped: 0));
      expect(archived[r'$event-0-0'], 'Правка 4411');
      expect(archived[r'$event-2-6'], r'Текст $event-2-6');
      expect(api.writeCalls, isEmpty);
      expect(api.mediaReads, isEmpty);
    },
    timeout: const Timeout(Duration(minutes: 3)),
    skip: _cryptoLibrary.isEmpty
        ? 'Укажите LIZA_VODOZEMAC_TEST_LIBRARY'
        : false,
  );

  // ledger:RL-history-import-source-picker
  for (final size in [const Size(320, 420), const Size(960, 600)]) {
    testWidgets('Длинный список источников на ширине ${size.width.toInt()}', (
      tester,
    ) async {
      final api = _Fixture(userId: _local);
      await tester.runAsync(() async {
        for (var index = 0; index < 80; index++) {
          api.addPickerRoom('!group-$index:example.test', 'Группа $index');
        }
        api.addPickerRoom(
          _sourceId,
          'Янтарный архив',
          encrypted: true,
          power: 0,
        );
        api.addPickerRoom('!member:example.test', 'Обычная группа', power: 0);
        api.addPickerRoom(
          '!channel:example.test',
          'Канал проекта',
          type: 'com.liza.channel',
        );
        api.addPickerRoom(_targetId, 'Целевая группа');
      });
      final events = [
        _text(r'$first', _day),
        _text(r'$outside', _day, sender: _absent),
      ];
      api.forwardPages[null] = _page('start', events);
      api.pages[null] = _page('end', events);

      await pumpImport(tester, api, size);
      await tapAndWait(tester, find.text('Проверить импорт'));
      // AC:RL-private-history-import/23
      expect(find.byType(CheckboxListTile), findsNothing);
      await tester.tap(find.text('Выбрать чат'));
      await tester.pumpAndSettle();

      final search = find.byType(TextField);
      expect(search, findsOneWidget);
      final scrollbars = find.byType(Scrollbar);
      final list = find.descendant(
        of: scrollbars.last,
        matching: find.byType(Scrollable),
      );
      expect(tester.widget<Scrollbar>(scrollbars.last).thumbVisibility, isTrue);
      final bounds = tester.getRect(list);
      expect(bounds.top, greaterThan(0));
      expect(bounds.bottom, lessThan(size.height));
      expect(find.text('Янтарный архив').hitTestable(), findsNothing);

      final position = tester.state<ScrollableState>(list).position;
      final trackpad = await tester.startGesture(
        bounds.center,
        kind: PointerDeviceKind.trackpad,
      );
      await trackpad.moveBy(const Offset(0, -160));
      await trackpad.moveBy(const Offset(0, -80));
      await trackpad.up();
      await tester.pumpAndSettle();
      expect(position.pixels, greaterThan(0));

      final beforeWheel = position.pixels;
      final lastRoom = find.text('Янтарный архив').hitTestable();
      for (var step = 0; step < 12 && lastRoom.evaluate().isEmpty; step++) {
        await tester.sendEventToBinding(
          PointerScrollEvent(
            kind: PointerDeviceKind.mouse,
            position: bounds.center,
            scrollDelta: const Offset(0, 560),
          ),
        );
        await tester.pumpAndSettle();
      }
      expect(position.pixels, greaterThan(beforeWheel));
      expect(lastRoom, findsOneWidget);

      Future<void> filter(String query) async {
        await tester.enterText(search, query);
        await tester.pumpAndSettle();
      }

      await filter('ЦЕЛЕВАЯ');
      expect(find.text('Ничего не найдено…'), findsOneWidget);
      await filter('КАНАЛ');
      expect(find.text('Ничего не найдено…'), findsOneWidget);

      await filter('ОБЫЧНАЯ');
      final memberRoom = find.widgetWithText(ListTile, 'Обычная группа');
      // AC:RL-history-import-source-picker/1
      expect(tester.widget<ListTile>(memberRoom).enabled, isTrue);

      await filter('ЯНТАРНЫЙ');
      await tapAndWait(tester, find.text('Янтарный архив'));
      expect(search, findsNothing);
      expect(find.text('Янтарный архив'), findsOneWidget);
      expect(find.text('С 12.09.2026'), findsOneWidget);
      expect(find.text('По 12.09.2026'), findsOneWidget);
      expect(api.pageReads, [null, null]);
      final next = find.widgetWithText(FilledButton, 'Далее');
      expect(tester.widget<FilledButton>(next).onPressed, isNotNull);
      await tapAndWait(tester, next);
      final review = tester.widget<HistoryImportReview>(
        find.byType(HistoryImportReview),
      );
      // AC:RL-private-history-import/6
      expect(review.plan.includeAbsent, isTrue);
      expect(review.plan.total, 2);
      expect(review.plan.range.hasDates, isFalse);
      expect(find.text('Импортировать доступные сообщения'), findsNothing);
      expect(tester.takeException(), isNull);
    });
  }

  for (final size in [const Size(320, 500), const Size(960, 680)]) {
    testWidgets(
      'Отдельная привязка капсул, отмена и повтор на ширине ${size.width}',
      (tester) async {
        final api = _Fixture(userId: _local);
        await tester.runAsync(() async {
          api.addPickerRoom(_sourceId, 'Совещания');
          api.addPickerRoom(_targetId, 'Целевая группа');
        });
        // Для переноса капсул достаточно выбрать источник. Недоступные сообщения не читаются.
        final events = [_encrypted(r'$locked', 'unavailable', 'opaque')];
        api.forwardPages[null] = _page('start', events);
        api.pages[null] = _page('end', events);
        final sent = <List<String>>[];
        final linked = {'old'};
        final rows = [
          for (final id in ['old', 'first', 'second', 'third', 'mirror'])
            {
              'id': id,
              'title': 'Встреча $id',
              'mirror': id == 'mirror',
              'started_at': _day.toUtc().toIso8601String(),
            },
        ];
        api.capsuleRequest = (request) async {
          expect(request.headers['authorization'], 'Bearer fixture-token');
          final room = request.url.queryParameters['room_id'];
          if (request.method == 'GET') {
            return api._json({
              'app_id': 'capsules',
              'capsules': room == _sourceId
                  ? rows
                  : rows.where((row) => linked.contains(row['id'])).toList(),
            });
          }
          expect(request.method, 'POST');
          expect(request.url.path, '/liza/chat-capsules/import');
          expect(room, _targetId);
          final data = jsonDecode(request.body) as Map;
          expect(data['source_room_id'], _sourceId);
          final ids = (data['capsule_ids'] as List).cast<String>();
          sent.add(ids);
          if (sent.length == 1) {
            linked.add(ids.first);
            return api._json({}, status: 502);
          }
          linked.addAll(ids);
          return api._json({'linked': ids});
        };
        await pumpImport(tester, api, size);
        await tapAndWait(tester, find.text('Проверить импорт'));
        await tester.tap(find.text('Выбрать чат'));
        await tester.pumpAndSettle();
        await tapAndWait(tester, find.text('Совещания'));
        final open = find.text('Перенести капсулы');
        await tester.ensureVisible(open);
        await tester.pumpAndSettle();
        await tapAndWait(tester, open);
        expect(find.text('Привязать (3)'), findsOneWidget);
        await tester.tap(find.text('Отмена'));
        await tester.pumpAndSettle();
        expect(sent, isEmpty);
        await tapAndWait(tester, open);
        await tester.scrollUntilVisible(
          find.text('Встреча third'),
          90,
          scrollable: find
              .descendant(
                of: find.byType(ListView),
                matching: find.byType(Scrollable),
              )
              .last,
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('Встреча third'));
        await tester.pumpAndSettle();
        await tapAndWait(tester, find.text('Привязать (2)'));
        expect(find.textContaining('Перенос не завершён'), findsOneWidget);
        await tapAndWait(tester, find.text('Обновить список'));
        await tapAndWait(tester, find.text('Привязать (1)'));
        // AC:RL-private-history-import/47
        expect(sent, [
          ['first', 'second'],
          ['second'],
        ]);
        expect(find.text('Капсулы привязаны к чату · 1'), findsOneWidget);
        expect(api.writeCalls, isEmpty);
        expect(api.eventReads, isEmpty);
        expect(api.pageReads, [null, null]);
        expect(tester.takeException(), isNull);
      },
    );
  }

  Future<void> pumpCapsules(
    WidgetTester tester,
    _Fixture api, {
    required HistoryImportRange range,
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('ru'),
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => showDialog<void>(
                context: context,
                builder: (_) => HistoryImportCapsules(
                  source: api.source,
                  target: api.target,
                  range: range,
                ),
              ),
              child: const Text('Выбрать встречи'),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tapAndWait(tester, find.text('Выбрать встречи'));
  }

  Future<void> tapInList(WidgetTester tester, String label) async {
    final finder = find.text(label);
    await tester.scrollUntilVisible(
      finder,
      90,
      scrollable: find.byType(Scrollable).last,
    );
    await tester.ensureVisible(finder);
    await tester.pumpAndSettle();
    await tester.tap(finder);
    await tester.pumpAndSettle();
  }

  for (final size in [const Size(320, 500), const Size(960, 680)]) {
    testWidgets(
      'Две папки дополняют 7 прямых капсул до 13, ширина ${size.width}',
      (tester) async {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        final api = _Fixture(userId: _local);
        final rows = [
          for (var i = 1; i <= 13; i++)
            {
              'id': 'meeting$i',
              'mirror': i > 7,
              'started_at': (i > 7 ? _yesterday : _day)
                  .toUtc()
                  .toIso8601String(),
              'published_to': [
                if (i <= 2 || i == 8) {'type': 'folder', 'id': 'rila'},
                if (i > 8) {'type': 'folder', 'id': 'launch'},
                {'type': 'folder', 'id': 'unrelated'},
              ],
            },
        ];
        final folders = [
          {
            'id': 'rila',
            'name': 'RILA',
            'is_primary': true,
            'can_link': true,
            'can_move_primary': true,
          },
          {'id': 'launch', 'name': 'Запуск', 'can_link': true},
        ];
        final posts = <Map>[];
        var moved = false;
        api.capsuleRequest = (request) async {
          final source = request.url.queryParameters['room_id'] == _sourceId;
          if (request.method == 'GET') {
            expect(
              request.url.queryParameters['import_side'],
              source ? 'source' : 'target',
            );
            return api._json({
              'app_id': 'capsules',
              'capsules': source || posts.isNotEmpty
                  ? rows
                  : rows.take(7).toList(),
              'folders': [
                if (source || posts.isNotEmpty)
                  for (final folder in folders)
                    {
                      ...folder,
                      'is_primary': folder['id'] == 'rila' && source != moved,
                    },
              ],
              'can_manage_folders': !source,
            });
          }
          expect(source, isFalse);
          final data = jsonDecode(request.body) as Map;
          posts.add(data);
          if (data.containsKey('move_primary_id')) {
            moved = true;
            return api._json({'primary_id': data['move_primary_id']});
          }
          return api._json({'linked_folders': data['folder_ids']});
        };
        await pumpCapsules(
          tester,
          api,
          range: HistoryImportRange(startDate: _day, endDate: _day),
        );
        expect(find.text('Папки исходного чата'), findsOneWidget);
        expect(
          tester.widget<FilledButton>(find.byType(FilledButton)).onPressed,
          isNull,
        );
        // AC:RL-private-history-import/55
        const title = 'Сделать «RILA» основной в целевом чате';
        await tapInList(tester, title);
        await tester.scrollUntilVisible(
          find.text('RILA'),
          90,
          scrollable: find.byType(Scrollable).last,
        );
        await tester.pumpAndSettle();
        expect(find.textContaining('Основная в исходном чате'), findsOneWidget);
        expect(
          find.textContaining('Новых капсул для чата · 1'),
          findsOneWidget,
        );
        expect(
          tester
              .widget<CheckboxListTile>(
                find.widgetWithText(CheckboxListTile, 'RILA'),
              )
              .value,
          isTrue,
        );
        await tapInList(tester, 'Запуск');
        // AC:RL-private-history-import/52
        expect(find.text('Всего новых капсул · 6'), findsOneWidget);
        await tapAndWait(tester, find.text('Далее'));
        expect(find.textContaining('текущим и будущим'), findsOneWidget);
        expect(find.textContaining('вне периода'), findsOneWidget);
        expect(find.textContaining('Управление перейдёт'), findsOneWidget);
        await tapAndWait(tester, find.text('Назад'));
        expect(posts, isEmpty);
        await tapAndWait(tester, find.text('Далее'));
        await tapAndWait(tester, find.text('Подтвердить перенос'));
        expect(posts, [
          {
            'source_room_id': _sourceId,
            'folder_ids': ['rila', 'launch'],
          },
          {
            'source_room_id': _sourceId,
            'move_primary_id': 'rila',
            'expected_primary_id': null,
          },
        ]);
        // AC:RL-private-history-import/56
        expect(find.textContaining('Привязано папок · 2'), findsOneWidget);
        expect(find.text('Все капсулы и папки совпадают'), findsOneWidget);
        expect(find.text('Капсулы за всё время · 13 из 13'), findsOneWidget);
        expect(find.text('Папки · 2 из 2'), findsOneWidget);
        expect(
          find.text('Основная папка в целевом чате · RILA'),
          findsOneWidget,
        );
        await tapAndWait(tester, find.text('Проверить ещё раз'));
        expect(find.text('Все капсулы и папки совпадают'), findsOneWidget);
        expect(find.byType(FilledButton), findsNothing);
        await tapAndWait(tester, find.text('Отмена'));
        await tapAndWait(tester, find.text('Выбрать встречи'));
        expect(find.text('Папки исходного чата'), findsNothing);
        expect(
          find.text('Все капсулы и папки доступны в целевом чате'),
          findsOneWidget,
        );
        expect(find.byType(FilledButton), findsNothing);
        expect(posts, hasLength(2));
        expect(api.writeCalls, isEmpty);
        expect(api.pageReads, isEmpty);
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets(
    'Уже связанная основная папка, конфликт, подтверждение и сохранение прежней',
    (tester) async {
      final api = _Fixture(userId: _local);
      var previous = 'Прежняя';
      var moved = false;
      final posts = <Map>[];
      api.capsuleRequest = (request) async {
        final source = request.url.queryParameters['room_id'] == _sourceId;
        if (request.method == 'GET') {
          return api._json({
            'app_id': 'capsules',
            'capsules': [],
            'folders': [
              {
                'id': 'rila',
                'name': 'RILA',
                'can_link': true,
                'is_primary': source != moved,
                'can_move_primary': true,
              },
              if (!source)
                {'id': previous, 'name': previous, 'is_primary': !moved},
            ],
            'can_manage_folders': true,
          });
        }
        final data = jsonDecode(request.body) as Map;
        posts.add(data);
        expect(data['move_primary_id'], 'rila');
        expect(data['expected_primary_id'], previous);
        expect(data.containsKey('folder_ids'), isFalse);
        if (posts.length == 1) {
          previous = 'Другая';
          return api._json({}, status: 409);
        }
        moved = true;
        return api._json({'primary_id': 'rila'});
      };
      await pumpCapsules(tester, api, range: const HistoryImportRange());
      for (final name in ['Прежняя', 'Другая']) {
        expect(
          tester.widget<CheckboxListTile>(find.byType(CheckboxListTile)).value,
          isFalse,
        );
        await tapInList(tester, 'Сделать «RILA» основной в целевом чате');
        await tapAndWait(tester, find.text('Далее'));
        expect(
          find.textContaining('«$name» в целевом чате станет дополнительной'),
          findsOneWidget,
        );
        await tapAndWait(tester, find.text('Подтвердить перенос'));
        if (posts.length == 1) {
          expect(find.textContaining('привязки изменились'), findsOneWidget);
          await tapAndWait(tester, find.text('Обновить список'));
        }
      }
      expect(posts, hasLength(2));
      expect(find.textContaining('папок 1. Они сохранены'), findsOneWidget);
      expect(find.text('Все капсулы и папки совпадают'), findsNothing);
      expect(find.text('Основная папка в целевом чате · RILA'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Можно добавить папку без права сменить основную, ложного совпадения нет',
    (tester) async {
      final api = _Fixture(userId: _local);
      var posts = 0;
      api.capsuleRequest = (request) async {
        final source = request.url.queryParameters['room_id'] == _sourceId;
        if (request.method == 'GET') {
          return api._json({
            'app_id': 'capsules',
            'capsules': [],
            'folders': [
              if (source || posts != 0)
                {
                  'id': 'folder',
                  'name': 'RILA',
                  'can_link': true,
                  'is_primary': source,
                  'can_move_primary': false,
                },
            ],
            'can_manage_folders': true,
          });
        }
        posts++;
        final data = jsonDecode(request.body) as Map;
        expect(data['folder_ids'], ['folder']);
        return api._json({
          'linked_folders': ['folder'],
        });
      };
      await pumpCapsules(tester, api, range: const HistoryImportRange());
      final option = find.widgetWithText(
        CheckboxListTile,
        'Сделать «RILA» основной в целевом чате',
      );
      expect(tester.widget<CheckboxListTile>(option).onChanged, isNull);
      await tapInList(tester, 'RILA');
      await tapAndWait(tester, find.text('Далее'));
      expect(find.textContaining('останется прежней'), findsOneWidget);
      await tapAndWait(tester, find.text('Привязать'));
      expect(posts, 1);
      expect(find.text('Папки · 1 из 1'), findsOneWidget);
      expect(find.text('Ожидалась основная папка «RILA»'), findsOneWidget);
      expect(find.text('Все капсулы и папки совпадают'), findsNothing);
    },
  );

  for (final variant in [
    'разные ID',
    'только публикация',
    'нет ответа',
    'изменился источник',
  ]) {
    testWidgets('Повторная сверка без записи, $variant', (tester) async {
      final api = _Fixture(userId: _local);
      var posts = 0;
      var reads = 0;
      api.capsuleRequest = (request) async {
        final source = request.url.queryParameters['room_id'] == _sourceId;
        if (request.method == 'GET') {
          reads++;
          if (posts > 0 && !source && reads <= 4 && variant == 'нет ответа') {
            return api._json({}, status: 502);
          }
          return api._json({
            'app_id': 'capsules',
            'can_manage_folders': true,
            'folders': [],
            'capsules': [
              if (source || posts != 0)
                {
                  'id': !source && variant == 'разные ID' ? 'b' : 'a',
                  'started_at': _day.toUtc().toIso8601String(),
                  'mirror': !source && variant == 'только публикация',
                },
              if (posts != 0 && source && variant == 'изменился источник')
                {'id': 'new'},
            ],
          });
        }
        posts++;
        return api._json({
          'linked': ['a'],
        });
      };
      await pumpCapsules(tester, api, range: const HistoryImportRange());
      await tapAndWait(tester, find.text('Привязать (1)'));
      expect(reads, 4);
      expect(find.text('Все капсулы и папки совпадают'), findsNothing);
      if (variant == 'нет ответа') {
        expect(
          find.textContaining('сверить результат не удалось'),
          findsOneWidget,
        );
        await tapAndWait(tester, find.text('Обновить список'));
        expect(find.text('Все капсулы и папки совпадают'), findsOneWidget);
      } else {
        expect(
          find.textContaining(switch (variant) {
            'разные ID' => 'Капсулы за всё время · 0 из 1',
            'только публикация' => 'Прямые привязки · 0 из 1',
            _ => 'исходный чат изменился',
          }),
          findsOneWidget,
        );
        await tapAndWait(tester, find.text('Проверить ещё раз'));
      }
      expect(posts, 1);
      expect(reads, 6);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('Папки и встречи вместе, пересечение и повтор после обрыва', (
    tester,
  ) async {
    final api = _Fixture(userId: _local);
    final rows = [
      for (final id in ['a', 'b', 'mirror', 'outside'])
        {
          'id': id,
          'mirror': id == 'mirror',
          'started_at': (id == 'outside' ? _tomorrow : _day)
              .toUtc()
              .toIso8601String(),
          'published_to': [
            if (id != 'outside') {'type': 'folder', 'id': 'one'},
            if (id == 'mirror') {'type': 'folder', 'id': 'two'},
            if (id == 'outside') {'type': 'room', 'id': 'two'},
          ],
        },
    ];
    final folders = [
      for (final id in [
        'one',
        'two',
        'three',
        'four',
        'five',
        'six',
        'skip',
        'existing',
      ])
        {'id': id, 'name': 'Папка $id', 'can_link': true},
    ];
    final linked = {'existing'};
    final posts = <Map>[];
    api.capsuleRequest = (request) async {
      final source = request.url.queryParameters['room_id'] == _sourceId;
      if (request.method == 'GET') {
        return api._json({
          'app_id': 'capsules',
          'capsules': source
              ? rows
              : posts.isEmpty
              ? []
              : rows.take(3).toList(),
          'folders': source
              ? folders
              : folders.where((f) => linked.contains(f['id'])).toList(),
          'can_manage_folders': true,
        });
      }
      final data = jsonDecode(request.body) as Map;
      posts.add(data);
      if (data.containsKey('capsule_ids')) {
        return api._json({'linked': data['capsule_ids']});
      }
      final ids = (data['folder_ids'] as List).cast<String>();
      if (posts.length == 2) {
        linked.add(ids.first);
        return api._json({}, status: 502);
      }
      linked.addAll(ids);
      return api._json({'linked_folders': ids});
    };
    await pumpCapsules(
      tester,
      api,
      range: HistoryImportRange(startDate: _day, endDate: _day),
    );
    expect(find.text('Привязать (2)'), findsOneWidget);
    for (final id in ['one', 'two', 'three', 'four', 'five', 'six']) {
      await tapInList(tester, 'Папка $id');
    }
    expect(find.text('Папка existing'), findsNothing);
    expect(find.text('Всего новых капсул · 3'), findsOneWidget);
    await tapInList(tester, 'Выбрать все отдельные капсулы');
    expect(find.text('Всего новых капсул · 3'), findsOneWidget);
    await tapInList(tester, 'Выбрать все отдельные капсулы');
    await tapAndWait(tester, find.text('Далее'));
    expect(find.textContaining('Выбрано папок · 6'), findsOneWidget);
    await tapAndWait(tester, find.text('Привязать'));
    expect(find.textContaining('Перенос не завершён'), findsOneWidget);
    await tapAndWait(tester, find.text('Обновить список'));
    expect(find.text('Папка one'), findsNothing);
    expect(find.text('Всего новых капсул · 0'), findsOneWidget);
    await tapAndWait(tester, find.text('Далее'));
    expect(find.textContaining('Выбрано папок · 5'), findsOneWidget);
    await tapAndWait(tester, find.text('Привязать'));
    // AC:RL-private-history-import/53
    expect(posts, [
      {
        'source_room_id': _sourceId,
        'capsule_ids': ['a', 'b'],
      },
      {
        'source_room_id': _sourceId,
        'folder_ids': ['one', 'two', 'three', 'four', 'five'],
      },
      {
        'source_room_id': _sourceId,
        'folder_ids': ['two', 'three', 'four', 'five', 'six'],
      },
    ]);
    expect(api.writeCalls, isEmpty);
    expect(tester.takeException(), isNull);
  });

  for (final manage in [true, false]) {
    testWidgets('Права на папку и на целевой чат, управление чатом $manage', (
      tester,
    ) async {
      final api = _Fixture(userId: _local);
      var unavailable = true;
      final posts = <Map>[];
      api.capsuleRequest = (request) async {
        if (request.method == 'GET') {
          final source = request.url.queryParameters['room_id'] == _sourceId;
          return api._json({
            'app_id': 'capsules',
            'capsules': source
                ? [
                    {
                      'id': 'meeting',
                      'started_at': _day.toUtc().toIso8601String(),
                    },
                  ]
                : [],
            if (!unavailable)
              'folders': source
                  ? [
                      {'id': 'a', 'name': 'Папка А', 'can_link': !manage},
                    ]
                  : [],
            'can_manage_folders': manage,
          });
        }
        final data = jsonDecode(request.body) as Map;
        posts.add(data);
        return api._json({'linked': data['capsule_ids']});
      };
      await pumpCapsules(tester, api, range: const HistoryImportRange());
      expect(find.textContaining('Не удалось проверить папки'), findsOneWidget);
      expect(find.text('Привязать (1)'), findsOneWidget);
      unavailable = false;
      await tapAndWait(tester, find.text('Обновить список'));
      final tile = find.widgetWithText(CheckboxListTile, 'Папка А');
      expect(tester.widget<CheckboxListTile>(tile).onChanged, isNull);
      expect(
        find.textContaining(
          manage
              ? 'владельца или администратора папки'
              : 'модератора целевого чата',
        ),
        findsOneWidget,
      );
      await tapAndWait(tester, find.text('Привязать (1)'));
      expect(posts, [
        {
          'source_room_id': _sourceId,
          'capsule_ids': ['meeting'],
        },
      ]);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets(
    'Период капсул включает последнюю минуту и делит подтверждённый список на порции',
    (tester) async {
      final api = _Fixture(userId: _local);
      final batches = <List<String>>[];
      await tester.runAsync(() async {
        api.addPickerRoom(_sourceId, 'Совещания');
        api.addPickerRoom(_targetId, 'Совещания');
      });
      final start = _day.add(const Duration(hours: 14));
      final rows = [
        for (final offset in [-1, 0, 1, 2, 3, 4, 59999, 60000])
          {
            'id': 'meeting$offset',
            'title': 'Встреча $offset',
            'started_at': start
                .add(Duration(milliseconds: offset))
                .toUtc()
                .toIso8601String(),
          },
      ];
      api.capsuleRequest = (request) async {
        if (request.method == 'GET') {
          return api._json({
            'app_id': 'capsules',
            'capsules': request.url.queryParameters['room_id'] == _sourceId
                ? rows
                : [],
          });
        }
        final data = jsonDecode(request.body) as Map;
        final ids = (data['capsule_ids'] as List).cast<String>();
        batches.add(ids);
        return api._json({'linked': ids});
      };
      await pumpCapsules(
        tester,
        api,
        range: HistoryImportRange(
          startDate: _day,
          endDate: _day,
          startMinute: 840,
          endMinute: 840,
        ),
      );
      expect(batches, isEmpty);
      await tapAndWait(tester, find.text('Привязать (6)'));
      expect(batches, [
        ['meeting0', 'meeting1', 'meeting2', 'meeting3', 'meeting4'],
        ['meeting59999'],
      ]);
      expect(api.writeCalls, isEmpty);
      expect(tester.takeException(), isNull);
    },
  );

  // ledger:RL-private-history-import
  testWidgets(
    'Импорт доступных сообщений требует подтверждения пропуска семи сообщений',
    (tester) async {
      final api = _Fixture(
        userId: _local,
        encryption: _ImportEncryption(_DeviceKeyManager()),
      );
      await tester.runAsync(() async {
        api.addPickerRoom(_sourceId, 'Архив', encrypted: true, power: 0);
        api.addPickerRoom(_targetId, 'Целевая группа');
      });
      final text = _text(r'$text', _day);
      final events = [
        text,
        for (var i = 0; i < 7; i++)
          _encrypted('\$locked-$i', 'no-key', 'opaque'),
      ];
      api.events[r'$text'] = text;
      api.forwardPages[null] = _page('start', events);
      api.pages[null] = _page('end', events);
      // AC:RL-private-history-import/64
      var shared = 0;
      api.memoryRequest = (request) async {
        if (request.url.pathSegments.last == 'memory') {
          return api._json({
            'operations': [
              if (api.operation?['completed'] == true)
                api.operation!['operation_id'],
            ],
            'excluded': 0,
          });
        }
        if (request.method == 'GET') {
          return api._json({
            'total': 1,
            'events': [
              {...text, 'event_id': r'$copied', 'room_id': _targetId},
            ],
          });
        }
        shared += (jsonDecode(request.body)['messages'] as List).length;
        return api._json({'added': 1, 'existing': 0});
      };
      await pumpImport(tester, api, const Size(320, 600));
      await tapAndWait(tester, find.text('Проверить импорт'));
      await tester.tap(find.text('Выбрать чат'));
      await tester.pumpAndSettle();
      await tapAndWait(tester, find.text('Архив'));
      await tapAndWait(
        tester,
        find.text('Далее'),
        timeout: const Duration(seconds: 12),
      );

      final available = find.text('Импортировать доступные сообщения');
      // AC:RL-private-history-import/39
      expect(available.hitTestable(), findsOneWidget);
      await tester.tap(available);
      await tester.pumpAndSettle();
      expect(find.text('Пропустить сообщения без ключей?'), findsOneWidget);
      // AC:RL-private-history-import/40
      expect(
        find.textContaining('К импорту — 1\nПропустим без ключей — 7'),
        findsOneWidget,
      );
      expect(api.writeCalls, isEmpty);
      await tester.tap(find.text('Отмена'));
      await tester.pumpAndSettle();
      // AC:RL-private-history-import/41
      expect(find.byType(AlertDialog), findsNothing);
      expect(api.writeCalls, isEmpty);
      expect(shared, 0);

      await tester.tap(available);
      await tester.pumpAndSettle();
      await tapAndWait(tester, find.text('Импортировать'));
      expect(find.text('История импортирована'), findsOneWidget);
      // AC:RL-private-history-import/42
      expect(api.eventReads, [r'$text']);
      expect(api.sentEvents.length, 1);
      expect(shared, 1);
      await tester.tap(find.byIcon(Icons.close));
      await tester.pumpAndSettle();
      await tapAndWait(tester, find.text('Проверить импорт'));
      expect(find.text('Импортировано 1 из 1 событий'), findsOneWidget);
      expect(api.sentEvents.length, 1);
      expect(shared, 1);
      expect(tester.takeException(), isNull);
    },
  );

  for (final size in [const Size(320, 600), const Size(960, 680)]) {
    testWidgets(
      'Пропуск недоступного файла и битого зашифрованного сообщения требует подтверждения (${size.width.toInt()}px)',
      variant: const TargetPlatformVariant({
        TargetPlatform.iOS,
        TargetPlatform.android,
        TargetPlatform.macOS,
        TargetPlatform.windows,
      }),
      (tester) async {
        final api = _Fixture(
          userId: _local,
          encryption: _ImportEncryption(_DeviceKeyManager()),
        );
        await tester.runAsync(() async {
          api.addPickerRoom(_sourceId, 'Архив', encrypted: true, power: 0);
          api.addPickerRoom(_targetId, 'Целевая группа');
        });
        final text = _text(r'$text', _day);
        final brokenEncrypted = _encrypted(r'$broken', 'broken-session', '');
        final missingFile = _event(
          r'$missingFile',
          _day,
          content: {
            'msgtype': 'm.file',
            'body': 'карантин.pdf',
            'url': 'mxc://example.test/quarantined',
          },
        );
        final events = [text, brokenEncrypted, missingFile];
        api.events[r'$text'] = text;
        api.forwardPages[null] = _page('start', events);
        api.pages[null] = _page('end', events);
        var shared = 0;
        api.memoryRequest = (request) async {
          if (request.url.pathSegments.last == 'memory') {
            return api._json({
              'operations': [
                if (api.operation?['completed'] == true)
                  api.operation!['operation_id'],
              ],
              'excluded': 0,
            });
          }
          if (request.method == 'GET') {
            return api._json({
              'total': 1,
              'events': [
                {...text, 'event_id': r'$copied', 'room_id': _targetId},
              ],
            });
          }
          shared += (jsonDecode(request.body)['messages'] as List).length;
          return api._json({'added': 1, 'existing': 0});
        };

        await pumpImport(tester, api, size);
        await tapAndWait(tester, find.text('Проверить импорт'));
        await tester.tap(find.text('Выбрать чат'));
        await tester.pumpAndSettle();
        await tapAndWait(tester, find.text('Архив'));
        await tapAndWait(
          tester,
          find.text('Далее'),
          timeout: const Duration(seconds: 12),
        );

        // AC:RL-private-history-import/67
        expect(
          find.text(
            'Можно пропустить недоступные сообщения и файлы или восстановить доступ и повторить проверку',
          ),
          findsOneWidget,
        );
        final available = find.text('Импортировать доступные сообщения');
        expect(available.hitTestable(), findsOneWidget);

        await tester.tap(available);
        await tester.pumpAndSettle();
        expect(find.text('Пропустить недоступные сообщения?'), findsOneWidget);
        expect(
          find.textContaining(
            'К импорту — 1\n'
            'Пропустим без расшифровки — 1\n'
            'Пропустим с недоступными файлами — 1',
          ),
          findsOneWidget,
        );
        expect(api.writeCalls, isEmpty);

        await tester.tap(find.text('Отмена'));
        await tester.pumpAndSettle();
        expect(find.byType(AlertDialog), findsNothing);
        expect(api.writeCalls, isEmpty);
        expect(shared, 0);

        await tester.tap(available);
        await tester.pumpAndSettle();
        await tapAndWait(tester, find.text('Импортировать'));
        expect(find.text('История импортирована'), findsOneWidget);
        expect(api.eventReads, [r'$text']);
        expect(api.sentEvents.length, 1);
        expect(shared, 1);
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets(
    'Подтверждение пропуска только недоступного файла не показывает счётчик расшифровки',
    (tester) async {
      final api = _Fixture(userId: _local);
      await tester.runAsync(() async {
        api.addPickerRoom(_sourceId, 'Архив', power: 0);
        api.addPickerRoom(_targetId, 'Целевая группа');
      });
      final text = _text(r'$text', _day);
      final missingFile = _event(
        r'$missingFile',
        _day,
        content: {
          'msgtype': 'm.file',
          'body': 'карантин.pdf',
          'url': 'mxc://example.test/quarantined',
        },
      );
      api.events[r'$text'] = text;
      api.forwardPages[null] = _page('start', [text, missingFile]);
      api.pages[null] = _page('end', [text, missingFile]);

      await pumpImport(tester, api, const Size(320, 600));
      await tapAndWait(tester, find.text('Проверить импорт'));
      await tester.tap(find.text('Выбрать чат'));
      await tester.pumpAndSettle();
      await tapAndWait(tester, find.text('Архив'));
      await tapAndWait(
        tester,
        find.text('Далее'),
        timeout: const Duration(seconds: 12),
      );

      final available = find.text('Импортировать доступные сообщения');
      expect(available.hitTestable(), findsOneWidget);
      await tester.tap(available);
      await tester.pumpAndSettle();

      expect(find.text('Пропустить недоступные сообщения?'), findsOneWidget);
      expect(
        find.textContaining('К импорту — 1\nПропустим с недоступными файлами — 1'),
        findsOneWidget,
      );
      expect(find.textContaining('Пропустим без расшифровки'), findsNothing);
      await tapAndWait(tester, find.text('Импортировать'));
      expect(find.text('История импортирована'), findsOneWidget);
      expect(api.eventReads, [r'$text']);
      expect(api.sentEvents.length, 1);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('Итог завершённого импорта доступен при новом открытии диалога', (
    tester,
  ) async {
    final api = _Fixture();
    api.operation =
        api.descriptor({
            'operation_id': _operationId,
            'source_room_id': _sourceId,
            'mode': 'archive',
            'items': [
              {
                'event_id': r'$copied',
                'type': 'm.room.message',
                'media': <String, Object?>{},
              },
            ],
          })
          ..['next_index'] = 1
          ..['completed'] = true
          ..['marker_event_id'] = r'$marker';

    tester.view.physicalSize = const Size(320, 700);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('ru'),
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => HistoryImportDialog.open(context, api.target),
              child: const Text('Проверить импорт'),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    Future<void> tapAndWait(String label, int reads) async {
      await tester.runAsync(() async {
        await tester.tap(find.text(label));
        final deadline = DateTime.now().add(const Duration(seconds: 3));
        do {
          await tester.pump(const Duration(milliseconds: 16));
          if (api.operationStatusQueries.length >= reads &&
              find.byType(LinearProgressIndicator).evaluate().isEmpty &&
              find.byType(CircularProgressIndicator).evaluate().isEmpty) {
            break;
          }
          await Future<void>.delayed(const Duration(milliseconds: 10));
        } while (DateTime.now().isBefore(deadline));
      });
      await tester.pumpAndSettle();
    }

    await tapAndWait('Проверить импорт', 1);

    final l10n = L10n.of(tester.element(find.byType(HistoryImportDialog)));
    expect(api.operationStatusQueries, [true]);
    expect(find.text('История импортирована'), findsOneWidget);
    expect(find.text(l10n.historyImportOpenInChat), findsOneWidget);
    expect(find.text('Продолжить импорт'), findsNothing);
    expect(find.text('Далее'), findsNothing);
    await tapAndWait('Новый импорт', 2);

    expect(api.operationStatusQueries, [true, false]);
    expect(find.text('История импортирована'), findsNothing);
    expect(find.text(l10n.historyImportOpenInChat), findsNothing);
    expect(api.writeCalls, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Поля периода выровнены и сбрасываются на узком экране', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(320, 420);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    var range = HistoryImportRange(startDate: _day, endDate: _tomorrow);

    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('ru'),
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        home: Scaffold(
          body: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 20),
            child: StatefulBuilder(
              builder: (context, setState) => HistoryImportOptions(
                range: range,
                availableRange: HistoryImportRange(
                  startDate: DateTime(2026, 9, 11),
                  endDate: _tomorrow,
                ),
                enabled: true,
                onRangeChanged: (value) => setState(() => range = value),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final fields = find.byType(OutlinedButton);
    expect(fields, findsNWidgets(4));
    expect(
      tester.getSize(fields.first).width,
      tester.getSize(fields.at(1)).width,
    );
    expect(
      tester.getTopLeft(fields.first).dy,
      tester.getTopLeft(fields.at(1)).dy,
    );
    expect(tester.takeException(), isNull);

    await tester.tap(fields.at(2));
    await tester.pumpAndSettle();
    expect(find.byType(TimePickerDialog), findsOneWidget);
    final inputs = find.descendant(
      of: find.byType(TimePickerDialog),
      matching: find.byType(EditableText),
    );
    await tester.enterText(inputs.first, '18');
    await tester.enterText(inputs.last, '30');
    await tester.pumpAndSettle();
    await tester.tap(
      find.text(
        MaterialLocalizations.of(
          tester.element(find.byType(TimePickerDialog)),
        ).okButtonLabel,
      ),
    );
    await tester.pumpAndSettle();
    expect(range.startMinute, 1110);
    expect(find.text('18:30'), findsOneWidget);
    expect(
      historyImportRangeLabel(tester.element(fields.first), range),
      contains('18:30'),
    );
    await tester.tap(find.text('Сбросить'));
    await tester.pumpAndSettle();
    expect(range.hasTimes, isFalse);
    expect(range.startTimestamp, isNull);
    expect(range.endTimestamp, isNull);
    expect(find.text('Вся доступная история'), findsOneWidget);
    expect(find.text('Сбросить'), findsNothing);
    expect(find.text('С 11.09.2026'), findsOneWidget);
    expect(find.text('По 13.09.2026'), findsOneWidget);
  });

  test(
    'фильтрует сообщения до миллисекунды включительно в пределах одной минуты',
    () async {
      final api = _Fixture();
      final time = DateTime(2026, 9, 12, 18, 30);
      final first = _text(r'$first', time);
      final last = _text(
        r'$last',
        time.add(const Duration(milliseconds: 59999)),
      );
      api.pages[null] = _page('start', [
        _text(r'$after', time.add(const Duration(minutes: 1))),
        last,
        first,
        _text(r'$before', time.subtract(const Duration(milliseconds: 1))),
      ]);
      api.events.addAll({r'$first': first, r'$last': last});
      final plan = await api.preflight(
        range: HistoryImportRange(
          startDate: _day,
          endDate: _day,
          startMinute: 1110,
          endMinute: 1110,
        ),
      );
      // AC:RL-private-history-import/46
      expect(plan.total, 2);
      await api.service.execute(plan);
      expect(api.eventReads, [r'$first', r'$last']);
      expect(api.operation!['start_ts'], time.millisecondsSinceEpoch);
      expect(api.operation!['end_ts'], time.millisecondsSinceEpoch + 59999);
    },
  );

  test('границы в соседних сутках и неверный интервал', () async {
    final range = HistoryImportRange(
      startDate: _day,
      endDate: _tomorrow,
      startMinute: 1439,
      endMinute: 0,
    );
    expect(range.isValid, isTrue);
    expect(range.includes(_lastMillisecond), isTrue);
    expect(range.includes(_tomorrow), isTrue);
    expect(range.includes(_tomorrow.add(const Duration(minutes: 1))), isFalse);
    expect(range.includes(null), isFalse);
    expect(const HistoryImportRange().includes(null), isTrue);
    final api = _Fixture();
    await expectLater(
      api.preflight(
        range: HistoryImportRange(
          startDate: _day,
          endDate: _day,
          startMinute: 1,
          endMinute: 0,
        ),
      ),
      throwsA(_failure('invalid_range')),
    );
    expect(api.pageReads, isEmpty);
  });

  test('Определяет даты сообщений без сужения всей истории', () async {
    final api = _Fixture();
    final first = _text(r'$first', _yesterday);
    final last = _text(r'$last', _tomorrow);
    final reaction = _event(
      r'$reaction',
      _tomorrow.add(const Duration(days: 1)),
      type: 'm.reaction',
      content: {
        'm.relates_to': {
          'rel_type': 'm.annotation',
          'event_id': r'$last',
          'key': '+1',
        },
      },
    );
    api.forwardPages[null] = _page('start', [], end: 'visible');
    api.forwardPages['visible'] = _page('visible', [first, last]);
    api.pages[null] = _page('newest', [reaction, last, first]);
    final range = await api.service.getAvailableRange(api.source);

    expect(range.startDate, DateTime(2026, 9, 11));
    expect(range.endDate, _tomorrow);
    expect(api.pageReads, unorderedEquals([null, null, 'visible']));
    expect(api.eventReads, isEmpty);
    expect(api.mediaReads, isEmpty);

    final plan = await api.preflight();
    expect(plan.total, 3);
    expect(plan.range.hasDates, isFalse);
    expect(plan.newestVisible, _tomorrow);
    expect(api.writeCalls, isEmpty);
  });

  testWidgets('Проверка импорта компактна и раскрывает аудиторию по нажатию', (
    tester,
  ) async {
    final api = _Fixture();
    api.pages[null] = _page('start', [
      _text(r'$answer', _day, sender: _absent),
      _text(r'$first', _day),
      _event(r'$create', _day, type: 'm.room.create', content: {})
        ..['state_key'] = '',
    ]);
    final plan = (await tester.runAsync(
      () => api.preflight(includeAbsent: true),
    ))!;
    tester.view.physicalSize = const Size(320, 560);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('ru'),
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        home: Scaffold(
          body: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 20),
            child: HistoryImportReview(plan: plan),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(find.textContaining('страниц'), findsNothing);
    expect(find.textContaining('5000'), findsNothing);
    expect(find.text('К импорту'), findsOneWidget);
    expect(find.text(_local), findsNothing);
    expect(
      tester.getSize(find.byType(HistoryImportReview)).height,
      lessThan(220),
    );

    await tester.tap(find.text('Доступ к копии'));
    await tester.pumpAndSettle();

    expect(find.text('Анна'), findsOneWidget);
    expect(find.text(_local), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  test('читает страницы до конца, включая пустую страницу с токеном', () async {
    final api = _Fixture();
    api.pages[null] = _page('start', [
      _text(r'$tomorrow', _tomorrow),
      _text(r'$reply', _lastMillisecond, extra: _reply(r'$yesterday')),
    ], end: 'empty');
    api.pages['empty'] = _page('empty', [], end: 'older');
    api.pages['older'] = _page('older', [
      _text(r'$reply', _lastMillisecond, extra: _reply(r'$yesterday')),
      _text(r'$first', _day),
      _text(r'$yesterday', _yesterday),
    ]);

    final plan = await api.preflight(
      range: HistoryImportRange(startDate: _day, endDate: _day),
    );

    expect(api.pageReads, [null, 'empty', 'older']);
    expect(plan.pages, 3);
    expect(plan.total, 2);
    expect(plan.fallbackReplies, 1);
    expect(plan.oldestVisible, _yesterday);
    expect(plan.newestVisible, _tomorrow);
    expect(plan.mayBePartial, isTrue);
    expect(plan.canStart, isTrue);
    expect(api.writeCalls, isEmpty);
  });

  test('останавливает циклическую пагинацию', () async {
    final api = _Fixture();
    api.pages[null] = _page('start', [], end: 'one');
    api.pages['one'] = _page('one', [], end: 'two');
    api.pages['two'] = _page('two', [], end: 'one');

    await expectLater(api.preflight(), throwsA(_failure('pagination_stalled')));
    expect(api.writeCalls, isEmpty);
  });

  test(
    'узкий период остаётся доступен за длинной серией пустых страниц',
    () async {
      final api = _Fixture();
      api.pages[null] = _page('start', [], end: '1');
      for (var index = 1; index <= 2000; index++) {
        api.pages['$index'] = _page('$index', [], end: '${index + 1}');
      }
      api.pages['2001'] = _page('2001', [_text(r'$first', _day)]);

      final plan = await api.preflight(
        range: HistoryImportRange(startDate: _day, endDate: _day),
      );

      expect(plan.pages, 2002);
      expect(plan.oldestVisible, _day);
      expect(plan.total, 1);
      expect(plan.truncated, isFalse);
    },
  );

  test(
    'проверяет видимую политику хранения при доступном создании чата',
    () async {
      final api = _Fixture();
      api.pages[null] = _page('start', [
        _text(r'$text', _day),
        _event(
          r'$retention',
          _yesterday,
          type: 'm.room.retention',
          content: {'max_lifetime': 86400000},
        )..['state_key'] = '',
        _event(r'$create', _yesterday, type: 'm.room.create', content: {})
          ..['state_key'] = '',
      ]);

      final plan = await api.preflight();

      expect(plan.total, 1);
      expect(plan.mayBePartial, isTrue);
      expect(plan.oldestVisible, _day);
    },
  );

  test('запрашивает недостающий ключ из копии один раз за проверку', () async {
    final backup = _MissingBackupKeyManager();
    final api = _Fixture(
      encryption: _BackupEncryption(backup),
      keyResponseIdleTimeout: const Duration(milliseconds: 50),
    );
    api.pages[null] = _page('start', [
      for (final id in [r'$first', r'$second'])
        _event(
          id,
          _day,
          type: 'm.room.encrypted',
          content: {
            'algorithm': 'm.megolm.v1.aes-sha2',
            'session_id': 'old-session',
            'ciphertext': 'opaque',
          },
        ),
    ]);

    final plan = await api.preflight();

    expect(backup.requests, [(_sourceId, 'old-session')]);
    expect(plan.missingKeyEventIds, unorderedEquals([r'$first', r'$second']));
    expect(plan.canStart, isFalse);
    expect(plan.canSkipMissingKeys, isFalse);
    await expectLater(
      api.service.execute(plan, skipMissingKeys: true),
      throwsA(_failure('not_ready')),
    );
    expect(api.writeCalls, isEmpty);
  });

  test(
    'для сессий со слешем читает копию комнаты один раз и только для нужных ключей',
    () async {
      final keys = _DeviceKeyManager();
      final api = _Fixture(
        encryption: _ImportEncryption(keys),
        keyResponseIdleTimeout: const Duration(milliseconds: 30),
      );
      api.backupSessions.addAll(['/start', 'mid/dle', 'unrelated']);
      api.pages[null] = _page('start', [
        _encrypted(r'$first', '/start', 'opaque'),
        _encrypted(r'$second', 'mid/dle', 'opaque'),
        _encrypted(r'$third', '/start', 'opaque'),
        _encrypted(r'$absent', 'no/entry', 'opaque'),
      ]);

      final plan = await api.preflight();

      expect(api.backupReads, [_sourceId]);
      expect(keys.requests, isEmpty);
      expect(keys.restored, unorderedEquals(['/start', 'mid/dle']));
      expect(
        keys.deviceRequests.map((e) => e.$2),
        unorderedEquals(['/start', 'mid/dle', 'no/entry']),
      );
      expect(plan.missingKeys, 4);
      expect(plan.canStart, isFalse);
      expect(api.writeCalls, isEmpty);
    },
  );

  test(
    'при отказе копии комнаты сохраняет запросы устройствам и обычный путь без слеша',
    () async {
      final keys = _DeviceKeyManager();
      final api =
          _Fixture(
              encryption: _ImportEncryption(keys),
              keyResponseIdleTimeout: const Duration(milliseconds: 30),
            )
            ..backupResponse = Future.value(
              http.Response('{"errcode":"M_NOT_FOUND"}', 404),
            );
      api.pages[null] = _page('start', [
        _encrypted(r'$a', 'one/two', 'opaque'),
        _encrypted(r'$b', '/three', 'opaque'),
        _encrypted(r'$c', 'ordinary+id', 'opaque'),
      ]);

      final plan = await api.preflight();

      expect(api.backupReads, [_sourceId]);
      expect(keys.requests, [(_sourceId, 'ordinary+id')]);
      expect(keys.deviceRequests, hasLength(3));
      expect(plan.missingKeys, 3);
      expect(plan.canStart, isFalse);
      expect(api.writeCalls, isEmpty);
    },
  );

  test('при зависании копии комнаты проверка завершается без записи', () async {
    final keys = _DeviceKeyManager();
    final api = _Fixture(
      encryption: _ImportEncryption(keys),
      keyResponseMaxTimeout: const Duration(milliseconds: 60),
      keyResponseIdleTimeout: const Duration(milliseconds: 30),
    )..backupResponse = Completer<http.Response>().future;
    api.pages[null] = _page('start', [
      _encrypted(r'$first', 'one/two', 'opaque'),
      _encrypted(r'$second', '/three', 'opaque'),
    ]);

    final plan = await api.preflight().timeout(const Duration(seconds: 2));
    expect(api.backupReads, [_sourceId]);
    expect(keys.requests, isEmpty);
    expect(keys.deviceRequests, hasLength(2));
    expect(plan.missingKeys, 2);
    expect(plan.canStart, isFalse);
    expect(api.writeCalls, isEmpty);
  });

  test('ждёт ключ один раз на сессию и сообщает, если его нет', () async {
    final keys = _DeviceKeyManager();
    final api = _Fixture(encryption: _ImportEncryption(keys));
    api.pages[null] = _page('start', [
      _text(r'$text', _day),
      for (final id in [r'$first', r'$second'])
        _encrypted(id, 'old-session', 'opaque'),
    ]);

    final pending = api.preflight();
    var finished = false;
    unawaited(pending.then((_) => finished = true));
    await keys.requestSent.future.timeout(const Duration(seconds: 3));
    expect(keys.requests, [(_sourceId, 'old-session')]);
    expect(keys.deviceRequests, [(_sourceId, 'old-session', 'sender-key')]);
    api.source.onSessionKeyReceived.add('other-session');
    await Future<void>.delayed(Duration.zero);
    expect(finished, isFalse);

    final plan = await pending.timeout(const Duration(seconds: 12));
    expect(plan.missingKeyEventIds, [r'$second', r'$first']);
    expect(plan.canStart, isFalse);
    expect(api.writeCalls, isEmpty);
  });

  test('зависший запрос ключа не удерживает проверку', () async {
    final keys = _DeviceKeyManager()..dispatch = Completer<void>().future;
    final api = _Fixture(
      encryption: _ImportEncryption(keys),
      idleTimeout: const Duration(milliseconds: 100),
    );
    api.pages[null] = _page('start', [
      _text(r'$text', _day),
      _encrypted(r'$encrypted', 'old-session', 'opaque'),
    ]);

    final checking = api.preflight();
    await keys.requestSent.future.timeout(const Duration(seconds: 3));
    expect(keys.deviceRequests, [(_sourceId, 'old-session', 'sender-key')]);

    final result = await checking.timeout(const Duration(seconds: 2));
    expect(result.missingKeyEventIds, [r'$encrypted']);
    expect(result.canStart, isFalse);
    expect(api.writeCalls, isEmpty);
  });

  test(
    'восстанавливает ключ со слешем из копии при проверке и продолжении импорта',
    () async {
      final keys = _DeviceKeyManager();
      final api = _Fixture(encryption: _ImportEncryption(keys));
      api.client.rooms.add(api.source);
      var group = vod.GroupSession();
      while (!group.sessionId.contains('/')) {
        group = vod.GroupSession();
      }
      final fullKey = group.toInbound();
      final oldest = _encryptText(group, r'$oldest');
      final partialKey = group.toInbound();
      final recent = _encryptText(group, r'$recent');
      keys.session = _storedKey(partialKey);
      api.backupSessions.add(group.sessionId);
      keys.backupKeys[group.sessionId] = _storedKey(fullKey);
      api.pages[null] = _page('start', [recent, oldest]);
      for (final event in [oldest, recent]) {
        api.events[event['event_id'] as String] = event;
      }

      final plan = await api.preflight();
      expect(plan.canStart, isTrue);
      expect(plan.total, 2);
      expect(api.backupReads, [_sourceId]);
      expect(api.writeCalls, isEmpty);

      keys.sessions.clear();
      final operation = await api.service.execute(plan);
      expect(operation.completed, isTrue);
      expect(api.backupReads, [_sourceId, _sourceId]);
      expect(keys.requests, isEmpty);
      expect(keys.deviceRequests, isEmpty);
      expect(api.sentEvents.length, 2);
    },
    skip: _cryptoLibrary.isEmpty
        ? 'Укажите путь к Vodozemac в LIZA_VODOZEMAC_TEST_LIBRARY'
        : false,
  );

  test(
    'использует поздний ключ Megolm для истории, её ответов и продолжения',
    () async {
      final keys = _DeviceKeyManager()..dispatch = Completer<void>().future;
      final api = _Fixture(encryption: _ImportEncryption(keys));
      api.client.rooms.add(api.source);
      final group = vod.GroupSession();
      final fullKey = group.toInbound();
      final oldest = _encryptText(group, r'$oldest');
      final partialKey = group.toInbound();
      final recent = _encryptText(group, r'$recent');
      final reply = _text(r'$reply', _day, extra: _reply(r'$oldest'));
      expect(partialKey.firstKnownIndex, 1);
      keys.session = _storedKey(partialKey);
      api.pages[null] = _page('start', [reply, recent, oldest]);
      for (final event in [oldest, recent, reply]) {
        api.events[event['event_id'] as String] = event;
      }

      final pending = api.preflight();
      await keys.requestSent.future.timeout(const Duration(seconds: 3));
      keys.receive(api.source, _storedKey(fullKey));
      final plan = await pending.timeout(const Duration(seconds: 3));

      expect(keys.deviceRequests, [(_sourceId, group.sessionId, 'sender-key')]);
      expect(plan.missingKeys, 0);
      expect(plan.canStart, isTrue);
      expect(plan.total, 3);
      expect(plan.fallbackReplies, 0);
      expect(api.writeCalls, isEmpty);

      keys
        ..sessions.clear()
        ..session = _storedKey(partialKey)
        ..requestSent = Completer<void>()
        ..dispatch = null;
      final copying = api.service.execute(plan);
      await keys.requestSent.future.timeout(const Duration(seconds: 3));
      keys.receive(api.source, _storedKey(fullKey));
      final operation = await copying.timeout(const Duration(seconds: 3));

      expect(operation.completed, isTrue);
      expect(api.eventReads, [r'$oldest', r'$recent', r'$reply']);
      expect(api.sentEvents.length, 3);
    },
    skip: _cryptoLibrary.isEmpty
        ? 'Укажите путь к Vodozemac в LIZA_VODOZEMAC_TEST_LIBRARY'
        : false,
  );

  test(
    'запрашивает ключ у устройств, даже если у события нет sender_key',
    () async {
      final keys = _DeviceKeyManager();
      final api = _Fixture(
        encryption: _ImportEncryption(keys),
        keyResponseIdleTimeout: const Duration(milliseconds: 50),
      );
      api.pages[null] = _page('start', [
        _event(
          r'$noSenderKey',
          _day,
          type: EventTypes.Encrypted,
          content: {
            'algorithm': AlgorithmTypes.megolmV1AesSha2,
            'session_id': 'no-sender-key-session',
            'ciphertext': 'opaque',
          },
        ),
      ]);

      final plan = await api.preflight();

      expect(keys.requests, [(_sourceId, 'no-sender-key-session')]);
      expect(keys.deviceRequests, [(_sourceId, 'no-sender-key-session', null)]);
      expect(plan.missingKeyEventIds, [r'$noSenderKey']);
      expect(plan.canStart, isFalse);
    },
  );

  test(
    'ключ, пришедший во время проверки вложений, открывает раннее событие без повторной проверки и повторного скачивания',
    () async {
      final earlyGroup = vod.GroupSession();
      final lateGroup = vod.GroupSession();
      final earlyKey = earlyGroup.toInbound();
      final lateKey = lateGroup.toInbound();
      final earlyEvent = _encryptText(earlyGroup, r'$early');
      final lateEvent = _encryptText(lateGroup, r'$late');
      final mediaEvent = _event(
        r'$media',
        _day,
        content: {
          'msgtype': 'm.file',
          'body': 'документ',
          'url': 'mxc://example.test/trigger',
        },
      );

      final keys = _DeviceKeyManager();
      var downloadCount = 0;
      late final _Fixture api;
      api = _Fixture(
        encryption: _ImportEncryption(keys),
        idleTimeout: const Duration(milliseconds: 50),
        keyResponseIdleTimeout: const Duration(milliseconds: 50),
        download: (request) async {
          downloadCount++;
          if (downloadCount == 1) {
            keys.receive(api.source, _storedKey(earlyKey));
            keys.receive(api.source, _storedKey(lateKey));
          }
          return http.StreamedResponse(Stream.value([1, 2, 3]), 200);
        },
      );
      // dir=b возвращает события от новых к старым; preflight обходит их в обратном порядке: $early -> $media -> $late.
      api.pages[null] = _page('start', [lateEvent, mediaEvent, earlyEvent]);

      final plan = await api.preflight().timeout(const Duration(seconds: 5));
      expect(downloadCount, 1);
      expect(plan.missingKeyEventIds, isEmpty);
      expect(plan.total, 3);
      expect(plan.canStart, isTrue);
    },
    skip: _cryptoLibrary.isEmpty
        ? 'Укажите путь к Vodozemac в LIZA_VODOZEMAC_TEST_LIBRARY'
        : false,
  );

  test(
    'продлевает окно ожидания ключей, пока приходят новые сессии',
    () async {
      final groups = List.generate(4, (_) => vod.GroupSession());
      final inbounds = [for (final g in groups) g.toInbound()];
      final events = [
        for (var i = 0; i < groups.length; i++)
          _encryptText(groups[i], '\$stream_$i'),
      ];

      final keys = _DeviceKeyManager();
      final api = _Fixture(
        encryption: _ImportEncryption(keys),
        keyResponseIdleTimeout: const Duration(milliseconds: 120),
        keyResponseMaxTimeout: const Duration(seconds: 2),
      );
      api.pages[null] = _page('start', events.reversed.toList());

      final checking = api.preflight();
      await keys.requestSent.future.timeout(const Duration(seconds: 3));
      // Подаём 4 сессии каждые 70 мс (итого 280 мс > 120 мс idle-таймаута).
      for (final inbound in inbounds) {
        await Future<void>.delayed(const Duration(milliseconds: 70));
        keys.receive(api.source, _storedKey(inbound));
      }

      final plan = await checking.timeout(const Duration(seconds: 3));
      expect(plan.missingKeyEventIds, isEmpty);
      expect(plan.total, 4);
      expect(plan.canStart, isTrue);
    },
    skip: _cryptoLibrary.isEmpty
        ? 'Укажите путь к Vodozemac в LIZA_VODOZEMAC_TEST_LIBRARY'
        : false,
  );

  test(
    'частичный ключ Megolm допускает пропуск только семи согласованных сообщений',
    () async {
      final keys = _DeviceKeyManager();
      final api = _Fixture(
        encryption: _ImportEncryption(keys),
        keyResponseIdleTimeout: const Duration(milliseconds: 50),
      );
      final group = vod.GroupSession();
      final fullKey = group.toInbound();
      final early = [
        for (var i = 0; i < 6; i++) _encryptText(group, '\$early-$i'),
      ];
      keys.session = _storedKey(group.toInbound());
      final recent = _encryptText(group, r'$recent');
      api.pages[null] = _page('start', [
        recent,
        ...early.reversed,
        _encryptText(vod.GroupSession(), r'$other'),
      ]);
      api.events[r'$recent'] = recent;

      final plan = await api.preflight();
      expect(plan.canSkipMissingKeys, isTrue);
      expect(plan.missingKeys, 7);
      expect(plan.total, 1);

      // Потеря ключа после проверки не разрешает пропустить ещё одно сообщение.
      keys.session = null;
      await expectLater(
        api.service.execute(plan, skipMissingKeys: true),
        throwsA(_failure('missing_room_key')),
      );
      expect(api.sentEvents, isEmpty);
      final pending = await api.service.getOperation(api.target);
      expect(pending!.nextIndex, 0);
      expect(pending.total, 1);

      // Даже с полным ключом продолжаем по ранее подтверждённому списку.
      keys.session = _storedKey(fullKey);
      final done = await api.service.resume(pending);
      expect(done.completed, isTrue);
      expect(api.eventReads, [r'$recent', r'$recent']);
      expect(api.sentEvents.length, 1);
    },
    skip: _cryptoLibrary.isEmpty
        ? 'Укажите путь к Vodozemac в LIZA_VODOZEMAC_TEST_LIBRARY'
        : false,
  );

  test(
    'только с подтверждением переносит доступные сообщения и ответы без исходника',
    () async {
      final api = _Fixture(
        encryption: _ImportEncryption(_DeviceKeyManager()),
        keyResponseIdleTimeout: const Duration(milliseconds: 30),
      );
      final reply = _text(r'$answer', _day, extra: _reply(r'$locked'));
      final text = _text(r'$text', _day);
      api.pages[null] = _page('start', [
        reply,
        _encrypted(r'$locked', 'no-key', 'opaque'),
        text,
      ]);
      api.events.addAll({r'$text': text, r'$answer': reply});
      final plan = await api.preflight();
      expect(plan.total, 2);
      expect(plan.missingKeyEventIds, [r'$locked']);
      expect(plan.fallbackReplies, 1);
      expect(plan.canStart, isFalse);
      expect(plan.canSkipMissingKeys, isTrue);
      await expectLater(
        api.service.execute(plan),
        throwsA(_failure('not_ready')),
      );
      expect(api.writeCalls, isEmpty);

      final done = await api.service.execute(plan, skipMissingKeys: true);
      expect(done.completed, isTrue);
      expect(done.total, 2);
      expect(api.eventReads, [r'$text', r'$answer']);
      final items = (api.operation!['items'] as List)
          .cast<Map<String, Object?>>();
      expect(items.map((item) => item['event_id']), [r'$text', r'$answer']);
      expect(items.last['fallback_reply'], isTrue);
      expect(api.sentEvents.length, 2);
    },
  );

  test('не разрешает пропустить повреждённое зашифрованное событие', () async {
    final api = _Fixture(
      encryption: _ImportEncryption(_DeviceKeyManager()),
      keyResponseIdleTimeout: const Duration(milliseconds: 30),
    );
    api.pages[null] = _page('start', [
      _text(r'$text', _day),
      _encrypted(r'$locked', 'no-key', 'opaque'),
      _encrypted(r'$malformed', 'broken', ''),
    ]);

    final plan = await api.preflight();
    expect(plan.total, 1);
    expect(plan.canStart, isFalse);
    expect(plan.canSkipMissingKeys, isFalse);
    expect(plan.canSkipUnavailable, isTrue);
    await expectLater(
      api.service.execute(plan, skipMissingKeys: true),
      throwsA(_failure('not_ready')),
    );
    expect(api.writeCalls, isEmpty);

    // AC:RL-private-history-import/66
    api.events[r'$text'] = _text(r'$text', _day);
    final done = await api.service.execute(plan, skipUnavailable: true);
    expect(done.completed, isTrue);
    expect(done.total, 1);
    expect(api.eventReads, [r'$text']);
    expect(api.sentEvents.length, 1);
  });

  test(
    'с явным подтверждением пропускает сообщение с недоступным файлом и сохраняет ответ',
    () async {
      final api = _Fixture();
      final text = _text(r'$text', _day);
      final missingFile = _event(
        r'$file',
        _day,
        content: {
          'msgtype': 'm.file',
          'body': 'карантин.pdf',
          'url': 'mxc://example.test/missing',
        },
      );
      final reply = _text(r'$reply', _day, extra: _reply(r'$file'));
      final edit = _text(
        r'$edit',
        _day,
        extra: {
          'm.relates_to': {'rel_type': 'm.replace', 'event_id': r'$file'},
          'm.new_content': {'msgtype': 'm.text', 'body': 'правка'},
        },
      );
      final reaction = _event(
        r'$reaction',
        _day,
        type: 'm.reaction',
        content: {
          'm.relates_to': {
            'rel_type': 'm.annotation',
            'event_id': r'$file',
            'key': '+',
          },
        },
      );
      api.pages[null] = _page('start', [
        reaction,
        edit,
        reply,
        missingFile,
        text,
      ]);
      api.events.addAll({r'$text': text, r'$reply': reply});

      final plan = await api.preflight();
      // AC:RL-private-history-import/65
      expect(plan.total, 2);
      expect(plan.missingFiles, 1);
      expect(plan.missingFileEvents, 1);
      expect(plan.missingFileEventIds, [r'$file']);
      expect(plan.fallbackReplies, 1);
      expect(plan.relationSkipped, 2);
      expect(plan.canStart, isFalse);
      expect(plan.canSkipMissingKeys, isFalse);
      expect(plan.canSkipUnavailable, isTrue);
      await expectLater(
        api.service.execute(plan),
        throwsA(_failure('not_ready')),
      );
      await expectLater(
        api.service.execute(plan, skipMissingKeys: true),
        throwsA(_failure('not_ready')),
      );
      expect(api.writeCalls, isEmpty);

      final done = await api.service.execute(plan, skipUnavailable: true);
      expect(done.completed, isTrue);
      expect(done.total, 2);
      expect(api.eventReads, [r'$text', r'$reply']);
      final items = (api.operation!['items'] as List)
          .cast<Map<String, Object?>>();
      expect(items.map((item) => item['event_id']), [r'$text', r'$reply']);
      expect(items.last['fallback_reply'], isTrue);
      expect(api.sentEvents.length, 2);
    },
  );

  test('нельзя пропустить недоступные файлы при превышении лимита или нуле готовых', () async {
    final truncatedApi = _Fixture();
    truncatedApi.pages[null] = _page('start', [
      for (var i = 0; i <= historyImportEventLimit; i++)
        _text('\$event-$i', _day),
      _event(
        r'$missingFile',
        _day,
        content: {
          'msgtype': 'm.file',
          'body': 'документ',
          'url': 'mxc://example.test/missing',
        },
      ),
    ]);
    final truncatedPlan = await truncatedApi.preflight();
    expect(truncatedPlan.truncated, isTrue);
    expect(truncatedPlan.missingFiles, 1);
    expect(truncatedPlan.canSkipUnavailable, isFalse);
    await expectLater(
      truncatedApi.service.execute(truncatedPlan, skipUnavailable: true),
      throwsA(_failure('not_ready')),
    );
    expect(truncatedApi.writeCalls, isEmpty);

    final emptyApi = _Fixture();
    emptyApi.pages[null] = _page('start', [
      _event(
        r'$onlyMissing',
        _day,
        content: {
          'msgtype': 'm.file',
          'body': 'документ',
          'url': 'mxc://example.test/missing',
        },
      ),
    ]);
    final emptyPlan = await emptyApi.preflight();
    expect(emptyPlan.total, 0);
    expect(emptyPlan.missingFiles, 1);
    expect(emptyPlan.canSkipUnavailable, isFalse);
    await expectLater(
      emptyApi.service.execute(emptyPlan, skipUnavailable: true),
      throwsA(_failure('not_ready')),
    );
    expect(emptyApi.writeCalls, isEmpty);
  });

  test('нельзя подтвердить пропуск ключей при превышении лимита', () async {
    final api = _Fixture(
      encryption: _ImportEncryption(_DeviceKeyManager()),
      keyResponseIdleTimeout: const Duration(milliseconds: 30),
    );
    api.pages[null] = _page('start', [
      for (var i = 0; i <= historyImportEventLimit; i++)
        _text('\$event-$i', _day),
      _encrypted(r'$locked', 'no-key', 'opaque'),
    ]);

    final plan = await api.preflight();
    expect(plan.truncated, isTrue);
    expect(plan.missingKeys, 1);
    expect(plan.canSkipMissingKeys, isFalse);
    await expectLater(
      api.service.execute(plan, skipMissingKeys: true),
      throwsA(_failure('not_ready')),
    );
    expect(api.writeCalls, isEmpty);
  });

  test('отмечает недоступные ключ и файл, блокируя подтверждение', () async {
    final api = _Fixture(
      encryption: _ImportEncryption(_DeviceKeyManager()),
      keyResponseIdleTimeout: const Duration(milliseconds: 30),
    );
    api.pages[null] = _page('start', [
      _text(r'$text', _day),
      _event(
        r'$encrypted',
        _day,
        type: 'm.room.encrypted',
        content: {
          'algorithm': 'm.megolm.v1.aes-sha2',
          'session_id': 'local-session',
          'ciphertext': 'opaque',
        },
      ),
      _event(
        r'$file',
        _day,
        content: {
          'msgtype': 'm.file',
          'body': 'документ',
          'url': 'mxc://example.test/missing',
        },
      ),
    ]);

    final plan = await api.preflight();

    expect(plan.missingKeys, 1);
    expect(plan.missingKeyEventIds, [r'$encrypted']);
    expect(plan.missingFiles, 1);
    expect(plan.missingFileEventIds, [r'$file']);
    // AC:RL-private-history-import/4
    expect(plan.canStart, isFalse);
    expect(plan.canSkipMissingKeys, isFalse);
    await expectLater(
      api.service.execute(plan, skipMissingKeys: true),
      throwsA(_failure('not_ready')),
    );
    await expectLater(
      api.service.execute(plan),
      throwsA(_failure('not_ready')),
    );
    expect(api.writeCalls, isEmpty);
  });

  test(
    'считает отсутствующих авторов и пропускает правки без оригинала',
    () async {
      final api = _Fixture();
      api.pages[null] = _page('start', [
        _text(
          r'$edit',
          _day,
          extra: {
            'm.relates_to': {
              'rel_type': 'm.replace',
              'event_id': r'$elsewhere',
            },
            'm.new_content': {'msgtype': 'm.text', 'body': 'правка'},
          },
        ),
        _event(
          r'$reaction',
          _day,
          type: 'm.reaction',
          content: {
            'm.relates_to': {
              'rel_type': 'm.annotation',
              'event_id': r'$parent',
              'key': '+',
            },
          },
        ),
        _text(r'$parent', _day, sender: _absent),
      ]);

      final without = await api.preflight();
      expect(without.absent, 1);
      expect(without.relationSkipped, 2);
      expect(without.total, 0);

      final withAbsent = await api.preflight(includeAbsent: true);
      expect(withAbsent.absent, 1);
      expect(withAbsent.relationSkipped, 1);
      expect(withAbsent.service, 1);
      expect(withAbsent.preserved, 1);
      expect(withAbsent.total, 2);
    },
  );

  test(
    'проверяет файл правки и её миниатюру, переносит один объект на хеш',
    () async {
      final api = _Fixture();
      final parent = _text(r'$parent', _day);
      final edit = _text(
        r'$edit',
        _day,
        extra: {
          'msgtype': 'm.file',
          'm.relates_to': {'rel_type': 'm.replace', 'event_id': r'$parent'},
          'm.new_content': {
            'msgtype': 'm.file',
            'body': 'документ',
            'url': 'mxc://example.test/document',
            'info': {'thumbnail_url': 'mxc://example.test/preview'},
          },
        },
      );
      api.pages[null] = _page('start', [edit, parent]);
      api.events.addAll({r'$parent': parent, r'$edit': edit});
      api.media.addAll({
        'document': [97, 98, 99],
        'preview': [97, 98, 99],
      });

      final plan = await api.preflight();
      expect(api.mediaReads, ['document', 'preview']);
      expect(api.writeCalls, isEmpty);
      final operation = await api.service.execute(plan);

      expect(operation.completed, isTrue);
      expect(api.eventReads, [r'$parent', r'$edit']);
      expect(api.mediaReads, ['document', 'preview', 'document', 'preview']);
      expect(api.uploads, {
        _digest: [97, 98, 99],
      });
      final items = api.operation!['items'] as List;
      expect(items[1]['media'], {
        'm.new_content.url': {
          'sha256': _digest,
          'size': 3,
          'content_type': 'application/octet-stream',
        },
        'm.new_content.info.thumbnail_url': {
          'sha256': _digest,
          'size': 3,
          'content_type': 'application/octet-stream',
        },
      });
      expect(api.sentEvents[1]!['content'], {
        'msgtype': 'm.file',
        'body': 'сообщение',
        'm.relates_to': {'rel_type': 'm.replace', 'event_id': r'$parent'},
        'm.new_content': {
          'msgtype': 'm.file',
          'body': 'документ',
          'info': <String, Object?>{},
        },
      });
    },
  );

  test('сохраняет одну одинаковую реакцию от служебного аккаунта', () async {
    final api = _Fixture();
    final events = [
      _text(r'$parent', _day),
      _reaction(r'$first', _absent, '+'),
      _reaction(r'$duplicate', _otherAbsent, '+'),
      _reaction(r'$different', _otherAbsent, '-'),
      _reaction(r'$preserved', _local, '+'),
    ];
    api.pages[null] = _page('start', events.reversed.toList());
    for (final event in events) {
      api.events[event['event_id'] as String] = event;
    }

    final plan = await api.preflight(includeAbsent: true);

    expect(plan.relationSkipped, 1);
    expect(plan.service, 2);
    expect(plan.preserved, 2);
    await api.service.execute(plan);
    expect(api.eventReads, [
      r'$parent',
      r'$first',
      r'$different',
      r'$preserved',
    ]);
  });

  _Fixture withAttachment(
    Future<http.StreamedResponse> Function(http.BaseRequest) download, {
    bool encrypted = false,
    Duration? idleTimeout,
  }) {
    final api = _Fixture(
      download: download,
      crypto: const _FixtureCrypto(),
      checkOverrides: const {'max_upload_size': 12000},
      idleTimeout: idleTimeout,
    );
    final event = _event(
      r'$file',
      _day,
      content: {
        'msgtype': 'm.file',
        'body': 'документ',
        if (encrypted)
          'file': _encryptedFile('file')
        else
          'url': 'mxc://example.test/file',
      },
    );
    api.pages[null] = _page('start', [event]);
    api.events[r'$file'] = event;
    return api;
  }

  for (final (label, status, expectedReads) in [
    ('повторно получает файл', 200, 2),
    ('прекращает попытки после второго обрыва', 0, 2),
    ('не повторяет отказ в доступе', 403, 1),
  ]) {
    test('первый запрос до начала загрузки — $label', () async {
      final requests = <http.BaseRequest>[];
      final api = withAttachment((request) async {
        requests.add(request);
        if (status == 0 || (status == 200 && requests.length == 1)) {
          throw http.ClientException('Connection closed before headers');
        }
        return http.StreamedResponse(
          Stream.value([97, 98, 99]),
          status,
          contentLength: 3,
        );
      });

      final plan = await api.preflight();
      expect(requests, hasLength(expectedReads));
      expect(requests.toSet(), hasLength(expectedReads));
      for (final request in requests) {
        expect(request.headers['range'], isNull);
        expect(request.headers['authorization'], 'Bearer fixture-token');
        expect(request.followRedirects, isFalse);
      }
      expect(plan.canStart, status == 200);
      expect(plan.missingFiles, status == 200 ? 0 : 1);
      expect(api.writeCalls, isEmpty);
    });
  }

  test('докачивает файл по частям при проверке и записи', () async {
    final bytes = List.generate(12000, (i) => i % 251);
    Stream<List<int>> interrupted() async* {
      yield bytes.sublist(0, 7998);
      yield [255, 255]; // Повреждённый хвост должен быть перезаписан.
      throw http.ClientException('unexpected EOF');
    }

    final ranges = <String?>[];
    final api = withAttachment((request) async {
      expect(request, isA<http.Abortable>());
      expect(request.followRedirects, isFalse);
      expect(request.headers['authorization'], 'Bearer fixture-token');
      final range = request.headers['range'];
      ranges.add(range);
      if (range == null) {
        return http.StreamedResponse(
          interrupted(),
          200,
          contentLength: bytes.length,
        );
      }
      final start = range == 'bytes=3904-' ? 3904 : 9000;
      final end = start == 3904 ? 8999 : 11999;
      return http.StreamedResponse(
        Stream.value(bytes.sublist(start, end + 1)),
        206,
        contentLength: end + 1 - start,
        headers: {'content-range': 'bytes $start-$end/12000'},
      );
    });

    final plan = await api.preflight();
    // AC:RL-private-history-import/43
    expect(plan.canStart, isTrue);
    expect(api.writeCalls, isEmpty);
    final operation = await api.service.execute(plan);
    expect(operation.completed, isTrue);
    const sequence = [null, 'bytes=3904-', 'bytes=9000-'];
    expect(ranges, [...sequence, ...sequence]);
    expect(api.uploads.values.single, orderedEquals(bytes));
    expect(api.sentEvents, hasLength(1));
  });

  test(
    'отменяет зависший запрос и заменяет тело при полном ответе на Range',
    () async {
      final aborted = Completer<void>();
      final stalled = StreamController<List<int>>();
      addTearDown(() => unawaited(stalled.close()));
      final ranges = <String?>[];
      final api = withAttachment(
        (request) async {
          final range = request.headers['range'];
          ranges.add(range);
          if (ranges.length == 1) {
            unawaited(
              (request as http.Abortable).abortTrigger!.then(
                (_) => aborted.complete(),
              ),
            );
            stalled.add([0]);
            return http.StreamedResponse(stalled.stream, 200, contentLength: 3);
          }
          return http.StreamedResponse(
            Stream.value([97, 98, 99]),
            200,
            contentLength: 3,
          );
        },
        encrypted: true,
        idleTimeout: const Duration(milliseconds: 100),
      );

      final plan = await api.preflight();
      // AC:RL-private-history-import/44
      expect(plan.canStart, isTrue);
      expect(aborted.isCompleted, isTrue);
      expect(ranges, [null, 'bytes=0-']);
      await api.service.execute(plan);
      expect(api.uploads.values.single, [6, 7, 8]);
    },
  );

  test(
    'после докачки трёх файлов можно подтвердить пропуск семи сообщений',
    () async {
      final resumed = <String>[];
      final api = _Fixture(
        encryption: _ImportEncryption(_DeviceKeyManager()),
        keyResponseIdleTimeout: const Duration(milliseconds: 30),
        crypto: const _FixtureCrypto(),
        download: (request) async {
          if (request.headers['range'] == null) {
            return http.StreamedResponse(
              Stream.value([97]),
              200,
              contentLength: 3,
            );
          }
          resumed.add(request.url.pathSegments.last);
          return http.StreamedResponse(
            Stream.value([97, 98, 99]),
            206,
            contentLength: 3,
            headers: {'content-range': 'bytes 0-2/3'},
          );
        },
      );
      final files = [
        for (var i = 0; i < 3; i++)
          _event(
            '\$file-$i',
            _day,
            content: {
              'msgtype': 'm.file',
              'body': 'документ $i',
              'file': _encryptedFile('file-$i'),
            },
          ),
      ];
      api.pages[null] = _page('start', [
        for (var i = 0; i < 7; i++)
          _encrypted('\$locked-$i', 'no-key', 'opaque'),
        ...files,
      ]);
      for (final event in files) {
        api.events[event['event_id'] as String] = event;
      }

      final plan = await api.preflight();
      expect(plan.missingKeys, 7);
      expect(plan.missingFiles, 0);
      expect(plan.total, 3);
      expect(plan.canStart, isFalse);
      expect(plan.canSkipMissingKeys, isTrue);
      expect(resumed, unorderedEquals(['file-0', 'file-1', 'file-2']));
      expect(api.writeCalls, isEmpty);
      await api.service.execute(plan, skipMissingKeys: true);
      expect(api.sentEvents, hasLength(3));
      expect(api.uploads.values.single, [6, 7, 8]);
    },
  );

  for (final (label, status, range, data) in [
    ('отказано в доступе', 403, null, [97, 98, 99]),
    ('переадресация', 302, null, [97, 98, 99]),
    ('неверное начало', 206, 'bytes 1-2/3', [98, 99]),
    ('неверный конец', 206, 'bytes 0-3/3', [97, 98, 99]),
    ('другой размер', 206, 'bytes 0-2/4', [97, 98, 99]),
    ('лишние байты', 206, 'bytes 0-1/3', [97, 98, 99]),
    ('неверный хеш', 206, 'bytes 0-2/3', [97, 98, 100]),
    ('размер изменился при полном ответе', 200, null, [97, 98, 99, 100]),
  ]) {
    test('блокирует импорт после докачки — $label', () async {
      final ranges = <String?>[];
      final api = withAttachment((request) async {
        ranges.add(request.headers['range']);
        if (ranges.length == 1) {
          return http.StreamedResponse(
            Stream.value([97]),
            200,
            contentLength: 3,
          );
        }
        return http.StreamedResponse(
          Stream.value(data),
          status,
          headers: {if (range != null) 'content-range': range},
        );
      }, encrypted: true);
      final plan = await api.preflight();
      // AC:RL-private-history-import/45
      expect(ranges, [null, 'bytes=0-']);
      expect(plan.missingFileEventIds, [r'$file']);
      expect(plan.canStart, isFalse);
      expect(plan.canSkipMissingKeys, isFalse);
      expect(api.writeCalls, isEmpty);
    });
  }

  for (final size in [null, 12001]) {
    test('блокирует превышение лимита при размере ответа $size', () async {
      var reads = 0;
      final api = withAttachment((request) async {
        reads++;
        return http.StreamedResponse(
          Stream.value(Uint8List(12001)),
          200,
          contentLength: size,
        );
      });
      final plan = await api.preflight();
      expect(reads, 1);
      expect(plan.missingFileEventIds, [r'$file']);
      expect(plan.canStart, isFalse);
      expect(api.writeCalls, isEmpty);
    });
  }

  for (final headersArrive in [false, true]) {
    final phase = headersArrive ? 'после заголовков' : 'до заголовков';
    test('прерывает зависшее скачивание $phase', () async {
      final chunks = StreamController<List<int>>();
      final started = Completer<void>();
      final releaseHeaders = Completer<http.StreamedResponse>();
      final aborted = Completer<void>();
      final api = _Fixture(
        idleTimeout: const Duration(milliseconds: 100),
        download: (request) {
          if (request is http.Abortable) {
            unawaited(request.abortTrigger?.then((_) => aborted.complete()));
          }
          started.complete();
          return headersArrive
              ? Future.value(http.StreamedResponse(chunks.stream, 200))
              : releaseHeaders.future;
        },
      );
      api.pages[null] = _page('start', [
        _event(
          r'$attachment',
          _day,
          content: {
            'msgtype': 'm.file',
            'body': 'документ',
            'url': 'mxc://example.test/attachment',
          },
        ),
        _text(r'$text', _day),
      ]);

      try {
        final checking = api.preflight();
        await started.future.timeout(const Duration(seconds: 3));
        if (headersArrive) chunks.add([1]);
        final result = await checking.timeout(const Duration(seconds: 2));
        expect(result.missingFileEventIds, [r'$attachment']);
        expect(result.total, 1);
        expect(result.canStart, isFalse);
        expect(api.writeCalls, isEmpty);
        await aborted.future.timeout(const Duration(seconds: 2));
      } finally {
        unawaited(chunks.close());
      }
    });
  }

  test('блокирует пустой файл, даже когда скачивание ответило 200', () async {
    final api = _Fixture();
    api.pages[null] = _page('start', [
      _event(
        r'$empty',
        _day,
        content: {
          'msgtype': 'm.file',
          'body': 'документ',
          'url': 'mxc://example.test/empty',
        },
      ),
    ]);
    api.media['empty'] = [];

    final plan = await api.preflight();

    expect(plan.missingFileEventIds, [r'$empty']);
    expect(plan.canStart, isFalse);
    expect(api.writeCalls, isEmpty);
  });

  test('блокирует повреждённую миниатюру до расшифровки', () async {
    final api = _Fixture(crypto: const _FixtureCrypto());
    final event = _event(
      r'$image',
      _day,
      content: {
        'msgtype': 'm.image',
        'body': 'картинка',
        'file': _encryptedFile('image'),
        'info': {'thumbnail_file': _encryptedFile('thumbnail')},
      },
    );
    api.pages[null] = _page('start', [event]);
    api.media.addAll({
      'image': [97, 98, 99],
      'thumbnail': [97, 98, 100],
    });

    final plan = await api.preflight();

    expect(plan.missingFileEventIds, [r'$image']);
    expect(plan.missingFiles, 1);
    expect(plan.canStart, isFalse);
    expect(api.writeCalls, isEmpty);
  });

  test(
    'сохраняет ключи файлов на устройстве и загружает открытые байты',
    () async {
      final api = _Fixture(crypto: const _FixtureCrypto());
      final event = _event(
        r'$file',
        _day,
        content: {
          'msgtype': 'm.file',
          'body': 'документ',
          'file': _encryptedFile('file'),
        },
      );
      api.pages[null] = _page('start', [event]);
      api.events[r'$file'] = event;
      api.media['file'] = [97, 98, 99];

      await api.service.execute(await api.preflight());

      expect(api.uploads.values.single, [6, 7, 8]);
      expect(api.sentEvents[0]!['content'], {
        'msgtype': 'm.file',
        'body': 'документ',
      });
    },
  );

  test(
    'перечитывает хеш файла и останавливается после изменения байтов',
    () async {
      final api = _Fixture();
      final event = _event(
        r'$file',
        _day,
        content: {
          'msgtype': 'm.file',
          'body': 'документ',
          'url': 'mxc://example.test/document',
        },
      );
      api.pages[null] = _page('start', [event]);
      api.events[r'$file'] = event;
      api.media['document'] = [97, 98, 99];
      final plan = await api.preflight();
      api.media['document'] = [97, 98, 100];

      await expectLater(
        api.service.execute(plan),
        throwsA(_failure('source_media_changed')),
      );
      expect(api.uploads, isEmpty);
      expect(api.sentEvents, isEmpty);
    },
  );

  test(
    'подтверждает текстовый ответ без недоступного родителя и файла',
    () async {
      final api = _Fixture();
      final event = _event(
        r'$reply',
        _day,
        content: {
          'msgtype': 'm.file',
          'body': 'ответ',
          'url': 'mxc://example.test/document',
          ..._reply(r'$outside'),
        },
      );
      api.pages[null] = _page('start', [event]);
      api.events[r'$reply'] = event;
      api.media['document'] = [97, 98, 99];

      await api.service.execute(await api.preflight());

      expect(api.mediaReads, ['document']);
      expect(api.uploads, isEmpty);
      expect((api.operation!['items'] as List).single, {
        'event_id': r'$reply',
        'type': 'm.room.message',
        'fallback_reply': true,
        'media': <String, Object?>{},
      });
      expect(api.sentEvents[0]!['content'], {
        'msgtype': 'm.file',
        'body': 'ответ',
        ..._reply(r'$outside'),
      });
    },
  );

  test('пропускает правку сообщения другого автора', () async {
    final api = _Fixture();
    api.pages[null] = _page('start', [
      _text(
        r'$edit',
        _day,
        extra: {
          'm.relates_to': {'rel_type': 'm.replace', 'event_id': r'$parent'},
          'm.new_content': {'msgtype': 'm.text', 'body': 'правка'},
        },
      ),
      _text(r'$parent', _day, sender: _absent),
    ]);

    final plan = await api.preflight(includeAbsent: true);

    expect(plan.total, 1);
    expect(plan.relationSkipped, 1);
  });

  test('оставляет только публичный код серверной ошибки импорта', () async {
    final api = _Fixture(checkError: 'LIZA_IMPORT_OUTSIDE_AUDIENCE');

    await expectLater(
      api.service.check(source: api.source, target: api.target),
      throwsA(_failure('LIZA_IMPORT_OUTSIDE_AUDIENCE')),
    );
    expect(api.pageReads, isEmpty);
  });

  test(
    'берёт оставшиеся ID из операции и перечитывает без новой пагинации',
    () async {
      final api = _Fixture();
      api.operation = api.descriptor({
        'operation_id': _operationId,
        'source_room_id': _sourceId,
        'start_ts': null,
        'end_ts': null,
        'include_absent': false,
        'audience': [_local],
        'mode': 'archive',
        'items': [
          {
            'event_id': r'$first',
            'type': 'm.room.message',
            'media': <String, Object?>{},
          },
          {
            'event_id': r'$remaining',
            'type': 'm.room.message',
            'media': <String, Object?>{},
          },
        ],
      })..['next_index'] = 1;
      api.events[r'$remaining'] = _text(r'$remaining', _day);
      final operation = await api.service.getOperation(api.target);
      final progress = <(int, int)>[];

      final finished = await api.service.resume(
        operation!,
        onProgress: (done, all) {
          progress.add((done, all));
        },
      );

      expect(api.pageReads, isEmpty);
      expect(api.eventReads, [r'$remaining']);
      expect(api.sentEvents.keys, [1]);
      expect(progress, [(1, 2), (2, 2)]);
      expect(finished.mode, HistoryImportMode.archive);
      expect(finished.markerEventId, r'$marker');
    },
  );
}

Matcher _failure(String code) =>
    isA<HistoryImportException>().having((error) => error.code, 'code', code);

Map<String, Object?> _page(String start, List<Object?> chunk, {String? end}) =>
    {'start': start, if (end != null) 'end': end, 'chunk': chunk};

Map<String, Object?> _event(
  String id,
  DateTime time, {
  String type = 'm.room.message',
  String sender = _local,
  required Map<String, Object?> content,
}) => {
  'type': type,
  'event_id': id,
  'room_id': _sourceId,
  'sender': sender,
  'origin_server_ts': time.millisecondsSinceEpoch,
  'content': content,
};

Map<String, Object?> _text(
  String id,
  DateTime time, {
  String sender = _local,
  Map<String, Object?> extra = const {},
}) => _event(
  id,
  time,
  sender: sender,
  content: {'msgtype': 'm.text', 'body': 'сообщение', ...extra},
);

Map<String, Object?> _reply(String id) => {
  'm.relates_to': {
    'm.in_reply_to': {'event_id': id},
  },
};

Map<String, Object?> _encrypted(
  String id,
  String sessionId,
  String ciphertext,
) => _event(
  id,
  _day,
  type: EventTypes.Encrypted,
  content: {
    'algorithm': AlgorithmTypes.megolmV1AesSha2,
    'session_id': sessionId,
    'sender_key': 'sender-key',
    'ciphertext': ciphertext,
  },
);

Map<String, Object?> _encryptText(vod.GroupSession session, String id) =>
    _encrypted(
      id,
      session.sessionId,
      session.encrypt(
        jsonEncode({
          'room_id': _sourceId,
          'type': EventTypes.Message,
          'content': {'msgtype': 'm.text', 'body': id},
        }),
      ),
    );

SessionKey _storedKey(vod.InboundGroupSession session) => SessionKey(
  content: {},
  inboundGroupSession: session,
  key: _local,
  roomId: _sourceId,
  sessionId: session.sessionId,
  senderKey: 'sender-key',
  senderClaimedKeys: {},
);

Map<String, Object?> _reaction(String id, String sender, String key) => _event(
  id,
  _day,
  sender: sender,
  type: 'm.reaction',
  content: {
    'm.relates_to': {
      'rel_type': 'm.annotation',
      'event_id': r'$parent',
      'key': key,
    },
  },
);

Map<String, Object?> _encryptedFile(String id) => {
  'v': 'v2',
  'url': 'mxc://example.test/$id',
  'key': {
    'kty': 'oct',
    'alg': 'A256CTR',
    'key_ops': ['decrypt'],
    'k': base64Url.encode(List.filled(32, 0)),
  },
  'iv': base64.encode(List.filled(16, 0)),
  'hashes': {'sha256': 'ungWv48Bz+pBQUDeXa4iI7ADYaOWF3qctBD/YfIAFa0'},
};

class _FixtureCrypto extends NativeImplementationsDummy {
  const _FixtureCrypto();

  @override
  Future<Uint8List?> decryptFile(
    EncryptedFile file, {
    bool retryInDummy = true,
  }) async => Uint8List.fromList([6, 7, 8]);
}

class _Fixture {
  Future<http.Response> Function(http.Request request)? capsuleRequest;
  Future<http.Response> Function(http.Request request)? memoryRequest;
  final pages = <String?, Map<String, Object?>>{};
  final forwardPages = <String?, Map<String, Object?>>{};
  final events = <String, Map<String, Object?>>{};
  final media = <String, List<int>>{};
  final uploads = <String, List<int>>{};
  final sentEvents = <int, Map<String, Object?>>{};
  final pageReads = <String?>[];
  final eventReads = <String>[];
  final mediaReads = <String>[];
  final backupReads = <String>[];
  final backupSessions = <String>{};
  Future<http.Response>? backupResponse;
  final writeCalls = <String>[];
  final operationStatusQueries = <bool>[];
  final NativeImplementations crypto;
  final Future<http.StreamedResponse> Function(http.BaseRequest)? download;
  final Duration? idleTimeout;
  final Duration? keyResponseIdleTimeout;
  final Duration? keyResponseMaxTimeout;
  final String? checkError;
  final Map<String, Object?> checkOverrides;
  final Encryption? encryption;
  final String? userId;
  Map<String, Object?>? operation;

  _Fixture({
    this.crypto = NativeImplementations.dummy,
    this.download,
    this.idleTimeout,
    this.keyResponseIdleTimeout,
    this.keyResponseMaxTimeout,
    this.checkError,
    this.checkOverrides = const {},
    this.encryption,
    this.userId,
  }) {
    addTearDown(() => client.dispose(closeDatabase: false));
  }

  late final client =
      _FixtureClient(
          httpClient: _ImportMockClient(_request, download),
          nativeImplementations: crypto,
          encryption: encryption,
          userID: userId,
        )
        ..homeserver = Uri.https('example.test')
        ..accessToken = 'fixture-token';

  late final service = HistoryImportService(
    client,
    keyDispatchIdleTimeout: idleTimeout ?? const Duration(seconds: 12),
    keyResponseIdleTimeout:
        keyResponseIdleTimeout ?? const Duration(seconds: 8),
    keyResponseMaxTimeout:
        keyResponseMaxTimeout ?? const Duration(seconds: 120),
    sourceMediaIdleTimeout: idleTimeout ?? const Duration(seconds: 30),
  );
  late final source = Room(id: _sourceId, client: client);
  late final target = Room(id: _targetId, client: client);

  void addPickerRoom(
    String id,
    String name, {
    int power = 99,
    String? type,
    bool encrypted = false,
  }) {
    final room = Room(id: id, client: client)..partial = false;
    final states = <String, Map<String, Object?>>{
      EventTypes.RoomCreate: {if (type != null) 'type': type},
      EventTypes.RoomName: {'name': name},
      EventTypes.RoomPowerLevels: {
        'users': {_local: power},
      },
      if (encrypted)
        EventTypes.Encryption: {'algorithm': AlgorithmTypes.megolmV1AesSha2},
    };
    for (final entry in states.entries) {
      room.setState(
        StrippedStateEvent(
          type: entry.key,
          stateKey: '',
          senderId: '@creator:example.test',
          content: entry.value,
        ),
        notifyRoomState: false,
      );
    }
    client.rooms.add(room);
  }

  Future<HistoryImportPlan> preflight({
    HistoryImportRange range = const HistoryImportRange(),
    bool includeAbsent = false,
  }) async => service.preflight(
    source: source,
    target: target,
    check: await service.check(source: source, target: target),
    range: range,
    includeAbsent: includeAbsent,
  );

  Map<String, Object?> descriptor(Map<String, Object?> body) => {
    ...body,
    'source_name': 'Исходная',
    'target_name': 'Целевая',
    'target_room_id': _targetId,
    'next_index': 0,
    'completed': false,
    'marker_event_id': null,
  };

  Future<http.Response> _request(http.Request request) async {
    final segments = request.url.pathSegments;
    if (segments.contains('chat-capsules')) return capsuleRequest!(request);
    if (segments.contains('memory')) {
      if (memoryRequest != null) return memoryRequest!(request);
      expect(request.method, 'GET');
      expect(segments.last, 'memory');
      return _json({'errcode': 'M_NOT_FOUND'}, status: 404);
    }
    if (segments.contains('room_keys')) {
      backupReads.add(segments.last);
      expect(request.method, 'GET');
      expect(segments, [
        '_matrix',
        'client',
        'v3',
        'room_keys',
        'keys',
        _sourceId,
      ]);
      expect(request.url.queryParameters['version'], '1');
      if (backupResponse case final response?) {
        return response;
      }
      return _json({
        'sessions': {
          for (final id in backupSessions)
            id: {
              'first_message_index': 0,
              'forwarded_count': 0,
              'is_verified': true,
              'session_data': {'ciphertext': 'opaque'},
            },
        },
      });
    }
    if (segments.last == 'messages') {
      expect(segments[4], _sourceId);
      final token = request.url.queryParameters['from'];
      pageReads.add(token);
      final pagination = switch (request.url.queryParameters['dir']) {
        'b' => pages,
        'f' => forwardPages,
        _ => throw StateError('Не указано направление пагинации'),
      };
      return _json(pagination[token]!);
    }
    if (segments.length == 7 && segments[5] == 'event') {
      expect(segments[4], _sourceId);
      eventReads.add(segments.last);
      return _json(events[segments.last]!);
    }
    if (segments.contains('download')) {
      expect(segments.take(6), [
        '_matrix',
        'client',
        'v1',
        'media',
        'download',
        'example.test',
      ]);
      expect(request.headers['authorization'], 'Bearer fixture-token');
      mediaReads.add(segments.last);
      final bytes = media[segments.last];
      if (bytes == null) return _json({'errcode': 'M_NOT_FOUND'}, status: 404);
      return http.Response.bytes(bytes, 200);
    }
    expect(segments.take(7), [
      '_matrix',
      'client',
      'unstable',
      'ru.liza.history_import',
      'v1',
      'rooms',
      _targetId,
    ]);
    if (segments.last == 'check') {
      expect(jsonDecode(request.body), {'source_room_id': _sourceId});
      if (checkError != null) {
        return _json({
          'errcode': checkError,
          'error': 'Детали запроса',
        }, status: 403);
      }
      return _json({
        'source_name': 'Исходная',
        'target_name': 'Целевая',
        'mode': 'timeline',
        'audience': [
          {'user_id': _local, 'display_name': 'Анна'},
        ],
        'preserve_authors': [_local],
        'source_members': [_local, _absent, _otherAbsent],
        'max_upload_size': 1024,
        ...checkOverrides,
      });
    }
    if (segments.last == 'operation' && request.method == 'GET') {
      final includeCompleted =
          request.url.queryParameters['include_completed'] == 'true';
      operationStatusQueries.add(includeCompleted);
      return _json({
        'operation': operation?['completed'] == true && !includeCompleted
            ? null
            : operation,
      });
    }
    writeCalls.add(request.url.path);
    if (segments.last == 'operation' && request.method == 'POST') {
      operation = descriptor(jsonDecode(request.body) as Map<String, Object?>);
      return _json({'operation': operation});
    }
    if (segments.last == 'finish') {
      operation!['completed'] = true;
      operation!['marker_event_id'] = r'$marker';
      return _json({'operation': operation});
    }
    if (segments[segments.length - 2] == 'events') {
      final index = int.parse(segments.last);
      sentEvents[index] = jsonDecode(request.body) as Map<String, Object?>;
      operation!['next_index'] = index + 1;
      return _json({'event_id': r'$written'});
    }
    if (segments[segments.length - 2] == 'media') {
      expect(request.headers['content-type'], 'application/octet-stream');
      expect(uploads, isNot(contains(segments.last)));
      uploads[segments.last] = request.bodyBytes;
      return _json({'uri': 'mxc://example.test/new'});
    }
    fail('Неожиданный запрос ${request.method} ${request.url.path}');
  }

  http.Response _json(Object? value, {int status = 200}) => http.Response(
    jsonEncode(value),
    status,
    headers: {'content-type': 'application/json; charset=utf-8'},
  );
}

class _ImportMockClient extends MockClient {
  _ImportMockClient(super.fn, this.download);

  final Future<http.StreamedResponse> Function(http.BaseRequest)? download;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    final download = this.download;
    if (download != null && request.url.pathSegments.contains('download')) {
      return download(request);
    }
    return super.send(request);
  }
}

class _FixtureClient extends Client {
  _FixtureClient({
    required super.httpClient,
    required super.nativeImplementations,
    this.encryption,
    this.userID,
  }) : super('import-test', database: _UnusedDatabase());

  @override
  final String? userID;

  @override
  final Encryption? encryption;

  @override
  String get deviceID => 'IMPORTER';
}

class _ImportEncryption extends _BackupEncryption {
  _ImportEncryption([KeyManager? keys])
    : super(keys ?? _MissingBackupKeyManager());

  @override
  String get identityKey => 'importer-key';

  final decodedIds = <String>[];

  @override
  Future<Event> decryptRoomEvent(
    Event event, {
    bool store = false,
    EventUpdateType updateType = EventUpdateType.timeline,
    bool waitForKeyBackupAndRetry = false,
  }) async {
    decodedIds.add(event.eventId);
    return Event(
      eventId: event.eventId,
      room: event.room,
      senderId: event.senderId,
      originServerTs: event.originServerTs,
      type: EventTypes.Message,
      content: {'msgtype': 'm.text', 'body': 'расшифрованная копия'},
      originalSource: event,
    );
  }
}

class _BackupEncryption implements Encryption {
  _BackupEncryption(this.keyManager);

  @override
  final KeyManager keyManager;
  @override
  bool get enabled => true;

  @override
  Future<void> dispose() async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _MissingBackupKeyManager implements KeyManager {
  final requests = <(String, String)>[];

  @override
  SessionKey? getInboundGroupSession(String roomId, String sessionId) => null;

  @override
  Future<SessionKey?> loadInboundGroupSession(
    String roomId,
    String sessionId,
  ) async => null;

  @override
  Future<bool> isCached() async => true;

  @override
  Future<void> loadSingleKey(String roomId, String sessionId) async {
    requests.add((roomId, sessionId));
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _DeviceKeyManager extends _MissingBackupKeyManager {
  final restored = <String>[];
  final backupKeys = <String, SessionKey>{};

  @override
  Future<GetRoomKeysVersionCurrentResponse> getRoomKeysBackupInfo([
    bool useCache = true,
  ]) async => GetRoomKeysVersionCurrentResponse(
    algorithm: BackupAlgorithm.mMegolmBackupV1Curve25519AesSha2,
    authData: {},
    count: 1,
    etag: 'etag',
    version: '1',
  );

  @override
  Future<void> loadFromResponse(RoomKeys keys) async {
    final room = keys.rooms[_sourceId]!;
    final id = room.sessions.keys.single;
    restored.add(id);
    final key = backupKeys[id];
    if (key != null) sessions['$_sourceId|$id'] = key;
  }

  final deviceRequests = <(String, String, String?)>[];
  Completer<void> requestSent = Completer<void>();
  Future<void>? dispatch;
  SessionKey? session;
  final sessions = <String, SessionKey>{};

  @override
  SessionKey? getInboundGroupSession(String roomId, String sessionId) {
    final stored = sessions['$roomId|$sessionId'];
    if (stored != null) return stored;
    return session?.roomId == roomId && session?.sessionId == sessionId
        ? session
        : null;
  }

  @override
  Future<void> request(
    Room room,
    String sessionId,
    String? senderKey, {
    bool tryOnlineBackup = true,
    bool onlineKeyBackupOnly = false,
  }) async {
    deviceRequests.add((room.id, sessionId, senderKey));
    if (!requestSent.isCompleted) requestSent.complete();
    if (dispatch case final response?) await response;
  }

  void receive(Room room, SessionKey key) {
    session = key;
    sessions['${key.roomId}|${key.sessionId}'] = key;
    room.onSessionKeyReceived.add(key.sessionId);
  }
}

class _UnusedDatabase implements DatabaseApi {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

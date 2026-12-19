// ledger:RL-chat-audit-december
// ignore_for_file: depend_on_referenced_packages

import 'dart:convert';
import 'dart:typed_data';

import 'package:cross_file/cross_file.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:matrix/matrix.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/config/setting_keys.dart';
import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat/capsule_upload_widget.dart';

import '../../utils/test_client.dart';

Widget _wrapWidget(Widget child, {Brightness brightness = Brightness.light}) =>
    MaterialApp(
      locale: const Locale('ru'),
      localizationsDelegates: L10n.localizationsDelegates,
      supportedLocales: L10n.supportedLocales,
      theme: ThemeData(brightness: brightness, useMaterial3: true),
      home: Scaffold(body: SingleChildScrollView(child: Center(child: child))),
    );

XFile _fakeFile(String name, List<int> bytes) =>
    XFile.fromData(Uint8List.fromList(bytes), name: name, path: name);

const _fastUploader = CapsuleChatUploader(
  maxChunkAttempts: 3,
  retryBaseDelay: Duration.zero,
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
    await client.dispose(closeDatabase: true);
  });

  // AC:RL-chat-audit-december/5f
  for (final brightness in [Brightness.light, Brightness.dark]) {
    testWidgets(
      'Карточка виджета соответствует стандарту card ≤400 px, шагу 1 и форматам 1 в 1 ($brightness)',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(1024, 720));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        var closed = false;
        await tester.pumpWidget(
          _wrapWidget(
            CapsuleUploadWidget(
              room: room,
              uploader: _fastUploader,
              onClose: () => closed = true,
            ),
            brightness: brightness,
          ),
        );
        await tester.pumpAndSettle();
        final card = find.byKey(const ValueKey('capsule-upload-widget'));
        expect(card, findsOneWidget);
        expect(tester.getSize(card).width, lessThanOrEqualTo(400));
        expect(find.text('Капсула'), findsOneWidget);
        expect(find.text('Шаг 1 из 2'), findsOneWidget);
        expect(find.text('Создать капсулу'), findsOneWidget);
        expect(find.text('Загрузите запись созвона или документ.'), findsOneWidget);
        expect(find.byKey(const ValueKey('capsule-upload-tab-file')), findsOneWidget);
        expect(find.byKey(const ValueKey('capsule-upload-tab-link')), findsOneWidget);
        expect(
          find.byKey(const ValueKey('capsule-upload-dropzone')),
          findsOneWidget,
        );
        expect(find.text('Перетащите файл сюда'), findsOneWidget);
        expect(
          find.text('Видео, аудио или текст (TXT, DOCX, PDF)'),
          findsOneWidget,
        );
        expect(find.text('Выбрать файл'), findsOneWidget);
        await tester.tap(find.byKey(const ValueKey('capsule-upload-close')));
        await tester.pumpAndSettle();
        expect(closed, isTrue);
      },
    );
  }

  testWidgets(
    'Клиентская валидация 1 в 1: отклоняет .doc, неподдерживаемые, пустые, лимиты и мульти-дроп без сетевых запросов',
    (tester) async {
      final original = client.httpClient;
      addTearDown(() => client.httpClient = original);
      var networkCalls = 0;
      client.httpClient = MockClient((_) async {
        networkCalls++;
        return http.Response('{}', 500);
      });

      final key = GlobalKey<CapsuleUploadWidgetState>();
      await tester.pumpWidget(
        _wrapWidget(
          CapsuleUploadWidget(
            key: key,
            room: room,
            uploader: _fastUploader,
            onClose: () {},
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Мульти-дроп на шаге 1 — без угадывания primaryIndex.
      await key.currentState!.handleDroppedFiles([
        _fakeFile('Повестка.txt', [1, 2, 3]),
        _fakeFile('Запись.mp4', [4, 5, 6]),
      ]);
      await tester.pumpAndSettle();
      expect(
        find.textContaining('Сначала загрузите один файл-основу'),
        findsOneWidget,
      );

      // Legacy .doc — явная подсказка про DOCX/PDF.
      await key.currentState!.handleDroppedFiles([
        _fakeFile('старый.doc', [1, 2, 3]),
      ]);
      await tester.pumpAndSettle();
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('capsule-upload-inline-error')),
          matching: find.textContaining('DOCX или PDF'),
        ),
        findsOneWidget,
      );

      // Убранные m4v/avi и неподдерживаемые форматы.
      for (final badName in ['clip.avi', 'clip.m4v', 'slides.pptx', 'noext']) {
        await key.currentState!.handleDroppedFiles([
          _fakeFile(badName, [1, 2]),
        ]);
        await tester.pumpAndSettle();
        expect(find.textContaining('Этот файл не подходит'), findsOneWidget);
      }

      // Пустой файл.
      await key.currentState!.handleDroppedFiles([
        _fakeFile('empty.docx', []),
      ]);
      await tester.pumpAndSettle();
      expect(find.textContaining('Файл пустой'), findsOneWidget);

      // Юнит-проверка лимитов 1 в 1 (TXT 2 МБ, DOCX 50 МБ, PDF 100 МБ, медиа 5 ГБ).
      final l10n = L10n.of(tester.element(find.byType(CapsuleUploadWidget)));
      expect(
        validateCapsuleBaseFile('note.txt', kCapsuleMaxTxtBytes, l10n),
        isNull,
      );
      expect(
        validateCapsuleBaseFile('note.txt', kCapsuleMaxTxtBytes + 1, l10n),
        contains('2 МБ'),
      );
      expect(
        validateCapsuleBaseFile('doc.docx', kCapsuleMaxDocxBytes, l10n),
        isNull,
      );
      expect(
        validateCapsuleBaseFile('doc.docx', kCapsuleMaxDocxBytes + 1, l10n),
        contains('50 МБ'),
      );
      expect(
        validateCapsuleBaseFile('doc.pdf', kCapsuleMaxPdfBytes, l10n),
        isNull,
      );
      expect(
        validateCapsuleBaseFile('doc.pdf', kCapsuleMaxPdfBytes + 1, l10n),
        contains('100 МБ'),
      );
      expect(
        validateCapsuleBaseFile('call.m4a', kCapsuleMaxMediaBytes, l10n),
        isNull,
      );
      expect(
        validateCapsuleBaseFile('call.mp4', kCapsuleMaxMediaBytes + 1, l10n),
        contains('5 ГБ'),
      );
      expect(networkCalls, 0);
    },
  );

  testWidgets(
    'Шаг 1 (с ретраем чанка) → Шаг 2: DOCX основа + PDF/TXT вложения, точечный повтор сбойного без дублей',
    (tester) async {
      final original = client.httpClient;
      addTearDown(() => client.httpClient = original);
      final createPayloads = <Map<String, dynamic>>[];
      var baseChunkFailures = 0;
      var badAttachFailedOnce = false;
      var uploadSeq = 0;

      client.httpClient = MockClient((req) async {
        if (req.url.path == '/liza/chat-capsules/uploads') {
          final body = jsonDecode(req.body) as Map<String, dynamic>;
          createPayloads.add(body);
          if (body['filename'] == 'broken.pptx' && !badAttachFailedOnce) {
            badAttachFailedOnce = true;
            return http.Response.bytes(
              utf8.encode(jsonEncode({'detail': 'Временный сбой хранилища'})),
              500,
              headers: {'content-type': 'application/json; charset=utf-8'},
            );
          }
          final id = 'u-${++uploadSeq}';
          return http.Response(
            jsonEncode({
              'upload_id': id,
              'chunk_size': 65536,
              'uploaded_bytes': 0,
            }),
            200,
          );
        }
        if (req.url.path == '/liza/chat-capsules/uploads/u-1/chunk') {
          if (baseChunkFailures == 0) {
            baseChunkFailures++;
            return http.Response('{"detail":"try again"}', 503);
          }
          return http.Response('{"uploaded_bytes":10}', 200);
        }
        if (req.url.path.endsWith('/chunk')) {
          return http.Response('{"uploaded_bytes":5}', 200);
        }
        if (req.url.path == '/liza/chat-capsules/uploads/u-1/complete') {
          return http.Response('{"capsule_id":"cap-42"}', 202);
        }
        if (req.url.path.endsWith('/complete')) {
          return http.Response(
            '{"capsule_id":"cap-42","file_id":"f-1","waiting":false}',
            202,
          );
        }
        return http.Response('{}', 404);
      });

      final key = GlobalKey<CapsuleUploadWidgetState>();
      String? openedCapsule;
      await tester.pumpWidget(
        _wrapWidget(
          CapsuleUploadWidget(
            key: key,
            room: room,
            isDragging: true,
            uploader: _fastUploader,
            onClose: () {},
            onOpenCapsule: (_, _, id) async => openedCapsule = id,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        find.text('Отпустите файл для загрузки'),
        findsOneWidget,
      );

      // Шаг 1: загрузка DOCX как основы (с временным 503 на первом чанке).
      await key.currentState!.handleDroppedFiles([
        _fakeFile('Договор.docx', [1, 2, 3, 4, 5, 6, 7, 8, 9, 10]),
      ]);
      await tester.pumpAndSettle();

      expect(baseChunkFailures, 1);
      expect(
        find.byKey(const ValueKey('capsule-upload-attachments')),
        findsOneWidget,
      );
      expect(find.text('Шаг 2 из 2 · Можно пропустить'), findsOneWidget);
      expect(find.text('Добавить вложения?'), findsOneWidget);
      expect(
        find.text(
          'Капсула уже собирается. Прикрепите к ней презентации, документы или другие файлы.',
        ),
        findsOneWidget,
      );
      expect(find.text('Договор.docx'), findsOneWidget);
      expect(find.text('Основной файл загружен'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('capsule-upload-attachments-primary-pick')),
        findsOneWidget,
      );

      // Шаг 2: дроп двух вложений (одно падает, второе проходит).
      await key.currentState!.handleDroppedFiles([
        _fakeFile('broken.pptx', [1, 2, 3, 4, 5]),
        _fakeFile('Приложение.pdf', [6, 7, 8, 9, 10]),
      ]);
      await tester.pumpAndSettle();

      expect(find.text('Временный сбой хранилища'), findsOneWidget);
      expect(find.text('Готово'), findsNWidgets(2));
      final retryBtn = find.byKey(const ValueKey('capsule-attachment-retry-att-1'));
      expect(retryBtn, findsOneWidget);

      // Точечный повтор сбойного файла не дублирует уже загруженный PDF.
      await tester.tap(retryBtn);
      await tester.pumpAndSettle();
      // 2 бейджа «Готово» у вложений + 1 кнопка «Готово» внизу карточки.
      expect(find.text('Готово'), findsNWidgets(3));
      expect(find.text('Открыть капсулу'), findsOneWidget);

      expect(createPayloads[0], {
        'filename': 'Договор.docx',
        'size': 10,
        'force': false,
        'purpose': 'recording',
      });
      final pdfCreates = createPayloads
          .where((p) => p['filename'] == 'Приложение.pdf')
          .toList();
      final brokenCreates = createPayloads
          .where((p) => p['filename'] == 'broken.pptx')
          .toList();
      expect(pdfCreates, hasLength(1));
      expect(pdfCreates.single, {
        'filename': 'Приложение.pdf',
        'size': 5,
        'purpose': 'attachment',
        'capsule_id': 'cap-42',
      });
      expect(brokenCreates, hasLength(2));

      final openBtn = find.byKey(const ValueKey('capsule-upload-open'));
      await tester.ensureVisible(openBtn);
      await tester.tap(openBtn);
      await tester.pumpAndSettle();
      expect(openedCapsule, 'cap-42');
    },
  );

  testWidgets(
    'Шаг 2 можно пропустить, а закрытие на шаге 2 не отменяет созданную капсулу',
    (tester) async {
      final original = client.httpClient;
      addTearDown(() => client.httpClient = original);
      var cancelCalls = 0;
      client.httpClient = MockClient((req) async {
        if (req.url.path.endsWith('/cancel')) {
          cancelCalls++;
          return http.Response('', 204);
        }
        if (req.url.path == '/liza/chat-capsules/uploads') {
          return http.Response(
            jsonEncode({
              'upload_id': 'u-skip',
              'chunk_size': 65536,
              'uploaded_bytes': 0,
            }),
            200,
          );
        }
        if (req.url.path == '/liza/chat-capsules/uploads/u-skip/chunk') {
          return http.Response('{"uploaded_bytes":4}', 200);
        }
        if (req.url.path == '/liza/chat-capsules/uploads/u-skip/complete') {
          return http.Response('{"capsule_id":"cap-99"}', 202);
        }
        return http.Response('{}', 404);
      });

      var closed = false;
      final key = GlobalKey<CapsuleUploadWidgetState>();
      await tester.pumpWidget(
        _wrapWidget(
          CapsuleUploadWidget(
            key: key,
            room: room,
            uploader: _fastUploader,
            onClose: () => closed = true,
          ),
        ),
      );
      await tester.pumpAndSettle();

      await key.currentState!.handleDroppedFiles([
        _fakeFile('Отчёт.pdf', [1, 2, 3, 4]),
      ]);
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('capsule-upload-skip')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('capsule-upload-skip')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('capsule-upload-done')), findsOneWidget);
      expect(find.text('Капсула создаётся'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('capsule-upload-close')));
      await tester.pumpAndSettle();
      expect(closed, isTrue);
      expect(cancelCalls, 0);
    },
  );

  testWidgets('Конфликт 409 предлагает повторную загрузку с force=true', (
    tester,
  ) async {
    final original = client.httpClient;
    addTearDown(() => client.httpClient = original);
    final forceFlags = <bool>[];
    client.httpClient = MockClient((req) async {
      if (req.url.path == '/liza/chat-capsules/uploads') {
        final body = jsonDecode(req.body) as Map<String, dynamic>;
        final force = body['force'] == true;
        forceFlags.add(force);
        if (!force) {
          return http.Response.bytes(
            utf8.encode(
              jsonEncode({
                'message': 'Эта запись уже загружена',
                'capsule_id': 'cap-old',
              }),
            ),
            409,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        }
        return http.Response(
          jsonEncode({
            'upload_id': 'u-force',
            'chunk_size': 65536,
            'uploaded_bytes': 0,
          }),
          200,
        );
      }
      if (req.url.path == '/liza/chat-capsules/uploads/u-force/chunk') {
        return http.Response('{"uploaded_bytes":4}', 200);
      }
      if (req.url.path == '/liza/chat-capsules/uploads/u-force/complete') {
        return http.Response('{"capsule_id":"cap-new"}', 202);
      }
      return http.Response('{}', 404);
    });

    await tester.pumpWidget(
      _wrapWidget(
        CapsuleUploadWidget(
          room: room,
          uploader: _fastUploader,
          onClose: () {},
          filePicker: () async => [_fakeFile('dup.mp4', [1, 2, 3, 4])],
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('capsule-upload-pick-button')));
    await tester.pumpAndSettle();

    expect(find.text('Эта запись уже загружена'), findsOneWidget);
    expect(find.text('Открыть существующую'), findsOneWidget);
    await tester.tap(find.text('Загрузить заново'));
    await tester.pumpAndSettle();

    expect(forceFlags, [false, true]);
    expect(
      find.byKey(const ValueKey('capsule-upload-attachments')),
      findsOneWidget,
    );
  });

  testWidgets('Ошибка валидации документа 422 от сервера показывается понятно', (
    tester,
  ) async {
    final original = client.httpClient;
    addTearDown(() => client.httpClient = original);
    client.httpClient = MockClient((req) async {
      if (req.url.path == '/liza/chat-capsules/uploads') {
        return http.Response(
          jsonEncode({
            'upload_id': 'u-scan',
            'chunk_size': 65536,
            'uploaded_bytes': 0,
          }),
          200,
        );
      }
      if (req.url.path == '/liza/chat-capsules/uploads/u-scan/chunk') {
        return http.Response('{"uploaded_bytes":4}', 200);
      }
      if (req.url.path == '/liza/chat-capsules/uploads/u-scan/complete') {
        return http.Response.bytes(
          utf8.encode(
            jsonEncode({
              'detail':
                  'В этом PDF нет текстового слоя (похоже на скан). Загрузите PDF с текстом или DOCX.',
            }),
          ),
          422,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      }
      return http.Response('{}', 404);
    });

    await tester.pumpWidget(
      _wrapWidget(
        CapsuleUploadWidget(
          room: room,
          uploader: _fastUploader,
          onClose: () {},
          filePicker: () async => [_fakeFile('scan.pdf', [1, 2, 3, 4])],
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('capsule-upload-pick-button')));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('capsule-upload-error')), findsOneWidget);
    expect(find.textContaining('нет текстового слоя'), findsOneWidget);
  });

  testWidgets(
    'При 404 от старого сервера доступен запасной переход в мини-апп Капсул',
    (tester) async {
      final original = client.httpClient;
      addTearDown(() => client.httpClient = original);
      client.httpClient = MockClient((_) async => http.Response('{}', 404));
      var fallbackOpened = false;
      await tester.pumpWidget(
        _wrapWidget(
          CapsuleUploadWidget(
            room: room,
            uploader: _fastUploader,
            onClose: () {},
            filePicker: () async => [_fakeFile('demo.mp4', [1, 2, 3])],
            onFallbackMiniApp: (_, _) async => fallbackOpened = true,
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('capsule-upload-pick-button')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('capsule-upload-error')),
        findsOneWidget,
      );
      await tester.tap(find.text('Открыть загрузку в Капсулах'));
      await tester.pumpAndSettle();
      expect(fallbackOpened, isTrue);
    },
  );

  testWidgets(
    'Вкладка «Ссылка» (Яндекс.Диск): проверка папки, выбор видео, создание и переход на шаг 2',
    (tester) async {
      final original = client.httpClient;
      addTearDown(() => client.httpClient = original);
      Map<String, dynamic>? createdPayload;

      client.httpClient = MockClient((req) async {
        if (req.url.path == '/liza/chat-capsules/uploads/link/check') {
          return http.Response.bytes(
            utf8.encode(
              jsonEncode({
                'kind': 'folder',
                'path': 'disk:/Записи',
                'items': [
                  {
                    'path': 'disk:/Записи/call.mp4',
                    'name': 'call.mp4',
                    'size': 2048,
                    'mime': 'video/mp4',
                    'recording': true,
                    'audio_only': false,
                  },
                  {
                    'path': 'disk:/Записи/audio.mp3',
                    'name': 'audio.mp3',
                    'size': 512,
                    'mime': 'audio/mpeg',
                    'recording': true,
                    'audio_only': true,
                  },
                ],
              }),
            ),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        }
        if (req.url.path == '/liza/chat-capsules/uploads/link') {
          createdPayload = jsonDecode(req.body) as Map<String, dynamic>;
          return http.Response('{"capsule_id":"cap-link-9"}', 201);
        }
        return http.Response('{}', 404);
      });

      await tester.pumpWidget(
        _wrapWidget(
          CapsuleUploadWidget(
            room: room,
            uploader: _fastUploader,
            onClose: () {},
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('capsule-upload-tab-link')));
      await tester.pumpAndSettle();
      expect(
        find.text(
          'Вставьте публичную ссылку на запись с Яндекс.Диска — файл или папку.',
        ),
        findsOneWidget,
      );

      await tester.enterText(
        find.byKey(const ValueKey('capsule-upload-link-input')),
        'https://yadi.sk/d/folder123',
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('capsule-upload-link-check')));
      await tester.pumpAndSettle();

      expect(find.text('call.mp4'), findsOneWidget);
      expect(find.text('audio.mp3'), findsOneWidget);

      await tester.tap(
        find.byKey(const ValueKey('capsule-upload-link-submit')),
      );
      await tester.pumpAndSettle();

      expect(createdPayload, {
        'url': 'https://yadi.sk/d/folder123',
        'path': 'disk:/Записи/call.mp4',
        'force': false,
      });
      expect(
        find.byKey(const ValueKey('capsule-upload-attachments')),
        findsOneWidget,
      );
      expect(find.text('call.mp4'), findsOneWidget);
      expect(find.text('Основной файл загружен'), findsOneWidget);
    },
  );

  testWidgets(
    'Вкладка «Ссылка»: отклоняет документ и поддерживает повтор с force=true при 409',
    (tester) async {
      final original = client.httpClient;
      addTearDown(() => client.httpClient = original);
      final forceFlags = <bool>[];
      var checkCount = 0;

      client.httpClient = MockClient((req) async {
        if (req.url.path == '/liza/chat-capsules/uploads/link/check') {
          checkCount++;
          if (checkCount == 1) {
            return http.Response.bytes(
              utf8.encode(
                jsonEncode({
                  'kind': 'file',
                  'path': null,
                  'name': 'report.pdf',
                  'size': 100,
                  'mime': 'application/pdf',
                  'recording': false,
                }),
              ),
              200,
              headers: {'content-type': 'application/json; charset=utf-8'},
            );
          }
          return http.Response.bytes(
            utf8.encode(
              jsonEncode({
                'kind': 'file',
                'path': null,
                'name': 'meeting.mp4',
                'size': 4096,
                'mime': 'video/mp4',
                'recording': true,
              }),
            ),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        }
        if (req.url.path == '/liza/chat-capsules/uploads/link') {
          final body = jsonDecode(req.body) as Map<String, dynamic>;
          final force = body['force'] == true;
          forceFlags.add(force);
          if (!force) {
            return http.Response.bytes(
              utf8.encode(
                jsonEncode({
                  'message': 'Эта запись уже есть',
                  'capsule_id': 'cap-old',
                }),
              ),
              409,
              headers: {'content-type': 'application/json; charset=utf-8'},
            );
          }
          return http.Response('{"capsule_id":"cap-forced"}', 201);
        }
        return http.Response('{}', 404);
      });

      await tester.pumpWidget(
        _wrapWidget(
          CapsuleUploadWidget(
            room: room,
            uploader: _fastUploader,
            onClose: () {},
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('capsule-upload-tab-link')));
      await tester.pumpAndSettle();

      // 1) Не видеозапись — кнопка создания недоступна, показана ошибка.
      await tester.enterText(
        find.byKey(const ValueKey('capsule-upload-link-input')),
        'https://yadi.sk/i/doc1',
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('capsule-upload-link-check')));
      await tester.pumpAndSettle();
      expect(
        find.text('Это не похоже на запись созвона: нужен видеофайл'),
        findsOneWidget,
      );
      final submitBtn = tester.widget<FilledButton>(
        find.byKey(const ValueKey('capsule-upload-link-submit')),
      );
      expect(submitBtn.onPressed, isNull);

      // 2) Валидная ссылка с 409 → повтор с force=true.
      await tester.enterText(
        find.byKey(const ValueKey('capsule-upload-link-input')),
        'https://yadi.sk/i/vid1',
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('capsule-upload-link-check')));
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const ValueKey('capsule-upload-link-submit')),
      );
      await tester.pumpAndSettle();

      expect(find.text('Эта запись уже есть'), findsOneWidget);
      await tester.tap(find.text('Загрузить заново'));
      await tester.pumpAndSettle();
      expect(forceFlags, [false, true]);
      expect(
        find.byKey(const ValueKey('capsule-upload-attachments')),
        findsOneWidget,
      );
    },
  );
}

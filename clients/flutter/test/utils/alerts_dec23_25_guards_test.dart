// ignore_for_file: depend_on_referenced_packages
// Воспроизводящие unit-тесты для Пакетов 1–7 разбора алертов 23–25.12:
// P-01 (WebNotificationAdapter), P-02 (InvalidMxcUriException / downloadMxcCached),
// P-03 (safeResizeImageSync), P-06 (SystemPasteboardReader),
// P-10 (SessionKeyRequestCoordinator + utdDetailForEvent),
// P-11 (WebAudioCache), P-14 (StartupGate).
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:image/image.dart' as img;
import 'package:matrix/matrix.dart';
import 'package:scroll_to_index/scroll_to_index.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:liza/utils/chat_scroll_geometry.dart';
import 'package:liza/utils/client_download_content_extension.dart';
import 'package:liza/utils/clipboard_paste.dart';
import 'package:liza/utils/journey_points.dart';
import 'package:liza/utils/safe_image_resizer.dart';
import 'package:liza/utils/session_key_request_coordinator.dart';
import 'package:liza/utils/startup_gate.dart';
import 'package:liza/utils/web_audio_cache.dart';
import 'package:liza/utils/web_notification_adapter.dart';

import 'test_client.dart';

Uint8List _samplePng({int width = 32, int height = 16}) {
  final image = img.Image(width: width, height: height);
  img.fill(image, color: img.ColorRgb8(10, 120, 220));
  return Uint8List.fromList(img.encodePng(image));
}

class _CountingApi extends FakeMatrixApi {
  int getCalls = 0;
  int mediaGetCalls = 0;
  Future<http.Response>? Function(http.Request request)? handler;

  @override
  FutureOr<http.Response> mockIntercept(http.Request request) {
    if (request.method == 'GET') {
      getCalls++;
      if (request.url.path.contains('/media/')) mediaGetCalls++;
    }
    return handler?.call(request) ?? super.mockIntercept(request);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('P-01: WebNotificationAdapter', () {
    tearDown(WebNotificationAdapter.resetForTest);

    test('отсутствующий API не падает и не запрашивает разрешение', () async {
      var requested = false;
      var created = false;
      WebNotificationAdapter.driver = WebNotificationDriver(
        isSupported: () => false,
        permission: () => throw StateError('must not touch permission'),
        requestPermission: () async {
          requested = true;
          return 'granted';
        },
        create: (_, {body, icon, tag}) => created = true,
      );

      expect(WebNotificationAdapter.isSupported, isFalse);
      expect(WebNotificationAdapter.permission, isNull);
      expect(await WebNotificationAdapter.requestPermissionIfNeeded(), isNull);
      expect(WebNotificationAdapter.show('Hi', body: 'Body'), isFalse);
      expect(requested, isFalse);
      expect(created, isFalse);
    });

    test('denied не вызывает requestPermission и не показывает уведомление', () async {
      var requested = false;
      WebNotificationAdapter.driver = WebNotificationDriver(
        isSupported: () => true,
        permission: () => 'denied',
        requestPermission: () async {
          requested = true;
          return 'denied';
        },
        create: (_, {body, icon, tag}) => fail('must not show when denied'),
      );

      expect(
        await WebNotificationAdapter.requestPermissionIfNeeded(),
        'denied',
      );
      expect(requested, isFalse);
      expect(WebNotificationAdapter.show('Hi'), isFalse);
    });

    test('ошибка requestPermission и исключение конструктора глотаются безопасно', () async {
      WebNotificationAdapter.driver = WebNotificationDriver(
        isSupported: () => true,
        permission: () => 'default',
        requestPermission: () => Future.error(StateError('Safari blocked')),
        create: (_, {body, icon, tag}) {},
      );
      expect(await WebNotificationAdapter.requestPermissionIfNeeded(), isNull);

      WebNotificationAdapter.driver = WebNotificationDriver(
        isSupported: () => true,
        permission: () => 'granted',
        requestPermission: () async => 'granted',
        create: (_, {body, icon, tag}) => throw StateError('TypeError'),
      );
      expect(WebNotificationAdapter.show('Hi', body: 'Test'), isFalse);
    });

    test('при granted показывает уведомление и возвращает true', () {
      String? seenTitle;
      String? seenBody;
      String? seenTag;
      WebNotificationAdapter.driver = WebNotificationDriver(
        isSupported: () => true,
        permission: () => 'granted',
        requestPermission: () async => 'granted',
        create: (title, {body, icon, tag}) {
          seenTitle = title;
          seenBody = body;
          seenTag = tag;
        },
      );

      expect(
        WebNotificationAdapter.show('Liza', body: 'Hello', tag: '!r:x'),
        isTrue,
      );
      expect(seenTitle, 'Liza');
      expect(seenBody, 'Hello');
      expect(seenTag, '!r:x');
    });
  });

  group('P-02: валидация MXC и конечного HTTP URI', () {
    test('isValidMxcUri и isValidHttpMediaUri отсекают пустые и битые адреса', () {
      expect(isValidMxcUri(Uri()), isFalse);
      expect(isValidMxcUri(Uri.parse('https://example.com/a')), isFalse);
      expect(isValidMxcUri(Uri.parse('mxc://example.com')), isFalse);
      expect(isValidMxcUri(Uri.parse('mxc:///mediaId')), isFalse);
      expect(isValidMxcUri(Uri.parse('mxc://example.com/a/b')), isFalse);
      expect(isValidMxcUri(Uri.parse('mxc://example.com/%FF')), isFalse);
      expect(isValidMxcUri(Uri.parse('mxc://example.com/media123')), isTrue);

      expect(isValidHttpMediaUri(Uri()), isFalse);
      expect(isValidHttpMediaUri(Uri.parse('/_matrix/media/r0/a')), isFalse);
      expect(isValidHttpMediaUri(Uri.parse('mxc://example.com/a')), isFalse);
      expect(
        isValidHttpMediaUri(Uri.parse('https://example.com/_matrix/a')),
        isTrue,
      );
    });

    test('невалидный MXC бросает permanent InvalidMxcUriException без HTTP-вызова', () async {
      final api = _CountingApi();
      final client = await prepareTestClient(loggedIn: true, httpClient: api);
      addTearDown(() => client.dispose(closeDatabase: true));
      await client.abortSync();
      api.getCalls = 0;

      for (final bad in [
        Uri(),
        Uri.parse('https://example.invalid/not-mxc'),
        Uri.parse('mxc://example.invalid'),
        Uri.parse('mxc://example.invalid/%FF'),
      ]) {
        await expectLater(
          client.downloadMxcCached(bad),
          throwsA(
            isA<InvalidMxcUriException>()
                .having((e) => e.reason, 'reason', 'invalid_mxc')
                .having((e) => e.isPermanent, 'isPermanent', isTrue),
          ),
        );
      }
      expect(api.getCalls, 0);
    });

    test('потеря homeserver бросает non-permanent InvalidMxcUriException без HTTP', () async {
      final api = _CountingApi();
      final client = await prepareTestClient(loggedIn: false, httpClient: api);
      addTearDown(() => client.dispose(closeDatabase: true));
      client.homeserver = null;
      api.getCalls = 0;

      await expectLater(
        client.downloadMxcCached(Uri.parse('mxc://example.invalid/abc123')),
        throwsA(
          isA<InvalidMxcUriException>()
              .having((e) => e.reason, 'reason', 'no_homeserver')
              .having((e) => e.isPermanent, 'isPermanent', isFalse),
        ),
      );
      expect(api.getCalls, 0);
    });

    test('thumbnail HTTP 400 переходит на оригинал и кэширует валидную картинку; logout перед fallback безопасен', () async {
      final png = _samplePng();
      sqfliteFfiInit();
      final mediaCalls = <String>[];
      late Client client;
      var dropHomeserverOn400 = false;
      final api = MockClient((req) async {
        final path = req.url.path;
        if (path.endsWith('/_matrix/client/versions')) {
          return http.Response(jsonEncode({'versions': ['v1.11']}), 200);
        }
        if (path.contains('/thumbnail/')) {
          mediaCalls.add('thumbnail');
          if (dropHomeserverOn400) client.homeserver = null;
          return http.Response('no thumb', 400);
        }
        if (path.contains('/download/')) {
          mediaCalls.add('download');
          return http.Response.bytes(png, 200);
        }
        return http.Response('{}', 404);
      });
      final tempDir = await Directory.systemTemp.createTemp('liza_p02_');
      addTearDown(() => tempDir.delete(recursive: true));
      client = Client(
        'p02-cache-test',
        httpClient: api,
        database: await MatrixSdkDatabase.init(
          'p02-cache-test',
          database: await databaseFactoryFfi.openDatabase(':memory:'),
          sqfliteFactory: databaseFactoryFfi,
          fileStorageLocation: tempDir.uri,
        ),
      );
      addTearDown(() => client.dispose(closeDatabase: true));
      client.homeserver = Uri.parse('https://hs.example');
      client.accessToken = 'token';

      final mxc = Uri.parse('mxc://example.invalid/img400');
      final first = await client.downloadMxcCached(
        mxc,
        width: 100,
        height: 100,
        isThumbnail: true,
      );
      expect(first, equals(png));
      expect(mediaCalls, ['thumbnail', 'download']);

      // Повторный вызов берёт из кэша без новых HTTP-запросов.
      final second = await client.downloadMxcCached(
        mxc,
        width: 100,
        height: 100,
        isThumbnail: true,
      );
      expect(second, equals(png));
      expect(mediaCalls, ['thumbnail', 'download']);

      // Если между 400 на thumbnail и fallback клиент разлогинился (homeserver == null),
      // fallback не зовёт httpClient.get(Uri()).
      dropHomeserverOn400 = true;
      await expectLater(
        client.downloadMxcCached(
          Uri.parse('mxc://example.invalid/img400_logout'),
          width: 100,
          height: 100,
          isThumbnail: true,
        ),
        throwsA(
          isA<InvalidMxcUriException>()
              .having((e) => e.reason, 'reason', 'no_homeserver')
              .having((e) => e.isPermanent, 'isPermanent', isFalse),
        ),
      );
      expect(mediaCalls, ['thumbnail', 'download', 'thumbnail']);
    });
  });

  group('P-03: safeResizeImageSync', () {
    test('корректный PNG масштабируется с сохранением оригинальных размеров и blurhash', () {
      final bytes = _samplePng(width: 64, height: 32);
      final resized = safeResizeImageSync(
        MatrixImageFileResizeArguments(
          bytes: bytes,
          maxDimension: 16,
          fileName: 'photo.png',
          calcBlurhash: true,
        ),
      );
      expect(resized, isNotNull);
      expect(resized!.width, 16);
      expect(resized.height, 8);
      expect(resized.originalWidth, 64);
      expect(resized.originalHeight, 32);
      expect(resized.blurhash, isNotEmpty);
      expect(resized.mimeType, 'image/png');
    });

    test('битые, пустые или неподдерживаемые байты возвращают null без TypeError', () {
      for (final bad in [
        Uint8List(0),
        Uint8List.fromList([0x00, 0x01, 0x02, 0x03, 0xFF]),
        Uint8List.fromList('<svg></svg>'.codeUnits),
      ]) {
        final res = safeResizeImageSync(
          MatrixImageFileResizeArguments(
            bytes: bad,
            maxDimension: 200,
            fileName: 'broken.png',
            calcBlurhash: false,
          ),
        );
        expect(res, isNull);
      }
    });
  });

  group('P-06: SystemPasteboardReader', () {
    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, null);
    });

    test('PlatformException и MissingPluginException возвращают null', () async {
      final reader = SystemPasteboardReader();

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, (call) async {
            if (call.method == 'Clipboard.getData') {
              throw PlatformException(code: 'denied', message: 'no access');
            }
            return null;
          });
      expect(await reader.text(), isNull);

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, (call) async {
            if (call.method == 'Clipboard.getData') {
              throw MissingPluginException('missing');
            }
            return null;
          });
      expect(await reader.text(), isNull);
    });
  });

  group('P-10: SessionKeyRequestCoordinator и utdDetailForEvent', () {
    late Client clientA;
    late Client clientB;
    late Room roomA;
    late Room roomB;

    setUp(() async {
      clientA = await prepareTestClient(loggedIn: true);
      await clientA.abortSync();
      clientB = Client(
        'Liza Account B',
        httpClient: FakeMatrixApi(),
        database: clientA.database,
        verificationMethods: const {},
      );
      roomA = Room(id: '!room1:example.invalid', client: clientA);
      roomB = Room(id: '!room1:example.invalid', client: clientB);
    });

    tearDown(() async {
      await clientA.dispose(closeDatabase: true);
      await clientB.dispose(closeDatabase: false);
    });

    Event makeEvent(
      Room room, {
      String id = r'$e1',
      Map<String, Object?>? content,
      bool redacted = false,
    }) => Event(
      eventId: id,
      senderId: '@alice:example.invalid',
      originServerTs: DateTime.now(),
      type: EventTypes.Encrypted,
      content: content ?? const {},
      unsigned: redacted
          ? {
              'redacted_because': {
                'event_id': r'$red1',
                'type': EventTypes.Redaction,
                'sender': '@alice:example.invalid',
                'origin_server_ts': DateTime.now().millisecondsSinceEpoch,
                'content': <String, Object?>{},
              },
            }
          : null,
      room: room,
    );

    test('дедупликация inFlight, backoff после ошибки, изоляция аккаунтов и сброс', () async {
      var nowMs = 1000;
      final coord = SessionKeyRequestCoordinator(
        maxAttempts: 3,
        baseFailureBackoffMs: 30000,
        successTtlMs: 600000,
        clock: () => nowMs,
      );

      final evA = makeEvent(
        roomA,
        content: const {'can_request_session': true, 'session_id': 'sess1'},
      );
      final evB = makeEvent(
        roomB,
        content: const {'can_request_session': true, 'session_id': 'sess1'},
      );

      // Первый вызов уходит в полёт, параллельный дубль для того же аккаунта отсекается.
      final completer = Completer<void>();
      var callsA = 0;
      expect(
        coord.requestIfNeeded(
          evA,
          performRequest: (_) {
            callsA++;
            return completer.future;
          },
        ),
        isTrue,
      );
      expect(coord.phaseOf(clientA.clientName, roomA.id, 'sess1'), SessionKeyRequestPhase.inFlight);
      expect(coord.requestIfNeeded(evA, performRequest: (_) async => callsA++), isFalse);

      // Другой аккаунт с теми же roomId+sessionId изолирован и запускает свой запрос.
      var callsB = 0;
      expect(coord.requestIfNeeded(evB, performRequest: (_) async => callsB++), isTrue);
      await Future<void>.delayed(Duration.zero);
      expect(callsB, 1);

      // Ошибка первого запроса переводит в failed → раньше backoff повтор заблокирован.
      completer.completeError(StateError('network down'));
      await Future<void>.delayed(Duration.zero);
      expect(coord.phaseOf(clientA.clientName, roomA.id, 'sess1'), SessionKeyRequestPhase.failed);

      nowMs += 29999;
      expect(coord.requestIfNeeded(evA, performRequest: (_) async => callsA++), isFalse);

      // После истечения backoff повтор разрешён и переводит в succeeded.
      nowMs += 1;
      expect(coord.requestIfNeeded(evA, performRequest: (_) async => callsA++), isTrue);
      await Future<void>.delayed(Duration.zero);
      expect(callsA, 2);
      expect(coord.phaseOf(clientA.clientName, roomA.id, 'sess1'), SessionKeyRequestPhase.succeeded);

      // В пределах TTL успешный запрос не повторяется.
      nowMs += 10000;
      expect(coord.requestIfNeeded(evA, performRequest: (_) async => callsA++), isFalse);

      // Восстановление сессии / logout очищает состояние.
      coord.markSessionRecovered(clientA.clientName, roomA.id, 'sess1');
      expect(coord.phaseOf(clientA.clientName, roomA.id, 'sess1'), isNull);
      coord.clearForClient(clientB.clientName);
      expect(coord.phaseOf(clientB.clientName, roomB.id, 'sess1'), isNull);
    });

    test('при переполнении maxEntries никогда не вытесняет inFlight и не сжигает maxAttempts на успехах', () async {
      var nowMs = 1000;
      final coord = SessionKeyRequestCoordinator(
        maxAttempts: 2,
        baseFailureBackoffMs: 1000,
        successTtlMs: 5000,
        maxEntries: 2,
        clock: () => nowMs,
      );

      final gate1 = Completer<void>();
      final gate2 = Completer<void>();
      final ev1 = makeEvent(roomA, content: const {'can_request_session': true, 'session_id': 's1'});
      final ev2 = makeEvent(roomA, content: const {'can_request_session': true, 'session_id': 's2'});
      final ev3 = makeEvent(roomA, content: const {'can_request_session': true, 'session_id': 's3'});

      expect(coord.requestIfNeeded(ev1, performRequest: (_) => gate1.future), isTrue);
      expect(coord.requestIfNeeded(ev2, performRequest: (_) => gate2.future), isTrue);
      // Все слоты заняты inFlight → третий не вытесняет активный запрос.
      expect(coord.requestIfNeeded(ev3, performRequest: (_) async {}), isFalse);
      expect(coord.phaseOf(clientA.clientName, roomA.id, 's1'), SessionKeyRequestPhase.inFlight);

      // После завершения s1 слот освобождается для вытеснения; s2 остаётся inFlight.
      gate1.complete();
      await Future<void>.delayed(Duration.zero);
      expect(coord.phaseOf(clientA.clientName, roomA.id, 's1'), SessionKeyRequestPhase.succeeded);
      expect(coord.requestIfNeeded(ev3, performRequest: (_) async {}), isTrue);
      expect(coord.phaseOf(clientA.clientName, roomA.id, 's2'), SessionKeyRequestPhase.inFlight);
      gate2.complete();
      await Future<void>.delayed(Duration.zero);

      // Успешные запросы не расходуют maxAttempts: после TTL можно запросить повторно 3+ раза.
      for (var i = 0; i < 3; i++) {
        nowMs += 6000;
        expect(coord.requestIfNeeded(ev3, performRequest: (_) async {}), isTrue);
        await Future<void>.delayed(Duration.zero);
      }
    });

    test('utdDetailForEvent закрывает слепую зону cause=other', () {
      expect(
        utdDetailForEvent(makeEvent(roomA, redacted: true)),
        'redacted',
      );
      expect(
        utdDetailForEvent(makeEvent(roomA, content: const {'session_id': 's1'})),
        'missing_ciphertext',
      );
      expect(
        utdDetailForEvent(makeEvent(roomA, content: const {'ciphertext': 'abc'})),
        'missing_session_id',
      );
      expect(
        utdDetailForEvent(
          makeEvent(roomA, content: const {'ciphertext': 'abc', 'session_id': 's1'}),
        ),
        'missing_body',
      );
      expect(
        utdDetailForEvent(
          makeEvent(
            roomA,
            content: const {
              'ciphertext': 'abc',
              'session_id': 's1',
              'body': 'FormatException: unexpected character',
            },
          ),
        ),
        'format_error',
      );
      expect(
        utdDetailForEvent(
          makeEvent(
            roomA,
            content: const {
              'ciphertext': 'abc',
              'session_id': 's1',
              'body': 'SomeWeirdException: boom',
            },
          ),
        ),
        'unclassified_exception',
      );
    });
  });

  group('P-11: WebAudioCache', () {
    MatrixFile audio(int size, [String name = 'v.ogg']) =>
        MatrixFile(bytes: Uint8List(size), name: name, mimeType: 'audio/ogg');

    test('повторный запрос — cacheHit без второго GET, параллельный — inflightJoin', () async {
      final cache = WebAudioCache(maxBytes: 1024, maxEntries: 3, maxEntryBytes: 512);
      var loads = 0;
      final gate = Completer<MatrixFile>();

      final f1 = cache.getOrLoad('acc|!r|\$1|mxc://a/1', () {
        loads++;
        return gate.future;
      });
      final f2 = cache.getOrLoad('acc|!r|\$1|mxc://a/1', () {
        loads++;
        return Future.value(audio(100));
      });
      gate.complete(audio(100));

      final r1 = await f1;
      final r2 = await f2;
      expect(loads, 1);
      expect(r1.source, WebAudioFetchSource.network);
      expect(r2.source, WebAudioFetchSource.inflightJoin);

      final r3 = await cache.getOrLoad('acc|!r|\$1|mxc://a/1', () async {
        loads++;
        return audio(100);
      });
      expect(loads, 1);
      expect(r3.source, WebAudioFetchSource.cacheHit);
      expect(cache.totalBytes, 100);
    });

    test('LRU-вытеснение, oversized, не кэширует ошибку и защищён от гонки logout', () async {
      final cache = WebAudioCache(maxBytes: 250, maxEntries: 2, maxEntryBytes: 200);

      await cache.getOrLoad('acc|!r|\$1|m', () async => audio(120));
      await cache.getOrLoad('acc|!r|\$2|m', () async => audio(120));
      expect(cache.entryCount, 2);
      expect(cache.totalBytes, 240);

      // Третий файл вытесняет самый старый ($1).
      await cache.getOrLoad('acc|!r|\$3|m', () async => audio(120));
      expect(cache.containsFresh('acc|!r|\$1|m'), isFalse);
      expect(cache.containsFresh('acc|!r|\$2|m'), isTrue);
      expect(cache.containsFresh('acc|!r|\$3|m'), isTrue);

      // Oversized (> maxEntryBytes) возвращается, но в кэш не оседает.
      final big = await cache.getOrLoad('acc|!r|\$big|m', () async => audio(220));
      expect(big.file.bytes.length, 220);
      expect(cache.containsFresh('acc|!r|\$big|m'), isFalse);

      // Ошибка не кэшируется.
      await expectLater(
        cache.getOrLoad('acc|!r|\$err|m', () => Future.error(StateError('fail'))),
        throwsStateError,
      );
      expect(cache.containsFresh('acc|!r|\$err|m'), isFalse);

      // clearForClient во время in-flight загрузки не даёт запоздалому ответу попасть в кэш.
      final gate = Completer<MatrixFile>();
      final pending = cache.getOrLoad('acc|!r|\$race|m', () => gate.future);
      cache.clearForClient('acc');
      gate.complete(audio(80));
      await pending;
      expect(cache.containsFresh('acc|!r|\$race|m'), isFalse);
      expect(cache.entryCount, 0);
    });
  });

  group('P-14: StartupGate state machine', () {
    test('hasInitError оставляет failed=true, затем успешное восстановление зовёт markRecovered', () async {
      var failedCalls = 0;
      var runningCalls = 0;
      var recoveredCalls = 0;
      var initErrorCalls = 0;

      final gate = StartupGate(
        markFailed: () => failedCalls++,
        markRunning: () async => runningCalls++,
        markRecovered: () => recoveredCalls++,
        markInitError: () async => initErrorCalls++,
        showFailure: () {},
        showSlow: () {},
        report: (_, _, {required fatal}) {},
      );

      await gate.guiShown(hasInitError: true);
      expect(gate.failed, isTrue);
      expect(failedCalls, 1);
      expect(initErrorCalls, 1);
      expect(runningCalls, 0);
      expect(recoveredCalls, 0);

      // Успешный повтор снимает failed и сообщает о восстановлении.
      await gate.guiShown(hasInitError: false);
      expect(gate.failed, isFalse);
      expect(runningCalls, 1);
      expect(recoveredCalls, 1);
    });
  });

  group('P-09: retryAlignRowBottomToDivider отменяется при пользовательском скролле', () {
    test('hasUserInterruptedDividerRetry ловит userScrollDirection даже при isAutoScrolling=true', () {
      expect(
        hasUserInterruptedDividerRetry(
          userScrollDirection: ScrollDirection.forward,
          isAutoScrolling: true,
          currentPixels: 100,
          initialPixels: 100,
        ),
        isTrue,
      );
      expect(
        hasUserInterruptedDividerRetry(
          userScrollDirection: ScrollDirection.idle,
          isAutoScrolling: true,
          currentPixels: 250,
          initialPixels: 100,
        ),
        isFalse,
      );
      expect(
        hasUserInterruptedDividerRetry(
          userScrollDirection: ScrollDirection.idle,
          isAutoScrolling: false,
          currentPixels: 105,
          initialPixels: 100,
        ),
        isTrue,
      );
    });

    testWidgets('пользовательский drag во время endOfFrame отменяет повторный scrollToIndex', (
      tester,
    ) async {
      final controller = AutoScrollController();
      addTearDown(controller.dispose);
      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: SizedBox(
            height: 300,
            child: ListView.builder(
              controller: controller,
              itemCount: 100,
              itemBuilder: (_, i) => SizedBox(height: 60, child: Text('row $i')),
            ),
          ),
        ),
      );
      var recomputeCalls = 0;
      final retryFuture = retryAlignRowBottomToDivider(
        controller,
        r'$target',
        recomputeIndex: () {
          recomputeCalls++;
          return 50;
        },
        isAlive: () => true,
      );
      // Пользователь скроллит список до завершения кадра endOfFrame.
      await tester.drag(find.byType(ListView), const Offset(0, -180));
      await tester.pump();
      final result = await retryFuture;
      expect(result, isNull);
      expect(recomputeCalls, 0);
      expect(controller.position.pixels, greaterThan(0));
    });
  });
}

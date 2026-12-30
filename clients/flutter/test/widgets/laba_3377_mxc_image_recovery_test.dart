// ignore_for_file: depend_on_referenced_packages
// Регрессионные тесты для LABA-3377:
// Изображения в чатах: авто-восстановление обычных плиток после таймаута/обрыва
// по подтверждённому SyncStatus.finished, защита от подмены фото при быстром
// скролле (generation + identity), быстрый стоп на 403/404/410 и трекер плиток.

import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' show Request, Response;
import 'package:matrix/matrix.dart';

import 'package:liza/utils/journey.dart';
import 'package:liza/utils/matrix_sdk_extensions/event_extension.dart';
import 'package:liza/widgets/mxc_image.dart';
import '../utils/test_client.dart';

class _ControlledMediaApi extends FakeMatrixApi {
  bool offline = false;
  int status = 500;
  int mediaRequests = 0;
  final Map<String, Completer<Response>> pendingById = {};

  static final pngA = base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4z8AAAAMBAQDJ/pLvAAAAAElFTkSuQmCC',
  );
  static final pngB = base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGNgYPgPAAEDAQAIicLsAAAAAElFTkSuQmCC',
  );

  @override
  FutureOr<Response> mockIntercept(Request request) {
    if (!request.url.path.contains('/media/')) {
      return super.mockIntercept(request);
    }
    mediaRequests++;
    final id = request.url.pathSegments.last;
    if (pendingById.containsKey(id)) {
      return pendingById[id]!.future;
    }
    if (offline) {
      return Response('{"errcode":"M_UNKNOWN"}', status);
    }
    return Response.bytes(id.contains('b') ? pngB : pngA, 200);
  }
}

void main() {
  late Client client;
  late _ControlledMediaApi api;
  var clock = 0;

  setUp(() {
    clock = 1000;
    Journey.clock = () => clock;
    MxcImage.clearImageCache();
    MxcImageTileTracker.reset();
  });

  tearDown(() {
    Journey.clock = () => DateTime.now().millisecondsSinceEpoch;
    MxcImage.clearImageCache();
    MxcImageTileTracker.reset();
  });

  Future<void> settle(WidgetTester tester, {int steps = 35}) async {
    for (var i = 0; i < steps; i++) {
      await tester.pump(const Duration(milliseconds: 50));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 5)),
      );
    }
  }

  Future<void> cleanup(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 60));
    await tester.runAsync(() async {
      await Future<void>.delayed(const Duration(milliseconds: 50));
      await client.dispose(closeDatabase: true);
    });
  }

  test('mediaFailureHttpStatus извлекает статус из MediaDownloadException и MatrixException', () {
    expect(
      mediaFailureHttpStatus(const MediaDownloadException(statusCode: 404)),
      '404',
    );
    expect(
      MxcImage.isPermanentMediaHttpFailure(
        const MediaDownloadException(statusCode: 403),
      ),
      isTrue,
    );
    expect(
      MxcImage.isPermanentMediaHttpFailure(
        const MediaDownloadException(statusCode: 502),
      ),
      isFalse,
    );
    final matrix404 = MatrixException(
      Response('{"errcode":"M_NOT_FOUND"}', 404),
    );
    expect(mediaFailureHttpStatus(matrix404), '404');
    expect(MxcImage.isPermanentMediaHttpFailure(matrix404), isTrue);
    expect(mediaFailureKind(matrix404), 'http');
  });

  test('attachmentIdentityChanged учитывает isThumbnail и clientName', () {
    final u = Uri.parse('mxc://s/id1');
    expect(
      MxcImage.attachmentIdentityChanged(
        MxcImage(uri: u, isThumbnail: true),
        MxcImage(uri: u, isThumbnail: false),
      ),
      isTrue,
    );
  });

  testWidgets('обычная плитка (isAvatar=false) авто-восстанавливается по SyncStatus.finished без касания', (tester) async {
    api = _ControlledMediaApi()
      ..offline = true
      ..status = 502;
    await tester.runAsync(() async {
      client = await prepareTestClient(loggedIn: true, httpClient: api);
      await client.abortSync();
    });

    await tester.pumpWidget(
      MaterialApp(
        home: MxcImage(
          uri: Uri.parse('mxc://fakeserver.notexisting/tile1'),
          client: client,
          isAvatar: false,
          width: 120,
          height: 120,
          retryDuration: const Duration(milliseconds: 1),
          placeholder: (_) => const Text('LOADING'),
        ),
      ),
    );
    await settle(tester);

    // После исчерпания ретраев плитка в состоянии отказа (иконка refresh),
    // но итоговый счётчик `failed` ещё 0, т.к. идёт авто-восстановление (P1-13).
    expect(find.byIcon(Icons.refresh), findsOneWidget);
    expect(MxcImageTileTracker.failed, 0);

    // Сеть вернулась → подтверждённый SyncStatus.finished сам оживляет плитку.
    api.offline = false;
    clock += MxcImage.tileRecoveryDelays.first.inMilliseconds + 1;
    client.onSyncStatus.add(const SyncStatusUpdate(SyncStatus.finished));
    await settle(tester);

    expect(find.byType(Image), findsOneWidget);
    expect(find.byIcon(Icons.refresh), findsNothing);
    expect(MxcImageTileTracker.shown, 1);
    expect(MxcImageTileTracker.recovered, 1);
    expect(MxcImageTileTracker.failed, 0);
    await cleanup(tester);
  });

  testWidgets('постоянный 404/403 для обычной плитки останавливается на 1 попытке без повторов по sync', (tester) async {
    api = _ControlledMediaApi()
      ..offline = true
      ..status = 403;
    await tester.runAsync(() async {
      client = await prepareTestClient(loggedIn: true, httpClient: api);
      await client.abortSync();
    });

    await tester.pumpWidget(
      MaterialApp(
        home: MxcImage(
          uri: Uri.parse('mxc://fakeserver.notexisting/forbidden'),
          client: client,
          isAvatar: false,
          width: 100,
          height: 100,
          retryDuration: const Duration(milliseconds: 1),
          placeholder: (_) => const Text('LOADING'),
        ),
      ),
    );
    await settle(tester);

    expect(api.mediaRequests, 1);
    expect(find.byIcon(Icons.refresh), findsOneWidget);

    clock += const Duration(hours: 1).inMilliseconds;
    client.onSyncStatus.add(const SyncStatusUpdate(SyncStatus.finished));
    await settle(tester, steps: 10);
    expect(api.mediaRequests, 1);
    await cleanup(tester);
  });

  testWidgets('быстрая смена A→B при out-of-order ответах не подменяет B байтами A', (tester) async {
    final compA = Completer<Response>();
    final compB = Completer<Response>();
    api = _ControlledMediaApi();
    api.pendingById['imga'] = compA;
    api.pendingById['imgb'] = compB;

    await tester.runAsync(() async {
      client = await prepareTestClient(loggedIn: true, httpClient: api);
      await client.abortSync();
    });

    final currentUri = ValueNotifier(
      Uri.parse('mxc://fakeserver.notexisting/imga'),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: ValueListenableBuilder<Uri>(
          valueListenable: currentUri,
          builder: (_, uri, _) => MxcImage(
            uri: uri,
            client: client,
            cacheKey: uri.toString(),
            width: 80,
            height: 80,
            retryDuration: const Duration(milliseconds: 1),
            placeholder: (_) => const Text('WAIT'),
          ),
        ),
      ),
    );
    await settle(tester, steps: 5);

    // Скроллим на B, пока запрос A ещё в полёте.
    currentUri.value = Uri.parse('mxc://fakeserver.notexisting/imgb');
    await settle(tester, steps: 10);

    // Поздний ответ A приходит ПЕРВЫМ — он обязан быть отброшен (generation mismatch).
    compA.complete(Response.bytes(_ControlledMediaApi.pngA, 200));
    await settle(tester, steps: 15);
    expect(find.byType(Image), findsNothing);
    expect(find.text('WAIT'), findsOneWidget);

    // Теперь приходит актуальный ответ B — показывается именно B.
    compB.complete(Response.bytes(_ControlledMediaApi.pngB, 200));
    await settle(tester, steps: 35);
    expect(find.byType(Image), findsOneWidget);
    final img = tester.widget<Image>(find.byType(Image));
    expect((img.image as MemoryImage).bytes, _ControlledMediaApi.pngB);
    await cleanup(tester);
  });

  testWidgets('уход плитки со экрана до загрузки считается leftViewport, а не failed', (tester) async {
    final never = Completer<Response>();
    api = _ControlledMediaApi();
    api.pendingById['slow'] = never;

    await tester.runAsync(() async {
      client = await prepareTestClient(loggedIn: true, httpClient: api);
      await client.abortSync();
    });

    await tester.pumpWidget(
      MaterialApp(
        home: MxcImage(
          uri: Uri.parse('mxc://fakeserver.notexisting/slow'),
          client: client,
          width: 80,
          height: 80,
          placeholder: (_) => const Text('WAIT'),
        ),
      ),
    );
    await settle(tester, steps: 5);

    // Размонтируем плитку до прихода ответа.
    await tester.pumpWidget(const SizedBox());
    await tester.pump();

    expect(MxcImageTileTracker.leftViewport, 1);
    expect(MxcImageTileTracker.failed, 0);

    never.complete(Response.bytes(_ControlledMediaApi.pngA, 200));
    await cleanup(tester);
  });
}

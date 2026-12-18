// ignore_for_file: depend_on_referenced_packages
// ledger:RL-stories-bar-load-resilience
//
// Аватарка, не загрузившаяся из-за обрыва сети, появляется сама после
// восстановления, без касания (LABA-3003).
import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' show Request, Response;
import 'package:matrix/matrix.dart';

import 'package:liza/utils/journey.dart';
import 'package:liza/widgets/mxc_image.dart';
import '../utils/test_client.dart';

class _Api extends FakeMatrixApi {
  bool offline = true;
  int status = 500;
  int mediaRequests = 0;

  // PNG 1×1.
  static final _png = base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGP4'
    'z8DwHwAFAAH/iZk9HQAAAABJRU5ErkJggg==',
  );

  @override
  FutureOr<Response> mockIntercept(Request request) {
    if (!request.url.path.contains('/media/')) {
      return super.mockIntercept(request);
    }
    mediaRequests++;
    return offline
        ? Response('{"errcode":"M_UNKNOWN"}', status)
        : Response.bytes(_png, 200);
  }
}

void main() {
  late Client client;
  late _Api api;
  var clock = 0;

  setUp(() {
    clock = 1000;
    Journey.clock = () => clock;
  });

  tearDown(() {
    Journey.clock = () => DateTime.now().millisecondsSinceEpoch;
  });

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 40; i++) {
      await tester.pump(const Duration(milliseconds: 100));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 5)),
      );
    }
  }

  Future<void> pumpAvatar(WidgetTester tester, Uri uri) async {
    await tester.runAsync(() async {
      client = await prepareTestClient(loggedIn: true, httpClient: api);
      await client.abortSync();
    });
    await tester.pumpWidget(
      MaterialApp(
        home: MxcImage(
          uri: uri,
          client: client,
          isAvatar: true,
          width: 40,
          height: 40,
          retryDuration: const Duration(milliseconds: 1),
          placeholder: (_) => const Text('A'),
        ),
      ),
    );
    await settle(tester);
  }

  void sync() => client.onSync.add(SyncUpdate(nextBatch: 'n'));

  Future<void> teardown(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 90));
    await tester.runAsync(() async {
      await Future<void>.delayed(const Duration(milliseconds: 50));
      await client.dispose(closeDatabase: true);
    });
  }

  testWidgets('AC:RL-stories-bar-load-resilience/6 — сеть вернулась: буква '
      'сменяется фото без касания', (tester) async {
    api = _Api();
    final uri = Uri.parse('mxc://fakeserver.notexisting/recovering');
    await pumpAvatar(tester, uri);
    expect(find.text('A'), findsOneWidget);
    expect(MxcImage.avatarState(uri), isFalse);

    api.offline = false;
    clock += MxcImage.avatarRecoveryDelays.first.inMilliseconds + 1;
    sync();
    await settle(tester);

    expect(find.byType(Image), findsOneWidget);
    expect(find.text('A'), findsNothing);
    expect(MxcImage.avatarState(uri), isTrue);
    await teardown(tester);
  });

  testWidgets('AC:RL-stories-bar-load-resilience/17 — сервер лежал дольше всех '
      'пауз: повторы продолжаются и фото появляется', (tester) async {
    api = _Api();
    await pumpAvatar(
      tester,
      Uri.parse('mxc://fakeserver.notexisting/long-off'),
    );
    for (var i = 0; i < 4; i++) {
      final before = api.mediaRequests;
      clock += const Duration(hours: 1).inMilliseconds;
      sync();
      await settle(tester);
      expect(api.mediaRequests, greaterThan(before), reason: 'повтор ${i + 1}');
    }
    api.offline = false;
    clock += const Duration(hours: 1).inMilliseconds;
    sync();
    await settle(tester);
    expect(find.byType(Image), findsOneWidget);
    await teardown(tester);
  });

  testWidgets('AC:RL-stories-bar-load-resilience/6 — файла нет (404): '
      'повторов по sync нет', (tester) async {
    api = _Api()..status = 404;
    await pumpAvatar(tester, Uri.parse('mxc://fakeserver.notexisting/missing'));
    final before = api.mediaRequests;
    clock += const Duration(hours: 1).inMilliseconds;
    sync();
    await settle(tester);
    expect(api.mediaRequests, before);
    await teardown(tester);
  });
}

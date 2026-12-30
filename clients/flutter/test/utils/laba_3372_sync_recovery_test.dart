// Регрессионные тесты для LABA-3372:
// Связь на iPhone и Mac. Восстановление синхронизации после обрыва, сна и
// смены сети без перезапуска.

import 'dart:async';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:matrix/matrix.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/utils/app_foreground_clock.dart';
import 'package:liza/utils/connect_guard_client.dart';
import 'package:liza/utils/failover_routing_http_client.dart';
import 'package:liza/utils/http_stack.dart';
import 'package:liza/utils/journey.dart';
import 'package:liza/utils/native_http_transport.dart';
import 'package:liza/utils/net_error_class.dart';
import 'package:liza/utils/network_recovery_trigger.dart';
import 'package:liza/utils/sync_abort_http_client.dart';
import 'package:liza/utils/sync_stall_watch.dart';

class _TrackingClient extends http.BaseClient {
  final List<Uri> requested = [];
  final Map<String, Completer<http.StreamedResponse>> inflightByPath = {};

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    requested.add(request.url);
    final c = Completer<http.StreamedResponse>();
    inflightByPath[request.url.path] = c;
    if (request is http.AbortableRequest && request.abortTrigger != null) {
      unawaited(
        request.abortTrigger!.then((_) {
          if (!c.isCompleted) {
            c.completeError(http.RequestAbortedException(request.url));
          }
        }),
      );
    }
    return c.future;
  }
}

class _ProgrammableClient extends http.BaseClient {
  _ProgrammableClient(this.handler);
  final Future<http.StreamedResponse> Function(http.BaseRequest) handler;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) =>
      handler(request);
}

class _CloseTrackingClient extends http.BaseClient {
  _CloseTrackingClient(this._inner, this.onClose);
  final http.Client _inner;
  final void Function() onClose;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) =>
      _inner.send(request);

  @override
  void close() {
    onClose();
    _inner.close();
  }
}

void main() {
  group('LABA-3372: Failover / long-poll / versions validation', () {
    setUp(() {
      FailoverState.resetForTest();
      EndpointSource.override = {'primary.example': 'mirror.example'};
      FailoverState.staggerDelay = const Duration(milliseconds: 30);
      FailoverState.staggerProbeTimeout = const Duration(milliseconds: 50);
    });

    tearDown(() {
      FailoverState.resetForTest();
      EndpointSource.override = null;
    });

    test('isValidVersionsResponse требует HTTP 200 и JSON с полем versions', () {
      expect(
        FailoverState.isValidVersionsResponse(
          http.Response('{"versions":["v1.1"]}', 200),
        ),
        isTrue,
      );
      expect(
        FailoverState.isValidVersionsResponse(
          http.Response('<html>captive portal</html>', 200),
        ),
        isFalse,
      );
      expect(
        FailoverState.isValidVersionsResponse(
          http.Response('{"versions":["v1.1"]}', 401),
        ),
        isFalse,
      );
      expect(
        FailoverState.isValidVersionsResponse(
          http.Response('<html>"versions"</html>', 200),
        ),
        isFalse,
      );
      expect(
        FailoverState.isValidVersionsResponse(
          http.Response('{"versions":null}', 200),
        ),
        isFalse,
      );
      expect(
        FailoverState.isValidVersionsResponse(
          http.Response('{"versions":[]}', 200),
        ),
        isFalse,
      );
      expect(
        FailoverState.isValidVersionsResponse(
          http.Response('{"errcode":"M_UNKNOWN"}', 502),
        ),
        isFalse,
      );
    });

    test('isLongPollSyncRequest отличает long-poll /sync от initial sync и upload', () {
      expect(
        FailoverRoutingHttpClient.isLongPollSyncRequest(
          http.Request(
            'GET',
            Uri.parse(
              'https://primary.example/_matrix/client/v3/sync?timeout=30000&since=s1',
            ),
          ),
        ),
        isTrue,
      );
      expect(
        FailoverRoutingHttpClient.isLongPollSyncRequest(
          http.Request(
            'GET',
            Uri.parse(
              'https://primary.example/_matrix/client/v3/sync?timeout=30000',
            ),
          ),
        ),
        isFalse,
      );
      expect(
        FailoverRoutingHttpClient.isLongPollSyncRequest(
          http.Request(
            'POST',
            Uri.parse('https://primary.example/_matrix/media/v3/upload'),
          ),
        ),
        isFalse,
      );
    });

    test('здоровый long-poll /sync НЕ переключается на зеркало по staggerDelay', () async {
      var primaryProbes = 0;
      var mirrorProbes = 0;
      FailoverState.probePrimary = (_) async {
        primaryProbes++;
        return true;
      };
      FailoverState.probeMirror = (_) async {
        mirrorProbes++;
        return true;
      };

      final hosts = <String>[];
      final inner = _ProgrammableClient((req) async {
        hosts.add(req.url.host);
        await Future<void>.delayed(const Duration(milliseconds: 90));
        return http.StreamedResponse(
          Stream.value('{"next_batch":"s2"}'.codeUnits),
          200,
        );
      });
      final client = FailoverRoutingHttpClient(inner, enabled: true);

      final resp = await client.send(
        http.Request(
          'GET',
          Uri.parse(
            'https://primary.example/_matrix/client/v3/sync?timeout=30000&since=s1',
          ),
        ),
      );
      expect(resp.statusCode, 200);
      expect(primaryProbes, greaterThanOrEqualTo(1));
      expect(mirrorProbes, 0);
      expect(hosts, ['primary.example']);
      expect(FailoverState.isOnMirror, isFalse);
    });

    test('мёртвый primary на long-poll /sync быстро переключается на зеркало', () async {
      FailoverState.probePrimary = (_) async => false;
      FailoverState.probeMirror = (_) async => true;

      final hosts = <String>[];
      final inner = _ProgrammableClient((req) async {
        hosts.add(req.url.host);
        if (req.url.host == 'primary.example') {
          final c = Completer<http.StreamedResponse>();
          if (req is http.AbortableRequest && req.abortTrigger != null) {
            unawaited(
              req.abortTrigger!.then((_) {
                if (!c.isCompleted) {
                  c.completeError(http.RequestAbortedException(req.url));
                }
              }),
            );
          }
          return c.future;
        }
        return http.StreamedResponse(
          Stream.value('{"next_batch":"s2"}'.codeUnits),
          200,
        );
      });
      final client = FailoverRoutingHttpClient(inner, enabled: true);

      final resp = await client.send(
        http.Request(
          'GET',
          Uri.parse(
            'https://primary.example/_matrix/client/v3/sync?timeout=30000&since=s1',
          ),
        ),
      );
      expect(resp.statusCode, 200);
      expect(hosts, contains('mirror.example'));
      expect(FailoverState.isOnMirror, isTrue);
    });
  });

  group('LABA-3372: SyncAbortHttpClient — адресная отмена только /sync', () {
    test('abortStaleSyncs рвёт только /sync, не трогая параллельный /upload', () async {
      final inner = _TrackingClient();
      final client = SyncAbortHttpClient(inner);

      final syncFuture = client.send(
        http.Request(
          'GET',
          Uri.parse('https://example.org/_matrix/client/v3/sync?timeout=30000'),
        ),
      );
      final uploadFuture = client.send(
        http.Request(
          'POST',
          Uri.parse('https://example.org/_matrix/media/v3/upload'),
        ),
      );

      await Future<void>.delayed(Duration.zero);
      expect(SyncAbortHttpClient.activeSyncCount, 1);

      final aborted = SyncAbortHttpClient.abortStaleSyncs();
      expect(aborted, 1);

      await expectLater(
        syncFuture,
        throwsA(isA<http.RequestAbortedException>()),
      );

      // Параллельный upload продолжает жить и успешно завершается.
      inner.inflightByPath['/_matrix/media/v3/upload']!.complete(
        http.StreamedResponse(
          Stream.value('{"content_uri":"mxc://a/b"}'.codeUnits),
          200,
        ),
      );
      final uploadResp = await uploadFuture;
      expect(uploadResp.statusCode, 200);
      expect(SyncAbortHttpClient.activeSyncCount, 0);
    });

    test('P1-5: изоляция по clientTag и адресная отмена зависшего ТЕЛА /sync после заголовков', () async {
      SyncAbortHttpClient.resetForTest();
      final body1 = StreamController<List<int>>();
      final body2 = StreamController<List<int>>();
      final c1 = SyncAbortHttpClient(
        _ProgrammableClient((_) async => http.StreamedResponse(body1.stream, 200)),
        clientTag: 'acc1',
      );
      final c2 = SyncAbortHttpClient(
        _ProgrammableClient((_) async => http.StreamedResponse(body2.stream, 200)),
        clientTag: 'acc2',
      );

      final resp1 = await c1.send(
        http.Request('GET', Uri.parse('https://example.org/_matrix/client/v3/sync')),
      );
      final resp2 = await c2.send(
        http.Request('GET', Uri.parse('https://example.org/_matrix/client/v3/sync')),
      );
      expect(SyncAbortHttpClient.activeSyncCount, 2);

      // Отменяем только acc1 — тело resp1 получает RequestAbortedException, а acc2 живёт.
      final err1 = expectLater(
        resp1.stream.toBytes(),
        throwsA(isA<http.RequestAbortedException>()),
      );
      expect(SyncAbortHttpClient.abortStaleSyncs(clientTag: 'acc1'), 1);
      await err1;

      final resp2Future = resp2.stream.bytesToString();
      body2.add('{"next_batch":"ok"}'.codeUnits);
      await body2.close();
      expect(await resp2Future, '{"next_batch":"ok"}');
      expect(SyncAbortHttpClient.activeSyncCount, 0);
      expect(body1.hasListener, isFalse);
      unawaited(body1.close());
    });

    test('P0-5: GracefulCloseClient не обрывает активный upload при close() старого транспорта', () async {
      final uploadGate = Completer<http.StreamedResponse>();
      var innerClosed = false;
      final base = _ProgrammableClient((_) => uploadGate.future);
      final trackedClose = _CloseTrackingClient(base, () => innerClosed = true);
      final graceful = GracefulCloseClient(trackedClose);
      final client = SyncAbortHttpClient(graceful);

      final uploadFuture = client.send(
        http.Request('POST', Uri.parse('https://example.org/_matrix/media/v3/upload')),
      );
      await Future<void>.delayed(Duration.zero);

      // Закрываем старый транспорт (как при `_refreshHttpClients`).
      client.close();
      expect(innerClosed, isFalse, reason: 'внутренний транспорт ждёт активный upload');

      uploadGate.complete(
        http.StreamedResponse(Stream.value('{"content_uri":"mxc://s/1"}'.codeUnits), 200),
      );
      final resp = await uploadFuture;
      expect(await resp.stream.bytesToString(), '{"content_uri":"mxc://s/1"}');
      expect(innerClosed, isTrue);
    });
  });

  group('LABA-3372: ConnectGuardClient — пере-взвод по TTL и invalidateAll', () {
    tearDown(ConnectGuardClient.resetGlobalEpochForTest);

    test('сбрасывает proven по TTL простоя и по invalidateAll()', () async {
      var now = 1000;
      var call = 0;
      final inner = _ProgrammableClient((req) async {
        call++;
        if (call == 1) {
          return http.StreamedResponse(const Stream.empty(), 200);
        }
        final c = Completer<http.StreamedResponse>();
        if (req is http.Abortable && req.abortTrigger != null) {
          unawaited(
            req.abortTrigger!.then((_) {
              if (!c.isCompleted) {
                c.completeError(http.RequestAbortedException(req.url));
              }
            }),
          );
        }
        return c.future;
      });
      final guard = ConnectGuardClient(
        inner,
        connected: (_) => false,
        pingAfter: const Duration(milliseconds: 10),
        connectTimeout: const Duration(milliseconds: 30),
        provenTtl: const Duration(minutes: 2),
        clock: () => now,
      );

      final u = Uri.parse('https://guarded.example/_matrix/client/v3/versions');
      final first = await guard.send(http.Request('GET', u));
      expect(first.statusCode, 200);

      // Прошло > 2 минут — proven истёк, guard снова активен и режет зависание.
      now += const Duration(minutes: 3).inMilliseconds;
      await expectLater(
        guard.send(http.Request('GET', u)),
        throwsA(isA<ConnectTimeoutException>()),
      );

      // Снова успешный ответ, затем invalidateAll() → снова режет.
      final inner2 = _ProgrammableClient((req) async {
        if (req.url.path.endsWith('/ok')) {
          return http.StreamedResponse(const Stream.empty(), 200);
        }
        final c = Completer<http.StreamedResponse>();
        if (req is http.Abortable && req.abortTrigger != null) {
          unawaited(
            req.abortTrigger!.then((_) {
              if (!c.isCompleted) {
                c.completeError(http.RequestAbortedException(req.url));
              }
            }),
          );
        }
        return c.future;
      });
      final guard2 = ConnectGuardClient(
        inner2,
        connected: (_) => false,
        pingAfter: const Duration(milliseconds: 10),
        connectTimeout: const Duration(milliseconds: 30),
        provenTtl: const Duration(minutes: 2),
        clock: () => now,
      );
      await guard2.send(
        http.Request('GET', Uri.parse('https://g2.example/ok')),
      );
      ConnectGuardClient.invalidateAll();
      await expectLater(
        guard2.send(http.Request('GET', Uri.parse('https://g2.example/hang'))),
        throwsA(isA<ConnectTimeoutException>()),
      );
    });
  });

  group('LABA-3372: SyncStallWatch и NetworkRecoveryTrigger на Mac', () {
    test('SyncStallWatch исключает сон/блокировку Mac и не переключает после dispose', () async {
      SharedPreferences.setMockInitialValues({});
      HttpStackState.nativeSupportedOverride = true;
      HttpStackState.notifier.value = HttpStack.native;
      Journey.resetForTest();
      AppForegroundClock.resetForTest();
      var now = 1797600000000;
      Journey.clock = () => now;
      final statuses = StreamController<SyncStatusUpdate>(sync: true);
      var locked = true;
      var switches = 0;
      var probes = 0;
      final probeGate = Completer<bool>();

      final watch = SyncStallWatch(
        statuses: statuses.stream,
        isActive: () => true,
        isOnScreen: () => true,
        isSleepingOrLocked: () => locked,
        onSwitchStack: () => switches++,
        probeStack: (_) {
          probes++;
          return probeGate.future;
        },
        probeReach: () async => 'home_down',
        takeSnapshot: () async => null,
        netSignature: () async => const {'10.0.0.1'},
      )..start();

      // Первый sync прошёл — включаем сторож.
      statuses.add(const SyncStatusUpdate(SyncStatus.finished));
      // Пока Mac заблокирован/спит, простой не копится и пробы не идут.
      for (var i = 0; i < 12; i++) {
        now += 10000;
        watch.check();
        await Future<void>.delayed(Duration.zero);
      }
      expect(probes, 0);
      expect(switches, 0);

      // Разблокировали — копим простой до switchAfter (90с), стартует проба.
      locked = false;
      for (var i = 0; i < 10; i++) {
        now += 10000;
        watch.check();
        await Future<void>.delayed(Duration.zero);
      }
      expect(probes, 1);

      // Ушли / dispose до ответа пробы → поздний ответ НЕ переключает стек.
      watch.dispose();
      probeGate.complete(true);
      await Future<void>.delayed(Duration.zero);
      expect(switches, 0);

      await statuses.close();
      Journey.clock = () => DateTime.now().millisecondsSinceEpoch;
      HttpStackState.resetForTest();
    });

    test('P1-7: уход в фон и быстрый возврат до ответа пробы инвалидируют устаревшую пробу', () async {
      SharedPreferences.setMockInitialValues({});
      HttpStackState.nativeSupportedOverride = true;
      HttpStackState.notifier.value = HttpStack.native;
      Journey.resetForTest();
      AppForegroundClock.resetForTest();
      var now = 1797600000000;
      Journey.clock = () => now;
      final statuses = StreamController<SyncStatusUpdate>(sync: true);
      var onScreen = true;
      var switches = 0;
      final probeGate = Completer<bool>();

      final watch = SyncStallWatch(
        statuses: statuses.stream,
        isActive: () => true,
        isOnScreen: () => onScreen,
        onSwitchStack: () => switches++,
        probeStack: (_) => probeGate.future,
        probeReach: () async => 'home_down',
        takeSnapshot: () async => null,
        netSignature: () async => const {'10.0.0.1'},
      )..start();

      statuses.add(const SyncStatusUpdate(SyncStatus.finished));
      for (var i = 0; i < 10; i++) {
        now += 10000;
        watch.check();
        await Future<void>.delayed(Duration.zero);
      }

      // Свернуть и быстро вернуть до ответа пробы.
      onScreen = false;
      watch.onLifecycle();
      onScreen = true;
      watch.onLifecycle();

      probeGate.complete(true);
      await Future<void>.delayed(Duration.zero);
      expect(switches, 0);

      watch.dispose();
      await statuses.close();
      Journey.clock = () => DateTime.now().millisecondsSinceEpoch;
      HttpStackState.resetForTest();
    });

    test('NetworkRecoveryTrigger на macOS реагирует на смену сети при enableDesktopNetworkChange=true', () async {
      final stream = StreamController<List<ConnectivityResult>>();
      var fires = 0;
      final trigger = NetworkRecoveryTrigger(
        stream: stream.stream,
        isMobile: false,
        enableDesktopNetworkChange: true,
        debounce: Duration.zero,
        onRefresh: () => fires++,
      )..start();

      stream.add(const [ConnectivityResult.wifi]);
      await Future<void>.delayed(const Duration(milliseconds: 10));
      stream.add(const [ConnectivityResult.ethernet]);
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(fires, 1);

      trigger.dispose();
      await stream.close();
    });
  });
}

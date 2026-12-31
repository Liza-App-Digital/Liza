import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:matrix/matrix.dart';

import 'package:liza/utils/background_http_request.dart';
import 'package:liza/utils/bot_commands_registry.dart';
import 'package:liza/utils/bot_miniapp_registry.dart';
import 'package:liza/utils/failover_routing_http_client.dart';
import 'package:liza/utils/http_stack.dart';
import 'package:liza/utils/mirror_manifest.dart';

class _FakeHttp extends http.BaseClient {
  _FakeHttp(this.handler);

  final Future<http.StreamedResponse> Function(
    http.BaseRequest request,
    Stream<List<int>> body,
  )
  handler;

  final hosts = <String>[];
  final paths = <String>[];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    hosts.add(request.url.host);
    paths.add(request.url.path);
    return handler(request, request.finalize());
  }
}

class _MockClient extends Fake implements Client {
  _MockClient({
    required Uri homeserver,
    required String userId,
    required String token,
  }) : _homeserver = homeserver,
       _userId = userId,
       _token = token;

  final Uri _homeserver;
  final String _userId;
  final String _token;

  @override
  Uri? get homeserver => _homeserver;

  @override
  String? get userID => _userId;

  @override
  String? get accessToken => _token;
}

http.StreamedResponse _resp(int status, [String body = 'ok']) =>
    http.StreamedResponse(Stream.value(utf8.encode(body)), status);

void main() {
  setUp(() {
    FailoverState.resetForTest();
    FailoverState.staggerDelay = Duration.zero;
    FailoverState.reverseStaggerDelay = Duration.zero;
    FailoverState.probePrimary = (_) async => false;
    FailoverState.probeMirror = (_) async => false;
    EndpointSource.override = null;
    MirrorManifestStore.instance.resetForTest();
    BotMiniAppRegistry.instance.reset();
    BotCommandsRegistry.instance.reset();
  });

  tearDown(() {
    FailoverState.resetForTest();
    EndpointSource.override = null;
    MirrorManifestStore.instance.resetForTest();
    BotMiniAppRegistry.instance.reset();
    BotCommandsRegistry.instance.reset();
    HttpStackState.resetForTest();
  });

  group('Asymmetric FailoverState & probes (LABA-3445)', () {
    test(
      'сбой вспомогательного bot.tech.liza.ru залипает ТОЛЬКО его и не трогает Matrix',
      () async {
        final fake = _FakeHttp((req, body) async {
          if (req.url.host == 'bot.tech.liza.ru') {
            throw const SocketException('Connection timed out');
          }
          await body.drain<void>();
          return _resp(200);
        });
        final client = FailoverRoutingHttpClient(fake, enabled: true);

        await client.send(
          http.Request('GET', Uri.https('bot.tech.liza.ru', '/liza/mybots')),
        );
        expect(fake.hosts, ['bot.tech.liza.ru', 'bot.w.liza.ru']);
        expect(FailoverState.isOnMirror, isFalse);
        expect(FailoverState.onAlias('bot.tech.liza.ru'), isTrue);
        expect(
          FailoverState.onAlias('synapse.liza.laba.prodamus.tech'),
          isFalse,
        );
        expect(FailoverState.onAlias('versions.tech.liza.ru'), isFalse);

        // Matrix и другие вспомогательные сервисы продолжают ходить на primary.
        fake.hosts.clear();
        await client.send(
          http.Request(
            'GET',
            Uri.https('synapse.liza.laba.prodamus.tech', '/_matrix/client/versions'),
          ),
        );
        await client.send(
          http.Request('GET', Uri.https('versions.tech.liza.ru', '/health')),
        );
        expect(fake.hosts, [
          'synapse.liza.laba.prodamus.tech',
          'versions.tech.liza.ru',
        ]);
      },
    );

    test(
      'сбой корпоративного Matrix (liza.cyber-agro.ru) не считается aux и переключает контур',
      () {
        expect(FailoverState.isAuxiliaryHost('liza.cyber-agro.ru'), isFalse);
        expect(
          FailoverState.isAuxiliaryHost('synapse.liza.laba.prodamus.tech'),
          isFalse,
        );
        expect(FailoverState.isAuxiliaryHost('bot.tech.liza.ru'), isTrue);
        expect(FailoverState.isAuxiliaryHost('versions.tech.liza.ru'), isTrue);
        expect(FailoverState.isAuxiliaryHost('auth.tech.liza.ru'), isTrue);

        FailoverState.stick('liza.cyber-agro.ru');
        expect(FailoverState.isOnMirror, isTrue);
        expect(FailoverState.onAlias('bot.tech.liza.ru'), isTrue);
      },
    );

    test(
      'unstick вспомогательного хоста не снимает глобальный Matrix-контур',
      () {
        FailoverState.stick('synapse.liza.laba.prodamus.tech');
        expect(FailoverState.isOnMirror, isTrue);

        FailoverState.unstick('bot.tech.liza.ru', reason: 'mirror_down');
        expect(FailoverState.isOnMirror, isTrue);
        expect(
          FailoverState.onAlias('synapse.liza.laba.prodamus.tech'),
          isTrue,
        );
      },
    );

    test('HTTP 503 и 404 от зеркала возвращаются без закрепления маршрута', () async {
      for (final status in [503, 502, 404]) {
        FailoverState.resetForTest();
        FailoverState.staggerDelay = Duration.zero;
        final fake = _FakeHttp((req, body) async {
          if (req.url.host == 'synapse.liza.laba.prodamus.tech') {
            throw const SocketException('Connection timed out');
          }
          await body.drain<void>();
          return _resp(status, 'mirror-error');
        });
        final resp = await FailoverRoutingHttpClient(fake, enabled: true).send(
          http.Request(
            'GET',
            Uri.https('synapse.liza.laba.prodamus.tech', '/_matrix/client/versions'),
          ),
        );
        expect(resp.statusCode, status);
        expect(FailoverState.isOnMirror, isFalse, reason: 'status=$status');
      }
    });

    test('service-specific probes и валидатор отклоняют HTML-заглушки', () {
      expect(
        EndpointSource.probeUriForHost('synapse.liza.laba.prodamus.tech').path,
        '/_matrix/client/versions',
      );
      expect(
        EndpointSource.probeUriForHost('auth.tech.liza.ru').path,
        '/healthz',
      );
      expect(
        EndpointSource.probeUriForHost('bot.tech.liza.ru').path,
        '/health',
      );
      expect(
        EndpointSource.probeUriForCandidate(
          const (contourId: 'vk-w-liza-ru', host: 'bot.w.liza.ru'),
          canonicalPrimaryHost: 'bot.tech.liza.ru',
        ),
        Uri.https('bot.w.liza.ru', '/health'),
      );

      expect(
        FailoverState.isValidAuxProbeResponse(
          http.Response('{"ok":true}', 200, headers: {'content-type': 'application/json'}),
        ),
        isTrue,
      );
      expect(
        FailoverState.isValidAuxProbeResponse(
          http.Response('{"status":"ok"}', 200, headers: {'content-type': 'application/json'}),
        ),
        isTrue,
      );
      expect(
        FailoverState.isValidAuxProbeResponse(
          http.Response('{"status":"error"}', 200, headers: {'content-type': 'application/json'}),
        ),
        isFalse,
      );
      expect(
        FailoverState.isValidAuxProbeResponse(
          http.Response('{"ok":true,"error":"db down"}', 200),
        ),
        isFalse,
      );
      expect(
        FailoverState.isValidAuxProbeResponse(
          http.Response('plain text ok', 200),
        ),
        isFalse,
      );
      expect(
        FailoverState.isValidAuxProbeResponse(
          http.Response('<html>captive</html>', 200, headers: {'content-type': 'text/html'}),
        ),
        isFalse,
      );
      expect(
        FailoverState.isValidAuxProbeResponse(
          http.Response('<!DOCTYPE html><html>captive</html>', 200),
        ),
        isFalse,
      );
      expect(
        FailoverState.isValidAuxProbeResponse(http.Response('   ', 200)),
        isFalse,
      );
      expect(
        FailoverState.isValidAuxProbeResponse(http.Response('err', 503)),
        isFalse,
      );
    });

    test(
      'P1-4: stick() сбрасывает in-flight пробу прошлого поколения, новый checkPrimaryAlive стартует свежую пробу',
      () async {
        FailoverState.stick('synapse.liza.laba.prodamus.tech');
        final first = Completer<bool>();
        final second = Completer<bool>();
        var calls = 0;
        FailoverState.probePrimary = (_) {
          calls++;
          return calls == 1 ? first.future : second.future;
        };

        final f1 = FailoverState.checkPrimaryAlive('synapse.liza.laba.prodamus.tech');
        // Повторный stick() увеличивает generation и сбрасывает старую ссылку.
        FailoverState.stick('synapse.liza.laba.prodamus.tech');
        final f2 = FailoverState.checkPrimaryAlive('synapse.liza.laba.prodamus.tech');

        expect(calls, 2);
        expect(identical(f1, f2), isFalse);
        first.complete(true);
        second.complete(false);
        expect(await f2, isFalse);
      },
    );

    test(
      'P1-3: смена сети во время висящей пробы сразу запускает новую пробу и игнорирует старую (обратный порядок завершения)',
      () async {
        FailoverState.stick('synapse.liza.laba.prodamus.tech');
        final firstProbe = Completer<bool>();
        final secondProbe = Completer<bool>();
        var probeCalls = 0;
        FailoverState.probePrimary = (_) {
          probeCalls++;
          return probeCalls == 1 ? firstProbe.future : secondProbe.future;
        };

        // Первая проба на Wi-Fi ещё висит.
        FailoverState.maybeProbePrimary(
          'synapse.liza.laba.prodamus.tech',
          force: true,
        );
        expect(probeCalls, 1);

        // Переключение на LTE — обязана стартовать вторая проба немедленно.
        FailoverState.onNetworkChanged();
        expect(probeCalls, 2);

        // Вторая проба завершилась первой и вернула на primary.
        secondProbe.complete(true);
        await Future<void>.delayed(Duration.zero);
        expect(FailoverState.isOnMirror, isFalse);

        // Снова залипли на зеркале, и тут долетела старая 1-я проба — должна
        // быть отброшена проверкой generation.
        FailoverState.stick('synapse.liza.laba.prodamus.tech');
        firstProbe.complete(true);
        await Future<void>.delayed(Duration.zero);
        expect(FailoverState.isOnMirror, isTrue);
      },
    );

    test(
      'P1-4: обратный stagger не отменяет актуальный forceMirror / смену поколения во время пробы',
      () async {
        FailoverState.stick('synapse.liza.laba.prodamus.tech');
        FailoverState.reverseStaggerDelay = const Duration(milliseconds: 25);
        final probe = Completer<bool>();
        FailoverState.probePrimary = (_) => probe.future;

        final mirrorResp = Completer<http.StreamedResponse>();
        var mirrorAborted = false;
        final fake = _FakeHttp((req, body) {
          if (req.url.host == 'prod.w.liza.ru') {
            if (req is http.Abortable && req.abortTrigger != null) {
              req.abortTrigger!.then((_) => mirrorAborted = true);
            }
            return mirrorResp.future;
          }
          return body.drain<void>().then((_) => _resp(200, 'primary'));
        });

        final future = FailoverRoutingHttpClient(fake, enabled: true).send(
          http.Request(
            'GET',
            Uri.https('synapse.liza.laba.prodamus.tech', '/_matrix/client/v3/sync'),
          ),
        );

        await Future<void>.delayed(const Duration(milliseconds: 45));
        // Пока проба летела — маршрут сменился (новый stick / смена сети).
        FailoverState.stick('synapse.liza.laba.prodamus.tech');
        probe.complete(true);
        await Future<void>.delayed(const Duration(milliseconds: 20));

        expect(mirrorAborted, isFalse);
        expect(FailoverState.isOnMirror, isTrue);

        mirrorResp.complete(_resp(200, 'mirror-still-won'));
        final resp = await future;
        expect(await resp.stream.bytesToString(), 'mirror-still-won');
        expect(fake.hosts, ['prod.w.liza.ru']);
      },
    );

    test(
      'P1-5: поздняя подписка старого транспорта на отозванный _ReplayableBody не мешает новой попытке',
      () async {
        FailoverState.staggerDelay = const Duration(milliseconds: 25);
        FailoverState.probeMirror = (_) async => true;

        Stream<List<int>>? stalePrimaryBody;
        final primaryHung = Completer<http.StreamedResponse>();
        String? mirrorPayload;

        final fake = _FakeHttp((req, body) async {
          if (req.url.host == 'synapse.liza.laba.prodamus.tech') {
            // Транспорт НЕ подписался на body сразу (симуляция IOClient до openUrl).
            stalePrimaryBody = body;
            return primaryHung.future;
          }
          mirrorPayload = await utf8.decodeStream(body);
          return _resp(200, 'mirror-ok');
        });

        final req = http.Request(
          'POST',
          Uri.https('synapse.liza.laba.prodamus.tech', '/_matrix/client/v3/keys/query'),
        )..body = '{"device_keys":{}}';

        final resp = await FailoverRoutingHttpClient(fake, enabled: true).send(req);
        expect(resp.statusCode, 200);
        expect(mirrorPayload, '{"device_keys":{}}');

        // Запоздалая подписка старого транспорта на отозванный поток завершается
        // чисто (пустым потоком) без исключений и порчи состояния.
        expect(stalePrimaryBody, isNotNull);
        final staleBytes = await stalePrimaryBody!.toList();
        expect(staleBytes, isEmpty);
      },
    );

    test(
      'P1-5: sendHeaderDeadline делит общий абсолютный бюджет между primary и кандидатами',
      () async {
        var now = 1000;
        FailoverState.clock = () => now;
        FailoverState.sendHeaderDeadline = const Duration(milliseconds: 50);

        final fake = _FakeHttp((req, body) async {
          // Primary потратил весь бюджет 60 мс и упал по connect error.
          now += 60;
          throw const SocketException('Connection timed out');
        });

        final sendReq = http.Request(
          'PUT',
          Uri.https(
            'synapse.liza.laba.prodamus.tech',
            '/_matrix/client/v3/rooms/!room:example/send/m.room.message/txn999',
          ),
        )..body = '{"msgtype":"m.text","body":"hi"}';

        await expectLater(
          FailoverRoutingHttpClient(fake, enabled: true).send(sendReq),
          throwsA(isA<TimeoutException>()),
        );
        // Кандидаты зеркала не получили новый свежий таймер после исчерпания бюджета.
        expect(fake.hosts, ['synapse.liza.laba.prodamus.tech']);
      },
    );

    test('generation guard отбрасывает устаревшую пробу после нового stick', () async {
      FailoverState.stick('synapse.liza.laba.prodamus.tech');
      final probeCompleter = Completer<bool>();
      FailoverState.probePrimary = (_) => probeCompleter.future;

      FailoverState.maybeProbePrimary(
        'synapse.liza.laba.prodamus.tech',
        force: true,
      );
      // Пока проба летела — снова случился отказ (stick увеличил generation).
      FailoverState.stick('synapse.liza.laba.prodamus.tech');

      probeCompleter.complete(true);
      await Future<void>.delayed(Duration.zero);
      expect(FailoverState.isOnMirror, isTrue);
    });

    test(
      'обратный stagger (mirror → primary) быстро отменяет зависший GET на зеркале и возвращает на primary',
      () async {
        FailoverState.stick('synapse.liza.laba.prodamus.tech');
        FailoverState.reverseStaggerDelay = const Duration(milliseconds: 30);
        FailoverState.probePrimary = (_) async => true;

        var mirrorAborted = false;
        final hungMirror = Completer<http.StreamedResponse>();
        final fake = _FakeHttp((req, body) {
          if (req.url.host == 'prod.w.liza.ru') {
            if (req is http.Abortable && req.abortTrigger != null) {
              req.abortTrigger!.then((_) => mirrorAborted = true);
            }
            return hungMirror.future;
          }
          return body.drain<void>().then((_) => _resp(200, 'primary-ok'));
        });

        final resp = await FailoverRoutingHttpClient(fake, enabled: true).send(
          http.Request(
            'GET',
            Uri.https('synapse.liza.laba.prodamus.tech', '/_matrix/client/v3/sync'),
          ),
        );
        expect(resp.statusCode, 200);
        expect(await resp.stream.bytesToString(), 'primary-ok');
        expect(mirrorAborted, isTrue);
        expect(FailoverState.isOnMirror, isFalse);
      },
    );

    test(
      'обратный stagger НЕ обрывает уже начатый PUT с прочитанным телом на зеркале',
      () async {
        FailoverState.stick('synapse.liza.laba.prodamus.tech');
        FailoverState.reverseStaggerDelay = const Duration(milliseconds: 25);
        FailoverState.probePrimary = (_) async => true;

        final fake = _FakeHttp((req, body) async {
          await body.drain<void>();
          await Future<void>.delayed(const Duration(milliseconds: 70));
          return _resp(200, 'mirror-put-ok');
        });

        final req = http.Request(
          'PUT',
          Uri.https('synapse.liza.laba.prodamus.tech', '/_matrix/media/v3/upload'),
        )..body = 'bytes';
        final resp = await FailoverRoutingHttpClient(
          fake,
          enabled: true,
        ).send(req);
        expect(await resp.stream.bytesToString(), 'mirror-put-ok');
        expect(fake.hosts, ['prod.w.liza.ru']);
      },
    );

    test(
      'sendHeaderDeadline физически отменяет зависший PUT /send и дренирует поздний ответ',
      () async {
        FailoverState.sendHeaderDeadline = const Duration(milliseconds: 40);
        var aborted = false;
        var lateBodyDrained = false;
        final lateResponse = Completer<http.StreamedResponse>();

        final fake = _FakeHttp((req, body) {
          if (req is http.Abortable && req.abortTrigger != null) {
            req.abortTrigger!.then((_) => aborted = true);
          }
          return lateResponse.future;
        });

        final sendReq = http.Request(
          'PUT',
          Uri.https(
            'synapse.liza.laba.prodamus.tech',
            '/_matrix/client/v3/rooms/!room:example/send/m.room.message/txn123',
          ),
        )..body = '{"msgtype":"m.text","body":"hi"}';

        await expectLater(
          FailoverRoutingHttpClient(fake, enabled: true).send(sendReq),
          throwsA(isA<TimeoutException>()),
        );
        expect(aborted, isTrue);

        // Поздний ответ от транспорта должен быть отменён (onCancel), а не
        // зависать на бесконечном чтении потока (P1-6).
        final lateStream = StreamController<List<int>>(
          onCancel: () {
            lateBodyDrained = true;
          },
        );
        lateResponse.complete(http.StreamedResponse(lateStream.stream, 200));
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(lateBodyDrained, isTrue);
        unawaited(lateStream.close());
      },
    );
  });

  group('Background HTTP AbortableRequest & registries (LABA-3445)', () {
    test('sendBackgroundHttpRequest физически отменяет запрос по таймауту', () async {
      var aborted = false;
      var lateDrained = false;
      final pending = Completer<http.StreamedResponse>();

      final fake = _FakeHttp((req, body) {
        if (req is http.Abortable && req.abortTrigger != null) {
          req.abortTrigger!.then((_) => aborted = true);
        }
        return pending.future;
      });

      await expectLater(
        sendBackgroundHttpRequest(
          client: fake,
          method: 'GET',
          url: Uri.https('bot.tech.liza.ru', '/liza/mybots'),
          timeout: const Duration(milliseconds: 30),
        ),
        throwsA(isA<TimeoutException>()),
      );
      expect(aborted, isTrue);

      final lateStream = StreamController<List<int>>(
        onCancel: () {
          lateDrained = true;
        },
      );
      pending.complete(http.StreamedResponse(lateStream.stream, 200));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(lateDrained, isTrue);
      unawaited(lateStream.close());
    });

    test(
      'BotMiniAppRegistry изолирует кэш по (host, userID) на одном homeserver',
      () async {
        final c1 = _MockClient(
          homeserver: Uri.https('synapse.liza.laba.prodamus.tech'),
          userId: '@alice:example',
          token: 'tok-alice',
        );
        final c2 = _MockClient(
          homeserver: Uri.https('synapse.liza.laba.prodamus.tech'),
          userId: '@bob:example',
          token: 'tok-bob',
        );

        BotMiniAppRegistry.instance.httpClient = _FakeHttp((req, body) async {
          await body.drain<void>();
          final isAlice = req.headers['Authorization'] == 'Bearer tok-alice';
          return _resp(
            200,
            jsonEncode({
              'apps': [
                {
                  'bot_mxid': isAlice ? '@alicebot:example' : '@bobbot:example',
                  'app_url': isAlice ? 'https://alice.app' : 'https://bob.app',
                  'app_id': isAlice ? 'a1' : 'b1',
                  'name': isAlice ? 'AliceApp' : 'BobApp',
                },
              ],
            }),
          );
        });

        BotMiniAppRegistry.instance.ensureLoaded(c1);
        BotMiniAppRegistry.instance.ensureLoaded(c2);
        await Future<void>.delayed(const Duration(milliseconds: 30));

        expect(
          BotMiniAppRegistry.instance.launchForBotMxid(c1, '@alicebot:example')?.appId,
          'a1',
        );
        expect(
          BotMiniAppRegistry.instance.launchForBotMxid(c1, '@bobbot:example'),
          isNull,
        );
        expect(
          BotMiniAppRegistry.instance.launchForBotMxid(c2, '@bobbot:example')?.appId,
          'b1',
        );
        expect(
          BotMiniAppRegistry.instance.launchForBotMxid(c2, '@alicebot:example'),
          isNull,
        );
      },
    );

    test('BotCommandsRegistry пересоздаёт внутренний httpClient при смене стека', () {
      HttpStackState.nativeSupportedOverride = true;
      HttpStackState.notifier.value = HttpStack.native;
      final first = BotCommandsRegistry.instance.httpClient;
      HttpStackState.notifier.value = HttpStack.dart;
      final second = BotCommandsRegistry.instance.httpClient;
      expect(identical(first, second), isFalse);
    });
  });
}

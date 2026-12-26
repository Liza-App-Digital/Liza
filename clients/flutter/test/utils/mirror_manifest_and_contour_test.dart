import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:ed25519_edwards/ed25519_edwards.dart' as ed;
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/utils/failover_routing_http_client.dart';
import 'package:liza/utils/mirror_manifest.dart';
import 'package:liza/utils/playback_correlation.dart';

/// ledger:RL-whitelist-contour-routing

class _Ed25519TestVerifier implements MirrorSignatureVerifier {
  @override
  bool verify({
    required String publicKey,
    required String message,
    required String signature,
  }) {
    try {
      return ed.verify(
        ed.PublicKey(base64.decode(base64.normalize(publicKey))),
        Uint8List.fromList(utf8.encode(message)),
        base64.decode(base64.normalize(signature)),
      );
    } catch (_) {
      return false;
    }
  }
}

String _b64Unpadded(List<int> bytes) =>
    base64.encode(bytes).replaceAll('=', '');

String _signEnvelope(
  Map<String, Object?> manifest,
  ed.PrivateKey priv, {
  String keyId = 'k1',
}) {
  final payloadB64 = _b64Unpadded(utf8.encode(jsonEncode(manifest)));
  final msg = Uint8List.fromList(
    utf8.encode('$mirrorSigningPrefix$payloadB64'),
  );
  final sig = ed.sign(priv, msg);
  return jsonEncode({
    'key_id': keyId,
    'payload': payloadB64,
    'signature': _b64Unpadded(sig),
  });
}

Map<String, Object?> _sampleManifest({
  int version = 1,
  bool enabled = true,
  String baseDomain = 'w.liza.ru',
}) => {
  'schema': 1,
  'version': version,
  'enabled': enabled,
  'generated_at': '2026-12-25T19:00:00Z',
  'contours': [
    {
      'id': 'vk-mirror',
      'priority': 1,
      'base_domain': baseDomain,
      'probe_url': 'https://prod.$baseDomain/_matrix/client/versions',
      'exact': {
        'synapse.liza.laba.prodamus.tech': 'prod.$baseDomain',
        'auth.tech.liza.ru': 'auth.$baseDomain',
        'bot.tech.liza.ru': 'bot.$baseDomain',
        'versions.tech.liza.ru': 'versions.$baseDomain',
        'web.liza.ru': 'web.$baseDomain',
      },
      'rules': [
        {
          'suffix': '.liza.ru',
          'target_suffix': '.$baseDomain',
          'single_label': true,
        },
      ],
    },
  ],
};

class _FakeHttp extends http.BaseClient {
  _FakeHttp(this.handler);

  final Future<http.StreamedResponse> Function(
    http.BaseRequest request,
    Stream<List<int>> body,
  )
  handler;

  final hosts = <String>[];
  final uris = <Uri>[];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    hosts.add(request.url.host);
    uris.add(request.url);
    return handler(request, request.finalize());
  }
}

http.StreamedResponse _resp(int status, [String body = 'ok']) =>
    http.StreamedResponse(Stream.value(utf8.encode(body)), status);

/// Эталонный конверт, подписанный Python `servers/version-gate/app/mirrors.py`
/// (проверяет побайтовую совместимость Python ↔ Dart).
const _pythonPubKey = 'CJeXTfneeUQ/6A0/LX5TLIZjweJby9Hc3fe15v44v8Q';
const _pythonSignedEnvelope =
    '{"key_id":"k1","payload":"eyJjb250b3VycyI6W3siYmFzZV9kb21haW4iOiJ3LmxpemEucnUiLCJleGFjdCI6eyJhdXRoLnRlY2gubGl6YS5ydSI6ImF1dGgudy5saXphLnJ1IiwiYm90LnRlY2gubGl6YS5ydSI6ImJvdC53LmxpemEucnUiLCJkZXZlbG9wZXIudGVjaC5saXphLnJ1IjoiZGV2ZWxvcGVyLncubGl6YS5ydSIsImVycm9ycy50ZWNoLmxpemEucnUiOiJlcnJvcnMudy5saXphLnJ1IiwibGl6YS5jeWJlci1hZ3JvLnJ1IjoiY3liZXItYWdyby53LmxpemEucnUiLCJtZS5saXphLnJ1IjoibWUudy5saXphLnJ1IiwibWVkaWEudGVjaC5saXphLnJ1IjoibWVkaWEudy5saXphLnJ1Iiwic2RrLnRlY2gubGl6YS5ydSI6InNkay53LmxpemEucnUiLCJzaGVsbC5hcHAudGVjaC5saXphLnJ1Ijoic2hlbGwudy5saXphLnJ1Iiwic3RvcmUuYXBwLnRlY2gubGl6YS5ydSI6InN0b3JlLncubGl6YS5ydSIsInN5bmFwc2UubGl6YS5sYWJhLnByb2RhbXVzLnRlY2giOiJwcm9kLncubGl6YS5ydSIsInRyYW5zY3JpYmUudGVjaC5saXphLnJ1IjoidHJhbnNjcmliZS53LmxpemEucnUiLCJ2ZXJzaW9ucy50ZWNoLmxpemEucnUiOiJ2ZXJzaW9ucy53LmxpemEucnUiLCJ3ZWIubGl6YS5ydSI6IndlYi53LmxpemEucnUifSwiaWQiOiJ2ay13LWxpemEtcnUiLCJwcmlvcml0eSI6MSwicHJvYmVfdXJsIjoiaHR0cHM6Ly9wcm9kLncubGl6YS5ydS9fbWF0cml4L2NsaWVudC92ZXJzaW9ucyIsInJ1bGVzIjpbeyJzaW5nbGVfbGFiZWwiOnRydWUsInN1ZmZpeCI6Ii5saXphLnJ1IiwidGFyZ2V0X3N1ZmZpeCI6Ii53LmxpemEucnUifSx7InNpbmdsZV9sYWJlbCI6dHJ1ZSwic3VmZml4IjoiLnN0b3JlLmFwcC50ZWNoLmxpemEucnUiLCJ0YXJnZXRfc3VmZml4IjoiLnN0b3JlLncubGl6YS5ydSJ9XX1dLCJlbmFibGVkIjp0cnVlLCJnZW5lcmF0ZWRfYXQiOiIyMDI2LTEyLTI1VDE5OjIxOjEyWiIsInNjaGVtYSI6MSwidmVyc2lvbiI6N30","signature":"aDAsKwCxbCrImdmWcmdTXOVj8ARfY08sNBRYYzvdcpH2hcPFt8ZH4a2tM7zBH0238PbENvhZhGVbjETAbNUEAA"}';

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    MirrorManifestStore.instance.resetForTest();
    FailoverState.resetForTest();
    EndpointSource.override = null;
  });

  tearDown(() {
    MirrorManifestStore.instance.resetForTest();
    FailoverState.resetForTest();
    EndpointSource.override = null;
  });

  test('AC:RL-whitelist-contour-routing/1 — Ed25519 проверка (вкл. Python '
      'version-gate вектор), битая подпись и пустые ключи отклоняются', () {
    final verifier = _Ed25519TestVerifier();

    // Побайтовый вектор из Python servers/version-gate/app/mirrors.py.
    final parsed = MirrorManifestStore.verifyAndParseEnvelope(
      _pythonSignedEnvelope,
      publicKeys: const {'k1': _pythonPubKey},
      verifier: verifier,
    );
    expect(parsed, isNotNull);
    expect(parsed!.version, 7);
    expect(parsed.primaryContour?.id, 'vk-w-liza-ru');

    // Пустые ключи -> fail-closed.
    expect(
      MirrorManifestStore.verifyAndParseEnvelope(
        _pythonSignedEnvelope,
        publicKeys: const {},
        verifier: verifier,
      ),
      isNull,
    );

    // Неизвестный key_id -> fail-closed.
    expect(
      MirrorManifestStore.verifyAndParseEnvelope(
        _pythonSignedEnvelope,
        publicKeys: const {'k2': _pythonPubKey},
        verifier: verifier,
      ),
      isNull,
    );

    // Подмена подписи -> fail-closed.
    final decoded = jsonDecode(_pythonSignedEnvelope) as Map<String, dynamic>;
    final sig = decoded['signature'] as String;
    decoded['signature'] = (sig[0] == 'a' ? 'b' : 'a') + sig.substring(1);
    expect(
      MirrorManifestStore.verifyAndParseEnvelope(
        jsonEncode(decoded),
        publicKeys: const {'k1': _pythonPubKey},
        verifier: verifier,
      ),
      isNull,
    );
  });

  test('AC:RL-whitelist-contour-routing/2 — анти-откат версии, kill-switch '
      'и цепочка обновления version-gate primary → mirror → bootstrap S3', () async {
    final kp = ed.generateKey();
    final pub = _b64Unpadded(kp.publicKey.bytes);
    final store = MirrorManifestStore.instance
      ..verifier = _Ed25519TestVerifier()
      ..publicKeysOverride = {'k1': pub}
      ..bootstrapUrlsOverride = ['https://hb.ru-msk.vkcloud-storage.ru/liza/mirrors.json'];

    final v2 = _signEnvelope(
      _sampleManifest(version: 2, baseDomain: 'w.liza-new.ru'),
      kp.privateKey,
    );
    final v1 = _signEnvelope(_sampleManifest(version: 1), kp.privateKey);
    final v3Kill = _signEnvelope(
      _sampleManifest(version: 3, enabled: false),
      kp.privateKey,
    );

    // Primary и mirror version-gate недоступны → срабатывает bootstrap S3!
    final fake = _FakeHttp((req, body) async {
      await body.drain<void>();
      if (req.url.host == 'hb.ru-msk.vkcloud-storage.ru') {
        return _resp(200, v2);
      }
      throw const SocketException('Connection timed out');
    });
    final ok = await store.refresh(client: fake);
    expect(ok, isTrue);
    expect(fake.hosts, [
      'versions.tech.liza.ru',
      'versions.w.liza.ru',
      'hb.ru-msk.vkcloud-storage.ru',
    ]);
    expect(store.current.version, 2);
    expect(
      EndpointSource.aliasFor('synapse.liza.laba.prodamus.tech'),
      'prod.w.liza-new.ru',
    );

    // Откат на v1 отклонён.
    expect(await store.applySignedEnvelope(v1), isFalse);
    expect(store.current.version, 2);

    // Kill-switch v3 выключает зеркала без релиза.
    expect(await store.applySignedEnvelope(v3Kill), isTrue);
    expect(store.current.enabled, isFalse);
    expect(EndpointSource.aliasFor('synapse.liza.laba.prodamus.tech'), isNull);
  });

  test('AC:RL-whitelist-contour-routing/3 — встроенный дефолт *.w.liza.ru '
      'мапит 11 Synapse, будущие *.liza.ru и сервисы без двойного рерайта', () {
    expect(
      EndpointSource.aliasFor('synapse.liza.laba.prodamus.tech'),
      'prod.w.liza.ru',
    );
    expect(
      EndpointSource.aliasFor('liza.cyber-agro.ru'),
      'cyber-agro.w.liza.ru',
    );
    expect(EndpointSource.aliasFor('nadezhda.liza.ru'), 'nadezhda.w.liza.ru');
    expect(EndpointSource.aliasFor('newcorp.liza.ru'), 'newcorp.w.liza.ru');
    expect(EndpointSource.aliasFor('auth.tech.liza.ru'), 'auth.w.liza.ru');
    expect(EndpointSource.aliasFor('bot.tech.liza.ru'), 'bot.w.liza.ru');
    expect(EndpointSource.aliasFor('media.tech.liza.ru'), 'media.w.liza.ru');
    expect(
      EndpointSource.aliasFor('transcribe.tech.liza.ru'),
      'transcribe.w.liza.ru',
    );
    expect(
      EndpointSource.aliasFor('versions.tech.liza.ru'),
      'versions.w.liza.ru',
    );
    expect(EndpointSource.aliasFor('web.liza.ru'), 'web.w.liza.ru');
    expect(
      EndpointSource.aliasFor('shop.store.app.tech.liza.ru'),
      'shop.store.w.liza.ru',
    );
    // Уже зеркальный хост не переписывается повторно.
    expect(EndpointSource.aliasFor('prod.w.liza.ru'), isNull);
    expect(EndpointSource.aliasFor('w.liza.ru'), isNull);
    // Сторонние домены не трогаем.
    expect(EndpointSource.aliasFor('example.com'), isNull);
  });

  test('AC:RL-whitelist-contour-routing/4 — контурная липкость: отказ synapse '
      'сразу переводит auth и bot на зеркало с первой попытки', () async {
    final fake = _FakeHttp((req, body) async {
      if (req.url.host == 'synapse.liza.laba.prodamus.tech') {
        throw const SocketException('Connection reset by peer');
      }
      await body.drain<void>();
      return _resp(200);
    });
    final client = FailoverRoutingHttpClient(fake, enabled: true);

    await client.send(
      http.Request(
        'GET',
        Uri.https('synapse.liza.laba.prodamus.tech', '/_matrix/client/versions'),
      ),
    );
    expect(fake.hosts, ['synapse.liza.laba.prodamus.tech', 'prod.w.liza.ru']);
    fake.hosts.clear();

    // Следующие запросы к другим сервисам контура идут сразу в зеркало!
    await client.send(
      http.Request('GET', Uri.https('auth.tech.liza.ru', '/healthz')),
    );
    await client.send(
      http.Request('GET', Uri.https('bot.tech.liza.ru', '/healthz')),
    );
    expect(fake.hosts, ['auth.w.liza.ru', 'bot.w.liza.ru']);
  });

  test('AC:RL-whitelist-contour-routing/5 — staggered probe переключает '
      'зависший connect быстро, не срабатывает при мёртвом зеркале и не рвёт '
      'уже начатую заливку PUT', () async {
    FailoverState.staggerDelay = const Duration(milliseconds: 40);
    FailoverState.probeMirror = (_) async => true;

    // 1. Зависший GET на primary (DROP/TLS-hang) → через 40 мс проба зеркала
    //    и мгновенное переключение всего контура.
    final hungPrimary = Completer<http.StreamedResponse>();
    var primaryAborted = false;
    final fakeHang = _FakeHttp((req, body) {
      if (req.url.host == 'synapse.liza.laba.prodamus.tech') {
        if (req is http.Abortable && req.abortTrigger != null) {
          req.abortTrigger!.then((_) => primaryAborted = true);
        }
        return hungPrimary.future;
      }
      return body.drain<void>().then((_) => _resp(200, 'from-mirror'));
    });
    final sw = Stopwatch()..start();
    final resp = await FailoverRoutingHttpClient(fakeHang, enabled: true).send(
      http.Request(
        'GET',
        Uri.https('synapse.liza.laba.prodamus.tech', '/_matrix/client/v3/sync'),
      ),
    );
    sw.stop();
    expect(resp.statusCode, 200);
    expect(await resp.stream.bytesToString(), 'from-mirror');
    expect(primaryAborted, isTrue);
    expect(FailoverState.isOnMirror, isTrue);
    expect(sw.elapsedMilliseconds, lessThan(2000));

    // 2. Мёртвое зеркало (медленная сеть) → staggered probe НЕ переключает.
    FailoverState.resetForTest();
    FailoverState.staggerDelay = const Duration(milliseconds: 30);
    FailoverState.probeMirror = (_) async => false;
    final fakeSlow = _FakeHttp((req, body) async {
      await body.drain<void>();
      await Future<void>.delayed(const Duration(milliseconds: 90));
      return _resp(200, 'slow-primary');
    });
    final slowResp = await FailoverRoutingHttpClient(fakeSlow, enabled: true)
        .send(
          http.Request(
            'GET',
            Uri.https(
              'synapse.liza.laba.prodamus.tech',
              '/_matrix/client/versions',
            ),
          ),
        );
    expect(await slowResp.stream.bytesToString(), 'slow-primary');
    expect(fakeSlow.hosts, ['synapse.liza.laba.prodamus.tech']);
    expect(FailoverState.isOnMirror, isFalse);

    // 3. Активная заливка PUT (тело уже читается транспортом) → staggered probe
    //    НЕ обрывает, даже если зеркало отвечает.
    FailoverState.resetForTest();
    FailoverState.staggerDelay = const Duration(milliseconds: 30);
    FailoverState.probeMirror = (_) async => true;
    final fakeUpload = _FakeHttp((req, body) async {
      await body.drain<void>(); // транспорт уже начал/читает тело
      await Future<void>.delayed(const Duration(milliseconds: 90));
      return _resp(200, 'uploaded-primary');
    });
    final uploadReq = http.Request(
      'PUT',
      Uri.https('synapse.liza.laba.prodamus.tech', '/_matrix/media/v3/upload'),
    )..body = 'media-bytes';
    final uploadResp = await FailoverRoutingHttpClient(
      fakeUpload,
      enabled: true,
    ).send(uploadReq);
    expect(await uploadResp.stream.bytesToString(), 'uploaded-primary');
    expect(fakeUpload.hosts, ['synapse.liza.laba.prodamus.tech']);
    expect(FailoverState.isOnMirror, isFalse);
  });

  test('AC:RL-whitelist-contour-routing/6 — смена сети вызывает немедленный '
      'возврат на Selectel; скрытый debug-режим сохраняется', () async {
    FailoverState.stick('synapse.liza.laba.prodamus.tech');
    expect(FailoverState.isOnMirror, isTrue);

    final probed = Completer<String>();
    FailoverState.probePrimary = (host) async {
      probed.complete(host);
      return true;
    };
    FailoverState.onNetworkChanged();
    expect(await probed.future, 'synapse.liza.laba.prodamus.tech');
    await Future<void>.delayed(Duration.zero);
    expect(FailoverState.isOnMirror, isFalse);

    // Скрытый QA/debug override переживает перезапуск.
    await FailoverState.setModeOverride(ContourModeOverride.forceMirror);
    expect(FailoverState.isOnMirror, isTrue);
    FailoverState.resetForTest();
    await FailoverState.loadModeOverride();
    expect(FailoverState.modeOverride, ContourModeOverride.forceMirror);
    expect(FailoverState.isOnMirror, isTrue);

    await FailoverState.setModeOverride(ContourModeOverride.auto);
    expect(FailoverState.modeOverride, ContourModeOverride.auto);
  });

  test('AC:RL-whitelist-contour-routing/7 — Flutter Web origin-aware и '
      'доверие PlaybackCorrelation к верифицированным зеркалам', () {
    expect(FailoverState.bootstrapWebOrigin('web.liza.ru'), isFalse);
    expect(FailoverState.isWebMirrorActive, isFalse);

    expect(FailoverState.bootstrapWebOrigin('web.w.liza.ru'), isTrue);
    expect(FailoverState.isWebMirrorActive, isTrue);
    expect(FailoverState.isOnMirror, isTrue);

    final hs = Uri.https('synapse.liza.laba.prodamus.tech');
    expect(
      PlaybackCorrelation.isTrustedOrigin(
        Uri.https('prod.w.liza.ru', '/_matrix/client/v1/media/download/a/b'),
        homeserverUri: hs,
      ),
      isTrue,
    );
    expect(
      PlaybackCorrelation.isTrustedOrigin(
        Uri.https('cyber-agro.w.liza.ru', '/_matrix/client/v1/media/download/a/b'),
        homeserverUri: Uri.https('liza.cyber-agro.ru'),
      ),
      isTrue,
    );
    expect(
      PlaybackCorrelation.isTrustedOrigin(
        Uri.https('evil.example.com', '/_matrix/client/v1/media/download/a/b'),
        homeserverUri: hs,
      ),
      isFalse,
    );
  });

  test('AC:RL-whitelist-contour-routing/8 — медиа-GET маршрутизируется через '
      'белый контур', () async {
    final fake = _FakeHttp((req, body) async {
      if (req.url.host == 'synapse.liza.laba.prodamus.tech') {
        throw const SocketException('Connection timed out');
      }
      await body.drain<void>();
      return _resp(200, 'thumb-bytes');
    });
    final resp = await FailoverRoutingHttpClient(fake, enabled: true).send(
      http.Request(
        'GET',
        Uri.https(
          'synapse.liza.laba.prodamus.tech',
          '/_matrix/client/v1/media/thumbnail/synapse.liza.laba.prodamus.tech/abc',
        ),
      ),
    );
    expect(resp.statusCode, 200);
    expect(fake.hosts, ['synapse.liza.laba.prodamus.tech', 'prod.w.liza.ru']);
  });

  test('многоконтурный fallback: пока *.w.liza.ru не поднят в VK Cloud, '
      'synapse переходит на живой prod.hc.liza.ru без поломки auth', () async {
    final fake = _FakeHttp((req, body) async {
      if (req.url.host == 'synapse.liza.laba.prodamus.tech' ||
          req.url.host == 'prod.w.liza.ru') {
        throw const SocketException('Failed host lookup');
      }
      await body.drain<void>();
      return _resp(200, 'ok-${req.url.host}');
    });
    final client = FailoverRoutingHttpClient(fake, enabled: true);

    final resp = await client.send(
      http.Request(
        'GET',
        Uri.https('synapse.liza.laba.prodamus.tech', '/_matrix/client/versions'),
      ),
    );
    expect(resp.statusCode, 200);
    expect(await resp.stream.bytesToString(), 'ok-prod.hc.liza.ru');
    expect(fake.hosts, [
      'synapse.liza.laba.prodamus.tech',
      'prod.w.liza.ru',
      'prod.hc.liza.ru',
    ]);
    expect(FailoverState.activeContourId, 'selectel-hc-alias');

    // После закрепления selectel-hc-alias следующий запрос к auth идёт напрямую
    // на auth.tech.liza.ru (в selectel-hc-alias нет мёртвого auth.w.liza.ru).
    fake.hosts.clear();
    final authResp = await client.send(
      http.Request('GET', Uri.https('auth.tech.liza.ru', '/healthz')),
    );
    expect(authResp.statusCode, 200);
    expect(fake.hosts, ['auth.tech.liza.ru']);
  });
}

import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:liza/utils/e2ee_media_proxy.dart';
import 'package:liza/utils/e2ee_streaming_fallback.dart';
import 'package:liza/utils/playback_correlation.dart';
import 'package:liza/utils/stream_cache_proxy.dart';

/// Простой обратимый детерминированный XOR-шифр для host-тестов (без native vodozemac).
Uint8List _xorCipher({
  required Uint8List input,
  required Uint8List key,
  required Uint8List iv,
}) {
  final out = Uint8List(input.length);
  for (var i = 0; i < input.length; i++) {
    out[i] = input[i] ^ key[i % key.length] ^ iv[(i ~/ 16) % iv.length];
  }
  return out;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  late Uint8List Function({
    required Uint8List input,
    required Uint8List key,
    required Uint8List iv,
  }) origAes;
  late Directory tempDir;

  setUp(() async {
    origAes = E2eeMediaProxy.aesCtrImpl;
    E2eeMediaProxy.aesCtrImpl = _xorCipher;
    tempDir = await Directory.systemTemp.createTemp('liza-e2ee-fb-');
  });

  tearDown(() async {
    E2eeMediaProxy.aesCtrImpl = origAes;
    await StreamCacheProxy.instance.stop();
    if (await tempDir.exists()) await tempDir.delete(recursive: true);
  });

  group('AC-05, AC-20, AC-28 — E2eeStreamingFallback', () {
    final key = Uint8List.fromList(List.generate(32, (i) => (i * 7 + 3) & 0xff));
    final iv = Uint8List.fromList(List.generate(16, (i) => i < 8 ? i + 1 : 0));

    test('скачивание с 206 resume, корреляцией X-Liza-Playback и SHA-256 проверкой', () async {
      final cipher = Uint8List.fromList(List.generate(150000, (i) => (i * 19 + 5) & 0xff));
      final expectedSha = base64.encode(sha256.convert(cipher).bytes).replaceAll('=', '');
      final seenHeaders = <String>[];
      var reqCount = 0;

      final srv = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => srv.close(force: true));
      srv.listen((req) async {
        reqCount++;
        final h = req.headers.value(PlaybackCorrelation.headerName);
        if (h != null) seenHeaders.add(h);
        final rng = req.headers.value('range');
        if (rng == null) {
          // Первая попытка: отдаём половину и обрываем сокет (имитация mid-stream reset).
          final sock = await req.response.detachSocket(writeHeaders: false);
          sock.write(
            'HTTP/1.1 200 OK\r\n'
            'Content-Length: ${cipher.length}\r\n'
            'Connection: close\r\n\r\n',
          );
          sock.add(cipher.sublist(0, 70000));
          await sock.flush();
          sock.destroy();
          return;
        }
        final m = RegExp(r'^bytes=(\d+)-$').firstMatch(rng)!;
        final start = int.parse(m.group(1)!);
        final slice = cipher.sublist(start);
        req.response.statusCode = 206;
        req.response.headers.set('content-range', 'bytes $start-${cipher.length - 1}/${cipher.length}');
        req.response.contentLength = slice.length;
        req.response.add(slice);
        await req.response.close();
      });

      final aid = 'f' * 32;
      final res = await E2eeStreamingFallback.downloadAndDecryptRaw(
        uri: Uri.parse('http://127.0.0.1:${srv.port}/media'),
        keyBytes: key,
        ivBytes: iv,
        expectedSha256B64: expectedSha,
        declaredSize: cipher.length,
        attemptId: aid,
        sourceGeneration: 2,
        cancelToken: E2eeFallbackCancelToken(),
        tempDir: tempDir,
      );

      expect(reqCount, 2);
      expect(res.http206, 1);
      expect(res.bytesWritten, cipher.length);
      expect(seenHeaders, ['$aid;g=2;r=1', '$aid;g=2;r=2']);
      expect(await res.file.exists(), isTrue);
      await res.dispose();
      expect(await res.file.exists(), isFalse);
    });

    test('P0-3: отсутствующий или пустой SHA-256 отклоняется ДО загрузки (sha256_missing)', () async {
      await expectLater(
        E2eeStreamingFallback.downloadAndDecryptRaw(
          uri: Uri.parse('http://127.0.0.1:1/unused'),
          keyBytes: key,
          ivBytes: iv,
          expectedSha256B64: '',
          declaredSize: 1024,
          cancelToken: E2eeFallbackCancelToken(),
          tempDir: tempDir,
        ),
        throwsA(isA<E2eeFallbackException>().having((e) => e.code, 'code', 'sha256_missing')),
      );
    });

    test('sha256_mismatch удаляет временный файл и не выдаёт его плееру (AC-05)', () async {
      final cipher = Uint8List.fromList(List.generate(32000, (i) => i & 0xff));
      final srv = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => srv.close(force: true));
      srv.listen((req) async {
        req.response.statusCode = 200;
        req.response.contentLength = cipher.length;
        req.response.add(cipher);
        await req.response.close();
      });

      await expectLater(
        E2eeStreamingFallback.downloadAndDecryptRaw(
          uri: Uri.parse('http://127.0.0.1:${srv.port}/media'),
          keyBytes: key,
          ivBytes: iv,
          expectedSha256B64: 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA',
          cancelToken: E2eeFallbackCancelToken(),
          tempDir: tempDir,
        ),
        throwsA(isA<E2eeFallbackException>().having((e) => e.code, 'code', 'sha256_mismatch')),
      );
      final fbDir = Directory('${tempDir.path}/liza_e2ee_fallback');
      expect(fbDir.existsSync() ? fbDir.listSync() : const [], isEmpty);
    });

    test('лимит размера при неизвестном Content-Length и при simulatedFreeDiskBytes (AC-28)', () async {
      final srv = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => srv.close(force: true));
      srv.listen((req) async {
        req.response.statusCode = 200;
        // Без Content-Length (chunked) и больше maxBytes=10000
        req.response.add(Uint8List(20000));
        await req.response.close();
      });

      await expectLater(
        E2eeStreamingFallback.downloadAndDecryptRaw(
          uri: Uri.parse('http://127.0.0.1:${srv.port}/media'),
          keyBytes: key,
          ivBytes: iv,
          expectedSha256B64: 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA',
          maxBytes: 10000,
          cancelToken: E2eeFallbackCancelToken(),
          tempDir: tempDir,
        ),
        throwsA(isA<E2eeFallbackException>().having((e) => e.code, 'code', 'file_too_large')),
      );

      await expectLater(
        E2eeStreamingFallback.downloadAndDecryptRaw(
          uri: Uri.parse('http://127.0.0.1:${srv.port}/media'),
          keyBytes: key,
          ivBytes: iv,
          expectedSha256B64: 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA',
          declaredSize: 50 * 1024 * 1024,
          simulatedFreeDiskBytes: 10 * 1024 * 1024,
          cancelToken: E2eeFallbackCancelToken(),
          tempDir: tempDir,
        ),
        throwsA(isA<E2eeFallbackException>().having((e) => e.code, 'code', 'disk_full')),
      );
    });

    test('P1-7: нативный MethodChannel liza/storage возвращает доступные байты и блокирует нехватку места', () async {
      const ch = MethodChannel(E2eeStreamingFallback.storageChannelName);
      String? seenPath;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(ch, (call) async {
            if (call.method == 'getFreeDiskBytes') {
              seenPath = (call.arguments as Map?)?['path'] as String?;
              return 12 * 1024 * 1024; // 12 МБ свободно (< 256 МБ резерва)
            }
            return null;
          });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(ch, null);
        E2eeStreamingFallback.freeDiskBytesProvider = null;
      });

      final free = await E2eeStreamingFallback.queryNativeFreeDiskBytes(tempDir.path);
      expect(free, 12 * 1024 * 1024);
      expect(seenPath, tempDir.path);

      E2eeStreamingFallback.freeDiskBytesProvider =
          E2eeStreamingFallback.queryNativeFreeDiskBytes;
      await expectLater(
        E2eeStreamingFallback.downloadAndDecryptRaw(
          uri: Uri.parse('http://127.0.0.1:1/unused'),
          keyBytes: key,
          ivBytes: iv,
          expectedSha256B64: 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA',
          declaredSize: 20 * 1024 * 1024,
          cancelToken: E2eeFallbackCancelToken(),
          tempDir: tempDir,
        ),
        throwsA(isA<E2eeFallbackException>().having((e) => e.code, 'code', 'disk_full')),
      );
    });

    test('отмена на стадии загрузки не оставляет временных файлов (AC-20)', () async {
      final srv = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => srv.close(force: true));
      final cancel = E2eeFallbackCancelToken();
      srv.listen((req) async {
        req.response.statusCode = 200;
        req.response.contentLength = 100000;
        req.response.add(Uint8List(8192));
        await req.response.flush();
        await Future<void>.delayed(const Duration(milliseconds: 50));
        cancel.cancel();
      });

      await expectLater(
        E2eeStreamingFallback.downloadAndDecryptRaw(
          uri: Uri.parse('http://127.0.0.1:${srv.port}/media'),
          keyBytes: key,
          ivBytes: iv,
          expectedSha256B64: 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA',
          cancelToken: cancel,
          tempDir: tempDir,
        ),
        throwsA(isA<E2eeFallbackException>().having((e) => e.code, 'code', 'cancelled')),
      );
      final fbDir = Directory('${tempDir.path}/liza_e2ee_fallback');
      expect(fbDir.existsSync() ? fbDir.listSync() : const [], isEmpty);
    });
  });

  group('P1.1 — StreamCacheProxy кэширует backward-seek и считает reDownloadRatioPct', () {
    test('повторный Range в пределах блока отдаётся из кэша без upstream-запроса', () async {
      final data = Uint8List.fromList(List.generate(512 * 1024, (i) => i & 0xff));
      var upstreamHits = 0;
      final srv = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => srv.close(force: true));
      srv.listen((req) async {
        upstreamHits++;
        final rng = req.headers.value('range') ?? 'bytes=0-${data.length - 1}';
        final m = RegExp(r'^bytes=(\d+)-(\d*)$').firstMatch(rng)!;
        final s = int.parse(m.group(1)!);
        final e = m.group(2)!.isEmpty ? data.length - 1 : int.parse(m.group(2)!);
        final slice = data.sublist(s, e + 1);
        req.response.statusCode = 206;
        req.response.headers.set('content-range', 'bytes $s-$e/${data.length}');
        req.response.contentLength = slice.length;
        req.response.add(slice);
        await req.response.close();
      });

      final url = await StreamCacheProxy.instance.registerSession(
        upstreamUri: Uri.parse('http://127.0.0.1:${srv.port}/vid.mp4'),
        accountScope: '@u:test',
        knownSize: data.length,
        attemptId: 'b' * 32,
        sourceGeneration: 1,
        allowLoopback: true,
      );
      final sid = Uri.parse(url).pathSegments.first;
      final client = HttpClient();
      addTearDown(() => client.close(force: true));

      // 1-й запрос: 0..262143 (полный блок 256 КБ → попадает в кэш)
      final r1 = await (await client.getUrl(Uri.parse(url))
            ..headers.set('range', 'bytes=0-262143'))
          .close();
      final b1 = await r1.fold<List<int>>([], (a, b) => a..addAll(b));
      expect(r1.statusCode, 206);
      expect(b1.length, 262144);
      expect(upstreamHits, 1);

      // 2-й запрос (backward-seek внутрь первых 256 КБ) → CACHE HIT, upstreamHits остаётся 1!
      final r2 = await (await client.getUrl(Uri.parse(url))
            ..headers.set('range', 'bytes=1024-4095'))
          .close();
      final b2 = await r2.fold<List<int>>([], (a, b) => a..addAll(b));
      expect(r2.statusCode, 206);
      expect(b2, data.sublist(1024, 4096));
      expect(upstreamHits, 1);

      final m = StreamCacheProxy.instance.metrics(sid)!;
      expect(m.cacheHitBytes, 3072);
      expect(m.reDownloadRatioPct, lessThan(100));
      await StreamCacheProxy.instance.cancelSession(sid);
    });
  });
}

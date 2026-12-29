import 'dart:async';
import 'dart:typed_data';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:matrix/matrix.dart';

import 'package:liza/pages/chat/events/audio_prefetch.dart';
import 'package:liza/utils/matrix_sdk_extensions/event_extension.dart';
import 'package:liza/utils/web_audio_cache.dart';

import 'test_client.dart';

class _AudioApi extends FakeMatrixApi {
  final downloads = <String>[];
  Future<http.Response> Function()? onDownload;
  FutureOr<http.StreamedResponse> Function(http.BaseRequest)? onMediaRequest;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final handle = onMediaRequest;
    if (handle != null && request.url.path.contains('/media/download/')) {
      return handle(request);
    }
    return super.send(request);
  }

  @override
  FutureOr<http.Response> mockIntercept(http.Request request) {
    if (!request.url.path.contains('/media/download/')) {
      return super.mockIntercept(request);
    }
    downloads.add(request.url.pathSegments.last);
    return onDownload?.call() ?? Future.value(audioResponse());
  }
}

http.Response audioResponse() => http.Response.bytes(
  [0x4f, 0x67, 0x67, 0x53],
  200,
  headers: {'content-type': 'audio/ogg'},
);

// ledger:RL-audio-play-failure-context
// AC:RL-audio-play-failure-context/4
void main() {
  bool run({
    bool isVoice = true,
    bool pending = false,
    int? size = 600000,
    Duration age = const Duration(minutes: 5),
  }) => AudioPrefetch.shouldPrefetch(
    isVoice: isVoice,
    pendingWithoutBytes: pending,
    sizeBytes: size,
    age: age,
  );

  test('свежее небольшое голосовое, в том числе на границах, прогревается', () {
    expect(run(), isTrue);
    expect(
      run(size: AudioPrefetch.maxBytes, age: AudioPrefetch.maxAge),
      isTrue,
    );
  });

  test(
    'не прогреваем незалитое, старое и голосовое без допустимого размера',
    () {
      expect(run(isVoice: false), isFalse);
      expect(run(pending: true), isFalse);
      expect(run(size: null), isFalse);
      expect(run(size: AudioPrefetch.maxBytes + 1), isFalse);
      expect(run(age: const Duration(hours: 2)), isFalse);
    },
  );

  group('Web предзагрузка через очередь AudioPrefetch', () {
    late _AudioApi api;
    late Client client;
    late Room room;
    late DateTime now;
    final cache = WebAudioCache.instance;

    Event voice(String id, {Duration age = Duration.zero}) => Event(
      type: EventTypes.Message,
      eventId: '\$$id',
      room: room,
      senderId: '@alice:example.invalid',
      originServerTs: now.subtract(age),
      content: {
        'msgtype': MessageTypes.Audio,
        'body': 'voice.ogg',
        'org.matrix.msc3245.voice': <String, Object>{},
        'info': {'size': 4, 'mimetype': 'audio/ogg'},
        'url': 'mxc://fakeserver.notexisting/$id',
      },
    );

    Future<void> warm(Event event) =>
        AudioPrefetch.maybe(event, isWeb: true, now: () => now);

    setUp(() async {
      AudioPrefetch.enabled = true;
      AudioPrefetch.reset();
      cache.clearAll();
      now = DateTime(2026, 12, 28);
      api = _AudioApi();
      client = await prepareTestClient(loggedIn: true, httpClient: api);
      client.backgroundSync = false;
      await client.abortSync();
      room = Room(id: '!voice:example.invalid', client: client);
    });

    tearDown(() async {
      AudioPrefetch.enabled = false;
      cache.clearAll();
      await client.dispose(closeDatabase: true);
    });

    test('одновременный тап ждёт прогрев, следующий читает кэш', () async {
      final event = voice('shared');
      final key = WebAudioCache.keyForEvent(event);
      final requested = Completer<void>();
      final response = Completer<http.Response>();
      api.onDownload = () {
        requested.complete();
        return response.future;
      };
      final warming = warm(event);
      await requested.future;
      final playback = cache.getOrLoad(key, () async => fail('повторный GET'));
      response.complete(audioResponse());
      await warming;

      expect((await playback).source, WebAudioFetchSource.inflightJoin);
      expect(
        (await cache.getOrLoad(key, () async => fail('повторный GET'))).source,
        WebAudioFetchSource.cacheHit,
      );
      expect(api.downloads, ['shared']);
    });

    test('очередь повторно проверяет возраст перед сетевым запросом', () async {
      final requested = Completer<void>();
      final response = Completer<http.Response>();
      api.onDownload = () {
        requested.complete();
        return response.future;
      };
      final first = warm(voice('first'));
      await requested.future;
      final stale = warm(voice('expired', age: AudioPrefetch.maxAge));
      now = now.add(const Duration(seconds: 1));
      response.complete(audioResponse());
      await Future.wait([first, stale]);
      expect(api.downloads, ['first']);
    });

    test(
      'смена поколения не запускает старую очередь и не заполняет кэш',
      () async {
        final old = voice('old');
        final requested = Completer<void>();
        final response = Completer<http.Response>();
        api.onDownload = () {
          requested.complete();
          return response.future;
        };
        final first = warm(old);
        await requested.future;
        final queued = warm(voice('queued'));
        cache.clearForClient(client.clientName);
        response.complete(audioResponse());
        await Future.wait([first, queued]);
        expect(api.downloads, ['old']);
        expect(cache.containsFresh(WebAudioCache.keyForEvent(old)), isFalse);

        api.onDownload = null;
        await warm(voice('new-generation'));
        expect(api.downloads, ['old', 'new-generation']);
      },
    );

    for (final stallBody in [false, true]) {
      test(
        'дедлайн отменяет ${stallBody ? 'чтение тела' : 'ожидание заголовков'} '
        'до нового GET по тапу',
        () async {
          final event = voice('stalled');
          final key = WebAudioCache.keyForEvent(event);
          final attempts = <String>[];
          final headers = Completer<http.StreamedResponse>();
          final started = Completer<void>();
          final body = StreamController<List<int>>(onListen: started.complete);
          api.onMediaRequest = (request) {
            if (attempts.isNotEmpty) {
              attempts.add(
                request.headers.containsKey('range') ? 'range' : 'play',
              );
              final response = audioResponse();
              return http.StreamedResponse(
                Stream.value(response.bodyBytes),
                response.statusCode,
                headers: response.headers,
                contentLength: response.bodyBytes.length,
              );
            }
            attempts.add('warm');
            final abort = (request as http.Abortable).abortTrigger!;
            unawaited(
              abort.then((_) {
                attempts.add('abort');
                final failure = http.RequestAbortedException(request.url);
                if (stallBody) {
                  body.addError(failure);
                  unawaited(body.close());
                } else {
                  headers.completeError(failure);
                }
              }),
            );
            if (stallBody) {
              body.add([0x4f]);
              return http.StreamedResponse(body.stream, 200, contentLength: 4);
            }
            started.complete();
            return headers.future;
          };

          final warming = AudioPrefetch.maybe(
            event,
            isWeb: true,
            now: () => now,
            downloadTimeout: const Duration(milliseconds: 400),
          );
          await started.future.timeout(const Duration(seconds: 5));
          expect(attempts, ['warm']);

          final playback = cache.getOrLoad(
            key,
            event.downloadAndDecryptAttachmentHealed,
          );
          final played = await playback.timeout(const Duration(seconds: 5));
          await warming;
          expect(attempts, ['warm', 'abort', 'play']);
          expect(played.source, WebAudioFetchSource.network);
          expect(cache.containsFresh(key), isTrue);
        },
      );
    }
  });

  group('Дедлайн и повтор тапа', () {
    const key = 'account|!room|event|mxc';
    MatrixFile file(int size) =>
        MatrixFile(bytes: Uint8List(size), name: 'voice.ogg');

    test(
      'прогрев пропускает файл, который первым начал загружать тап',
      () async {
        final cache = WebAudioCache();
        final response = Completer<MatrixFile>();
        final playback = cache.getOrLoad(key, () => response.future);
        var releasedQueue = false;
        final warming = cache
            .prefetch(
              key,
              (_) async => fail('повторный GET'),
              timeout: AudioPrefetch.timeout,
              maxBytes: AudioPrefetch.maxBytes,
            )
            .then((_) => releasedQueue = true);
        await Future<void>.delayed(Duration.zero);
        expect(releasedQueue, isTrue);
        final selected = file(4);
        response.complete(selected);
        await warming;
        expect((await playback).file, same(selected));
        expect(cache.containsFresh(key), isTrue);
      },
    );

    test(
      'ошибка прогрева запускает только одну сетевую попытку для двух тапов',
      () async {
        final cache = WebAudioCache();
        final response = Completer<MatrixFile>();
        final warming = cache.prefetch(
          key,
          (_) => response.future,
          timeout: AudioPrefetch.timeout,
          maxBytes: AudioPrefetch.maxBytes,
        );
        final skipped = expectLater(warming, throwsStateError);
        var loads = 0;
        Future<MatrixFile> play() async {
          loads++;
          return file(4);
        }

        final first = cache.getOrLoad(key, play);
        final second = cache.getOrLoad(key, play);
        response.completeError(StateError('Ошибка прогрева'));
        await skipped;
        expect((await first).source, WebAudioFetchSource.network);
        expect((await second).file.bytes.length, 4);
        expect(loads, 1);
      },
    );

    test('таймаут освобождает тап, запоздалый файл не заменяет свежий', () {
      fakeAsync((clock) {
        final cache = WebAudioCache();
        final response = Completer<MatrixFile>();
        Object? warmError;
        cache
            .prefetch(
              key,
              (_) => response.future,
              timeout: AudioPrefetch.timeout,
              maxBytes: AudioPrefetch.maxBytes,
            )
            .catchError((Object error) {
              warmError = error;
            });
        final fresh = file(4);
        MatrixFile? played;
        cache.getOrLoad(key, () async => fresh).then((result) {
          played = result.file;
        });

        clock.elapse(AudioPrefetch.timeout);
        expect(warmError, isA<TimeoutException>());
        expect(played, same(fresh));
        response.complete(file(5));
        clock.flushMicrotasks();
        expect(cache.totalBytes, 4);
      });
    });

    test(
      'после закрытия сессии поздний результат не попадёт в плеер',
      () async {
        final cache = WebAudioCache();
        final response = Completer<MatrixFile>();
        final warm = cache.prefetch(
          key,
          (_) => response.future,
          timeout: AudioPrefetch.timeout,
          maxBytes: AudioPrefetch.maxBytes,
        );
        final play = cache.getOrLoad(key, () async => file(4));
        final checks = [
          expectLater(warm, throwsStateError),
          expectLater(play, throwsStateError),
        ];
        cache.clearAll();
        response.complete(file(5));
        await Future.wait(checks);
        expect(cache.totalBytes, 0);
      },
    );

    test('прогрев не держит в кэше файл свыше 1 МиБ', () async {
      final cache = WebAudioCache();
      await cache.prefetch(
        key,
        (_) async => file(AudioPrefetch.maxBytes + 1),
        timeout: AudioPrefetch.timeout,
        maxBytes: AudioPrefetch.maxBytes,
      );
      expect(cache.containsFresh(key), isFalse);
    });
  });
}

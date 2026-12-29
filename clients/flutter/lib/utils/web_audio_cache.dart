import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:matrix/matrix.dart';

/// Источник получения байтов в [WebAudioCache].
enum WebAudioFetchSource { cacheHit, inflightJoin, network }

class _CacheEntry {
  _CacheEntry({required this.file, required this.storedAtMs});

  final MatrixFile file;
  final int storedAtMs;

  int get bytes => file.bytes.length;
}

class _InFlightLoad {
  _InFlightLoad(this.prefetchAbort);

  final Completer<void>? prefetchAbort;
  final completer = Completer<MatrixFile>();
  bool invalidated = false;

  bool get isPrefetch => prefetchAbort != null;

  void abortPrefetch() {
    final abort = prefetchAbort;
    if (abort != null && !abort.isCompleted) abort.complete();
  }
}

/// Ограниченный in-memory LRU-кэш аудиофайлов для Web (P-11, AUDIO-PLAY).
///
/// На Web `matrix` SDK не имеет дискового файлового кэша
/// (`database_file_storage_stub.dart`), поэтому каждый запуск и повторное
/// прослушивание голосового заново качают весь файл по сети (2+ с на 350–920 КБ).
///
/// Инварианты:
/// - Хранение строго в памяти с жёстким лимитом [maxBytes] (25 МиБ),
///   [maxEntries] (30), [maxEntryBytes] (8 МиБ) и [ttlMs] (30 мин).
/// - Ключ включает идентичность клиента, комнаты, события и версии вложения.
/// - Одновременные запросы одного файла объединяются ([WebAudioFetchSource.inflightJoin]).
/// - Кэшируются только успешные загрузки; ошибки не оседают в кэше.
/// - Очистка инвалидирует текущие загрузки. При выходе из аккаунта смена
///   поколения также отменяет предзагрузки, ещё не начавшиеся в очереди.
class WebAudioCache {
  WebAudioCache({
    this.maxBytes = 25 * 1024 * 1024,
    this.maxEntries = 30,
    this.maxEntryBytes = 8 * 1024 * 1024,
    this.ttlMs = 30 * 60 * 1000,
    int Function()? clock,
  }) : _clock = clock ?? (() => DateTime.now().millisecondsSinceEpoch);

  static final WebAudioCache instance = WebAudioCache();

  final int maxBytes;
  final int maxEntries;
  final int maxEntryBytes;
  final int ttlMs;
  final int Function() _clock;

  // LinkedHashMap: порядок итерации — от самых старых (LRU) к самым свежим.
  final Map<String, _CacheEntry> _entries = {};
  final Map<String, _InFlightLoad> _inFlight = {};
  final Map<String, Object> _clientGenerations = {};
  int _totalBytes = 0;

  @visibleForTesting
  int get totalBytes => _totalBytes;

  @visibleForTesting
  int get entryCount => _entries.length;

  static String keyForEvent(Event event) {
    final mxc = event.attachmentOrThumbnailMxcUrl()?.toString() ?? '';
    return '${event.room.client.clientName}|${event.room.id}|${event.eventId}|$mxc';
  }

  Object generationForClient(String clientName) =>
      _clientGenerations.putIfAbsent(clientName, Object.new);

  bool containsFresh(String key) {
    final entry = _entries[key];
    if (entry == null) return false;
    if (_clock() - entry.storedAtMs >= ttlMs) {
      _removeEntry(key);
      return false;
    }
    return true;
  }

  /// Получить файл из кэша, присоединиться к идущей загрузке или загрузить
  /// через [loader].
  Future<({MatrixFile file, WebAudioFetchSource source})> getOrLoad(
    String key,
    Future<MatrixFile> Function() loader,
  ) => _getOrLoad(key, loader);

  /// Предзагрузка использует ту же in-flight запись, что и обычный тап.
  /// [loader] связывает отмену с HTTP, включая ожидание заголовков и тела.
  Future<void> prefetch(
    String key,
    Future<MatrixFile> Function(Completer<void> abort) loader, {
    required Duration timeout,
    required int maxBytes,
  }) async {
    // Уже начатый тап сам положит файл в кэш. Очереди прогрева не нужно
    // ждать его сетевого дедлайна, который продлевается с каждым чанком.
    if (_inFlight.containsKey(key)) return;
    final abort = Completer<void>();
    await _getOrLoad(
      key,
      () => loader(abort),
      prefetch: (timeout: timeout, bytes: maxBytes, abort: abort),
    );
  }

  Future<({MatrixFile file, WebAudioFetchSource source})> _getOrLoad(
    String key,
    Future<MatrixFile> Function() loader, {
    ({Duration timeout, int bytes, Completer<void> abort})? prefetch,
    bool retryPrefetchFailure = true,
  }) async {
    final now = _clock();
    final cached = _entries[key];
    if (cached != null) {
      if (now - cached.storedAtMs < ttlMs) {
        // Продвигаем в конец LRU-списка.
        _entries.remove(key);
        _entries[key] = cached;
        return (file: cached.file, source: WebAudioFetchSource.cacheHit);
      }
      _removeEntry(key);
    }

    final existing = _inFlight[key];
    if (existing != null) {
      try {
        final file = await existing.completer.future;
        return (file: file, source: WebAudioFetchSource.inflightJoin);
      } catch (_) {
        if (prefetch != null ||
            !existing.isPrefetch ||
            existing.invalidated ||
            !retryPrefetchFailure) {
          rethrow;
        }
        // Ошибка фонового прогрева не заменяет попытку пользователя.
        return _getOrLoad(key, loader, retryPrefetchFailure: false);
      }
    }

    final load = _InFlightLoad(prefetch?.abort);
    final completer = load.completer;
    _inFlight[key] = load;
    // У фоновой загрузки может не быть ни одного присоединившегося запроса.
    unawaited(completer.future.then<void>((_) {}, onError: (Object _) {}));
    try {
      final download = loader();
      final file = await (prefetch == null
          ? download
          : download.timeout(
              prefetch.timeout,
              onTimeout: () {
                load.abortPrefetch();
                throw TimeoutException(
                  'Истёк дедлайн прогрева аудио',
                  prefetch.timeout,
                );
              },
            ));
      if (load.invalidated && load.isPrefetch) {
        throw StateError('Сессия прогрева аудио завершена');
      }
      if (!load.invalidated &&
          (prefetch == null || file.bytes.length <= prefetch.bytes)) {
        _put(key, file);
      }
      completer.complete(file);
      return (file: file, source: WebAudioFetchSource.network);
    } catch (e, s) {
      load.abortPrefetch();
      completer.completeError(e, s);
      rethrow;
    } finally {
      if (identical(_inFlight[key], load)) {
        _inFlight.remove(key);
      }
    }
  }

  void _put(String key, MatrixFile file) {
    final size = file.bytes.length;
    if (size <= 0 || size > maxEntryBytes || size > maxBytes) return;
    _removeEntry(key);
    while (_entries.isNotEmpty &&
        (_entries.length >= maxEntries || _totalBytes + size > maxBytes)) {
      _removeEntry(_entries.keys.first);
    }
    _entries[key] = _CacheEntry(file: file, storedAtMs: _clock());
    _totalBytes += size;
  }

  void _removeEntry(String key) {
    final removed = _entries.remove(key);
    if (removed != null) _totalBytes -= removed.bytes;
  }

  /// Очистить все записи конкретного аккаунта (logout / смена клиента).
  void clearForClient(String clientName) {
    _clientGenerations.remove(clientName);
    final prefix = '$clientName|';
    final keys = _entries.keys.where((k) => k.startsWith(prefix)).toList();
    for (final k in keys) {
      _removeEntry(k);
    }
    _invalidateLoads(prefix);
  }

  /// Инвалидировать конкретное сообщение (например, после удаления/редакции).
  void invalidateEvent(String clientName, String roomId, String eventId) {
    final prefix = '$clientName|$roomId|$eventId|';
    final keys = _entries.keys.where((k) => k.startsWith(prefix)).toList();
    for (final k in keys) {
      _removeEntry(k);
    }
    _invalidateLoads(prefix);
  }

  void clearAll() {
    _clientGenerations.clear();
    _entries.clear();
    _invalidateLoads('');
    _totalBytes = 0;
  }

  void _invalidateLoads(String prefix) {
    _inFlight.removeWhere((key, load) {
      if (!key.startsWith(prefix)) return false;
      load.invalidated = true;
      load.abortPrefetch();
      return true;
    });
  }
}

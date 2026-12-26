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
/// - Очистка при logout/смене клиента/удалении сообщения защищена монотонным
///   поколением `_generation`, чтобы запоздавшее завершение загрузки не вернуло
///   устаревшие данные в очищенный кэш.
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
  final Map<String, Future<MatrixFile>> _inFlight = {};
  int _totalBytes = 0;
  int _generation = 0;

  @visibleForTesting
  int get totalBytes => _totalBytes;

  @visibleForTesting
  int get entryCount => _entries.length;

  static String keyForEvent(Event event) {
    final mxc = event.attachmentOrThumbnailMxcUrl()?.toString() ?? '';
    return '${event.room.client.clientName}|${event.room.id}|${event.eventId}|$mxc';
  }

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
  ) async {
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
      final file = await existing;
      return (file: file, source: WebAudioFetchSource.inflightJoin);
    }

    final gen = _generation;
    final completer = Completer<MatrixFile>();
    _inFlight[key] = completer.future;
    try {
      final file = await loader();
      if (gen == _generation) {
        _put(key, file);
      }
      completer.complete(file);
      return (file: file, source: WebAudioFetchSource.network);
    } catch (e, s) {
      completer.completeError(e, s);
      // Предотвращаем unhandled error, если к completer никто не присоединялся.
      unawaited(completer.future.then<void>((_) {}, onError: (Object _) {}));
      rethrow;
    } finally {
      if (identical(_inFlight[key], completer.future)) {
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
    _generation++;
    final prefix = '$clientName|';
    final keys = _entries.keys.where((k) => k.startsWith(prefix)).toList();
    for (final k in keys) {
      _removeEntry(k);
    }
    _inFlight.removeWhere((k, _) => k.startsWith(prefix));
  }

  /// Инвалидировать конкретное сообщение (например, после удаления/редакции).
  void invalidateEvent(String clientName, String roomId, String eventId) {
    _generation++;
    final prefix = '$clientName|$roomId|$eventId|';
    final keys = _entries.keys.where((k) => k.startsWith(prefix)).toList();
    for (final k in keys) {
      _removeEntry(k);
    }
    _inFlight.removeWhere((k, _) => k.startsWith(prefix));
  }

  void clearAll() {
    _generation++;
    _entries.clear();
    _inFlight.clear();
    _totalBytes = 0;
  }
}

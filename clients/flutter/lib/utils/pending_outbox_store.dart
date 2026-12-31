import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:matrix/matrix.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'package:liza/utils/atomic_write.dart';

/// Статус чтения долговечной копии байтов из [PendingOutboxStore]
/// (LABA-3373 P0-3): чётко отделяет фактическое отсутствие файла от временной
/// ошибки ФС и отсутствия платформенного хранилища (Web / pure unit tests).
enum PendingOutboxReadStatus { found, notFound, transientError, unavailable }

enum PendingOutboxSaveStatus { saved, failed, skippedOverLimit, unavailable }

typedef PendingOutboxReadResult = ({
  Uint8List? bytes,
  PendingOutboxReadStatus status,
  bool transientError,
});

/// Долговечное локальное хранилище байтов отправляемых голосовых и медиа
/// (LABA-3373 P0-3 / P1-4).
///
/// Matrix SDK (`room.dart:1182–1190`) удаляет свой временный кэш
/// `cache://file/<txid>` даже когда `sendEvent` вернул `null` (таймаут,
/// `all_down`, уход в фон). Эта копия живёт в `ApplicationSupportDirectory`
/// (вне чистимого ОС `Caches`/`tmp`) и удаляется при подтверждении сервером
/// (`eventId != null`), явной отмене, вытеснении/логауте или истечении TTL.
class PendingOutboxStore {
  PendingOutboxStore._();

  static final PendingOutboxStore instance = PendingOutboxStore._();

  /// Потолок размера одного файла для дисковой копии (50 МБ): голосовые,
  /// фото и обычные документы покрыты целиком; для сверхкрупных видео копию
  /// на диск не дублируем.
  static const int maxPersistedBytes = 50 * 1024 * 1024;

  static const String _dirName = 'liza_pending_outbox';

  /// Сериализует асинхронные операции `save`/`delete` по одному `txid`
  /// до фактического завершения I/O, а [_latestGeneration] гарантирует, что
  /// отложенный `delete(A)` не уничтожит данные, сохранённые новым поколением B
  /// (LABA-3440 P0-3 / AC-47).
  final Map<String, Future<void>> _serialQueues = {};
  final Map<String, int> _latestGeneration = {};

  /// Тестовый хук: позволяет детерминированно задержать физическое удаление
  /// в тесте AC-47 до завершения сохранения попытки B.
  @visibleForTesting
  Future<void> Function(String txid, int? expectedGeneration)?
  beforeDeleteHookForTest;

  Future<T> _serialized<T>(String txid, Future<T> Function() action) {
    final key = _safeKey(txid);
    final prev = _serialQueues[key] ?? Future<void>.value();
    final completer = Completer<T>();
    final next = prev.then<void>((_) async {
      try {
        completer.complete(await action());
      } catch (e, s) {
        completer.completeError(e, s);
      }
    });
    _serialQueues[key] = next.whenComplete(() {
      if (identical(_serialQueues[key], next)) {
        _serialQueues.remove(key);
      }
    });
    return completer.future;
  }

  /// В `test/flutter_test_config.dart` отключается для виджет-тестов с FakeAsync
  /// (где асинхронный `path_provider`/`dart:io` не завершается без `runAsync`);
  /// при явном [directoryOverride] хранилище всегда активно.
  @visibleForTesting
  static bool enabledInTests = true;

  @visibleForTesting
  Future<Directory> Function()? directoryOverride;

  Future<({Directory? dir, bool unavailable})> _resolveRootDir({
    bool create = false,
  }) async {
    if (kIsWeb || (!enabledInTests && directoryOverride == null)) {
      return (dir: null, unavailable: true);
    }
    try {
      final base = directoryOverride != null
          ? await directoryOverride!()
          : Directory(
              p.join((await getApplicationSupportDirectory()).path, _dirName),
            );
      if (create && !await base.exists()) {
        await base.create(recursive: true);
      }
      return (dir: base, unavailable: false);
    } on MissingPluginException {
      return (dir: null, unavailable: true);
    } on MissingPlatformDirectoryException {
      return (dir: null, unavailable: true);
    } on UnimplementedError {
      return (dir: null, unavailable: true);
    } on FlutterError {
      return (dir: null, unavailable: true);
    } catch (e) {
      Logs().w('[pending-outbox] каталог недоступен: ${e.runtimeType}');
      return (dir: null, unavailable: false);
    }
  }

  Future<Directory?> _rootDir({bool create = false}) async =>
      (await _resolveRootDir(create: create)).dir;

  static String _safeKey(String txid) =>
      txid.replaceAll(RegExp(r'[^A-Za-z0-9_.-]'), '_');

  /// Сохранить байты файла (и опционально превью) атомарно ДО вызова SDK.
  Future<bool> save(
    String txid,
    Uint8List bytes, {
    Uint8List? thumbnailBytes,
    int? generation,
  }) async =>
      await saveWithStatus(
        txid,
        bytes,
        thumbnailBytes: thumbnailBytes,
        generation: generation,
      ) ==
      PendingOutboxSaveStatus.saved;

  /// То же, что [save], но с явным разделением реального сбоя диска
  /// (`failed`) от Web/тестового окружения без хранилища (`unavailable`) и
  /// превышения лимита (`skippedOverLimit`) — LABA-3373 P0-3.
  ///
  /// При переданном [generation] сохраняет поколение ДО постановки в очередь,
  /// чтобы любой уже запланированный `delete(txid, expectedGeneration: old)`
  /// не стёр новые данные (LABA-3440 P0-3 / AC-47).
  Future<PendingOutboxSaveStatus> saveWithStatus(
    String txid,
    Uint8List bytes, {
    Uint8List? thumbnailBytes,
    int? generation,
  }) {
    if (kIsWeb || (!enabledInTests && directoryOverride == null)) {
      return Future.value(PendingOutboxSaveStatus.unavailable);
    }
    if (bytes.isEmpty || bytes.length > maxPersistedBytes) {
      return Future.value(PendingOutboxSaveStatus.skippedOverLimit);
    }
    final key = _safeKey(txid);
    if (generation != null) {
      final current = _latestGeneration[key] ?? 0;
      if (generation < current) {
        return Future.value(PendingOutboxSaveStatus.skippedOverLimit);
      }
      _latestGeneration[key] = generation;
    }
    return _serialized(txid, () async {
      if (generation != null && generation < (_latestGeneration[key] ?? 0)) {
        return PendingOutboxSaveStatus.skippedOverLimit;
      }
      final resolved = await _resolveRootDir(create: true);
      if (resolved.unavailable) return PendingOutboxSaveStatus.unavailable;
      final dir = resolved.dir;
      if (dir == null) return PendingOutboxSaveStatus.failed;
      try {
        await writeFileAtomically(File(p.join(dir.path, '$key.bin')), bytes);
        if (thumbnailBytes != null &&
            thumbnailBytes.isNotEmpty &&
            thumbnailBytes.length <= 5 * 1024 * 1024) {
          await writeFileAtomically(
            File(p.join(dir.path, '$key.thumb.bin')),
            thumbnailBytes,
          );
        }
        return PendingOutboxSaveStatus.saved;
      } catch (e) {
        Logs().w(
          '[pending-outbox] сбой записи (size=${bytes.length}): ${e.runtimeType}',
        );
        return PendingOutboxSaveStatus.failed;
      }
    });
  }

  Future<PendingOutboxReadResult> read(String txid) =>
      _readSuffix(txid, '.bin');

  Future<PendingOutboxReadResult> readThumbnail(String txid) =>
      _readSuffix(txid, '.thumb.bin');

  Future<PendingOutboxReadResult> _readSuffix(
    String txid,
    String suffix,
  ) async {
    if (kIsWeb) {
      return (
        bytes: null,
        status: PendingOutboxReadStatus.unavailable,
        transientError: false,
      );
    }
    final resolved = await _resolveRootDir();
    if (resolved.unavailable) {
      return (
        bytes: null,
        status: PendingOutboxReadStatus.unavailable,
        transientError: false,
      );
    }
    final dir = resolved.dir;
    if (dir == null) {
      return (
        bytes: null,
        status: PendingOutboxReadStatus.transientError,
        transientError: true,
      );
    }
    final file = File(p.join(dir.path, '${_safeKey(txid)}$suffix'));
    try {
      if (!await file.exists()) {
        return (
          bytes: null,
          status: PendingOutboxReadStatus.notFound,
          transientError: false,
        );
      }
      final data = await file.readAsBytes();
      if (data.isEmpty) {
        return (
          bytes: null,
          status: PendingOutboxReadStatus.notFound,
          transientError: false,
        );
      }
      return (
        bytes: data,
        status: PendingOutboxReadStatus.found,
        transientError: false,
      );
    } on PathNotFoundException {
      return (
        bytes: null,
        status: PendingOutboxReadStatus.notFound,
        transientError: false,
      );
    } catch (e) {
      Logs().w('[pending-outbox] сбой чтения: ${e.runtimeType}');
      return (
        bytes: null,
        status: PendingOutboxReadStatus.transientError,
        transientError: true,
      );
    }
  }

  Future<void> delete(String txid, {int? expectedGeneration}) async {
    if (kIsWeb || (!enabledInTests && directoryOverride == null)) return;
    final key = _safeKey(txid);
    final hook = beforeDeleteHookForTest;
    if (hook != null) {
      await hook(txid, expectedGeneration);
    }
    await _serialized(txid, () async {
      if (expectedGeneration != null &&
          expectedGeneration < (_latestGeneration[key] ?? 0)) {
        return;
      }
      final dir = await _rootDir();
      if (dir == null) return;
      for (final suffix in const ['.bin', '.thumb.bin']) {
        try {
          final f = File(p.join(dir.path, '$key$suffix'));
          if (await f.exists()) await f.delete();
        } catch (_) {}
      }
    });
  }

  Future<void> deleteAll(Iterable<String> txids) async {
    for (final txid in txids) {
      await delete(txid);
    }
  }

  /// Удаляет устаревшие или осиротевшие (не числящиеся в [keepTxids]) файлы
  /// из outbox (LABA-3373 P1-4).
  Future<void> pruneOlderThan(
    Duration maxAge, {
    DateTime? now,
    Set<String>? keepTxids,
    bool Function(String safeKey)? isActiveKey,
  }) async {
    if (kIsWeb) return;
    final dir = await _rootDir();
    if (dir == null || !await dir.exists()) return;
    final cutoff = (now ?? DateTime.now()).subtract(maxAge);
    final keepKeys = keepTxids?.map(_safeKey).toSet();
    try {
      await for (final entity in dir.list(followLinks: false)) {
        if (entity is! File) continue;
        try {
          final name = p.basename(entity.path);
          final baseKey = name.endsWith('.thumb.bin')
              ? name.substring(0, name.length - '.thumb.bin'.length)
              : name.endsWith('.bin')
              ? name.substring(0, name.length - '.bin'.length)
              : null;
          if (baseKey != null && (isActiveKey?.call(baseKey) ?? false)) {
            continue;
          }
          final stat = await entity.stat();
          final expired = stat.modified.isBefore(cutoff);
          final orphaned =
              keepKeys != null && baseKey != null && !keepKeys.contains(baseKey);
          if (expired || orphaned) {
            await entity.delete();
          }
        } catch (_) {}
      }
    } catch (_) {}
  }

  /// Проверяет, совпадает ли безопасный ключ файла с каким-либо активным txid.
  static String safeKeyFor(String txid) => _safeKey(txid);

  @visibleForTesting
  void resetForTest() {
    directoryOverride = null;
    beforeDeleteHookForTest = null;
    _serialQueues.clear();
    _latestGeneration.clear();
  }
}

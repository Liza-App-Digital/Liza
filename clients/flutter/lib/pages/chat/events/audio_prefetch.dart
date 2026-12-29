import 'dart:async';

import 'package:flutter/foundation.dart' show kIsWeb, visibleForTesting;
import 'package:matrix/matrix.dart';

import 'package:liza/utils/file_description.dart';
import 'package:liza/utils/matrix_sdk_extensions/event_extension.dart';
import 'package:liza/utils/matrix_sdk_extensions/history_import_event.dart';
import 'package:liza/utils/web_audio_cache.dart';

/// Тихая предзагрузка свежего небольшого голосового, пока пузырь на экране.
///
/// Зачем: p95 «тап → звук» у не закэшированных голосовых 2,4 с против 0,2 с у
/// закэшированных (замер «Эталона» AUDIO-PLAY за 10.12.2026) — почти всё время
/// уходит на скачивание. SDK кладёт тело в локальное хранилище после полной
/// загрузки, и тап по скачанному идёт по `cached=true`.
///
/// Границы, чтобы не жечь трафик: только свежее ([maxAge]), небольшое
/// ([maxBytes]), по одному за раз, только отправленные вложения. На Web байты
/// хранит [WebAudioCache]. Ошибка прогрева оставляет тапу обычную попытку.
abstract final class AudioPrefetch {
  static const Duration maxAge = Duration(hours: 1);
  static const int maxBytes = 1024 * 1024;
  static const Duration timeout = Duration(seconds: 45);

  /// В виджет-тестах выключено (`test/flutter_test_config.dart`): 45-секундный
  /// таймаут скачивания остаётся живым таймером после теста.
  @visibleForTesting
  static bool enabled = true;

  static final Set<(String, Object)> _queued = {};
  static Future<void> _tail = Future.value();

  @visibleForTesting
  static void reset() {
    _queued.clear();
    _tail = Future.value();
  }

  /// Решение «качать ли заранее» — чистая функция для теста.
  @visibleForTesting
  static bool shouldPrefetch({
    required bool isVoice,
    required bool pendingWithoutBytes,
    required int? sizeBytes,
    required Duration age,
  }) =>
      isVoice &&
      !pendingWithoutBytes &&
      sizeBytes != null &&
      sizeBytes > 0 &&
      sizeBytes <= maxBytes &&
      age <= maxAge;

  static Future<void> maybe(
    Event event, {
    bool isWeb = kIsWeb,
    DateTime Function() now = DateTime.now,
    Duration downloadTimeout = timeout,
  }) async {
    if (!enabled) return;
    try {
      final client = event.room.client;
      final clientName = client.clientName;
      final userId = client.userID;
      final cache = WebAudioCache.instance;
      final key = WebAudioCache.keyForEvent(event);
      final generation = cache.generationForClient(clientName);
      bool currentSession() =>
          client.isLogged() &&
          client.userID == userId &&
          identical(generation, cache.generationForClient(clientName));
      final size = event.content
          .tryGetMap<String, dynamic>('info')
          ?.tryGet<int>('size');
      bool eligible() => shouldPrefetch(
        isVoice: event.isVoiceAudioEvent,
        pendingWithoutBytes:
            event.redacted ||
            !event.status.isSent ||
            event.isPendingMediaWithoutBytes,
        sizeBytes: size,
        age: now().difference(event.originServerTs),
      );
      final queuedKey = (key, generation);
      if (!currentSession() || !eligible() || !_queued.add(queuedKey)) return;
      final queued = _tail.then((_) async {
        try {
          if (!currentSession() || !eligible()) return;
          final deadline = now().add(downloadTimeout);
          Future<MatrixFile> load([Completer<void>? abort]) =>
              event.downloadAndDecryptAttachmentHealed(
                downloadAbort: abort,
                onDownloadProgress: (received) {
                  if (received > maxBytes ||
                      !now().isBefore(deadline) ||
                      !currentSession()) {
                    throw StateError('Превышены границы предзагрузки');
                  }
                },
              );
          if (isWeb) {
            await cache.prefetch(
              key,
              load,
              timeout: downloadTimeout,
              maxBytes: maxBytes,
            );
          } else if (!await event.isAttachmentInLocalStore().timeout(
                downloadTimeout,
              ) &&
              currentSession()) {
            final remaining = deadline.difference(now());
            if (remaining > Duration.zero) await load().timeout(remaining);
          }
        } catch (e) {
          Logs().v('[AudioPrefetch] skipped', e);
        } finally {
          _queued.remove(queuedKey);
        }
      });
      _tail = queued;
      await queued;
    } catch (e) {
      Logs().v('[AudioPrefetch] skipped', e);
    }
  }
}

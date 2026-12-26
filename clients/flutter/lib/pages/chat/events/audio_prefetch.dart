import 'dart:async';

import 'package:flutter/foundation.dart' show kIsWeb, visibleForTesting;
import 'package:matrix/matrix.dart';

import 'package:liza/utils/file_description.dart';
import 'package:liza/utils/matrix_sdk_extensions/event_extension.dart';
import 'package:liza/utils/matrix_sdk_extensions/history_import_event.dart';

/// Тихая предзагрузка свежего небольшого голосового, пока пузырь на экране.
///
/// Зачем: p95 «тап → звук» у не закэшированных голосовых 2,4 с против 0,2 с у
/// закэшированных (замер «Эталона» AUDIO-PLAY за 10.12.2026) — почти всё время
/// уходит на скачивание. SDK кладёт тело в локальное хранилище после полной
/// загрузки, и тап по скачанному идёт по `cached=true`.
///
/// Границы, чтобы не жечь трафик: только свежее ([maxAge]), небольшое
/// ([maxBytes]), по одному за раз, не Web (там нет локального хранилища), не
/// чужая незалитая копия. Любая ошибка глотается — это оптимизация, а не путь
/// пользователя; сбой всплывёт как обычный тап с `[audio-fail]`.
abstract final class AudioPrefetch {
  static const Duration maxAge = Duration(hours: 1);
  static const int maxBytes = 1024 * 1024;
  static const Duration timeout = Duration(seconds: 45);

  /// В виджет-тестах выключено (`test/flutter_test_config.dart`): 45-секундный
  /// таймаут скачивания остаётся живым таймером после теста.
  @visibleForTesting
  static bool enabled = true;

  static final Set<String> _seen = <String>{};
  static Future<void> _tail = Future.value();

  @visibleForTesting
  static void reset() {
    _seen.clear();
    _tail = Future.value();
  }

  /// Решение «качать ли заранее» — чистая функция для теста.
  @visibleForTesting
  static bool shouldPrefetch({
    required bool isWeb,
    required bool isVoice,
    required bool pendingWithoutBytes,
    required int? sizeBytes,
    required Duration age,
  }) =>
      !isWeb &&
      isVoice &&
      !pendingWithoutBytes &&
      sizeBytes != null &&
      sizeBytes > 0 &&
      sizeBytes <= maxBytes &&
      age <= maxAge;

  static void maybe(Event event) {
    if (!enabled) return;
    try {
      final size = event.content
          .tryGetMap<String, dynamic>('info')
          ?.tryGet<int>('size');
      final ok = shouldPrefetch(
        isWeb: kIsWeb,
        isVoice: event.isVoiceAudioEvent,
        pendingWithoutBytes: event.isPendingMediaWithoutBytes,
        sizeBytes: size,
        age: DateTime.now().difference(event.originServerTs),
      );
      if (!ok || event.status.isSending || !_seen.add(event.eventId)) return;
      _tail = _tail.then((_) => _fetch(event));
    } catch (_) {}
  }

  static Future<void> _fetch(Event event) async {
    try {
      if (await event.isAttachmentInLocalStore()) return;
      await event.downloadAndDecryptAttachmentHealed().timeout(timeout);
    } catch (e) {
      Logs().v('[AudioPrefetch] skipped', e);
    }
  }
}

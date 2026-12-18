import 'package:liza/utils/journey.dart';
import 'package:liza/utils/net_error_class.dart';

/// Итог действия над уже скачанным файлом (сохранить / открыть / поделиться).
class FileActionResult {
  const FileActionResult.ok() : outcome = 'ok', phase = null, error = null;
  const FileActionResult.canceled()
    : outcome = 'canceled',
      phase = null,
      error = null;
  const FileActionResult.failed(String this.phase, Object this.error)
    : outcome = 'failed';

  final String outcome;

  /// `write` — не записалось, `handoff` — не открылось / не отдалось.
  final String? phase;
  final Object? error;
}

/// Одна попытка «получить файл» по действию человека (LABA-3011): `download` →
/// `write` → `dialog` → ровно один исход. Только для действий пользователя:
/// префетч, автоплей и транскрипция её не заводят. Без имени файла и mxc.
class MediaDownloadAttempt {
  MediaDownloadAttempt({
    required String action,
    required String msgType,
    required bool e2ee,
    int? size,
  }) : _attempt = Journey.start(
         'media_download',
         stage: 'download',
         base: {
           'action': action,
           'media_kind': mediaKindOf(msgType),
           'e2ee': e2ee,
           if (size != null && size > 0) 'size_bytes': size,
         },
       );

  final JourneyAttempt _attempt;
  int? _downloadMs;

  static String mediaKindOf(String msgType) => switch (msgType) {
    'm.image' || 'm.sticker' => 'image',
    'm.video' => 'video',
    'm.audio' => 'audio',
    'm.file' => 'file',
    _ => 'other',
  };

  void downloaded() => _downloadMs = _attempt.elapsedMs;

  void stage(String value) => _attempt.stage(value);

  void complete(FileActionResult result) {
    final error = result.error;
    if (error != null) {
      failed(result.phase!, error);
      return;
    }
    _finish(result.outcome, const {});
  }

  void canceled() => _finish('canceled', const {});

  void failed(String phase, Object error, {int? httpStatus}) =>
      _finish('failed', {
        'fail_phase': phase,
        'err_class': netErrorClass(error, httpStatus: httpStatus),
        'http_status': ?httpStatus,
      });

  void _finish(String outcome, Map<String, Object> fields) =>
      _attempt.finish(outcome, {'download_ms': ?_downloadMs, ...fields});
}

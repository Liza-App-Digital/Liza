import 'package:liza/l10n/l10n.dart';
import 'package:liza/utils/transcription_service.dart';

/// Текст отказа расшифровки для человека — один для пузыря голосового и для
/// диктовки на экране «Новый запрос».
String transcriptionErrorText(L10n l10n, Object error) {
  if (error is! TranscriptionException) return l10n.transcriptionFailed;
  return switch (error.kind) {
    TranscriptionErrorKind.network => l10n.transcriptionNetworkFailed,
    TranscriptionErrorKind.timeout => l10n.transcriptionTimeout,
    TranscriptionErrorKind.auth => l10n.transcriptionAuthFailed,
    TranscriptionErrorKind.serviceBusy => l10n.transcriptionServiceBusy,
    TranscriptionErrorKind.decrypt => l10n.transcriptionDecryptFailed,
    TranscriptionErrorKind.emptyAudio => l10n.transcriptionEmptyAudio,
    TranscriptionErrorKind.tooLong => l10n.transcriptionTooLong,
    TranscriptionErrorKind.server ||
    TranscriptionErrorKind.parse => l10n.transcriptionServerError,
  };
}

// ledger:RL-transcribe-download-retry
// Стадия «скачать вложение» повторяется один раз только на транспортном обрыве.
import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:liza/utils/matrix_sdk_extensions/event_extension.dart';
import 'package:liza/utils/transcription_service.dart';

void main() {
  test('AC:RL-transcribe-download-retry/1 — сеть и таймаут повторяются, HTTP/decrypt/прочее — нет', () {
    expect(
      TranscriptionService.isRetryableDownloadFailure(const SocketException('x')),
      isTrue,
    );
    expect(
      TranscriptionService.isRetryableDownloadFailure(http.ClientException('x')),
      isTrue,
    );
    expect(
      TranscriptionService.isRetryableDownloadFailure(TimeoutException('x')),
      isTrue,
    );
    expect(
      TranscriptionService.isRetryableDownloadFailure(kDecryptFailure),
      isFalse,
    );
    expect(
      TranscriptionService.isRetryableDownloadFailure(StateError('x')),
      isFalse,
    );
  });
}

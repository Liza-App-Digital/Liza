import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' show ClientException;
import 'package:liza/pages/chat/events/audio_play_journey.dart';

// ledger:RL-audio-play-failure-context
// AC:RL-audio-play-failure-context/1 AC:RL-audio-play-failure-context/2
void main() {
  group('audioPlayErrorClass', () {
    test('таймаут подключения → timeout', () {
      expect(audioPlayErrorClass(TimeoutException('x')), 'timeout');
      expect(
        audioPlayErrorClass(ClientException('Connection timed out')),
        'timeout',
      );
    });
    test('обрыв сокета → closed, DNS → dns, TLS → tls', () {
      expect(
        audioPlayErrorClass(
          ClientException('Connection closed before full header was received'),
        ),
        'closed',
      );
      expect(
        audioPlayErrorClass(SocketException('Failed host lookup: x')),
        'dns',
      );
      expect(audioPlayErrorClass(HandshakeException('bad')), 'tls');
      expect(audioPlayErrorClass(StateError('x')), 'other');
    });
  });

  group('AudioPrepareStats', () {
    test('считает попытки, первый байт и принятое по последней попытке', () {
      final s = AudioPrepareStats()..fileBytes = 600000;
      s.startAttempt();
      s.startAttempt();
      expect(s.attempts, 2);
      expect(s.firstByteMs, isNull);
      expect(s.bytesRecv, 0);
      s.onReceived(4096);
      expect(s.firstByteMs, isNotNull);
      expect(s.bytesRecv, 4096);
    });
  });
}

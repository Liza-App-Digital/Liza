import 'package:flutter_test/flutter_test.dart';
import 'package:liza/pages/chat/events/audio_prefetch.dart';

// ledger:RL-audio-play-failure-context
// AC:RL-audio-play-failure-context/4
void main() {
  bool run({
    bool isWeb = false,
    bool isVoice = true,
    bool pending = false,
    int? size = 600000,
    Duration age = const Duration(minutes: 5),
  }) => AudioPrefetch.shouldPrefetch(
    isWeb: isWeb,
    isVoice: isVoice,
    pendingWithoutBytes: pending,
    sizeBytes: size,
    age: age,
  );

  test('свежее небольшое голосовое — качаем заранее', () {
    expect(run(), isTrue);
  });

  test('не качаем: Web, не голосовое, незалитая копия, нет/большой размер, старое', () {
    expect(run(isWeb: true), isFalse);
    expect(run(isVoice: false), isFalse);
    expect(run(pending: true), isFalse);
    expect(run(size: null), isFalse);
    expect(run(size: AudioPrefetch.maxBytes + 1), isFalse);
    expect(run(age: const Duration(hours: 2)), isFalse);
  });
}

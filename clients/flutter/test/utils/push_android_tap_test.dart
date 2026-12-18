// Тап по системному FCM-баннеру на Android: баннер рисует система (LABA-1891),
// Dart его не показывал и тап не видел — Лиза открывалась на списке чатов.
//
// ledger:RL-android-push-tap-opens-chat

import 'package:flutter_test/flutter_test.dart';

import 'package:liza/utils/background_push.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('extras системного баннера открывают чат на событии', () async {
    // AC:RL-android-push-tap-opens-chat/1
    final opened = <(String, String?, String?)>[];
    final push = BackgroundPush.forTest(const []);
    Future<void> open({
      required String roomId,
      String? eventId,
      String? clientName,
    }) async => opened.add((roomId, eventId, clientName));

    await push.openAndroidPushTap({
      'room_id': '!r:s',
      'event_id': r'$e',
      'client_name': 'Liza',
    }, open: open);
    await push.openAndroidPushTap({'room_id': ''}, open: open);
    await push.openAndroidPushTap(null, open: open);

    expect(opened, [('!r:s', r'$e', 'Liza')]);
  });
}

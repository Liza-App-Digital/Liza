import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';

import 'package:liza/utils/background_push.dart';

Pusher _p(String key) => Pusher(
  pushkey: key,
  appId: 'app',
  appDisplayName: 'Liza',
  deviceDisplayName: 'dev',
  lang: 'en',
  kind: 'http',
  data: PusherData(
    url: Uri.parse('https://push.example/_matrix/push/v1/notify'),
  ),
);

void main() {
  test('pushersWithPushkey отбирает только pusher этого устройства', () {
    final res = BackgroundPush.pushersWithPushkey([
      _p('a'),
      _p('b'),
      _p('a'),
    ], 'a');
    expect(res.map((p) => p.pushkey), ['a', 'a']);
  });

  test('pushersWithPushkey: null и пустой список безопасны', () {
    expect(BackgroundPush.pushersWithPushkey(null, 'a'), isEmpty);
    expect(BackgroundPush.pushersWithPushkey([], 'a'), isEmpty);
  });
}

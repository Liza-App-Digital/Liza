import 'dart:async';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';

import 'package:liza/utils/wait_for_room_in_sync.dart';

class _Client extends Fake implements Client {
  final pendingSync = Completer<void>();
  Room? room;
  int calls = 0;

  @override
  Room? getRoomById(String id) => room;

  @override
  Future<void> oneShotSync({Duration? timeout}) {
    calls++;
    return pendingSync.future;
  }
}

class _Room extends Fake implements Room {
  @override
  Membership get membership => Membership.join;
}

void main() {
  test('Нулевой срок проверяет локальную комнату без запроса', () async {
    final client = _Client();
    Future<bool> check() =>
        waitForRoomInSync(client, '!room:example.test', timeout: Duration.zero);
    expect(await check(), isFalse);
    client.room = _Room();
    expect(await check(), isTrue);
    expect(client.calls, 0);
  });

  test('Ошибка запроса sync доступна вызывающему экрану', () async {
    final client = _Client();
    final result = waitForRoomInSync(client, '!room:example.test');
    final failure = StateError('sync failed');
    client.pendingSync.completeError(failure);
    await expectLater(result, throwsA(same(failure)));
    expect(client.calls, 1);
  });

  for (final arrives in [false, true]) {
    test('Зависший sync: на границе срока комната доступна = $arrives', () {
      fakeAsync((time) {
        final client = _Client();
        bool? result;
        waitForRoomInSync(client, '!room:example.test').then((v) => result = v);
        time.elapse(const Duration(milliseconds: 4999));
        expect(result, isNull);
        if (arrives) client.room = _Room();
        time.elapse(const Duration(milliseconds: 1));
        expect(result, arrives);
        client.pendingSync.complete();
        time.elapse(const Duration(seconds: 10));
        expect(client.calls, 1);
      });
    });
  }
}

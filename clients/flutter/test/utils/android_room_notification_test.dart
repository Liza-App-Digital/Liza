import 'dart:async';

// ledger:RL-push-read-banner-sweep
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:liza/utils/android_room_notification.dart';
import 'package:liza/utils/push_client_resolver.dart';

ActiveNotification _ours(int id, String client, String room, String event) =>
    ActiveNotification(id: id, tag: room, payload: '$client|$room|$event');

ActiveNotification _system(String room) => ActiveNotification(id: 0, tag: room);

void main() {
  test('Очередь изолирована по комнате и освобождается при ошибке', () async {
    final release = Completer<void>();
    final log = <int>[];
    final first = publishAndroidConversation('a', 'r', () async {
      log.add(1);
      await release.future;
      throw StateError('ошибка публикации');
    });
    final failed = expectLater(first, throwsStateError);
    final second = publishAndroidConversation('a', 'r', () async {
      log.add(2);
    });
    await publishAndroidConversation('a', 's', () async {
      log.add(3);
    });
    expect(log, [1, 3]);
    release.complete();
    await failed;
    await second;
    expect(log, [1, 3, 2]);
  });
  test(
    'Поздний повтор уже показанной строки не подменяет последнее сообщение',
    () {
      Message line(int ms, String text, String sender) => Message(
        text,
        DateTime.fromMillisecondsSinceEpoch(ms),
        Person(name: sender, key: sender),
      );
      final history = [line(1, 'раз', 'a'), line(2, 'два', 'b')];
      expect(hasNewerAndroidMessage(history, line(1, 'раз', 'a')), isTrue);
      expect(hasNewerAndroidMessage(history, line(1, 'раз', 'b')), isTrue);
      expect(hasNewerAndroidMessage(history, line(1, 'другое', 'a')), isTrue);
      expect(hasNewerAndroidMessage([history.last], history.first), isTrue);
      expect(
        hasNewerAndroidMessage(history, history.first, ownUserId: 'b'),
        isFalse,
      );
      expect(hasNewerAndroidMessage(history, line(3, 'раз', 'a')), isFalse);
    },
  );
  test(
    'Перенос без payload только из группы своего аккаунта, даже после выхода соседа',
    () {
      final own = androidPushGroup('c1', '@a:x', 'rooms');
      expect(own, isNot(contains('@a:x')));
      final active = [
        ActiveNotification(id: 0, tag: '!a', groupKey: own),
        ActiveNotification(
          id: pushEventNotificationId('c2', 'old'),
          tag: '!a',
          channelId: 'own',
        ),
        ActiveNotification(
          id: 1,
          tag: '!a',
          groupKey: androidPushGroup('c2', '@b:x', 'rooms'),
        ),
        ActiveNotification(id: 2, tag: '!b', groupKey: own),
        ActiveNotification(
          id: 3,
          tag: '!a',
          groupKey: own,
          payload: 'c2|!a|old',
        ),
        ActiveNotification(id: 4, tag: '!a', groupKey: own),
      ];
      AndroidNotificationKey? pick(String? user) => androidRoomConversation(
        active: active,
        ownClientName: 'c1',
        roomId: '!a',
        ownUserId: user,
      );
      expect(
        androidRoomNotificationsToCancel(
          active: active,
          ownClientName: 'c1',
          roomId: '!a',
          ownUserId: '@a:x',
          ownerlessIsOurs: false,
        ),
        [(id: 4, tag: '!a')],
      );
      expect(pick(null), isNull);
      expect(pick('@b:x'), isNull);
      expect(pick('@a:x'), (id: 4, tag: '!a'));
    },
  );
  group('Android: id уведомления = хэш события, тег = комната (Р5)', () {
    test('AC:RL-push-read-banner-sweep/11 id стабилен, зависит от события и '
        'аккаунта, не 0 и не по комнате', () {
      final a = pushEventNotificationId('c1', r'$e1');
      expect(
        pushEventNotificationId('c1', r'$e1'),
        a,
        reason: 'повтор = тот же id',
      );
      expect(pushEventNotificationId('c1', r'$e2'), isNot(a));
      expect(
        pushEventNotificationId('c2', r'$e1'),
        isNot(a),
        reason: 'два своих аккаунта в одной комнате — два уведомления',
      );
      expect(a, isNot(pushNotificationId('c1', '!room')));
      // Значение — sha256, а не String.hashCode: одинаково в любом процессе.
      expect(pushEventNotificationId('c1', r'$e1'), 614104003);
      for (var i = 0; i < 2000; i++) {
        final id = pushEventNotificationId('c', '\$$i');
        expect(id, greaterThan(0));
      }
    });

    test('AC:RL-push-read-banner-sweep/12 новое событие наследует переписку '
        'своего уведомления комнаты (новое или прежней сборки); баннер Play '
        'Services и чужой аккаунт — не переписка', () {
      final own = _ours(77, 'c1', '!a', r'$a1');
      expect(
        androidRoomConversation(
          active: [_system('!a'), _ours(5, 'c2', '!a', r'$x'), own],
          ownClientName: 'c1',
          roomId: '!a',
        ),
        (id: 77, tag: '!a'),
      );
      final legacy = ActiveNotification(
        id: pushNotificationId('c1', '!a'),
        payload: 'c1|!a|\$old',
      );
      expect(
        androidRoomConversation(
          active: [legacy],
          ownClientName: 'c1',
          roomId: '!a',
        ),
        (id: pushNotificationId('c1', '!a'), tag: null),
      );
      expect(
        androidRoomConversation(
          active: [_system('!a'), _ours(5, 'c2', '!a', r'$x'), own],
          ownClientName: 'c1',
          roomId: '!b',
        ),
        isNull,
      );
    });

    test('AC:RL-push-read-banner-sweep/13 снятие комнаты — по тегу и payload, '
        'вместе с баннером Play Services; баннер без владельца — только если '
        'комната не принадлежит другому аккаунту', () {
      final active = [
        _ours(11, 'c1', '!a', r'$a2'),
        _system('!a'),
        _ours(12, 'c1', '!b', r'$b1'),
        _ours(13, 'c2', '!a', r'$a2'),
        ActiveNotification(id: pushNotificationId('c1', '!a')),
      ];
      expect(
        androidRoomNotificationsToCancel(
          active: active,
          ownClientName: 'c1',
          roomId: '!a',
          ownerlessIsOurs: true,
        ),
        [
          (id: 11, tag: '!a'),
          (id: 0, tag: '!a'),
          (id: pushNotificationId('c1', '!a'), tag: null),
        ],
      );
      expect(
        androidRoomNotificationsToCancel(
          active: active,
          ownClientName: 'c1',
          roomId: '!a',
          ownerlessIsOurs: false,
        ),
        [(id: 11, tag: '!a')],
      );
    });

    test('AC:RL-push-read-banner-sweep/13 комната уведомления: payload, тег, '
        'id прежней сборки', () {
      expect(androidNotificationRoom(_ours(1, 'c', '!p', r'$e')), '!p');
      expect(androidNotificationRoom(_system('!t')), '!t');
      expect(
        androidNotificationRoom(
          ActiveNotification(id: '!r'.hashCode),
          ownClientName: 'c',
          roomIds: ['!q', '!r'],
        ),
        '!r',
      );
      expect(
        androidNotificationRoom(
          const ActiveNotification(id: 424242),
          ownClientName: 'c',
          roomIds: ['!q'],
        ),
        isNull,
      );
    });
  });
}

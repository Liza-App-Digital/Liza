// ledger:RL-matrix-sdk-upgrade
import 'dart:async';
import 'dart:io';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';

import 'package:liza/utils/invite_with_timeout.dart';

import 'test_client.dart';

class _Room extends Room {
  _Room(this._invite, Client client)
    : super(id: '!r:example.invalid', client: client);
  final Future<void> Function() _invite;

  @override
  Future<void> invite(String userID, {String? reason, bool? waitForSync}) =>
      _invite();
}

void main() {
  late Client client;
  setUp(() async => client = await prepareTestClient(loggedIn: true));

  group('таймаут приглашения [AC:RL-matrix-sdk-upgrade/25]', () {
    test('успех — возвращается без ожидания дедлайна', () async {
      await _Room(() async {}, client).inviteWithTimeout('@u:example.invalid');
    });

    test('исключение сервера пробрасывается как есть', () async {
      final room = _Room(() async => throw StateError('M_FORBIDDEN'), client);
      expect(
        room.inviteWithTimeout('@u:example.invalid'),
        throwsA(isA<StateError>()),
      );
    });

    test('зависание — InviteOutcomeUnknownException ровно по дедлайну', () {
      fakeAsync((async) {
        Object? error;
        _Room(
          () => Completer<void>().future,
          client,
        ).inviteWithTimeout('@u:example.invalid').catchError((Object e) {
          error = e;
        });
        async.elapse(inviteTimeout - const Duration(seconds: 1));
        expect(error, isNull, reason: 'до дедлайна ждём');
        async.elapse(const Duration(seconds: 2));
        expect(error, isA<InviteOutcomeUnknownException>());
      });
    });
  });

  test('ни одно место не зовёт Room.invite напрямую '
      '[AC:RL-matrix-sdk-upgrade/25]', () {
    const files = [
      'lib/pages/chat/chat.dart',
      'lib/pages/invitation_selection/invitation_selection.dart',
      'lib/pages/chat_access_settings/chat_access_settings_controller.dart',
      'lib/pages/chat_details/blocked_members.dart',
      'lib/widgets/member_actions_popup_menu_button.dart',
      'lib/widgets/interactive_bot_permissions.dart',
    ];
    final raw = RegExp(r'\.invite\(');
    for (final f in files) {
      expect(
        raw.hasMatch(File(f).readAsStringSync()),
        isFalse,
        reason: '$f: только inviteWithTimeout',
      );
    }
  });
}

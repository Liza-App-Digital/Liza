// ledger:RL-chat-invite-target
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/utils/client_manager.dart';
import 'package:liza/utils/federated_user_search_service.dart';
import 'package:liza/utils/invite_target.dart';
import 'package:liza/utils/invite_with_timeout.dart';

import 'invite_test_data.dart';
import 'search_sections_stubs.dart';

const room = '!project:a.example';
const space = '!laba:a.example';
const user = '@maxim:b.example';
const entry = {
  'user_id': user,
  'homeserver': 'b.example',
  'display_name': 'Максим',
  'account_type': 'company',
  'account_company_name': 'Партнёр',
  'external': true,
  'membership': null,
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'команда и одобрение заявки проверяют адресата, права и состояние [AC:RL-chat-invite-target/13]',
    () async {
      final client = await directoryTestClient();
      addTearDown(() => client.dispose(closeDatabase: true));
      final group = Room(id: room, client: client);
      client.rooms.add(group);
      ClientManager.registerLizaCommands(client);
      final api = fakeApi(client);
      final l10n = await lookupL10n(const Locale('ru'));
      var sent = 0;
      var canInvite = false;
      var found = false;
      String? membership;
      String? eventId;
      api.api['GET']![inviteTargetPath] = (dynamic query) {
        expect(query['room_id'], room);
        expect(query['user_id'], user);
        return inviteTargetResponse(
          roomId: room,
          spaceId: space,
          company: 'Лаба',
          canInvite: canInvite,
          canSearch: false,
          results: [
            if (found)
              {
                ...entry,
                'membership': membership,
                if (eventId != null) 'knock_event_id': eventId,
              },
          ],
        );
      };
      api.api['POST']!['/client/v3/rooms/${Uri.encodeComponent(room)}/invite'] =
          (_) {
            sent++;
            return <String, Object?>{};
          };
      Future<void> blocked() => expectLater(
        client.parseAndRunCommand(group, '/invite $user'),
        throwsA(isA<CommandException>()),
      );
      await blocked();
      canInvite = true;
      await blocked();
      found = true;
      for (membership in ['join', 'invite', 'knock']) {
        await blocked();
      }
      expect(
        await group.invitationBlockReason(user, l10n, approving: true),
        isNull,
      );
      String? pending;
      Future<String?> checkApproval() => group.invitationBlockReason(
        user,
        l10n,
        approving: true,
        onPendingRequest: (id) => pending = id,
      );
      expect(await checkApproval(), l10n.contactInviteCheckFailed);
      expect(pending, isNull);
      eventId = r'$pending';
      expect(await checkApproval(), isNull);
      expect(pending, eventId);
      membership = null;
      expect(
        await group.invitationBlockReason(user, l10n, approving: true),
        l10n.inviteScopeChanged,
      );
      expect(sent, 0);
      await client.parseAndRunCommand(group, '/invite $user');
      expect(sent, 1);
    },
  );

  test('адрес не переходит из точного поиска в обычный при опечатке', () {
    for (final query in [
      '@maxim:',
      '@:b.example',
      '@max im:hs',
      '@maxim:b.example/a',
    ]) {
      expect(isAddressQuery(query), isTrue);
      expect(isFullUserAddress(query), isFalse);
    }
    expect(isAddressQuery('@maxim'), isFalse);
    expect(isFullUserAddress(user), isTrue);
    expect(sameUserDirectory('@alice:b.example:8448', user), isFalse);
    expect(sameUserDirectory('@alice:b.example', user), isTrue);
    expect(sameUserDirectory(null, user), isFalse);
  });

  test(
    'неизвестная компания, не тот чат и неоднозначный ответ не дают профиля',
    () {
      final valid = inviteTargetResponse(
        roomId: room,
        company: 'Лаба',
        spaceId: space,
        results: [entry],
        personal: false,
      );
      InviteTarget parse(Map<String, dynamic> body) =>
          InviteTarget.fromJson(body, roomId: room, userId: user);
      expect(parse(valid).invitee!.userId, user);
      expect(parse(valid).invitee!.accountCompanyName, 'Партнёр');
      expect(parse(valid).companyName, 'Лаба');
      final legacy = {...entry}..remove('account_company_name');
      expect(
        parse({
          ...valid,
          'results': [legacy],
        }).invitee!.accountCompanyName,
        isNull,
      );
      expect(parse({...valid, 'results': []}).invitee, isNull);
      for (final body in [
        {...valid}..remove('space_id'),
        {...valid}..remove('company_name'),
        {...valid}..remove('requester_type'),
        {...valid}..remove('can_search_people'),
        {...valid, 'can_invite': false},
        {...valid, 'company_name': ''},
        {...valid, 'room_id': '!other:a.example'},
        {...valid, 'space_id': null, 'company_name': null},
        {
          ...valid,
          'results': [entry, entry],
        },
        for (final malformed in [
          {...entry, 'user_id': '@maxim:c.example'},
          {...entry, 'homeserver': 'c.example'},
          {...entry, 'account_type': 'unknown'},
          {...entry, 'account_type': 'personal'},
          {...entry, 'account_company_name': '  '},
          {...entry, 'account_company_name': false},
          {...entry, 'membership': 'ban'},
          {...entry}..remove('membership'),
        ])
          {
            ...valid,
            'results': [malformed],
          },
      ]) {
        expect(() => parse(body), throwsFormatException, reason: '$body');
      }
    },
  );

  test(
    'запрос контекста, полного адреса и выбранного места создания',
    () async {
      final client = await directoryTestClient();
      addTearDown(() => client.dispose(closeDatabase: true));
      final requests = <Map<String, String>>[];
      fakeApi(client).api['GET']![inviteTargetPath] = (dynamic query) {
        requests.add(Map<String, String>.from(query as Map));
        return inviteTargetResponse(
          roomId: query['room_id'] as String?,
          company: 'Лаба',
          spaceId: space,
          canSearch: false,
          results: [
            if (query['user_id'] != null) {...entry, 'membership': 'invite'},
          ],
        );
      };
      final service = FederatedUserSearchService(client);
      final target = await service.inviteTarget(room);
      expect(target.canSearchPeople, isFalse);
      expect(target.invitee, isNull);
      final result = await service.inviteTarget(room, userId: user);
      expect(result.invitee!.membership, Membership.invite);
      final destination = await service.creationTarget(
        channel: false,
        parentId: space,
      );
      expect(destination.companyName, 'Лаба');
      await service.creationTarget(channel: true);
      expect(requests, [
        {'room_id': room},
        {'room_id': room, 'user_id': user},
        {'creating': '1', 'kind': 'chat', 'parent_id': space},
        {'creating': '1', 'kind': 'channel'},
      ]);
      fakeApi(client).api['GET']![inviteTargetPath] = (_) =>
          inviteTargetResponse(canInvite: false);
      await expectLater(
        service.creationTarget(channel: false),
        throwsA(isA<CompanyScopeFetchException>()),
      );
    },
  );
}

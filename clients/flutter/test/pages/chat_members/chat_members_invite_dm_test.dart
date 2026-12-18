import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';
import 'package:provider/provider.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat_members/chat_members.dart';
import 'package:liza/pages/invitation_selection/invitation_selection.dart';
import 'package:liza/utils/client_manager.dart';
import 'package:liza/widgets/matrix.dart';
import '../../utils/test_client.dart';

class _Matrix extends MatrixState {
  _Matrix(this.client);
  @override
  final Client client;
}

void _setPowerLevels(Room room, String ownerId) {
  room.setState(
    Event(
      type: EventTypes.RoomPowerLevels,
      eventId: '\$${room.id}-pl',
      senderId: ownerId,
      originServerTs: DateTime.now(),
      room: room,
      content: {
        'invite': 50,
        'users': {ownerId: 100},
      },
      stateKey: '',
    ),
  );
}

void main() {
  late Client client;

  setUpAll(() async {
    await L10n.delegate.load(const Locale('ru'));
  });

  setUp(() async {
    client = await prepareTestClient(loggedIn: true);
    client.rooms.clear();
    FakeMatrixApi.client = client;
  });

  tearDown(() => client.dispose(closeDatabase: true));

  Future<void> pumpMembers(WidgetTester tester, Room room) async {
    final api = (client.httpClient as dynamic).inner as FakeMatrixApi;
    api.api['GET']!['/client/v3/rooms/${Uri.encodeComponent(room.id)}/members'] =
        (_) => {'chunk': const <Object?>[]};

    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('ru'),
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        home: Provider<MatrixState>.value(
          value: _Matrix(client),
          child: ChatMembersPage(roomId: room.id),
        ),
      ),
    );
    await tester.pump();
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );
    await tester.pump(const Duration(milliseconds: 50));
    await tester.pump(const Duration(milliseconds: 50));
  }

  testWidgets(
    'в личном чате (DM) кнопка приглашения скрыта даже при canInvite',
    (tester) async {
      final selfId = client.userID!;
      const peer = '@nadya:example.invalid';
      final dm = Room(id: '!dm:example.invalid', client: client);
      _setPowerLevels(dm, selfId);
      client.rooms.add(dm);
      client.accountData['m.direct'] = BasicEvent(
        type: 'm.direct',
        content: {
          peer: [dm.id],
        },
      );

      expect(dm.isDirectChat, isTrue);
      expect(dm.canInvite, isTrue);

      await pumpMembers(tester, dm);

      expect(find.byIcon(Icons.person_add_outlined), findsNothing);
    },
  );

  testWidgets('в групповом чате при canInvite кнопка приглашения показана', (
    tester,
  ) async {
    final selfId = client.userID!;
    final group = Room(id: '!group:example.invalid', client: client);
    _setPowerLevels(group, selfId);
    client.rooms.add(group);

    expect(group.isDirectChat, isFalse);
    expect(group.canInvite, isTrue);

    await pumpMembers(tester, group);

    expect(find.byIcon(Icons.person_add_outlined), findsOneWidget);
  });

  testWidgets('экран /invite в личном чате не показывает форму приглашения', (
    tester,
  ) async {
    final selfId = client.userID!;
    const peer = '@nadya:example.invalid';
    final dm = Room(id: '!dm-route:example.invalid', client: client);
    _setPowerLevels(dm, selfId);
    client.rooms.add(dm);
    client.accountData['m.direct'] = BasicEvent(
      type: 'm.direct',
      content: {
        peer: [dm.id],
      },
    );

    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('ru'),
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        home: Provider<MatrixState>.value(
          value: _Matrix(client),
          child: InvitationSelection(roomId: dm.id),
        ),
      ),
    );
    await tester.pump();
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );
    await tester.pump(const Duration(milliseconds: 50));

    expect(find.byType(TextField), findsNothing);
    expect(find.text('Нет прав доступа'), findsOneWidget);
  });

  test(
    'команда /invite заблокирована в личном чате и работает в группе',
    () async {
      ClientManager.registerLizaCommands(client);
      final selfId = client.userID!;
      const peer = '@nadya:example.invalid';
      const liza = '@liza:bots.liza.ru';

      final dm = Room(id: '!dm-cmd:example.invalid', client: client);
      _setPowerLevels(dm, selfId);
      final group = Room(id: '!group-cmd:example.invalid', client: client);
      _setPowerLevels(group, selfId);
      client.rooms.addAll([dm, group]);
      client.accountData['m.direct'] = BasicEvent(
        type: 'm.direct',
        content: {
          peer: [dm.id],
        },
      );

      final api = (client.httpClient as dynamic).inner as FakeMatrixApi;
      var dmInviteCalled = false;
      var groupInviteCalled = false;
      api.api['POST']!['/client/v3/rooms/${Uri.encodeComponent(dm.id)}/invite'] =
          (_) {
            dmInviteCalled = true;
            return <String, Object?>{};
          };
      api.api['POST']!['/client/v3/rooms/${Uri.encodeComponent(group.id)}/invite'] =
          (_) {
            groupInviteCalled = true;
            return <String, Object?>{};
          };

      await expectLater(
        client.parseAndRunCommand(dm, '/invite $liza'),
        throwsA(isA<CommandException>()),
      );
      expect(dmInviteCalled, isFalse);

      await client.parseAndRunCommand(group, '/invite $liza');
      expect(groupInviteCalled, isTrue);
    },
  );
}

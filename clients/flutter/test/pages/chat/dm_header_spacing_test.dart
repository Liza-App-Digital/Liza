// ledger:RL-dm-header-spacing
// Проверяет геометрию реального ChatAppBarTitle на настоящем Room.
// ignore_for_file: depend_on_referenced_packages

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';
import 'package:provider/provider.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat/chat.dart';
import 'package:liza/pages/chat/chat_app_bar_title.dart';
import 'package:liza/utils/user_role_service.dart';
import 'package:liza/widgets/avatar.dart';
import 'package:liza/widgets/matrix.dart' as liza_matrix;

import '../../utils/test_client.dart';

const _peer = '@petr:example.invalid';
const _buttonKey = Key('header-action');

class _MatrixHarness extends liza_matrix.MatrixState {
  _MatrixHarness(this.testClient, this.testRoles);

  final Client testClient;
  final UserRoleService testRoles;

  @override
  Client get client => testClient;

  @override
  UserRoleService get userRoleService => testRoles;
}

class _ControllerHarness extends ChatController {
  _ControllerHarness(this.testRoom);

  final Room testRoom;

  @override
  Room get room => testRoom;
}

void main() {
  late Client client;
  late UserRoleService roles;
  late _MatrixHarness matrix;

  setUp(() async {
    client = await prepareTestClient(loggedIn: true);
    client.backgroundSync = false;
    await client.abortSync();
    await client.handleSync(SyncUpdate(nextBatch: 'header-ready'));
    roles = UserRoleService(() => client);
    matrix = _MatrixHarness(client, roles);
  });

  tearDown(() async {
    roles.dispose();
    await client.dispose(closeDatabase: true);
  });

  Room room({required String name, required bool dm}) {
    final result = Room(
      id: dm ? '!header-dm:example.invalid' : '!header-group:example.invalid',
      client: client,
      membership: Membership.join,
    );
    client.rooms.add(result);
    if (dm) {
      result.setState(
        Event(
          eventId: r'$peer',
          senderId: _peer,
          originServerTs: DateTime.fromMillisecondsSinceEpoch(1000),
          type: EventTypes.RoomMember,
          stateKey: _peer,
          content: {'membership': 'join', 'displayname': name},
          room: result,
        ),
      );
      client.accountData['m.direct'] = BasicEvent(
        type: 'm.direct',
        content: {
          _peer: [result.id],
        },
      );
    } else {
      result.setState(
        Event(
          eventId: r'$name',
          senderId: client.userID!,
          originServerTs: DateTime.fromMillisecondsSinceEpoch(1000),
          type: EventTypes.RoomName,
          stateKey: '',
          content: {'name': name},
          room: result,
        ),
      );
    }
    return result;
  }

  Future<void> mount(
    WidgetTester tester,
    Room room, {
    double width = 1000,
  }) async {
    tester.view.physicalSize = Size(width, 700);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('ru'),
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        home: Provider<liza_matrix.MatrixState>.value(
          value: matrix,
          child: Scaffold(
            appBar: AppBar(
              titleSpacing: 0,
              leading: const BackButton(),
              title: ChatAppBarTitle(_ControllerHarness(room)),
              actions: [
                IconButton(
                  key: _buttonKey,
                  onPressed: () {},
                  icon: const Icon(Icons.search),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
  }

  double gap(WidgetTester tester, String name) =>
      tester.getTopLeft(find.text(name)).dx -
      tester.getTopRight(find.byType(Avatar)).dx;

  testWidgets('DM: от аватара до имени 6 dp', (tester) async {
    // AC:RL-dm-header-spacing/1
    const name = 'Пётр Гречихо';
    final dm = room(name: name, dm: true);
    expect(dm.directChatMatrixID, _peer);
    await mount(tester, dm);
    expect(gap(tester, name), closeTo(6, 0.01));
    expect(tester.takeException(), isNull);
  });

  for (final visibleRole in [false, true]) {
    testWidgets('DM: имя и посещение на одной вертикали, роль $visibleRole', (
      tester,
    ) async {
      // AC:RL-dm-header-spacing/2
      const name = 'Пётр Гречихо';
      if (visibleRole) {
        roles.applyToDeviceEvent(_peer, {
          'code': 'moderator',
          'label': 'Модератор',
        });
      }
      final dm = room(name: name, dm: true);
      await mount(tester, dm, width: 402);
      client.onPresenceChanged.add(
        CachedPresence(
          PresenceType.offline,
          const Duration(minutes: 5).inMilliseconds,
          null,
          false,
          _peer,
        ),
      );
      await tester.pump();
      final visit = find.textContaining('Посещение:');
      expect(visit, findsOneWidget);
      expect(
        tester.getTopLeft(visit).dx,
        closeTo(tester.getTopLeft(find.text(name)).dx, 0.01),
      );
      expect(
        find.text('Модератор'),
        visibleRole ? findsOneWidget : findsNothing,
      );
      if (visibleRole) {
        expect(
          tester.getTopLeft(find.text('Модератор')).dx,
          greaterThan(tester.getTopRight(visit).dx),
        );
      }
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('DM: длинное имя с многоточием не закрывает кнопку', (
    tester,
  ) async {
    // AC:RL-dm-header-spacing/3
    const name =
        'Очень длинное имя собеседника, которое не должно '
        'заходить на кнопку справа в узкой шапке личного чата';
    final dm = room(name: name, dm: true);
    await mount(tester, dm, width: 320);
    final title = find.text(name);
    final text = tester.widget<Text>(title);
    expect(text.maxLines, 1);
    expect(text.overflow, TextOverflow.ellipsis);
    expect(
      tester.renderObject<RenderParagraph>(title).didExceedMaxLines,
      isTrue,
    );
    expect(
      tester.getTopRight(title).dx,
      lessThanOrEqualTo(tester.getTopLeft(find.byKey(_buttonKey)).dx),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('Группа: от аватара до имени сохранены 12 dp', (tester) async {
    // AC:RL-dm-header-spacing/4
    const name = 'Группа испытаний';
    final group = room(name: name, dm: false);
    expect(group.directChatMatrixID, isNull);
    await mount(tester, group);
    expect(gap(tester, name), closeTo(12, 0.01));
    expect(tester.takeException(), isNull);
  });
}

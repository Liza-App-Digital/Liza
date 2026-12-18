import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:http/http.dart' as http;
import 'package:matrix/matrix.dart';
import 'package:provider/provider.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/widgets/chat_settings_popup_menu.dart';
import 'package:liza/widgets/matrix.dart';
import '../utils/test_client.dart';

class _ArchiveMenuApi extends FakeMatrixApi {
  _ArchiveMenuApi({this.canImport = false});

  final bool canImport;

  @override
  Future<http.Response> mockIntercept(http.Request request) async {
    final path = request.url.pathSegments;
    if (path.lastOrNull == 'menu' && path.contains('ru.liza.history_import')) {
      return http.Response(
        jsonEncode({'can_import': canImport, 'has_imported_history': true}),
        200,
      );
    }
    if (path.lastOrNull == 'operation' &&
        path.contains('ru.liza.history_import')) {
      return http.Response('{"operation":null}', 200);
    }
    return super.mockIntercept(request);
  }
}

class _MatrixWithClient extends MatrixState {
  _MatrixWithClient(this.client);

  @override
  final Client client;
}

Future<void> _pumpMenu(WidgetTester tester, Client client, Room room) async {
  tester.view.physicalSize = const Size(320, 480);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      locale: const Locale('ru'),
      localizationsDelegates: L10n.localizationsDelegates,
      supportedLocales: L10n.supportedLocales,
      home: Provider<MatrixState>.value(
        value: _MatrixWithClient(client),
        child: Scaffold(
          appBar: AppBar(actions: [ChatSettingsPopupMenu(room, false)]),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _openMenu(WidgetTester tester) async {
  await tester.runAsync(() async {
    await tester.tap(find.byIcon(Icons.more_vert));
    await Future<void>.delayed(Duration.zero);
    await tester.pump(const Duration(milliseconds: 300));
  });
  await tester.pumpAndSettle();
}

Future<void> _tapAction(WidgetTester tester, Finder action) async {
  await tester.runAsync(() async {
    await tester.tap(action);
    await Future<void>.delayed(Duration.zero);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
  });
}

void main() {
  testWidgets('В меню участника нет настройки архива даже у прежней копии', (
    tester,
  ) async {
    final client = (await tester.runAsync(
      () => prepareTestClient(loggedIn: true, httpClient: _ArchiveMenuApi()),
    ))!;
    addTearDown(client.dispose);
    final room = Room(
      id: '!archive-target:example.invalid',
      client: client,
      membership: Membership.join,
    );
    room.setState(
      Event(
        type: EventTypes.RoomJoinRules,
        eventId: r'$join-rules',
        stateKey: '',
        senderId: '@owner:example.invalid',
        originServerTs: DateTime(2026, 12, 3),
        room: room,
        content: {'join_rule': 'invite'},
      ),
    );
    room.setState(
      Event(
        type: EventTypes.RoomPowerLevels,
        eventId: r'$power-levels',
        stateKey: '',
        senderId: client.userID!,
        originServerTs: DateTime(2026, 12, 3),
        room: room,
        content: {
          'users': {client.userID!: 100},
        },
      ),
    );
    await _pumpMenu(tester, client, room);
    await _openMenu(tester);
    // AC:RL-private-history-import/21
    expect(find.text('Импорт'), findsNothing);
    expect(find.byTooltip('Как работает импорт'), findsNothing);
    // AC:RL-private-history-import/20
    expect(find.textContaining('архивные'), findsNothing);
    expect(find.byIcon(Icons.archive_outlined), findsNothing);
  });

  testWidgets('Справка рядом с импортом открывается отдельной кнопкой', (
    tester,
  ) async {
    final client = (await tester.runAsync(
      () => prepareTestClient(
        loggedIn: true,
        httpClient: _ArchiveMenuApi(canImport: true),
      ),
    ))!;
    addTearDown(client.dispose);
    final room = Room(
      id: '!import-target:example.invalid',
      client: client,
      membership: Membership.join,
    );
    await _pumpMenu(tester, client, room);
    await _openMenu(tester);

    final importAction = find.text('Импорт');
    final help = find.byTooltip('Как работает импорт');
    // AC:RL-private-history-import/1
    expect(importAction, findsOneWidget);
    // AC:RL-private-history-import/27
    expect(find.textContaining('архивные'), findsNothing);
    expect(help, findsOneWidget);
    expect(tester.getCenter(help).dy, tester.getCenter(importAction).dy);
    expect(
      tester.getRect(help).left,
      greaterThan(tester.getRect(importAction).right),
    );

    await _tapAction(tester, help);
    expect(find.text('Как работает импорт'), findsOneWidget);
    expect(find.textContaining('с шифрованием или без'), findsOneWidget);
    expect(find.text('Импорт истории'), findsNothing);
    await _tapAction(tester, find.text('Закрыть'));

    await _openMenu(tester);
    await _tapAction(tester, importAction);
    expect(find.text('Импорт истории'), findsOneWidget);
    expect(find.text('Как работает импорт'), findsNothing);
  });
}

// ledger:RL-participant-hidden-from-list
//
// Настоящая строка участника: бейдж «скрыт» только у скрытого. Сам тумблер
// «показать скрытых» живёт в экране участников — здесь проверяется строка.

// ignore_for_file: depend_on_referenced_packages

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat_details/participant_list_item.dart';
import 'package:liza/widgets/matrix.dart' as liza_matrix;

import '../../utils/test_client.dart';

class _State extends liza_matrix.MatrixState {
  _State(this._client, this._store);
  final Client _client;
  final SharedPreferences _store;
  @override
  Client get client => _client;
  @override
  SharedPreferences get store => _store;
}

void main() {
  late Client client;
  late Room room;
  late SharedPreferences store;

  setUp(() async {
    client = await prepareTestClient();
    room = Room(id: '!space:srv', client: client);
    SharedPreferences.setMockInitialValues({});
    store = await SharedPreferences.getInstance();
  });

  tearDown(() async {
    await client.dispose(closeDatabase: true);
  });

  testWidgets(
    'AC:RL-participant-hidden-from-list/5 — «скрыт» есть у скрытой строки и '
    'нет у обычной',
    (tester) async {
      User user(String name) => User(
        '@${name.toLowerCase()}:srv',
        membership: 'join',
        displayName: name,
        room: room,
      );
      final hidden = ParticipantListItem(user('Bob'), isHidden: true);
      final visible = ParticipantListItem(user('Carol'));
      await tester.pumpWidget(
        MaterialApp(
          locale: const Locale('ru'),
          localizationsDelegates: L10n.localizationsDelegates,
          supportedLocales: L10n.supportedLocales,
          home: Provider<liza_matrix.MatrixState>.value(
            value: _State(client, store),
            child: Scaffold(body: Column(children: [hidden, visible])),
          ),
        ),
      );
      await tester.pumpAndSettle();

      Finder badgeIn(Widget row) =>
          find.descendant(of: find.byWidget(row), matching: find.text('скрыт'));
      expect(badgeIn(hidden), findsOneWidget);
      expect(badgeIn(visible), findsNothing);
    },
  );
}

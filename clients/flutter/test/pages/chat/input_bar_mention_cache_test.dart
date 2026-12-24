// ignore_for_file: depend_on_referenced_packages

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/config/setting_keys.dart';
import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat/input_bar.dart';
import 'package:liza/widgets/matrix.dart' as liza_matrix;

import '../../utils/test_client.dart';

class _TestMatrixState extends liza_matrix.MatrixState {
  _TestMatrixState(this._client);

  final Client _client;

  @override
  Client get client => _client;

  @override
  bool isAiUser(String userId) => userId == liza_matrix.MatrixState.lizaMxid;
}

class _SlowParticipantsRoom extends Room {
  _SlowParticipantsRoom({
    required super.id,
    required super.client,
    super.summary,
  });

  final Completer<List<User>> loadCompleter = Completer<List<User>>();
  int requestCalls = 0;

  @override
  Future<List<User>> requestParticipants([
    List<Membership> memberships = const [Membership.join, Membership.invite],
    bool suppressWarning = false,
    bool? cache,
    bool force = false,
  ]) {
    requestCalls++;
    return loadCompleter.future;
  }
}

void _addMember(Room room, String mxid, String displayName) {
  room.setState(
    Event(
      type: EventTypes.RoomMember,
      stateKey: mxid,
      eventId: '\$member_$mxid',
      senderId: mxid,
      room: room,
      originServerTs: DateTime(2026),
      content: {'membership': 'join', 'displayname': displayName},
    ),
  );
}

void main() {
  late Client client;

  setUp(() async {
    InputBar.resetParticipantsLoadCache();
    SharedPreferences.setMockInitialValues({});
    await AppSettings.init(loadWebConfigFile: false);
    client = await prepareTestClient(loggedIn: true);
  });

  tearDown(() async {
    InputBar.resetParticipantsLoadCache();
    await client.dispose(closeDatabase: true);
  });

  Widget buildApp(
    Room room,
    TextEditingController controller,
    FocusNode focusNode,
  ) => MaterialApp(
    locale: const Locale('ru'),
    localizationsDelegates: L10n.localizationsDelegates,
    supportedLocales: L10n.supportedLocales,
    builder: (_, app) => Provider<liza_matrix.MatrixState>.value(
      value: _TestMatrixState(client),
      child: app!,
    ),
    home: Scaffold(
      body: Align(
        alignment: Alignment.bottomCenter,
        child: InputBar(
          room: room,
          controller: controller,
          focusNode: focusNode,
          minLines: 1,
          maxLines: 3,
          keyboardType: TextInputType.multiline,
          autofocus: false,
          decoration: const InputDecoration(),
          onChanged: (_) {},
          suggestionEmojis: const [],
        ),
      ),
    ),
  );

  testWidgets(
    'подсказки @ сразу показывают локальный кеш при медленном requestParticipants и дообновляются в фоне',
    (tester) async {
      final room = _SlowParticipantsRoom(
        id: '!fast-mentions:example.invalid',
        client: client,
        summary: RoomSummary.fromJson({'m.joined_member_count': 3}),
      );
      _addMember(room, client.userID!, 'Me');
      _addMember(room, '@alice:example.invalid', 'Алиса Смирнова');
      client.rooms.add(room);

      final controller = TextEditingController();
      final focusNode = FocusNode();
      addTearDown(controller.dispose);
      addTearDown(focusNode.dispose);

      await tester.pumpWidget(buildApp(room, controller, focusNode));
      await tester.pumpAndSettle();

      // Предпрогрев уже стартовал, но сеть ещё не ответила.
      expect(room.requestCalls, 1);
      expect(room.loadCompleter.isCompleted, isFalse);

      await tester.tap(find.byType(TextField));
      await tester.enterText(find.byType(TextField), '@');
      await tester.pumpAndSettle();

      // Локально известный участник появляется МГНОВЕННО, не дожидаясь сети.
      expect(find.text('Алиса Смирнова'), findsOneWidget);
      expect(find.text('Борис Петров'), findsNothing);

      // Завершаем фоновую загрузку с новым участником — открытый поповер
      // обновляется сам без изменения текста в поле ввода.
      _addMember(room, '@bob:example.invalid', 'Борис Петров');
      room.loadCompleter.complete(room.getParticipants());
      await tester.pumpAndSettle();

      expect(find.text('Алиса Смирнова'), findsOneWidget);
      expect(find.text('Борис Петров'), findsOneWidget);
      expect(controller.text, '@');
    },
  );

  testWidgets(
    'при пустом локальном кеше InputBar ждёт requestParticipants и показывает догруженных участников',
    (tester) async {
      final room = _SlowParticipantsRoom(
        id: '!cold-mentions:example.invalid',
        client: client,
      );
      _addMember(room, client.userID!, 'Me');
      client.rooms.add(room);

      final controller = TextEditingController();
      final focusNode = FocusNode();
      addTearDown(controller.dispose);
      addTearDown(focusNode.dispose);

      await tester.pumpWidget(buildApp(room, controller, focusNode));
      await tester.pumpAndSettle();

      await tester.tap(find.byType(TextField));
      await tester.enterText(find.byType(TextField), '@');
      await tester.pumpAndSettle();

      expect(room.requestCalls, 1);
      expect(find.text('Виктор Соколов'), findsNothing);

      _addMember(room, '@viktor:example.invalid', 'Виктор Соколов');
      room.loadCompleter.complete(room.getParticipants());
      await tester.pumpAndSettle();

      expect(find.text('Виктор Соколов'), findsOneWidget);
    },
  );
}

// ledger:RL-web-room-deeplink-sync — переход по web-ссылке на сообщение
// (`/#/rooms/!id%3Aserver?event=%24ev`) не показывает ложное «Вы больше не
// участвуете в этом чате» до завершения загрузки комнат и первого /sync.
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';
// ignore: implementation_imports
import 'package:matrix/src/utils/cached_stream_controller.dart';
import 'package:provider/provider.dart';

import 'package:liza/config/routes.dart';
import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat/chat.dart';
import 'package:liza/widgets/matrix.dart';

class _SyncableClient extends Fake implements Client {
  _SyncableClient({
    required this.loggedIn,
    Completer<void>? roomsLoadingCompleter,
  }) : _roomsLoading = roomsLoadingCompleter ?? (Completer<void>()..complete());

  final bool loggedIn;
  final Completer<void> _roomsLoading;
  final Map<String, Room> _rooms = {};
  @override
  final CachedStreamController<SyncUpdate> onSync = CachedStreamController();
  String? _prevBatch;

  @override
  bool isLogged() => loggedIn;

  @override
  String? get prevBatch => _prevBatch;

  @override
  Future<void>? get roomsLoading => _roomsLoading.future;

  @override
  List<Room> get rooms => _rooms.values.toList();

  @override
  Room? getRoomById(String id) => _rooms[id];

  void addRoom(Room room) {
    _rooms[room.id] = room;
  }

  void emitSync({String nextBatch = 'batch-1'}) {
    _prevBatch = nextBatch;
    onSync.add(SyncUpdate(nextBatch: nextBatch));
  }

  Future<void> close() async {
    await onSync.close();
  }
}

class _FakeMatrixWidget extends Fake implements Matrix {
  _FakeMatrixWidget(this.clients);
  @override
  final List<Client> clients;

  @override
  String toString({DiagnosticLevel minLevel = DiagnosticLevel.info}) =>
      'FakeMatrix';
}

class _FakeMatrixState extends Fake implements MatrixState {
  _FakeMatrixState(this.client, List<Client> allClients)
    : widget = _FakeMatrixWidget(allClients);

  @override
  final Client client;

  @override
  final Matrix widget;

  @override
  String toString({DiagnosticLevel minLevel = DiagnosticLevel.info}) =>
      'FakeMatrixState';
}

class _StubRoom extends Fake implements Room {
  _StubRoom(this.id, this.client);
  @override
  final String id;
  @override
  final Client client;
}

void main() {
  test(
    'AC:RL-web-room-deeplink-sync/1 — decodeRouteIdentifier декодирует '
    'percent-encoded roomId и eventId и идемпотентен',
    () {
      expect(
        decodeRouteIdentifier(
          '!CkxChhiNJiIylMxSSu%3Asynapse.liza.laba.prodamus.tech',
        ),
        '!CkxChhiNJiIylMxSSu:synapse.liza.laba.prodamus.tech',
      );
      expect(
        decodeRouteIdentifier(
          '%24V6WngbJtXTLyQnrH564R32-XSBodaWUFsd4pjRj8wh0',
        ),
        r'$V6WngbJtXTLyQnrH564R32-XSBodaWUFsd4pjRj8wh0',
      );
      expect(
        decodeRouteIdentifier(
          '!CkxChhiNJiIylMxSSu:synapse.liza.laba.prodamus.tech',
        ),
        '!CkxChhiNJiIylMxSSu:synapse.liza.laba.prodamus.tech',
      );
    },
  );

  test(
    'AC:RL-web-room-deeplink-sync/2 — findRoomAcrossClients находит комнату '
    'во втором залогиненном аккаунте',
    () async {
      final primary = _SyncableClient(loggedIn: true);
      final secondary = _SyncableClient(loggedIn: true);
      addTearDown(() async {
        await primary.close();
        await secondary.close();
      });
      const rid = '!CkxChhiNJiIylMxSSu:synapse.liza.laba.prodamus.tech';
      final room = _StubRoom(rid, secondary);
      secondary.addRoom(room);

      expect(findRoomAcrossClients(primary, [primary, secondary], rid), room);
    },
  );

  testWidgets(
    'AC:RL-web-room-deeplink-sync/3 — холодный старт до первого /sync '
    'держит спиннер вместо ложного «Вы больше не участвуете в этом чате» и '
    'открывает комнату по приходу sync',
    (tester) async {
      final loading = Completer<void>();
      final client = _SyncableClient(
        loggedIn: true,
        roomsLoadingCompleter: loading,
      );
      addTearDown(client.close);
      const rid = '!CkxChhiNJiIylMxSSu:synapse.liza.laba.prodamus.tech';
      const eid = r'$V6WngbJtXTLyQnrH564R32-XSBodaWUFsd4pjRj8wh0';

      Room? openedRoom;
      String? openedEventId;
      await tester.pumpWidget(
        MaterialApp(
          locale: const Locale('ru'),
          localizationsDelegates: L10n.localizationsDelegates,
          supportedLocales: L10n.supportedLocales,
          home: Provider<MatrixState>.value(
            value: _FakeMatrixState(client, [client]),
            child: ChannelPeekPage(
              roomId: rid,
              eventId: eid,
              roomBuilder: (room, eventId) {
                openedRoom = room;
                openedEventId = eventId;
                return Text('OPENED:${room.id}:$eventId');
              },
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 50));
      await tester.pump(const Duration(milliseconds: 50));
      await tester.pump(const Duration(milliseconds: 50));

      // Идёт загрузка стора — показан спиннер, НЕ ошибка членства.
      expect(find.byType(CircularProgressIndicator), findsOneWidget);
      expect(find.text('Вы больше не участвуете в этом чате'), findsNothing);

      // roomsLoading завершился с пустым кэшем (свежий Web-логин), ждём первый
      // /sync — всё ещё спиннер, НЕ ошибка членства.
      loading.complete();
      await tester.pump();
      expect(find.byType(CircularProgressIndicator), findsOneWidget);
      expect(find.text('Вы больше не участвуете в этом чате'), findsNothing);

      // Первый /sync принёс комнату — экран открывает комнату с eventId.
      final room = _StubRoom(rid, client);
      client.addRoom(room);
      client.emitSync();
      await tester.pump();

      expect(find.text('Вы больше не участвуете в этом чате'), findsNothing);
      expect(openedRoom, same(room));
      expect(openedEventId, eid);
      expect(find.text('OPENED:$rid:$eid'), findsOneWidget);
    },
  );
}

// ledger:RL-read-receipt-viewport-based
//
// 17.12.2026, Лена, «Laba RILA»: место чтения дальше загруженной ленты. Куда
// открывать чат, решает чистая `openReadPosition`.

import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/config/setting_keys.dart';
import 'package:liza/utils/read_marker_logic.dart';

import 'test_client.dart';

const _me = '@me:example.invalid';
const _bob = '@bob:example.invalid';
const _far = r'$far-away';

void main() {
  late Client client;
  late Room room;
  late int clock;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await AppSettings.init(loadWebConfigFile: false);
    client = await prepareTestClient(loggedIn: true);
    room = Room(id: '!r:example.invalid', client: client);
    clock = 1000000;
  });

  tearDown(() => client.dispose(closeDatabase: true));

  // Ленту пишем от новых к старым, как timeline.events.
  Event event(
    String id, {
    String sender = _bob,
    Map<String, Object?> extra = const {},
    int? ts,
    String type = EventTypes.Message,
    String? stateKey,
  }) => Event(
    eventId: id,
    senderId: sender,
    originServerTs: DateTime.fromMillisecondsSinceEpoch(ts ?? clock--),
    type: type,
    stateKey: stateKey,
    content: {'msgtype': 'm.text', 'body': id, ...extra},
    room: room,
  );

  Event imported(String id) => event(
    id,
    ts: 1000,
    extra: {
      'ru.liza.history_import': {
        'operation_id': 'op-1',
        'kind': 'event',
        'mode': 'timeline',
      },
    },
  );

  List<Event> live(int n, {String prefix = 'live'}) => [
    for (var i = n; i >= 1; i--) event('\$$prefix$i'),
  ];
  List<Event> import(int n) => [
    for (var i = n; i >= 1; i--) imported('\$import$i'),
  ];

  OpenReadPosition position(List<Event> events, {String marker = _far}) =>
      openReadPosition(events: events, markerId: marker, myUserId: _me);

  test('место чтения в окне — прежнее поведение с его индексом', () {
    expect(
      position(live(12), marker: r'$live4'),
      const ReadPositionInWindow(8),
    );
  });

  test('место чтения вне окна, импорта нет — кусок вокруг него', () {
    expect(position(live(130)), const ReadPositionFragment());
  });

  test('AC:RL-read-receipt-viewport-based/27 RILA: 51 живое над импортом до '
      'конца окна — граница на самом старом живом', () {
    expect(
      position([...live(51), ...import(149)]),
      const ReadPositionImportBoundary(r'$live1'),
    );
  });

  test('вступления и реакции внутри импорта границу не рвут', () {
    final join = event(
      r'$join',
      type: EventTypes.RoomMember,
      stateKey: _bob,
      extra: {'membership': 'join'},
    );
    final reaction = event(
      r'$reaction',
      type: EventTypes.Reaction,
      extra: {
        'm.relates_to': {
          'rel_type': RelationshipTypes.reaction,
          'event_id': r'$import1',
          'key': '👍',
        },
      },
    );
    expect(
      position([...live(5), ...import(50), join, reaction, ...import(50)]),
      const ReadPositionImportBoundary(r'$live1'),
    );
  });

  test('живое сообщение под импортом — граница не доказана, нужен кусок', () {
    expect(
      position([...live(5), ...import(50), ...live(3, prefix: 'old')]),
      const ReadPositionFragment(),
    );
  });

  test('в окне только импорт — непрочитанного нет', () {
    expect(position(import(130)), const ReadPositionNone());
  });

  test('над импортом только свои — непрочитанного нет', () {
    expect(
      position([
        event(r'$mine2', sender: _me),
        event(r'$mine1', sender: _me),
        ...import(50),
      ]),
      const ReadPositionNone(),
    );
  });

  test('свои сообщения у границы пропускаем: отсечка над первым чужим', () {
    expect(
      position([
        event(r'$mine3', sender: _me),
        event(r'$theirs', sender: _bob),
        event(r'$mine1', sender: _me),
        ...import(50),
      ]),
      const ReadPositionImportBoundary(r'$theirs'),
    );
  });

  test('свои сообщения в хвосте без импорта — всё равно кусок', () {
    expect(
      position([event(r'$mine', sender: _me), ...live(100)]),
      const ReadPositionFragment(),
    );
  });

  test('пустая лента и пустое место чтения — непрочитанного нет', () {
    expect(position([]), const ReadPositionNone());
    expect(position(live(5), marker: ''), const ReadPositionNone());
  });

  test('открытый кусок всегда позиционируется на отсечке, даже у края', () {
    for (final index in [0, 1, 7]) {
      final plan = openChatReadMarkerPlan(
        readMarkerEventIndex: index,
        canMarkLastEvent: false,
        inReadFragment: true,
      );
      expect(plan.scrollToDivider, isTrue, reason: 'index=$index');
      expect(plan.markLastEvent, isFalse, reason: 'index=$index');
    }
  });
}

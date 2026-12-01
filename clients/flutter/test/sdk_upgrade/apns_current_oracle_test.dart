// ledger:RL-matrix-sdk-upgrade
// AC:RL-matrix-sdk-upgrade/10
//
// Оракул актуальности снимка прочтения при снятии баннеров (AC-10). Снят на
// matrix 4.1.0 (25.11.2026). `_DeliveredRoomRead.current` (apns_push_service)
// сверяет identical(...) с объектом собственных квитанций, захваченным в
// начале прохода. В С1 квитанции уезжают из room account data
// `com.famedly.receipts_state` в отдельное поле `receiptState` — если сверка
// останется на старом месте, она всегда будет «актуальна», и баннер снимется
// по устаревшему снимку. Обязано остаться: состояние прочтения сменилось
// посреди прохода → баннер НЕ снимается; не сменилось → снимается.
// Смену делает адаптер (`replaceOwnReceiptState`) — так же, как sync.

// ignore_for_file: depend_on_referenced_packages

import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';

import 'package:liza/utils/apns_push_service.dart';

import '../utils/test_client.dart';
import 'sdk_adapter.dart';

const _roomId = '!apns-oracle:fakeServer.notExisting';
const _peer = '@peer:fakeServer.notExisting';
const _e1 = r'$apns-e1';
const _e2 = r'$apns-e2';

RawEvent _msg(String id, int ts) => rawEvent(
  type: EventTypes.Message,
  sender: _peer,
  eventId: id,
  ts: ts,
  content: {'msgtype': MessageTypes.Text, 'body': 'fixture'},
);

void main() {
  late Client client;
  late Room room;

  setUp(() async {
    client = await prepareTestClient(loggedIn: true);
    client.backgroundSync = false;
    room = await seedRoom(
      client,
      _roomId,
      timeline: [_msg(_e1, 1000), _msg(_e2, 2000)],
    );
    replaceOwnReceiptState(room, _e2);
  });

  tearDown(() => client.dispose(closeDatabase: true));

  /// Один проход снятия баннера [_e1]. [onLaterResolve] выполняется при
  /// каждом обращении к списку клиентов ПОСЛЕ первого — т.е. после того, как
  /// снимок прочтения комнаты захвачен, и до финальной сверки `current`.
  Future<List<String>> sweep({void Function()? onLaterResolve}) async {
    var calls = 0;
    final cancelled = <String>[];
    await ApnsPushService.clearReadBanners(
      clients: () {
        if (calls++ > 0) onLaterResolve?.call();
        return [client];
      },
      delivered: () async => [
        (
          requestId: 'req-e1',
          clientName: client.clientName,
          eventId: _e1,
          roomId: _roomId,
        ),
      ],
      cancel: (reads, _) async {
        cancelled.addAll(reads.map((r) => r.banner.eventId));
        return [for (final r in reads) r.banner.requestId];
      },
    );
    return cancelled;
  }

  test('контроль: прочтение не менялось → прочитанный баннер снят '
      'AC:RL-matrix-sdk-upgrade/10', () async {
    expect(await sweep(), [_e1]);
  });

  test('прочтение сменилось посреди прохода → current=false, баннер не снят '
      'AC:RL-matrix-sdk-upgrade/10', () async {
    expect(
      await sweep(onLaterResolve: () => replaceOwnReceiptState(room, _e2)),
      isEmpty,
      reason: 'снимок квитанций устарел — снимать по нему нельзя',
    );
  });

  test('после смены следующий проход снова снимает (снимок свежий) '
      'AC:RL-matrix-sdk-upgrade/10', () async {
    await sweep(onLaterResolve: () => replaceOwnReceiptState(room, _e2));
    expect(await sweep(), [_e1]);
  });
}

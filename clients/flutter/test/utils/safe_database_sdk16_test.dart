// С3 (matrix 16.0.4): SafeDatabaseApi поверх настоящей MatrixSdkDatabase.
//
// 14.1 свёл insertClient/updateClient в storeClient — обёртка обязана его
// пропускать, иначе логин и смена токена не доходят до БД. Там же SDK начал
// сохранять перестановку своего сообщения в начало фрагмента, когда оно
// приходит из синка (sent → synced). До 14.1 перестановка жила только в памяти:
// после перезапуска своё сообщение вставало ниже чужих, пришедших за время
// отправки.

import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:liza/utils/matrix_sdk_extensions/flutter_matrix_dart_sdk_database/safe_database_api.dart';
import 'test_client.dart';

void main() {
  late SafeDatabaseApi db;

  setUp(() async {
    db = SafeDatabaseApi(
      await MatrixSdkDatabase.init(
        'safe-sdk16',
        database: await databaseFactoryFfi.openDatabase(
          ':memory:',
          options: OpenDatabaseOptions(singleInstance: false),
        ),
        sqfliteFactory: databaseFactoryFfi,
      ),
    );
  });
  tearDown(() => db.close());

  test('storeClient пишет и переписывает запись клиента', () async {
    await db.storeClient(
      homeserverUrl: 'https://hs.example',
      token: 't1',
      userId: '@me:hs.example',
      deviceId: 'DEV',
      prevBatch: 'b1',
    );
    var stored = await db.getClient('safe-sdk16');
    expect(stored?['token'], 't1');
    expect(stored?['device_id'], 'DEV');

    await db.storeClient(
      homeserverUrl: 'https://hs.example',
      token: 't2',
      userId: '@me:hs.example',
      deviceId: 'DEV',
    );
    stored = await db.getClient('safe-sdk16');
    expect(stored?['token'], 't2');
    expect(stored?['user_id'], '@me:hs.example');
  });

  test('своё сообщение после синка стоит выше чужого и после перечитки '
      'из БД', () async {
    final client = await prepareTestClient(loggedIn: true);
    final room = client.rooms.first;

    Event ev(String id, String sender, EventStatus status, int ts) => Event(
      eventId: id,
      senderId: sender,
      type: EventTypes.Message,
      content: {'msgtype': 'm.text', 'body': id},
      originServerTs: DateTime.fromMillisecondsSinceEpoch(ts),
      status: status,
      room: room,
    );

    final own = client.userID!;
    // Своё ушло на сервер (sent), потом из синка пришло чужое, потом своё.
    await db.storeEventUpdate(
      room.id,
      ev(r'$own', own, EventStatus.sent, 1000),
      EventUpdateType.timeline,
      client,
    );
    await db.storeEventUpdate(
      room.id,
      ev(r'$other', '@bob:example.com', EventStatus.synced, 1001),
      EventUpdateType.timeline,
      client,
    );
    await db.storeEventUpdate(
      room.id,
      ev(r'$own', own, EventStatus.synced, 1002),
      EventUpdateType.timeline,
      client,
    );

    final ids = (await db.getEventList(room)).map((e) => e.eventId).toList();
    expect(ids, [r'$own', r'$other']);

    await client.dispose();
  });
}

// ledger:RL-scheduled-message-delivery
// Интеграционный прогон против одноразового Synapse с открытой регистрацией.
import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:vodozemac/vodozemac.dart' as vod;

import 'package:liza/utils/scheduled_messages.dart';

void main() {
  test(
    'Два клиента расшифровывают доставку через Olm после logout автора',
    () async {
      const library = String.fromEnvironment('LIZA_VODOZEMAC_TEST_LIBRARY');
      await vod.init(libraryPath: library, wasmPath: library);
      final stamp = DateTime.now().microsecondsSinceEpoch;
      final base = Uri.parse(
        const String.fromEnvironment('LIZA_SCHEDULED_TEST_SERVER'),
      );
      expect(base.host, anyOf('127.0.0.1', 'localhost', '::1'));
      Future<Client> user(String name) async {
        final db = await databaseFactoryFfi.openDatabase(
          ':memory:',
          options: OpenDatabaseOptions(singleInstance: false),
        );
        final c = Client(
          'Liza smoke',
          database: await MatrixSdkDatabase.init(
            name,
            database: db,
            sqfliteFactory: databaseFactoryFfi,
          ),
        );
        await c.checkHomeserver(base);
        await c.register(
          username: '$name$stamp',
          password: ScheduledMessages.newId(),
          auth: AuthenticationData(type: 'm.login.dummy'),
          initialDeviceDisplayName: 'Liza smoke',
        );
        await c.firstSyncReceived;
        return c;
      }

      Future<void> until(String label, bool Function() done) async {
        for (var n = 0; n < 200; n++) {
          if (done()) {
            return;
          }
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
        fail(label);
      }

      final a = await user('alpha'), b = await user('beta');
      addTearDown(() async {
        await a.dispose(closeDatabase: true);
        await b.dispose(closeDatabase: true);
      });
      final id = await a.createRoom(invite: [b.userID!]);
      await b.joinRoom(id);
      await until(
        'комната в sync',
        () =>
            a.getRoomById(id) != null &&
            b.getRoomById(id)?.membership == Membership.join,
      );
      final room = a.getRoomById(id)!, recipient = b.getRoomById(id)!;
      await room.enableEncryption();
      await until('шифрование', () => room.encrypted && recipient.encrypted);
      await room.requestParticipants();
      await until(
        'join',
        () =>
            room
                .getParticipants()
                .where((p) => p.membership == Membership.join)
                .length ==
            2,
      );
      final q = ScheduledMessages(room),
          due = DateTime.now().millisecondsSinceEpoch + 12000;
      await q.create('crypto', {
        'msgtype': 'm.text',
        'body': 'private schedule',
      }, sendAt: due);
      expect((await q.list()).single.content['body'], 'private schedule');
      await a.logout();
      expect(DateTime.now().millisecondsSinceEpoch, lessThan(due));
      for (var i = 0; i < 80; i++) {
        final events = (await b.getRoomEvents(
          id,
          Direction.b,
          limit: 10,
        )).chunk;
        final encrypted = events
            .where((e) => e.type == EventTypes.Encrypted)
            .toList();
        if (encrypted.isNotEmpty) {
          expect(encrypted.length, 1);
          final pub = Event.fromMatrixEvent(encrypted.single, recipient);
          expect(
            pub.originServerTs.millisecondsSinceEpoch,
            greaterThanOrEqualTo(due),
          );
          final opened = await b.encryption!.decryptRoomEvent(pub);
          if (opened.content['body'] == 'private schedule') {
            return;
          }
        }
        await Future<void>.delayed(const Duration(milliseconds: 500));
      }
      fail('получатель не расшифровал опубликованное сообщение');
    },
    timeout: const Timeout(Duration(seconds: 100)),
    skip: const String.fromEnvironment('LIZA_SCHEDULED_TEST_SERVER').isEmpty
        ? 'Требуется одноразовый локальный Synapse'
        : false,
  );
}

// Страж реестра регрессии: ledger:RL-matrix-sdk-upgrade (см. tests/registry/).
//
// macOS-нога golden С2 (AC-1/AC-6): golden-сборку под macOS без отдельного
// App ID владельца не поставить, поэтому host-тест открывает те же снимки
// golden v10/v11 (сняты сборкой С1 на iOS-симе — SQLCipher 4.10 из пода, тот же
// формат страниц, что у macOS) библиотекой macOS из build hook sqlite3
// (SQLCipher 4.18) тем же путём, что builder_native: ключ `applyLizaPragmaKey`,
// WAL, LizaSdkDatabase.open(). Снимки живут вне git (~/.liza-golden-db,
// `scripts/sdk-upgrade/golden-run.sh generate`); без них тест пропускается.
// ignore_for_file: depend_on_referenced_packages

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:liza/utils/matrix_sdk_extensions/flutter_matrix_dart_sdk_database/cipher.dart';
import 'package:liza/utils/matrix_sdk_extensions/flutter_matrix_dart_sdk_database/liza_sdk_database.dart';
import '../utils/test_client.dart';

final _root = Directory('${Platform.environment['HOME']}/.liza-golden-db');

void main() {
  late Client client;

  setUpAll(() async {
    client = await prepareTestClient(loggedIn: true);
  });

  // v11c2/v12 — снимки сборок С2 и С3 (SQLCipher 4.18): старая база 3819 на
  // дереве С4 — macOS-нога AC-24 до отдельного App ID владельца.
  for (final schema in ['v10', 'v11', 'v11c2', 'v12']) {
    for (final variant in ['backup', 'nobackup']) {
      final snap = Directory('${_root.path}/$schema/ios-sim/$variant');
      test(
        'golden $schema/$variant открывается SQLCipher из '
        'hooks на macOS [AC:RL-matrix-sdk-upgrade/6]',
        () async {
          final meta =
              jsonDecode(File('${snap.path}/meta.json').readAsStringSync())
                  as Map<String, dynamic>;
          final password = File(
            '${snap.path}/db_password',
          ).readAsStringSync().trim();
          final dir = await Directory.systemTemp.createTemp('liza_golden_');
          addTearDown(() => dir.delete(recursive: true));
          final path = '${dir.path}/golden.sqlite';
          File('${snap.path}/db.sqlite').copySync(path);
          final wal = File('${snap.path}/db.sqlite-wal');
          if (wal.existsSync()) wal.copySync('$path-wal');

          final factory = createDatabaseFactoryFfi();
          final helper = SQfLiteEncryptionHelper(
            factory: factory,
            path: path,
            cipher: password,
          );
          final raw = await factory.openDatabase(
            path,
            options: OpenDatabaseOptions(
              singleInstance: false,
              onConfigure: (db) async {
                await applyLizaPragmaKey(helper, db);
                await db.execute('PRAGMA journal_mode=WAL');
                await db.execute('PRAGMA busy_timeout=5000');
              },
            ),
          );
          addTearDown(raw.close);

          final cipher = await raw.rawQuery('PRAGMA cipher_version');
          expect('${cipher.single.values.single}', startsWith('4.'));

          final db = LizaSdkDatabase.buildWithoutOpen('golden', database: raw);
          await db.open();

          final version = await raw.query(
            'box_client',
            where: 'k = ?',
            whereArgs: ['version'],
          );
          expect(version.single['v'], '${MatrixSdkDatabase.version}');
          final stored = await db.getClient('golden');
          expect(stored?['user_id'], meta['user_id']);
          expect(stored?['device_id'], meta['device_id']);

          final sessions = await raw.rawQuery(
            'SELECT count(*) AS c FROM box_inbound_group_session',
          );
          final rawFacts = meta['raw_facts'] as Map<String, dynamic>;
          expect(
            sessions.single['c'],
            rawFacts['inbound_group_sessions'],
            reason: 'входящие megolm-сессии целы',
          );

          final unsent = meta['unsent'] as Map<String, dynamic>;
          final room = Room(id: meta['e2ee_room_id'] as String, client: client);
          final event = await db.getEventById(unsent['txid'] as String, room);
          expect(event?.body, unsent['text'], reason: 'неотправленное цело');
          expect(File(path).existsSync(), isTrue);
        },
        skip: snap.existsSync()
            ? false
            : 'нет снимка ${snap.path} (golden-run.sh generate)',
      );
    }
  }
}

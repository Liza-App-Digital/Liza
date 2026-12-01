// Страж реестра регрессии: ledger:RL-matrix-sdk-upgrade (см. tests/registry/).
//
// golden v10 → 8.1 (iOS-сим, 26.11.2026): миграция схемы SDK = clearCache()
// стирала неотправленные сообщения. LizaSdkDatabase переносит их через
// очистку внутри open(); пользовательский clearCache — как в SDK.
//
// Обрыв миграции и гонка с фоновым изолятом тапа по уведомлению — журнал
// liza_unsent_carry; устаревший маркер схемы после отката на 4.1 — сверка с
// версией в базе (openCheckingSchemaMarker).
// ignore_for_file: depend_on_referenced_packages

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:liza/utils/matrix_sdk_extensions/flutter_matrix_dart_sdk_database/cipher.dart';
import 'package:liza/utils/matrix_sdk_extensions/flutter_matrix_dart_sdk_database/db_file_guard.dart';
import 'package:liza/utils/matrix_sdk_extensions/flutter_matrix_dart_sdk_database/liza_sdk_database.dart';
import 'test_client.dart';

const _roomId = '!golden:example.invalid';

Future<Database> _openRaw() => databaseFactoryFfi.openDatabase(
  inMemoryDatabasePath,
  options: OpenDatabaseOptions(singleInstance: false),
);

/// Файл с WAL и busy_timeout — как `builder_native`, два соединения на путь.
/// С [key] — ключ SQLCipher тем же путём, что и в приложении.
Future<Database> _openFile(String path, {String? key}) =>
    databaseFactoryFfi.openDatabase(
      path,
      options: OpenDatabaseOptions(
        singleInstance: false,
        onConfigure: (db) async {
          if (key != null) {
            await applyLizaPragmaKey(
              SQfLiteEncryptionHelper(
                factory: databaseFactoryFfi,
                path: path,
                cipher: key,
              ),
              db,
            );
          }
          await db.rawQuery('PRAGMA journal_mode=WAL');
          await db.rawQuery('PRAGMA busy_timeout=5000');
        },
      ),
    );

Future<Object?> _version(Database raw) async => (await raw.query(
  'box_client',
  where: 'k = ?',
  whereArgs: ['version'],
)).single['v'];

Event _event(Room room, String id, EventStatus status, String body) => Event(
  eventId: id,
  senderId: '@alice:example.invalid',
  originServerTs: DateTime.now(),
  type: EventTypes.Message,
  content: {'msgtype': 'm.text', 'body': body},
  status: status,
  room: room,
);

/// Схема, которую SDK переводит через `clearCache()`. Шаг 11→12 (matrix
/// 16.0.4, `_migrateFromVersion`) — без очистки: переносит ключи устройств и
/// выходит, поэтому «прошлая схема» здесь — 10, а не `version - 1`.
const _clearingSchema = 10;

/// Пишет в [db] синхронизированное и неотправленное события и откатывает
/// метку схемы, как у файла, снятого прошлой сборкой.
Future<void> _seedOldSchema(
  Database raw,
  Client client,
  Room room, {
  int schema = _clearingSchema,
}) async {
  final db = MatrixSdkDatabase.buildWithoutOpen('golden', database: raw);
  await db.open();
  await db.storeEventUpdate(
    _roomId,
    _event(room, r'$synced', EventStatus.synced, 'старое'),
    EventUpdateType.timeline,
    client,
  );
  await db.storeEventUpdate(
    _roomId,
    _event(room, 'txn-unsent', EventStatus.error, 'офлайн'),
    EventUpdateType.timeline,
    client,
  );
  await raw.update(
    'box_client',
    {'v': '$schema'},
    where: 'k = ?',
    whereArgs: ['version'],
  );
}

void main() {
  late Client client;
  late Room room;

  setUpAll(() async {
    sqfliteFfiInit();
    client = await prepareTestClient(loggedIn: true);
    room = Room(id: _roomId, client: client);
  });

  test(
    'миграция схемы: неотправленное сохраняется, кэш синхронизированного чистится',
    () async {
      final raw = await _openRaw();
      await _seedOldSchema(raw, client, room);

      final db = LizaSdkDatabase.buildWithoutOpen('golden', database: raw);
      await db.open();

      final unsent = await db.getEventById('txn-unsent', room);
      expect(unsent?.status, EventStatus.error);
      expect(unsent?.body, 'офлайн');
      expect(await db.getEventById(r'$synced', room), isNull);
      final list = await db.getEventList(room, onlySending: true);
      expect(list.map((e) => e.eventId), ['txn-unsent']);
      final version = await raw.query(
        'box_client',
        where: 'k = ?',
        whereArgs: ['version'],
      );
      expect(version.single['v'], '${MatrixSdkDatabase.version}');
      await raw.close();
    },
  );

  test('11→12 (С3): без очистки — синхронизированное и неотправленное целы, '
      'ресинка нет', () async {
    final raw = await _openRaw();
    await _seedOldSchema(raw, client, room, schema: 11);

    final db = LizaSdkDatabase.buildWithoutOpen('golden', database: raw);
    await db.open();

    expect((await db.getEventById(r'$synced', room))?.body, 'старое');
    expect((await db.getEventById('txn-unsent', room))?.body, 'офлайн');
    expect(await _version(raw), '${MatrixSdkDatabase.version}');
    await raw.close();
  });

  test('red-proof: голый MatrixSdkDatabase теряет неотправленное', () async {
    final raw = await _openRaw();
    await _seedOldSchema(raw, client, room);

    final db = MatrixSdkDatabase.buildWithoutOpen('golden', database: raw);
    await db.open();

    expect(await db.getEventById('txn-unsent', room), isNull);
    await raw.close();
  });

  group('миграция переживает обрыв и гонку [AC:RL-matrix-sdk-upgrade/15]', () {
    test('обрыв между очисткой и возвратом: следующий open() возвращает '
        'неотправленное из журнала', () async {
      final raw = await _openRaw();
      await _seedOldSchema(raw, client, room);

      final crashed = LizaSdkDatabase.buildWithoutOpen('golden', database: raw)
        ..debugAfterClear = () async => throw StateError('процесс убит');
      await expectLater(crashed.open(), throwsStateError);
      // matrix ≥12 ставит метку новой схемы ДО clearCache: следующий open()
      // миграцию не повторит — строки обязан вернуть сам LizaSdkDatabase.
      expect(await _version(raw), '${MatrixSdkDatabase.version}');

      final db = LizaSdkDatabase.buildWithoutOpen('golden', database: raw);
      await db.open();

      final unsent = await db.getEventById('txn-unsent', room);
      expect(unsent?.body, 'офлайн');
      expect(unsent?.status, EventStatus.error);
      expect(await raw.query('liza_unsent_carry'), isEmpty);
      expect(await _version(raw), '${MatrixSdkDatabase.version}');
      await raw.close();
    });

    for (final key in [null, 'ключ-БД']) {
      final kind = key == null ? 'открытый файл' : 'SQLCipher 4.x с ключом';
      test(
        'вторая миграция на другом соединении посреди первой (фоновый '
        'изолят тапа), первая затем убита — неотправленное цело ($kind)',
        () async {
          final dir = await Directory.systemTemp.createTemp('liza_sdk_db_');
          addTearDown(() => dir.delete(recursive: true));
          final path = '${dir.path}/golden.sqlite';
          final rawA = await _openFile(path, key: key);
          final rawB = await _openFile(path, key: key);
          if (key != null) {
            final v = await rawA.rawQuery('PRAGMA cipher_version');
            expect('${v.single.values.single}', startsWith('4.'));
          }
          await _seedOldSchema(rawA, client, room);

          final b = LizaSdkDatabase.buildWithoutOpen('golden', database: rawB);
          // B видит уже очищенные таблицы и метку старой схемы; A убит до возврата.
          final a = LizaSdkDatabase.buildWithoutOpen('golden', database: rawA)
            ..debugAfterClear = () async {
              await b.open();
              throw StateError('основной изолят убит');
            };
          await expectLater(a.open(), throwsStateError);

          for (final raw in [rawA, rawB]) {
            final db = LizaSdkDatabase.buildWithoutOpen(
              'golden',
              database: raw,
            );
            await db.open();
            expect((await db.getEventById('txn-unsent', room))?.body, 'офлайн');
            expect(await _version(raw), '${MatrixSdkDatabase.version}');
          }
          expect(await rawA.query('liza_unsent_carry'), isEmpty);
          await rawA.close();
          await rawB.close();
        },
      );
    }

    test('фоновый изолят журнал не трогает — возвращает основной', () async {
      final raw = await _openRaw();
      await _seedOldSchema(raw, client, room);
      final crashed = LizaSdkDatabase.buildWithoutOpen('golden', database: raw)
        ..debugAfterClear = () async => throw StateError('процесс убит');
      await expectLater(crashed.open(), throwsStateError);
      final carried = await raw.query('liza_unsent_carry');
      expect(carried, isNotEmpty);

      final bg = LizaSdkDatabase.buildWithoutOpen(
        'golden',
        database: raw,
        restoreLeftover: false,
      );
      await bg.open();
      expect(await raw.query('liza_unsent_carry'), hasLength(carried.length));
      expect(await bg.getEventById('txn-unsent', room), isNull);

      final main = LizaSdkDatabase.buildWithoutOpen('golden', database: raw);
      await main.open();
      expect((await main.getEventById('txn-unsent', room))?.body, 'офлайн');
      expect(await raw.query('liza_unsent_carry'), isEmpty);
      await raw.close();
    });

    test('выход из аккаунта стирает журнал оборванной миграции', () async {
      final raw = await _openRaw();
      await _seedOldSchema(raw, client, room);
      final crashed = LizaSdkDatabase.buildWithoutOpen('golden', database: raw)
        ..debugAfterClear = () async => throw StateError('процесс убит');
      await expectLater(crashed.open(), throwsStateError);
      expect(await raw.query('liza_unsent_carry'), isNotEmpty);

      final db = LizaSdkDatabase.buildWithoutOpen('golden', database: raw);
      await db.open();
      await db.storeEventUpdate(
        _roomId,
        _event(room, 'txn-2', EventStatus.error, 'ещё'),
        EventUpdateType.timeline,
        client,
      );
      await carryUnsentRows(raw);
      await db.clear();

      final tables = await raw.query(
        'sqlite_master',
        where: 'name = ?',
        whereArgs: ['liza_unsent_carry'],
      );
      expect(tables, isEmpty);
      await raw.close();
    });
  });

  group('маркер схемы сверяется с базой [AC:RL-matrix-sdk-upgrade/14]', () {
    late Directory dir;
    late String path;
    var opens = 0;

    setUp(() async {
      dir = await Directory.systemTemp.createTemp('liza_schema_');
      path = '${dir.path}/golden.sqlite';
      opens = 0;
    });
    tearDown(() => dir.delete(recursive: true));

    Future<Database> open() {
      opens++;
      return _openFile(path);
    }

    /// База, открытая С1 (маркер 11), затем откатом на 4.1 (в базе 10).
    Future<void> seedRolledBack({required int stored}) async {
      final raw = await _openFile(path);
      await MatrixSdkDatabase.buildWithoutOpen('golden', database: raw).open();
      await raw.update(
        'box_client',
        {'v': '$stored'},
        where: 'k = ?',
        whereArgs: ['version'],
      );
      await raw.close();
      await writeSchemaMarker(path, MatrixSdkDatabase.version);
    }

    test(
      'после отката на 4.1 маркер врёт → копия pre-10 до миграции',
      () async {
        await seedRolledBack(stored: MatrixSdkDatabase.version - 1);
        String? backup;

        final db = await openCheckingSchemaMarker(
          path,
          openDatabase: open,
          sdkSchema: MatrixSdkDatabase.version,
          onSchemaBackup: (b) => backup = b,
        );

        expect(backup, contains('.pre-${MatrixSdkDatabase.version - 1}-'));
        expect(File(backup!).existsSync(), isTrue);
        expect(opens, 2);
        expect(
          await readStoredSchemaVersion(db),
          MatrixSdkDatabase.version - 1,
        );
        await db.close();
      },
    );

    test('маркер совпадает с базой → одно открытие, копии нет', () async {
      await seedRolledBack(stored: MatrixSdkDatabase.version);
      String? backup;

      final db = await openCheckingSchemaMarker(
        path,
        openDatabase: open,
        sdkSchema: MatrixSdkDatabase.version,
        onSchemaBackup: (b) => backup = b,
      );

      expect(backup, isNull);
      expect(opens, 1);
      await db.close();
    });

    test('новая база без таблиц — версии нет', () async {
      final raw = await _openRaw();
      expect(await readStoredSchemaVersion(raw), isNull);
      await raw.close();
    });
  });

  test('clearCache вне open() — как в SDK (игнор пользователя)', () async {
    final raw = await _openRaw();
    final db = LizaSdkDatabase.buildWithoutOpen('golden', database: raw);
    await db.open();
    await db.storeEventUpdate(
      _roomId,
      _event(room, 'txn-unsent', EventStatus.error, 'офлайн'),
      EventUpdateType.timeline,
      client,
    );

    await db.clearCache();

    expect(await db.getEventById('txn-unsent', room), isNull);
    await raw.close();
  });
}

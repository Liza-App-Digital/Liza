// Страж реестра регрессии: ledger:RL-db-quarantine-not-delete (см. tests/registry/).
//
// Инвариант: ни один путь открытия локальной БД не удаляет непустой файл
// безвозвратно — он уходит в `<path>.bak-<UTC>` вместе с `-wal`/`-journal`;
// путь `.sqlite` после этого свободен всегда (иначе петля перезапуска), а
// серия пустых сбойных БД не вытесняет настоящую копию.

library;

import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:liza/utils/matrix_sdk_extensions/flutter_matrix_dart_sdk_database/db_file_guard.dart';
import 'package:liza/utils/matrix_sdk_extensions/flutter_matrix_dart_sdk_database/password_witness.dart';

void main() {
  late Directory dir;
  late String path;
  final fixedNow = DateTime.utc(2026, 11, 25, 10, 0, 0);

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('db_guard_');
    path = '${dir.path}/liza.sqlite';
  });

  tearDown(() async {
    await Process.run('chmod', ['-R', 'u+w', dir.path]);
    if (await dir.exists()) await dir.delete(recursive: true);
  });

  Future<void> write(String p, String content) =>
      File(p).writeAsString(content);

  List<String> names() =>
      dir.listSync().map((e) => e.uri.pathSegments.last).toList()..sort();

  Future<bool> quarantine({
    DateTime? at,
    RenameFile? rename,
    List<DbStorageEvent>? events,
  }) => quarantineDatabaseFiles(
    path,
    now: () => at ?? fixedNow,
    rename: rename ?? (from, to) => File(from).rename(to),
    onEvent: events?.add,
  );

  group('карантин вместо удаления [AC:RL-db-quarantine-not-delete/1]', () {
    test(
      'основной файл переименован, содержимое цело, путь свободен',
      () async {
        await write(path, 'history');
        final events = <DbStorageEvent>[];

        expect(await quarantine(events: events), isTrue);

        expect(File(path).existsSync(), isFalse);
        expect(names(), ['liza.sqlite.bak-20261125T100000']);
        expect(
          await File('$path.bak-20261125T100000').readAsString(),
          'history',
        );
        expect(events, isEmpty);
      },
    );

    test('повтор в ту же секунду не затирает прежнюю копию', () async {
      // Первая крупнее: правило хранения оставит её как самую большую, а
      // вторую — как самую новую; проверяем, что одинаковое время не затирает.
      await write(path, 'first-and-bigger');
      await quarantine();
      await write(path, 'second');
      await quarantine(at: fixedNow.add(const Duration(milliseconds: 7)));

      expect(names(), [
        'liza.sqlite.bak-20261125T100000',
        'liza.sqlite.bak-20261125T100000007',
      ]);
    });
  });

  group('спутники WAL [AC:RL-db-quarantine-not-delete/2]', () {
    final cases = <String, List<String>>{
      'нет спутников': [],
      'только -wal': ['-wal'],
      'только -shm': ['-shm'],
      '-wal и -shm': ['-wal', '-shm'],
      '-journal': ['-journal'],
      'все и обрезок шифрования': ['-wal', '-shm', '-journal', '.encrypted'],
    };
    for (final entry in cases.entries) {
      test(entry.key, () async {
        await write(path, 'main');
        for (final s in entry.value) {
          await write('$path$s', 'side$s');
        }

        expect(await quarantine(), isTrue);

        final expected = <String>['liza.sqlite.bak-20261125T100000'];
        for (final s in ['-wal', '-journal']) {
          if (entry.value.contains(s)) {
            expected.add('liza.sqlite.bak-20261125T100000$s');
          }
        }
        expect(names(), expected..sort(), reason: '-shm и .encrypted удалены');
        for (final s in ['', '-wal', '-shm', '-journal', '.encrypted']) {
          expect(File('$path$s').existsSync(), isFalse, reason: 'остался $s');
        }
      });
    }
  });

  test('настоящая WAL-БД: копия открывается и строка в ней на месте '
      '[AC:RL-db-quarantine-not-delete/3]', () async {
    sqfliteFfiInit();
    final db = await databaseFactoryFfi.openDatabase(path);
    await db.execute('PRAGMA journal_mode=WAL');
    await db.execute('CREATE TABLE t (v TEXT)');
    await db.insert('t', {'v': 'keep-me'});
    await db.close();

    expect(await quarantine(), isTrue);

    final copy = await databaseFactoryFfi.openDatabase(
      '$path.bak-20261125T100000',
    );
    expect(await copy.query('t'), [
      {'v': 'keep-me'},
    ]);
    await copy.close();
  });

  group('отказ переименования [AC:RL-db-quarantine-not-delete/4]', () {
    test('rename падает → файл удалён, путь свободен, событие', () async {
      await write(path, 'main');
      await write('$path-wal', 'wal');
      final events = <DbStorageEvent>[];

      final freed = await quarantine(
        events: events,
        rename: (from, to) async =>
            throw PathAccessException(from, const OSError('locked', 32)),
      );

      expect(freed, isTrue);
      expect(names(), isEmpty);
      expect(events, everyElement(DbStorageEvent.renameFallbackDelete));
    });

    test(
      'не удаётся ни переименовать, ни удалить → false, не бросает',
      () async {
        await write(path, 'main');
        await Process.run('chmod', ['a-w', dir.path]);
        final events = <DbStorageEvent>[];

        final freed = await quarantine(
          events: events,
          rename: (from, to) async =>
              throw PathAccessException(from, const OSError('locked', 32)),
        );

        expect(freed, isFalse);
        expect(File(path).existsSync(), isTrue);
        expect(events.last, DbStorageEvent.pathNotFreed);
      },
    );
  });

  group('хранение копий [AC:RL-db-quarantine-not-delete/5]', () {
    test('пустой файл в карантин не попадает', () async {
      await write(path, '');
      await write('$path-wal', '');

      expect(await quarantine(), isTrue);
      expect(names(), isEmpty);
    });

    test('остаются самый большой и самый новый набор', () async {
      final sizes = [500, 10, 20];
      for (var i = 0; i < sizes.length; i++) {
        await write(path, 'x' * sizes[i]);
        await quarantine(at: fixedNow.add(Duration(minutes: i)));
      }

      expect(names(), [
        'liza.sqlite.bak-20261125T100000',
        'liza.sqlite.bak-20261125T100200',
      ]);
    });

    test('пять пустых сбоев подряд не вытесняют настоящую копию', () async {
      await write(path, 'x' * 1000);
      await quarantine();
      for (var i = 1; i <= 5; i++) {
        await write(path, '');
        await quarantine(at: fixedNow.add(Duration(minutes: i)));
      }

      expect(names(), ['liza.sqlite.bak-20261125T100000']);
    });

    test('старше 30 дней удаляется, включая самый большой', () async {
      await write(path, 'x' * 1000);
      await quarantine();
      await write(path, 'x' * 10);
      await quarantine(at: fixedNow.add(const Duration(days: 1)));
      // Ещё один сбой спустя 40 дней: обе прежние копии устарели.
      await write(path, 'x' * 20);
      await quarantine(at: fixedNow.add(const Duration(days: 41)));

      expect(names(), ['liza.sqlite.bak-20270105T100000']);
    });
  });

  group('копии не живут вечно [AC:RL-db-quarantine-not-delete/12]', () {
    test('выход из аккаунта удаляет все копии со спутниками', () async {
      await write(path, 'x' * 1000);
      await write('$path-wal', 'w');
      await quarantine();
      await write(path, 'x' * 10);
      await quarantine(at: fixedNow.add(const Duration(minutes: 1)));
      await write(path, 'live');
      expect(names().where((n) => n.contains('.bak-')), hasLength(3));

      await deleteQuarantinedDatabases(path);

      expect(names(), ['liza.sqlite']);
    });

    test('старт без нового сбоя чистит копии старше 30 дней', () async {
      await write(path, 'x' * 1000);
      await quarantine();
      await write(path, 'live');

      await pruneQuarantinedDatabases(
        path,
        now: () => fixedNow.add(const Duration(days: 29)),
      );
      expect(names(), ['liza.sqlite', 'liza.sqlite.bak-20261125T100000']);

      await pruneQuarantinedDatabases(
        path,
        now: () => fixedNow.add(const Duration(days: 31)),
      );
      expect(names(), ['liza.sqlite']);
    });

    test('нет каталога — не бросает', () async {
      await deleteQuarantinedDatabases('${dir.path}/nope/liza.sqlite');
      await pruneQuarantinedDatabases('${dir.path}/nope/liza.sqlite');
    });
  });

  group(
    'что делать после ошибки открытия [AC:RL-db-quarantine-not-delete/6]',
    () {
      final cases = <String, (Object, bool, OpenFailureAction)>{
        'PlatformException (Keychain залочен)': (
          PlatformException(code: 'KeychainLocked'),
          true,
          OpenFailureAction.keepPlatform,
        ),
        'SQLCipher не загрузился': (
          StateError(
            'SQLCipher library is not available, please check your dependencies!',
          ),
          true,
          OpenFailureAction.keepCipherUnavailable,
        ),
        'файл испорчен, основной изолят': (
          Exception('database disk image is malformed'),
          true,
          OpenFailureAction.quarantine,
        ),
        'файл испорчен, фоновый изолят': (
          Exception('database disk image is malformed'),
          false,
          OpenFailureAction.keep,
        ),
        'путь уже не освободился': (
          DatabasePathNotFreedException(Exception('x')),
          true,
          OpenFailureAction.keep,
        ),
        'прочий StateError': (
          StateError('other'),
          true,
          OpenFailureAction.quarantine,
        ),
      };
      for (final entry in cases.entries) {
        test(entry.key, () {
          final (error, allow, expected) = entry.value;
          expect(decideOpenFailure(error, allowQuarantine: allow), expected);
        });
      }
    },
  );

  group('файл занят — не порча, карантина нет '
      '[AC:RL-db-quarantine-not-delete/14]', () {
    // ∀ формулировка занятости, какие дают sqflite/ffi/sqlite3.
    final busy = <String, Object>{
      'текст SQLite': Exception('database is locked'),
      'таблица занята': Exception('database table is locked'),
      'ffi, код 5': Exception(
        'SqfliteFfiException(sqlite_error: 5, , SqliteException(5): '
        'while executing statement, database is locked)',
      ),
      'код 6': Exception('SqliteException(6): database table is locked'),
      'расширенный код 261': Exception('SqliteException(261): recovery'),
      'sqflite result code': Exception('open_failed (sqlite3 result code: 5)'),
    };
    for (final entry in busy.entries) {
      for (final allow in [true, false]) {
        test('${entry.key}, карантин ${allow ? 'разрешён' : 'запрещён'}', () {
          expect(
            decideOpenFailure(
              entry.value,
              allowQuarantine: allow,
              notADatabaseStreak: 9,
            ),
            OpenFailureAction.keepBusy,
          );
        });
      }
    }

    test('занятость не путается с порчей и несовместимостью', () {
      expect(
        decideOpenFailure(
          Exception('database disk image is malformed'),
          allowQuarantine: true,
        ),
        OpenFailureAction.quarantine,
      );
      expect(
        decideOpenFailure(
          Exception('SqliteException(26): file is not a database'),
          allowQuarantine: true,
          notADatabaseStreak: 1,
        ),
        OpenFailureAction.keepCipherIncompatible,
      );
      expect(isDatabaseBusyError(Exception('sqlite_error: 55')), isFalse);
    });

    test('событие с закрытым именем', () {
      expect(DbStorageEvent.databaseBusy.wire, 'database-busy');
    });
  });

  group('«file is not a database» — несовместимость, не порча '
      '[AC:RL-matrix-sdk-upgrade/17]', () {
    // Так выглядит ошибка sqflite_common_ffi (SQLITE_NOTADB, код 26).
    final notADb = Exception(
      'SqfliteFfiException(sqlite_error: 26, , SqliteException(26): '
      'while executing statement, file is not a database)',
    );

    test('запуски 1–2 подряд: файл не трогаем; 3-й — карантин', () {
      for (final streak in [0, 1, 2]) {
        expect(
          decideOpenFailure(
            notADb,
            allowQuarantine: true,
            notADatabaseStreak: streak,
          ),
          OpenFailureAction.keepCipherIncompatible,
          reason: 'запуск $streak',
        );
      }
      expect(
        decideOpenFailure(
          notADb,
          allowQuarantine: true,
          notADatabaseStreak: maxNotADatabaseStreak,
        ),
        OpenFailureAction.quarantine,
      );
    });

    test('фоновый изолят — никогда не карантин', () {
      expect(
        decideOpenFailure(
          notADb,
          allowQuarantine: false,
          notADatabaseStreak: 9,
        ),
        OpenFailureAction.keepCipherIncompatible,
      );
    });

    test(
      'счётчик запусков: растёт, сбрасывается, файл не похож на БД',
      () async {
        final t0 = DateTime(2026, 12, 1, 10);
        final gap = launchCountMinGap + const Duration(minutes: 1);
        expect(await bumpNotADatabaseStreak(path, now: t0), 1);
        expect(await bumpNotADatabaseStreak(path, now: t0.add(gap)), 2);
        expect(names().where((n) => n.endsWith('.sqlite')), isEmpty);
        await resetNotADatabaseStreak(path);
        expect(await bumpNotADatabaseStreak(path, now: t0), 1);
        await resetNotADatabaseStreak(path);
        expect(names(), isEmpty);
      },
    );

    // AC:RL-secure-storage-migration/8
    test('крэш-луп: запуски внутри разноса — один сбой, а не три '
        '[ledger:RL-secure-storage-migration AC-8]', () async {
      final t0 = DateTime(2026, 12, 1, 10);
      for (var i = 0; i < 6; i++) {
        expect(
          await bumpNotADatabaseStreak(
            path,
            now: t0.add(Duration(seconds: 20 * i)),
          ),
          1,
          reason: 'запуск $i в пределах разноса не наращивает счёт',
        );
      }
      // Разнесённые запуски доходят до порога и карантина.
      var streak = 1;
      for (var i = 1; i < maxNotADatabaseStreak; i++) {
        streak = await bumpNotADatabaseStreak(
          path,
          now: t0.add(launchCountMinGap * i + Duration(minutes: i)),
        );
      }
      expect(streak, maxNotADatabaseStreak);
      expect(
        decideOpenFailure(
          Exception('file is not a database'),
          allowQuarantine: true,
          notADatabaseStreak: streak,
        ),
        OpenFailureAction.quarantine,
      );
    });

    test('файл старого формата (одно число) читается и растёт', () async {
      await File('${schemaMarkerPath(path)}-notadb').writeAsString('2');
      expect(await bumpNotADatabaseStreak(path, now: DateTime(2026, 12, 1)), 3);
    });

    test('событие с закрытым именем', () {
      expect(DbStorageEvent.cipherIncompatible.wire, 'cipher-incompatible');
    });
  });

  test('имена копий не похожи на живую БД для счётчика Keychain '
      '[AC:RL-db-quarantine-not-delete/7]', () async {
    await write(path, 'main');
    await write('$path-wal', 'wal');
    await write('$path-journal', 'journal');
    await quarantine();
    // cipher.dart `_databaseFileExists` ищет окончание `.sqlite`.
    expect(names().where((n) => n.endsWith('.sqlite')), isEmpty);
  });

  group('копия до смены схемы [AC:RL-db-quarantine-not-delete/13]', () {
    Future<String?> backup({DateTime? at, CopyFile? copy, int schema = 11}) =>
        backupBeforeSchemaChange(
          path,
          sdkSchema: schema,
          now: () => at ?? fixedNow,
          copy: copy ?? (from, to) async => File(from).copy(to),
        );

    test('маркер рядом с БД, не похож на живую БД', () async {
      expect(schemaMarkerPath(path), '${dir.path}/liza.schema');
      await writeSchemaMarker(path, 11);
      expect(await readSchemaMarker(path), '11');
      await write(schemaMarkerPath(path), 'мусор');
      expect(await readSchemaMarker(path), isNull);
    });

    test('нет файла / пустой файл → копии нет', () async {
      expect(await backup(), isNull);
      await write(path, '');
      expect(await backup(), isNull);
      expect(names(), ['liza.sqlite']);
    });

    test('схема совпадает → копии нет', () async {
      await write(path, 'db');
      await writeSchemaMarker(path, 11);
      expect(await backup(), isNull);
      expect(names(), ['liza.schema', 'liza.sqlite']);
    });

    group('маркер после отката [AC:RL-matrix-sdk-upgrade/14]', () {
      test('маркер «11», в базе 10 (откат на 4.1) — устарел; '
          'совпадение, нет маркера, новая база — нет', () {
        expect(
          schemaMarkerIsStale(marker: '11', storedSchema: 10, sdkSchema: 11),
          isTrue,
        );
        expect(
          schemaMarkerIsStale(marker: '11', storedSchema: 11, sdkSchema: 11),
          isFalse,
        );
        expect(
          schemaMarkerIsStale(marker: null, storedSchema: 10, sdkSchema: 11),
          isFalse,
          reason: 'без маркера копия снимается до open() и так',
        );
        expect(
          schemaMarkerIsStale(marker: '11', storedSchema: null, sdkSchema: 11),
          isFalse,
          reason: 'новая база: мигрировать нечего',
        );
      });

      test('версия из базы важнее маркера: копия pre-10 снимается', () async {
        await write(path, 'db');
        await writeSchemaMarker(path, 11);

        final base = await backupBeforeSchemaChange(
          path,
          sdkSchema: 11,
          storedSchema: 10,
          now: () => fixedNow,
        );

        expect(base, '$path.pre-10-20261125T100000');
        expect(File(base!).readAsStringSync(), 'db');
      });
    });

    test('файл без маркера (сборки на 4.1) → pre-legacy со спутниками, '
        'исходник цел', () async {
      await write(path, 'db');
      await write('$path-wal', 'wal');
      await write('$path-journal', 'journal');
      await write('$path-shm', 'shm');

      final base = await backup();

      expect(base, '$path.pre-legacy-20261125T100000');
      expect(File(base!).readAsStringSync(), 'db');
      expect(File('$base-wal').readAsStringSync(), 'wal');
      expect(File('$base-journal').readAsStringSync(), 'journal');
      expect(File('$base-shm').existsSync(), isFalse);
      expect(File(path).readAsStringSync(), 'db');
      expect(File('$path-wal').readAsStringSync(), 'wal');
    });

    test('схема 10 → 11: прежняя копия удаляется только после новой', () async {
      await write(path, 'db-old');
      expect(await backup(), isNotNull);
      await write(path, 'db-10');
      await writeSchemaMarker(path, 10);

      final base = await backup(at: fixedNow.add(const Duration(hours: 1)));

      expect(base, '$path.pre-10-20261125T110000');
      expect(names().where((n) => n.contains('.pre-')), [
        'liza.sqlite.pre-10-20261125T110000',
      ]);

      await write(path, 'db-12');
      await writeSchemaMarker(path, 12);
      expect(
        await backup(
          at: fixedNow.add(const Duration(hours: 2)),
          copy: (from, to) async => throw const FileSystemException('ENOSPC'),
        ),
        isNull,
      );
      expect(names().where((n) => n.contains('.pre-')), [
        'liza.sqlite.pre-10-20261125T110000',
      ]);
    });

    test('копия не удалась на спутнике → частичной копии нет', () async {
      await write(path, 'db');
      await write('$path-wal', 'wal');
      var n = 0;
      final base = await backup(
        copy: (from, to) async {
          if (n++ > 0) throw const FileSystemException('ENOSPC');
          await File(from).copy(to);
        },
      );
      expect(base, isNull);
      expect(names(), ['liza.sqlite', 'liza.sqlite-wal']);
    });

    test('восстановление после карантина: база на месте, копия цела', () async {
      await write(path, 'db-10');
      await write('$path-wal', 'wal-10');
      final base = (await backup())!;
      // Миграция испортила файл → карантин освободил путь.
      await write(path, 'broken');
      expect(await quarantine(), isTrue);

      expect(await restoreSchemaBackup(path, base), isTrue);

      expect(File(path).readAsStringSync(), 'db-10');
      expect(File('$path-wal').readAsStringSync(), 'wal-10');
      expect(File(base).existsSync(), isTrue);
    });

    test('восстановление второй раз не повторяется', () async {
      expect(await schemaRestoreAlreadyTried(path), isFalse);
      await markSchemaRestoreTried(path, tried: true);
      expect(await schemaRestoreAlreadyTried(path), isTrue);
      await markSchemaRestoreTried(path, tried: false);
      expect(await schemaRestoreAlreadyTried(path), isFalse);
    });

    test('нет копии → восстановления нет, путь пуст', () async {
      expect(await restoreSchemaBackup(path, '$path.pre-10-x'), isFalse);
      expect(File(path).existsSync(), isFalse);
    });

    test('первый синк / выход удаляют копии со спутниками; '
        'старше 30 дней — на старте', () async {
      await write(path, 'db');
      await write('$path-wal', 'wal');
      await backup();
      await deleteSchemaBackups(path);
      expect(names(), ['liza.sqlite', 'liza.sqlite-wal']);

      await backup();
      await pruneSchemaBackups(
        path,
        now: () => fixedNow.add(const Duration(days: 29)),
      );
      expect(names().where((n) => n.contains('.pre-')), hasLength(2));
      await pruneSchemaBackups(
        path,
        now: () => fixedNow.add(const Duration(days: 31)),
      );
      expect(names().where((n) => n.contains('.pre-')), isEmpty);
    });

    test('имена копий и маркеров не оканчиваются на .sqlite', () async {
      await write(path, 'db');
      await write('$path-wal', 'wal');
      await backup();
      await writeSchemaMarker(path, 11);
      await markSchemaRestoreTried(path, tried: true);
      expect(
        names().where((n) => n != 'liza.sqlite' && n.endsWith('.sqlite')),
        isEmpty,
      );
    });

    test('нет каталога — не бросает', () async {
      final ghost = '${dir.path}/nope/liza.sqlite';
      expect(await backupBeforeSchemaChange(ghost, sdkSchema: 11), isNull);
      await deleteSchemaBackups(ghost);
      await pruneSchemaBackups(ghost);
      expect(await readSchemaMarker(ghost), isNull);
    });
  });

  group('пароль пересоздан [ledger:RL-db-quarantine-not-delete]', () {
    test('AC:RL-db-quarantine-not-delete/15 все зашифрованные базы уходят в '
        'карантин сразу, открытая и пустая — на месте', () async {
      final second = '${dir.path}/Liza-1797610290131.sqlite';
      final plain = '${dir.path}/plain.sqlite';
      final empty = '${dir.path}/empty.sqlite';
      await write(path, 'encrypted-main');
      await write('$path-wal', 'wal');
      await write(second, 'encrypted-second');
      await write(plain, 'SQLite format 3\u0000rest');
      await write(empty, '');
      await bumpNotADatabaseStreak(path);
      final pre = await backupBeforeSchemaChange(path, sdkSchema: 11);

      await markDatabasesOrphaned(dir.path);
      final events = <DbStorageEvent>[];
      for (final db in [path, second, plain, empty]) {
        await quarantineOrphanedDatabase(db, onEvent: events.add);
      }

      expect(events, [
        DbStorageEvent.quarantineRekeyed,
        DbStorageEvent.quarantineRekeyed,
      ]);
      expect(File(path).existsSync(), isFalse);
      expect(File(second).existsSync(), isFalse);
      expect(File(plain).existsSync(), isTrue);
      expect(File(empty).existsSync(), isTrue);
      expect(names().where((n) => n.contains('.bak-')), hasLength(3));
      expect(await restoreSchemaBackup(path, pre!), isFalse);
      expect(names().where((n) => n.contains('.pre-')), isEmpty);
      expect(
        names().where((n) => n.contains('orphaned') || n.contains('notadb')),
        isEmpty,
      );

      // Новая база под тем же именем второй раз не уводится.
      await write(path, 'fresh');
      await quarantineOrphanedDatabase(path, onEvent: events.add);
      expect(File(path).existsSync(), isTrue);
      expect(events, hasLength(2));
    });

    test(
      'AC:RL-db-quarantine-not-delete/15 без пометки базу не трогаем',
      () async {
        await write(path, 'encrypted');
        await quarantineOrphanedDatabase(path);
        expect(names(), ['liza.sqlite']);
      },
    );
  });
}

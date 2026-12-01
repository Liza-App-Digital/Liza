// Страж реестра регрессии: ledger:RL-matrix-sdk-upgrade (см. tests/registry/).
//
// С2: SQLCipher собирает сам sqlite3 3.x (build hook, pubspec
// `hooks.user_defines.sqlite3.source: sqlcipher`), без sqlcipher_flutter_libs и
// dlopen-обходов. Host-тест грузит ту же библиотеку, что и приложение на macOS:
// `cipher_version` не пуст, файл зашифрован, чужой ключ даёт «file is not a
// database» — это несовместимость (файл не трогаем), а не порча. Без SQLCipher
// после ключа база не открывается (fail-closed).
// ignore_for_file: depend_on_referenced_packages

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:liza/utils/matrix_sdk_extensions/flutter_matrix_dart_sdk_database/cipher.dart';
import 'package:liza/utils/matrix_sdk_extensions/flutter_matrix_dart_sdk_database/db_file_guard.dart';

void main() {
  late Directory dir;
  late String path;
  final factory = createDatabaseFactoryFfi();

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('liza_sqlcipher_');
    path = '${dir.path}/liza.sqlite';
  });
  tearDown(() => dir.delete(recursive: true));

  Future<Database> open(String key) {
    final helper = SQfLiteEncryptionHelper(
      factory: factory,
      path: path,
      cipher: key,
    );
    return factory.openDatabase(
      path,
      options: OpenDatabaseOptions(
        singleInstance: false,
        onConfigure: (db) => applyLizaPragmaKey(helper, db),
      ),
    );
  }

  test('SQLCipher из hooks: cipher_version не пуст, файл зашифрован, '
      'тот же ключ открывает [AC:RL-matrix-sdk-upgrade/6]', () async {
    final db = await open('ключ-А');
    final version = await db.rawQuery('PRAGMA cipher_version');
    expect('${version.single.values.single}', startsWith('4.'));
    await db.execute('CREATE TABLE t (v TEXT)');
    await db.insert('t', {'v': 'секрет'});
    await db.close();

    final header = File(path).readAsBytesSync().take(15).toList();
    expect(String.fromCharCodes(header), isNot('SQLite format 3'));

    final again = await open('ключ-А');
    expect((await again.query('t')).single['v'], 'секрет');
    await again.close();
  });

  test('чужой ключ → «file is not a database» → файл не трогаем '
      '[AC:RL-matrix-sdk-upgrade/17]', () async {
    final db = await open('ключ-А');
    await db.execute('CREATE TABLE t (v TEXT)');
    await db.close();
    final size = File(path).lengthSync();

    Object? error;
    try {
      final wrong = await open('ключ-Б');
      await wrong.query('t');
      await wrong.close();
    } catch (e) {
      error = e;
    }

    expect(error, isNotNull);
    expect(isNotADatabaseError(error!), isTrue, reason: '$error');
    expect(
      decideOpenFailure(error, allowQuarantine: true, notADatabaseStreak: 1),
      OpenFailureAction.keepCipherIncompatible,
    );
    expect(File(path).lengthSync(), size);
  });

  test('после ключа cipher_version пуст → не открываем (fail-closed) '
      '[AC:RL-matrix-sdk-upgrade/17]', () async {
    final db = _PlainSqliteAfterKey();
    final helper = SQfLiteEncryptionHelper(
      factory: factory,
      path: path,
      cipher: 'ключ',
    );

    await expectLater(
      applyLizaPragmaKey(helper, db),
      throwsA(
        predicate<Object>(
          (e) =>
              isCipherUnavailableError(e) &&
              decideOpenFailure(e, allowQuarantine: true) ==
                  OpenFailureAction.keepCipherUnavailable,
        ),
      ),
    );
    expect(db.queries, contains('PRAGMA cipher_compatibility = 4'));
  });
}

/// До ключа отвечает как SQLCipher, после — как обычный sqlite.
class _PlainSqliteAfterKey implements Database {
  final queries = <String>[];
  var _keyed = false;

  @override
  Future<List<Map<String, Object?>>> rawQuery(
    String sql, [
    List<Object?>? arguments,
  ]) async {
    queries.add(sql);
    if (sql.startsWith('PRAGMA KEY')) {
      _keyed = true;
      return [
        {'ok': 'ok'},
      ];
    }
    if (sql.startsWith('PRAGMA cipher_version')) {
      return _keyed
          ? const []
          : [
              {'cipher_version': '4.10.0'},
            ];
    }
    return const [];
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

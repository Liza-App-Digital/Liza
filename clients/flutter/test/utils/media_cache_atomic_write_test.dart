// Кэш медиа пишется атомарно (LABA-3011).
// ledger:RL-media-cache-atomic-write
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:liza/utils/atomic_write.dart';
import 'package:liza/utils/matrix_sdk_extensions/flutter_matrix_dart_sdk_database/liza_sdk_database.dart';

void main() {
  setUpAll(sqfliteFfiInit);

  late Directory dir;
  setUp(() async => dir = await Directory.systemTemp.createTemp('cache'));
  tearDown(() => dir.delete(recursive: true));

  final bytes = Uint8List.fromList(List.generate(2048, (i) => i % 251));
  final mxc = Uri.parse('mxc://liza.local/AbC?width=1&height=2');

  Future<LizaSdkDatabase> open(Uri location) async => LizaSdkDatabase.init(
    'atomic',
    database: await databaseFactoryFfi.openDatabase(inMemoryDatabasePath),
    fileStorageLocation: location,
  );

  test(
    'AC:RL-media-cache-atomic-write/1 своя запись читается SDK-шным getFile, '
    'временных файлов не остаётся',
    () async {
      final db = await open(dir.uri);
      await db.storeFile(mxc, bytes, 0);
      expect(await db.getFile(mxc), bytes);
      expect(dir.listSync().where((f) => f.path.endsWith('.part')), isEmpty);
      await db.close();
    },
  );

  test('AC:RL-media-cache-atomic-write/2 сбой записи не роняет операцию и не '
      'оставляет файла', () async {
    final db = await open(Directory('${dir.path}/нет/такого').uri);
    await db.storeFile(mxc, bytes, 0);
    expect(await db.getFile(mxc), isNull);
    await db.close();
  });

  test('AC:RL-media-cache-atomic-write/3 неудачная замена сохраняет прежний '
      'файл', () async {
    // Переименование поверх непустого каталога падает на всех платформах.
    final target = Directory('${dir.path}/занято')..createSync();
    File('${target.path}/x').writeAsStringSync('x');
    await expectLater(
      writeFileAtomically(File(target.path), bytes),
      throwsA(isA<FileSystemException>()),
    );
    expect(File('${target.path}/x').readAsStringSync(), 'x');
    expect(dir.listSync().where((f) => f.path.endsWith('.part')), isEmpty);
  });
}

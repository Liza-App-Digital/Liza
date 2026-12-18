// Android «Сохранить» отдаёт в канал путь, а не байты (LABA-3011).
// ledger:RL-android-file-save-streaming
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/utils/android_file_save.dart';
import 'package:liza/utils/matrix_sdk_extensions/matrix_file_extension.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tmp;
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  setUp(() async => tmp = await Directory.systemTemp.createTemp('save'));
  tearDown(() async {
    messenger.setMockMethodCallHandler(androidFileSaveChannel, null);
    await tmp.delete(recursive: true);
  });

  Iterable<File> leftovers() => tmp.listSync(recursive: true).whereType<File>();

  final bytes = Uint8List.fromList(List.generate(4096, (i) => i % 251));

  test('AC:RL-android-file-save-streaming/2 в канал уходит путь к файлу '
      'с теми же байтами', () async {
    MethodCall? seen;
    Uint8List? onDisk;
    final stages = <String>[];
    messenger.setMockMethodCallHandler(androidFileSaveChannel, (call) async {
      seen = call;
      onDisk = File(call.arguments['path'] as String).readAsBytesSync();
      return 'doc.bin';
    });
    final name = await saveViaAndroidDocument(
      bytes,
      'doc.bin',
      'application/octet-stream',
      tmpRoot: tmp,
      onStage: stages.add,
    );
    expect(name, 'doc.bin');
    expect((seen!.arguments as Map).keys.toSet(), {'path', 'name', 'mime'});
    expect(onDisk, bytes);
    expect(stages, ['write', 'dialog']);
    expect(leftovers(), isEmpty);
  });

  test(
    'AC:RL-android-file-save-streaming/3 отмена: null и без временного файла',
    () async {
      messenger.setMockMethodCallHandler(
        androidFileSaveChannel,
        (_) async => null,
      );
      expect(
        await saveViaAndroidDocument(bytes, 'a', 'b/c', tmpRoot: tmp),
        isNull,
      );
      expect(leftovers(), isEmpty);
    },
  );

  test('AC:RL-android-file-save-streaming/4 отказ записи пробрасывается, '
      'временный файл удалён', () async {
    messenger.setMockMethodCallHandler(
      androidFileSaveChannel,
      (_) async => throw PlatformException(code: 'write_failed'),
    );
    await expectLater(
      saveViaAndroidDocument(bytes, 'a', 'b/c', tmpRoot: tmp),
      throwsA(isA<PlatformException>()),
    );
    expect(leftovers(), isEmpty);
  });

  test('AC:RL-android-file-save-streaming/2 на Android не зовётся file_picker '
      'с байтами', () {
    final source = File(
      'lib/utils/matrix_sdk_extensions/matrix_file_extension.dart',
    ).readAsStringSync();
    final android = source.indexOf('return saveViaAndroidDocument(');
    final picker = source.indexOf('FilePicker.platform.saveFile(');
    expect(android, greaterThan(0));
    expect(android, lessThan(picker));
    expect(source.substring(0, android), contains('Platform.isAndroid'));
    final native = File(
      'android/app/src/main/kotlin/com/prodamus/laba/liza/android/MainActivity.kt',
    ).readAsStringSync();
    expect(native, contains('it.copyTo(out, 64 * 1024)'));
    expect(native, contains('DocumentsContract.deleteDocument'));
    expect(native, contains('super.onActivityResult'));
  });

  test('AC:RL-android-file-save-streaming/6 имя без пути не называется '
      'папкой', () async {
    final l10n = await L10n.delegate.load(const Locale('ru'));
    expect(savedFileMessage(l10n, 'probe.bin'), 'Файл сохранён: probe.bin');
    expect(savedFileMessage(l10n, '/a/b.bin'), 'Файл сохранён в /a/b.bin');
    expect(savedFileMessage(l10n, r'C:\a\b.bin'), contains('сохранён в'));
  });
}

import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

const androidFileSaveChannel = MethodChannel('liza/file_save');

const _staleAfter = Duration(hours: 1);

/// Android «Сохранить как» без передачи байтов в нативный слой (LABA-3011).
///
/// `FilePicker.saveFile(bytes:)` кладёт весь файл в Java-кучу одним массивом —
/// на большом вложении это `OutOfMemoryError`, который Dart поймать не может.
/// Здесь файл пишется во временный каталог, а в канал уходит только путь:
/// нативная сторона копирует его потоком в выбранный документ.
///
/// Возвращает имя сохранённого документа, `null` — пользователь отменил диалог.
Future<String?> saveViaAndroidDocument(
  Uint8List bytes,
  String name,
  String mime, {
  void Function(String stage)? onStage,
  @visibleForTesting Directory? tmpRoot,
}) async {
  final root = Directory(
    p.join((tmpRoot ?? await getTemporaryDirectory()).path, 'save_outbox'),
  );
  await root.create(recursive: true);
  await _dropStale(root);
  // Свой подкаталог на вызов: соседнее сохранение не должно стереть наш файл.
  final dir = await root.createTemp('s');
  try {
    onStage?.call('write');
    final tmp = File(p.join(dir.path, name));
    await tmp.writeAsBytes(bytes, flush: true);
    onStage?.call('dialog');
    return await androidFileSaveChannel.invokeMethod<String>('saveFromPath', {
      'path': tmp.path,
      'name': name,
      'mime': mime,
    });
  } finally {
    try {
      await dir.delete(recursive: true);
    } catch (_) {}
  }
}

/// Остатки от убитого во время диалога процесса.
Future<void> _dropStale(Directory root) async {
  final limit = DateTime.now().subtract(_staleAfter);
  try {
    await for (final entry in root.list()) {
      if ((await entry.stat()).modified.isBefore(limit)) {
        await entry.delete(recursive: true);
      }
    }
  } catch (_) {}
}

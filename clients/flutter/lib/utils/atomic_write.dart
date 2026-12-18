import 'dart:io';
import 'dart:typed_data';

int _partSeq = 0;

/// Пишет файл через временный сосед и переименование: по пути [file] лежит
/// либо прежнее содержимое, либо новое целиком. Прямая запись после смерти
/// процесса или на заполненном диске оставляла обрубок, а кэш считал его
/// готовым — «не открывается только у меня» (LABA-3011).
Future<void> writeFileAtomically(File file, Uint8List bytes) async {
  // Имя соседа не зависит от имени цели: длинное имя плюс суффикс не влезало в
  // предел файловой системы.
  final part = File('${file.parent.path}/.${pid}_${_partSeq++}.part');
  try {
    await part.writeAsBytes(bytes, flush: true);
    await part.rename(file.path);
  } catch (_) {
    try {
      await part.delete();
    } catch (_) {}
    rethrow;
  }
}

/// Путь файла кэша SDK: копия приватного `DatabaseFileStorage._getFileFromMxc`
/// (matrix 18). Расхождение ловит страж записи через свой `storeFile` и чтения
/// через SDK-шный `getFile`.
String mediaCacheFileName(Uri mxcUri) {
  final host = mxcUri.host.replaceAll('.', '_');
  final path = mxcUri.pathSegments.join('_');
  final query = mxcUri.queryParameters.entries
      .map((entry) => '${entry.key}${entry.value}')
      .join('_');
  return '${host}_${path}_$query';
}

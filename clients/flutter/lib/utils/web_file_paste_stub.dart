import 'package:cross_file/cross_file.dart';

/// Вне Web вставку ведёт `Clipboard`/`Pasteboard`.
void Function() listenWebFilePaste({
  required bool Function() enabled,
  required void Function(List<XFile> files) onFiles,
}) => () {};

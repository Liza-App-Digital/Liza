import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import 'package:matrix/matrix.dart';
import 'package:open_app_file/open_app_file.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'package:liza/utils/fluid_page.dart';
import 'package:liza/utils/matrix_sdk_extensions/matrix_file_extension.dart';

String _safePageFileName(Event event) {
  final raw = event.content['filename'];
  final fallback = raw is String && raw.trim().isNotEmpty
      ? p.basename(raw.trim())
      : 'page.html';
  final clean = fallback.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');
  if (clean.isEmpty) return 'page.html';
  return clean.toLowerCase().endsWith('.html') ||
          clean.toLowerCase().endsWith('.htm')
      ? clean
      : '$clean.html';
}

String _safePageTmpKey(Event event) {
  final sha = fluidPageSha256(event);
  return (sha ?? event.eventId).replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '_');
}

/// Сохранить проверенные байты HTML-страницы через системный диалог / share sheet.
/// При `protect_content == true` ничего не делает.
Future<bool> exportFluidPageHtml(
  Event event,
  BuildContext context, {
  Future<Uint8List> Function(Event event)? download,
}) async {
  if (fluidPageProtectContent(event)) return false;
  final bytes = await loadFluidPageBytes(event, download: download);
  if (!context.mounted) return false;
  final file = MatrixFile(
    bytes: bytes,
    name: _safePageFileName(event),
    mimeType: 'text/html',
  );
  file.save(context);
  return true;
}

/// Сохранить проверенные байты HTML-страницы во временный файл и открыть в
/// системном браузере (вне Web). При `protect_content == true` ничего не делает.
Future<bool> openFluidPageInBrowser(
  Event event, {
  Future<Uint8List> Function(Event event)? download,
}) async {
  if (kIsWeb || fluidPageProtectContent(event)) return false;
  final bytes = await loadFluidPageBytes(event, download: download);
  final tmpDir = await getTemporaryDirectory();
  final dir = Directory(
    p.join(tmpDir.path, 'fluid_pages', _safePageTmpKey(event)),
  );
  await dir.create(recursive: true);
  final tmpFile = File(p.join(dir.path, _safePageFileName(event)));
  await tmpFile.writeAsBytes(bytes, flush: true);
  if (Platform.isMacOS) {
    await Process.run('open', [tmpFile.path]);
  } else {
    await OpenAppFile.open(tmpFile.path);
  }
  return true;
}

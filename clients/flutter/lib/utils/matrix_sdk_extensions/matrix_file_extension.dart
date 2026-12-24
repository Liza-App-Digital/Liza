import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import 'package:file_picker/file_picker.dart';
import 'package:matrix/matrix.dart';
import 'package:mime/mime.dart';
import 'package:path/path.dart' as p;
import 'package:share_plus/share_plus.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/utils/android_file_save.dart';
import 'package:liza/utils/file_download_helper.dart';
import 'package:liza/utils/media_download_journey.dart';
import 'package:liza/utils/object_url.dart';
import 'package:liza/utils/size_string.dart';
import 'package:liza/widgets/app_toast.dart';

/// Достоверный mime-тип скачанного вложения.
///
/// SDK определяет mime по magic-байтам только когда в событии `info.mimetype`
/// ОТСУТСТВУЕТ (см. `MatrixFile`-конструктор: снифф идёт лишь для пустого mime).
/// Если отправитель — мост/бот — явно проставил `application/octet-stream`,
/// конструктор сохраняет эту заглушку и байты НЕ смотрит, поэтому настоящий
/// PNG/JPEG доезжает как octet-stream. Здесь пересниффиваем содержимое, но
/// только когда явного типа нет: валидный mime из события не перетираем.
/// package:mime сначала матчит magic-числа, потом расширение имени.
String _resolveMimeType(MatrixFile file) {
  final declared = file.mimeType;
  if (declared.isNotEmpty && declared != 'application/octet-stream') {
    return declared;
  }
  // headerBytes: package:mime читает лишь первые ~16 байт (длина самой длинной
  // сигнатуры), полный буфер не сканируется. Пустые/короткие bytes → null.
  return lookupMimeType('', headerBytes: file.bytes) ??
      _sniffMissingMagic(file.bytes) ??
      declared;
}

/// Форматы, которых НЕТ в magic-таблице package:mime, но которые реально
/// прилетают в чат. Реальный кейс (2026-07-17): картинка из буфера Windows
/// приходит как BMP без имени и без `info.mimetype`; package:mime знает `bmp`
/// только по расширению, поэтому снифф по содержимому его не ловит.
String? _sniffMissingMagic(List<int> bytes) {
  // BMP: сигнатура «BM» (0x42 0x4D) в первых двух байтах.
  if (bytes.length >= 2 && bytes[0] == 0x42 && bytes[1] == 0x4D) {
    return 'image/bmp';
  }
  return null;
}

/// Имя для диалога «Сохранить как», гарантированно непустое и с расширением.
///
/// Полученные изображения часто приходят без имени: у отправителя вставка из
/// буфера обмена / скриншот даёт пустой `filename` в Matrix-событии, а имя вида
/// `.jpg` — это пустой base с одним расширением. В обоих случаях macOS
/// NSSavePanel показывает пустое поле имени (file_picker кладёт `fileName`
/// в `nameFieldStringValue` как есть). Здесь достраиваем осмысленное имя:
/// корректное оставляем как есть, при пустом base генерируем
/// `<тип>_<timestamp>.<ext>`. Тип и расширение берём из [_resolveMimeType]
/// (mime события, а при заглушке octet-stream — снифф по байтам).
/// Символы, недопустимые в имени файла хотя бы на одной платформе, заменяем на
/// `_` — так же поступает Chrome при скачивании. Главный из них «:» (заявка
/// №51): на Web `package:path` работает в url-контексте и читает его как схему
/// URL, `extension('… 09:33 … .txt')` там пустой, и file_picker отказывался
/// сохранять; на Windows «:» в имени не допускается вовсе. Чистим ПОСЛЕ
/// basename, иначе `../../secret` превратился бы в `.._.._secret`.
/// [now] инъектируется в тестах ради детерминизма.
String safeSaveFileName(MatrixFile file, {DateTime? now}) {
  final raw = _fitNameBytes(
    p
        .basename(file.name)
        .trim()
        .replaceAll(RegExp(r'[:/\\*?"<>|\x00-\x1f]'), '_'),
  );
  final lastDot = raw.lastIndexOf('.');
  final base = lastDot > 0
      ? raw.substring(0, lastDot)
      : (lastDot == 0 ? '' : raw);
  final currentExt = lastDot >= 0 ? raw.substring(lastDot + 1) : '';
  // `application/octet-stream` — заглушка для неизвестного типа; для неё
  // extensionFromMime вернул бы бессмысленное «.so», поэтому считаем расширение
  // неизвестным. Тип для скачанного вложения определяем по mime, а не по
  // Dart-классу: downloadAndDecryptAttachment всегда отдаёт базовый MatrixFile.
  final mime = _resolveMimeType(file);
  final mimeExt = mime == 'application/octet-stream'
      ? null
      : extensionFromMime(mime);

  if (base.isEmpty) {
    final prefix = mime.startsWith('image/')
        ? 'image'
        : mime.startsWith('video/')
        ? 'video'
        : mime.startsWith('audio/')
        ? 'audio'
        : 'file';
    final ext = mimeExt ?? (currentExt.isNotEmpty ? currentExt : null);
    final ts = _saveFileTimestamp(now ?? DateTime.now());
    return ext == null ? '${prefix}_$ts' : '${prefix}_$ts.$ext';
  }
  if (currentExt.isEmpty && mimeExt != null) {
    // Имя с хвостовой точкой (`report.`) уже несёт разделитель — иначе вышло бы
    // `report..png`.
    final sep = raw.endsWith('.') ? '' : '.';
    return '$raw$sep$mimeExt';
  }
  return raw;
}

/// Имя уходит и в локальный временный файл, а там предел — 255 БАЙТ (не букв):
/// длинное кириллическое имя не записывалось (`ENAMETOOLONG`). Запас оставлен
/// под префиксы и расширение, которые добавляют вызывающие.
const _maxNameBytes = 200;

String _fitNameBytes(String name) {
  if (utf8.encode(name).length <= _maxNameBytes) return name;
  final dot = name.lastIndexOf('.');
  final ext = dot > 0 && name.length - dot <= 16 ? name.substring(dot) : '';
  final base = StringBuffer();
  var bytes = utf8.encode(ext).length;
  for (final rune in name.substring(0, name.length - ext.length).runes) {
    final char = String.fromCharCode(rune);
    bytes += utf8.encode(char).length;
    if (bytes > _maxNameBytes) break;
    base.write(char);
  }
  return '$base$ext';
}

/// Прямоугольник-источник для листа «Поделиться» на iPad:
/// https://github.com/fluttercommunity/plus_plugins/tree/main/packages/share_plus/share_plus#ipad
Rect? sharePositionOrigin(BuildContext context) {
  final box = context.findRenderObject() as RenderBox?;
  return box == null ? null : box.localToGlobal(Offset.zero) & box.size;
}

String _saveFileTimestamp(DateTime dt) {
  String two(int n) => n.toString().padLeft(2, '0');
  return '${dt.year}${two(dt.month)}${two(dt.day)}_'
      '${two(dt.hour)}${two(dt.minute)}${two(dt.second)}';
}

/// Системный диалог Android отдаёт только имя документа, а не путь: «сохранён
/// в probe.bin» читалось бы как имя папки.
String savedFileMessage(L10n l10n, String saved) =>
    saved.contains('/') || saved.contains(r'\')
    ? l10n.fileHasBeenSavedAt(saved)
    : l10n.fileSavedNamed(saved);

extension MatrixFileExtension on MatrixFile {
  /// Сохраняет файл на диск, возвращает итоговый путь (`null` — пользователь
  /// отменил диалог). Если [directory] задан — пишет туда без диалога
  /// (авто-сохранение в «Загрузки»/настроенную папку на desktop); иначе
  /// открывает системный диалог «Сохранить как» (web — прямая загрузка
  /// браузером). Снэкбар не показывает — это забота вызывающего (чтобы при
  /// пакетном скачивании не сыпать по уведомлению на файл).
  Future<String?> saveToDisk(
    L10n l10n, {
    Directory? directory,
    void Function(String stage)? onStage,
  }) async {
    final fileName = safeSaveFileName(this);
    if (directory != null) {
      onStage?.call('write');
      try {
        return await writeToDownloadDirectory(directory, fileName, bytes);
      } on FileSystemException catch (e) {
        // Песочница macOS: без entitlement на каталог прямая запись запрещена
        // (FileSystemException). Не роняем скачивание — откатываемся на
        // системный диалог «Сохранить как», где доступ выдаёт сам пользователь.
        Logs().w('Direct save to ${directory.path} failed, using dialog', e);
      }
    }
    // Web скачиваем сами: file_picker на Web отказывается сохранять файл без
    // расширения и пустой файл, а диалога «Сохранить как» в браузере всё равно
    // нет. Путь браузер не сообщает — возвращаем null, как и file_picker.
    if (kIsWeb) {
      downloadBytes(fileName, bytes, _resolveMimeType(this));
      return null;
    }
    if (!kIsWeb && Platform.isAndroid) {
      return saveViaAndroidDocument(
        bytes,
        fileName,
        _resolveMimeType(this),
        onStage: onStage,
      );
    }
    // Одного `fileName` мало: с FileType.any NSSavePanel только подставляет имя
    // по умолчанию, но не удерживает расширение (сотрёшь — сохранит без него).
    // FileType.custom + allowedExtensions заставляет панель закрепить расширение.
    // allowedExtensions валиден только с FileType.custom и обязан быть непустым.
    final ext = p.posix.extension(fileName).replaceFirst('.', '');
    onStage?.call('dialog');
    return FilePicker.platform.saveFile(
      dialogTitle: l10n.saveFile,
      fileName: fileName,
      type: ext.isEmpty ? filePickerFileType : FileType.custom,
      allowedExtensions: ext.isEmpty ? null : [ext],
      bytes: bytes,
    );
  }

  /// Messenger и тексты берутся синхронно, до первого `await`: виджет, с
  /// которого нажали, может исчезнуть, пока файл сохраняется.
  Future<FileActionResult> save(
    BuildContext context, {
    void Function(String stage)? onStage,
  }) => saveWith(
    ScaffoldMessenger.of(context),
    L10n.of(context),
    onStage: onStage,
    overlay: Overlay.maybeOf(context, rootOverlay: true),
  );

  Future<FileActionResult> saveWith(
    ScaffoldMessengerState scaffoldMessenger,
    L10n l10n, {
    void Function(String stage)? onStage,
    OverlayState? overlay,
  }) async {
    // Одиночное скачивание — всегда системный диалог «Сохранить как»
    // (directory: null). Пакетное скачивание (LABA-2202) отдельно вызывает
    // saveToDisk с директорией для тихого сохранения в «Загрузки».
    final String? downloadPath;
    try {
      downloadPath = await saveToDisk(l10n, onStage: onStage);
    } catch (e, s) {
      // Результат `save` часто никто не ждёт: без catch исключение ушло бы в
      // zone, и пользователь не увидел бы ничего (заявка №51).
      Logs().e('Failed to save file', e, s);
      showAppToastFromHost(
        overlay: overlay,
        fallbackMessenger: scaffoldMessenger,
        message: l10n.fileSaveFailed,
        tone: AppToastTone.error,
      );
      return FileActionResult.failed('write', e);
    }
    // На Web путь неизвестен всегда — это не отмена.
    if (downloadPath == null) {
      return kIsWeb
          ? const FileActionResult.ok()
          : const FileActionResult.canceled();
    }

    showAppToastFromHost(
      overlay: overlay,
      fallbackMessenger: scaffoldMessenger,
      message: savedFileMessage(l10n, downloadPath),
      tone: AppToastTone.success,
    );
    return const FileActionResult.ok();
  }

  FileType get filePickerFileType {
    if (this is MatrixImageFile) return FileType.image;
    if (this is MatrixAudioFile) return FileType.audio;
    if (this is MatrixVideoFile) return FileType.video;
    return FileType.any;
  }

  Future<FileActionResult> share(BuildContext context) => shareWith(
    ScaffoldMessenger.of(context),
    L10n.of(context),
    sharePositionOrigin(context),
    overlay: Overlay.maybeOf(context, rootOverlay: true),
  );

  Future<FileActionResult> shareWith(
    ScaffoldMessengerState scaffoldMessenger,
    L10n l10n,
    Rect? origin, {
    OverlayState? overlay,
  }) async {
    // `XFile.fromData` на IO игнорирует `name`, и получатель видит случайное
    // имя — задаём его через fileNameOverrides.
    final fileName = safeSaveFileName(this);
    try {
      final result = await SharePlus.instance.share(
        ShareParams(
          files: [XFile.fromData(bytes, name: fileName, mimeType: mimeType)],
          fileNameOverrides: [fileName],
          sharePositionOrigin: origin,
        ),
      );
      // `unavailable` — система не сообщила исход: успехом не считаем.
      return result.status == ShareResultStatus.success
          ? const FileActionResult.ok()
          : const FileActionResult.canceled();
    } catch (e, s) {
      Logs().e('Failed to share file', e, s);
      showAppToastFromHost(
        overlay: overlay,
        fallbackMessenger: scaffoldMessenger,
        message: l10n.oopsSomethingWentWrong,
        tone: AppToastTone.error,
      );
      return FileActionResult.failed('handoff', e);
    }
  }

  /// MIME передаём явно: без него конструктор SDK сниффит magic-байты, а
  /// `mime` 2.0.0 маппит EBML-заголовок (WebM/MKV) в несуществующий
  /// `audio/weba` — видео уходило `m.video` с аудио-MIME (заявка №57).
  MatrixFile get detectFileType {
    if (msgType == MessageTypes.Image) {
      return MatrixImageFile(bytes: bytes, name: name, mimeType: mimeType);
    }
    if (msgType == MessageTypes.Video) {
      return MatrixVideoFile(bytes: bytes, name: name, mimeType: mimeType);
    }
    if (msgType == MessageTypes.Audio) {
      return MatrixAudioFile(bytes: bytes, name: name, mimeType: mimeType);
    }
    return this;
  }

  String get sizeString => size.sizeString;
}

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import 'package:matrix/matrix.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/utils/monitoring.dart';
import 'package:liza/widgets/app_toast.dart';
import 'package:liza/utils/clipboard_safe.dart';
import 'package:liza/widgets/copy_toast.dart';

/// Persistent file logger that captures all [Logs] output events
/// and writes them to a rotating log file on disk.
///
/// Uses a [StringBuffer] + periodic sync writes instead of [IOSink] to avoid
/// "Bad state: StreamSink is bound to a stream" errors when log() is called
/// from zone error handlers while a flush is in progress.
class FileLogger {
  FileLogger._();
  static final FileLogger instance = FileLogger._();

  static const int _maxFileSizeBytes = 5 * 1024 * 1024; // 5 MB
  static const int _maxPendingBytes = 2 * 1024 * 1024; // 2 MB cap on async queue
  static const String _logFileName = 'liza.log';
  static const String _oldLogFileName = 'liza.old.log';

  File? _logFile;
  File? _oldLogFile;

  /// Mirror in user-visible documents directory so testers can retrieve
  /// the log from the Files app even when the UI is broken.
  File? _docsLogFile;

  final StringBuffer _buffer = StringBuffer();
  int _bufferedBytesEstimate = 0;
  bool _initialized = false;
  int _lastFlushedIndex = 0;
  int _pendingWriteBytes = 0;
  int _bytesSinceRotateCheck = 0;
  Future<void> _writeChain = Future<void>.value();
  Timer? _drainTimer;

  /// Initialize the file logger. Safe to call multiple times.
  Future<void> init() async {
    if (_initialized || kIsWeb) return;
    try {
      final dir = await getApplicationSupportDirectory();
      _logFile = File('${dir.path}/$_logFileName');
      _oldLogFile = File('${dir.path}/$_oldLogFileName');
      await _rotateIfNeeded();

      // Also set up documents directory mirror for Files app access
      try {
        final docsDir = await getApplicationDocumentsDirectory();
        _docsLogFile = File('${docsDir.path}/$_logFileName');
        await _rotateDocsIfNeeded();
      } catch (e) {
        debugPrint('FileLogger: documents directory mirror failed: $e');
      }

      _initialized = true;

      final now = DateTime.now().toIso8601String();
      _buffer.writeln('\n=== Session started at $now ===\n');

      // Periodically drain the buffer to disk asynchronously (no UI-isolate
      // sync fsync: LABA-3370).
      _drainTimer?.cancel();
      _drainTimer = Timer.periodic(
        const Duration(seconds: 2),
        (_) => unawaited(_drainBufferAsync()),
      );
    } catch (e) {
      debugPrint('FileLogger init failed: $e');
    }
  }

  /// Инициализация для хост-тестов поверх конкретных файлов без path_provider.
  @visibleForTesting
  void initForTest({required File logFile, File? oldLogFile, File? docsLogFile}) {
    _drainTimer?.cancel();
    _drainTimer = null;
    _logFile = logFile;
    _oldLogFile = oldLogFile;
    _docsLogFile = docsLogFile;
    _buffer.clear();
    _bufferedBytesEstimate = 0;
    _pendingWriteBytes = 0;
    _bytesSinceRotateCheck = 0;
    _writeChain = Future<void>.value();
    _lastFlushedIndex = Logs().outputEvents.length;
    _initialized = true;
  }

  @visibleForTesting
  Future<void> resetForTest() async {
    _drainTimer?.cancel();
    _drainTimer = null;
    await _writeChain;
    _initialized = false;
    _logFile = null;
    _oldLogFile = null;
    _docsLogFile = null;
    _buffer.clear();
    _bufferedBytesEstimate = 0;
    _pendingWriteBytes = 0;
    _bytesSinceRotateCheck = 0;
    _writeChain = Future<void>.value();
    _lastFlushedIndex = 0;
  }

  /// Collect new SDK log events into the buffer.
  void _collectSdkLogs() {
    final events = Logs().outputEvents;
    if (_lastFlushedIndex >= events.length) return;
    for (var i = _lastFlushedIndex; i < events.length; i++) {
      final event = events[i];
      _formatLogEvent(event);
      // Мост в мониторинг: ошибки SDK, что не доходят до глобальных хендлеров
      // (sync, decrypt, парсинг). Monitoring сам фильтрует сеть/дубли/троттл.
      if (event.level == Level.error || event.level == Level.wtf) {
        Monitoring.captureSdkError(
          event.exception,
          event.stackTrace,
          event.title,
        );
      }
    }
    _lastFlushedIndex = events.length;
  }

  void _appendLineToBuffer(String line) {
    // Оценка UTF-8 (верхняя граница ~3 байта на UTF-16 code unit для кириллицы)
    // защищает `_buffer` от неограниченного роста ещё до вызова `_drainBufferAsync`.
    final estimate = line.length * 3;
    if (_bufferedBytesEstimate + estimate > _maxPendingBytes) {
      return;
    }
    _buffer.write(line);
    _bufferedBytesEstimate += estimate;
  }

  void _formatLogEvent(LogEvent event) {
    final timestamp = DateTime.now().toIso8601String();
    final level = event.level.toString().split('.').last.toUpperCase();
    final sb = StringBuffer('[$timestamp] [$level] ${event.title}');
    if (event.exception != null) {
      sb.write(' - ${event.exception}');
    }
    if (event.stackTrace != null) {
      sb.write('\n${event.stackTrace}');
    }
    sb.writeln();
    _appendLineToBuffer(sb.toString());
  }

  /// Write a custom log line directly (for uncaught errors outside SDK).
  void log(String level, String message, [Object? error, StackTrace? stack]) {
    if (!_initialized) return;
    final timestamp = DateTime.now().toIso8601String();
    final sb = StringBuffer('[$timestamp] [$level] $message');
    if (error != null) sb.write(' - $error');
    if (stack != null) sb.write('\n$stack');
    sb.writeln();
    _appendLineToBuffer(sb.toString());
  }

  /// Асинхронный последовательный сброс буфера на диск без синхронного
  /// `fsync` на UI-изоляте (LABA-3370). Текущая порция отделяется до `await`,
  /// квота считается в реальных UTF-8 байтах (кириллица = 2 байта/символ),
  /// ошибки основного файла и зеркала изолированы, ротация и чтение логов
  /// сериализуются через `_writeChain`.
  Future<void> _drainBufferAsync() {
    if (!_initialized) return _writeChain;
    _collectSdkLogs();
    if (_buffer.isEmpty) return _writeChain;

    final data = _buffer.toString();
    _buffer.clear();
    _bufferedBytesEstimate = 0;
    final bytes = utf8.encode(data);
    final chunkBytes = bytes.length;
    if (_pendingWriteBytes + chunkBytes > _maxPendingBytes) {
      // Переполнение очереди при экстремально медленном диске: отбрасываем
      // самую свежую порцию вместо неограниченного роста памяти.
      debugPrint(
        'FileLogger: write queue cap reached ($_pendingWriteBytes bytes), dropping $chunkBytes bytes',
      );
      return _writeChain;
    }
    _pendingWriteBytes += chunkBytes;
    final primary = _logFile;
    final docs = _docsLogFile;
    _writeChain = _writeChain.then((_) async {
      try {
        _bytesSinceRotateCheck += chunkBytes;
        final shouldCheckRotate = _bytesSinceRotateCheck >= 64 * 1024;
        if (shouldCheckRotate) _bytesSinceRotateCheck = 0;
        // Пишем основной файл и зеркало независимо: отказ одного (disk full /
        // Windows lock errno=32) не должен терять запись во второй (P-15).
        if (primary != null) {
          try {
            if (shouldCheckRotate) await _rotateIfNeeded();
            await primary.writeAsBytes(bytes, mode: FileMode.append);
          } catch (e) {
            debugPrint('FileLogger primary drain failed: $e');
          }
        }
        if (docs != null) {
          try {
            if (shouldCheckRotate) await _rotateDocsIfNeeded();
            await docs.writeAsBytes(bytes, mode: FileMode.append);
          } catch (e) {
            debugPrint('FileLogger docs drain failed: $e');
          }
        }
      } finally {
        _pendingWriteBytes = (_pendingWriteBytes - chunkBytes).clamp(
          0,
          _maxPendingBytes * 2,
        );
      }
    });
    return _writeChain;
  }

  /// Дождаться сброса накопленных записей на диск (для тестов и экспорта).
  Future<void> flush() => _drainBufferAsync();

  Future<void> _rotateIfNeeded() async {
    if (_logFile == null) return;
    if (!await _logFile!.exists()) return;
    final size = await _logFile!.length();
    if (size > _maxFileSizeBytes) {
      if (await _oldLogFile!.exists()) {
        await _oldLogFile!.delete();
      }
      await _logFile!.rename(_oldLogFile!.path);
    }
  }

  Future<void> _rotateDocsIfNeeded() async {
    if (_docsLogFile == null) return;
    if (!await _docsLogFile!.exists()) return;
    final size = await _docsLogFile!.length();
    if (size > _maxFileSizeBytes) {
      await _docsLogFile!.delete();
    }
  }

  /// Лог-файлы (старый + текущий) как [XFile] для отправки.
  ///
  /// Источник — те же файлы, что и [readLogsText]; буфер сбрасывается перед
  /// чтением, чтобы попали последние записи. Пустой список — логов ещё нет.
  Future<List<XFile>> logXFiles() async {
    if (!_initialized || _logFile == null) return const [];
    // Drain any pending logs before sharing and wait for async writes.
    await _drainBufferAsync();

    final files = <XFile>[];
    if (_oldLogFile != null && await _oldLogFile!.exists()) {
      files.add(XFile(_oldLogFile!.path, mimeType: 'text/plain'));
    }
    if (await _logFile!.exists()) {
      files.add(XFile(_logFile!.path, mimeType: 'text/plain'));
    }
    return files;
  }

  /// Share log files via the system share sheet.
  Future<void> shareLogs(BuildContext context) async {
    final files = await logXFiles();
    if (files.isEmpty) return;

    final box = context.findRenderObject() as RenderBox?;
    await SharePlus.instance.share(
      ShareParams(
        files: files,
        sharePositionOrigin: box == null
            ? null
            : box.localToGlobal(Offset.zero) & box.size,
      ),
    );
  }

  /// Полный текст логов (старый + текущий файл), хронологически.
  ///
  /// Источник — ФАЙЛ, а не [Logs.outputEvents]: файл хранит всю историю
  /// (прошлые сессии, маркеры `=== Session started ===`, uncaught-ошибки),
  /// тогда как `outputEvents` — только текущая сессия в памяти.
  Future<String> readLogsText() async {
    if (!_initialized) return '';
    // Сбросить буфер перед чтением — иначе потеряем последние ~2с записей.
    await _drainBufferAsync();
    final parts = <String>[];
    if (_oldLogFile != null && await _oldLogFile!.exists()) {
      parts.add(await _oldLogFile!.readAsString());
    }
    if (_logFile != null && await _logFile!.exists()) {
      parts.add(await _logFile!.readAsString());
    }
    return parts.join('\n');
  }

  /// Хвост журнала не длиннее [maxBytes] байт: конец `liza.log`, а если он
  /// короче — добор концом `liza.old.log`. Читаем только хвост через
  /// [RandomAccessFile] (файл до 5 МБ, весь в память не тянем) и режем по
  /// границе строки, чтобы не начать с середины UTF-8 или стектрейса.
  Future<String> tailText(int maxBytes) async {
    final current = _logFile;
    if (!_initialized || current == null || maxBytes <= 0) return '';
    await _drainBufferAsync();
    final tail = await _tailBytes(current, maxBytes);
    var bytes = tail.bytes;
    var cut = tail.cut;
    final old = _oldLogFile;
    if (bytes.length < maxBytes && old != null) {
      final head = await _tailBytes(old, maxBytes - bytes.length);
      if (head.bytes.isNotEmpty) {
        bytes = [...head.bytes, 10, ...bytes];
        cut = head.cut;
      }
    }
    return logTailText(bytes, cut: cut);
  }

  static Future<({List<int> bytes, bool cut})> _tailBytes(
    File file,
    int maxBytes,
  ) async {
    if (!await file.exists()) return (bytes: const <int>[], cut: false);
    final raf = await file.open();
    try {
      final length = await raf.length();
      final start = length > maxBytes ? length - maxBytes : 0;
      await raf.setPosition(start);
      return (bytes: await raf.read(length - start), cut: start > 0);
    } finally {
      await raf.close();
    }
  }

  // Консервативно ниже потолка Binder-транзакции (~1 МБ): больший ClipData
  // на Android роняет приложение через TransactionTooLargeException.
  static const int _clipboardSafeBytes = 256 * 1024;

  /// Скопировать текст лога в буфер обмена.
  ///
  /// Основной путь выгрузки на Android: share файла отдаёт `content://`-URI,
  /// из которого «Скопировать» кладёт в буфер ссылку, а не содержимое. Здесь
  /// в буфер ложится именно текст — его можно вставить в чат поддержки.
  Future<void> copyLogsToClipboard(BuildContext context) async {
    // Захватываем до await — нельзя трогать context через async gap.
    final messenger = AppToastMessenger.of(context);
    final l10n = L10n.of(context);
    final full = await readLogsText();
    if (full.trim().isEmpty) {
      messenger.show(l10n.logsEmpty, tone: AppToastTone.info);
      return;
    }
    var text = full;
    var truncated = false;
    // Порог считаем в БАЙТАХ (кириллица = 2 байта/символ), не в code units.
    if (utf8.encode(full).length > _clipboardSafeBytes) {
      // Хвост важнее головы — свежие ошибки в конце лога.
      var cut = full.length - (_clipboardSafeBytes ~/ 2);
      if (cut < 0) cut = 0;
      // Резать по границе строки, иначе можно разорвать UTF-8/стектрейс.
      final nl = full.indexOf('\n', cut);
      if (nl != -1) cut = nl + 1;
      text = '${l10n.logTruncated}${full.substring(cut)}';
      truncated = true;
    }
    final copied = await copyTextToClipboard(text);
    if (!copied) return;
    messenger.show(
      truncated ? l10n.logsCopiedTruncated : l10n.logsCopied,
      tone: AppToastTone.success,
      duration: copyToastDuration,
      pillKey: const ValueKey('copy_toast_pill'),
    );
  }

  /// Get the total size of log files in bytes.
  Future<int> get logFilesSize async {
    if (!_initialized || _logFile == null) return 0;
    var size = 0;
    if (await _logFile!.exists()) size += await _logFile!.length();
    if (_oldLogFile != null && await _oldLogFile!.exists()) {
      size += await _oldLogFile!.length();
    }
    return size;
  }
}

/// Байты хвоста → текст. Обрезанный спереди хвост начинается с первой целой
/// строки: первая строка почти наверняка разорвана посередине.
@visibleForTesting
String logTailText(List<int> bytes, {required bool cut}) {
  var from = 0;
  if (cut) {
    final nl = bytes.indexOf(10);
    from = nl == -1 ? bytes.length : nl + 1;
  }
  return utf8.decode(bytes.sublist(from), allowMalformed: true);
}

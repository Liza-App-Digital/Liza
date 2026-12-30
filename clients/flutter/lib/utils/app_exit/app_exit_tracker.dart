import 'dart:convert';
import 'dart:io';

/// Улика нативного падения прошлого запуска (Windows-дамп).
class CrashEvidence {
  const CrashEvidence({
    required this.code,
    required this.module,
    required this.offset,
  });

  final int code;
  final String module;
  final int offset;

  /// Закрытый enum для журнала «Эталона»: имя модуля туда не уходит.
  String get moduleClass {
    final m = module.toLowerCase();
    if (m == 'liza.exe' || m == 'app.so') return 'app';
    if (m.startsWith('flutter_windows')) return 'flutter';
    if (m.contains('mpv') || m.contains('media_kit') || m.contains('avcodec')) {
      return 'media';
    }
    if (m.startsWith('sentry')) return 'sentry';
    if (m.contains('webview')) return 'webview';
    if (m == 'ntdll.dll' || m == 'kernelbase.dll' || m.startsWith('ucrt')) {
      return 'system';
    }
    return m.isEmpty ? 'none' : 'other';
  }

  /// Подпись для GlitchTip: без путей и содержимого памяти.
  String get signature =>
      '0x${code.toRadixString(16)} $module+0x${offset.toRadixString(16)}';
}

/// Чем закончился КАЖДЫЙ запуск приложения (LABA-3005, карточка CRASHES).
///
/// Файл пишется синхронно с самого начала `main()`: журнал «Эталона»
/// поднимается после входа, а падения на старте до него не доживают. Итог
/// прошлого запуска кладётся в очередь здесь же и уходит, когда журнал готов.
/// Ни одна ошибка трекера не должна доходить до старта приложения.
class AppExitTracker {
  AppExitTracker(this.file);

  static AppExitTracker? instance;

  final File file;
  static const maxPending = 20;

  Map<String, Object?> _open = {};

  /// Итог прошлого запуска, добавленный этим [begin].
  Map<String, Object?>? _last;
  final Stopwatch _boot = Stopwatch();
  List<Map<String, Object?>> _pending = [];
  List<String> _seen = [];
  static const maxSeen = 50;

  /// Дамп, найденный при этом запуске, — для отчёта в мониторинг.
  CrashEvidence? evidence;

  /// Закрыть запись прошлого запуска и открыть новую. [found] — дампы на
  /// диске по имени конверта; уже учтённые не считаются повторно (без сети
  /// Sentry держит конверт несколько запусков).
  void begin({
    required int build,
    Map<String, CrashEvidence> found = const {},
  }) {
    _read();
    evidence = null;
    for (final entry in found.entries) {
      if (_seen.contains(entry.key)) continue;
      evidence = entry.value;
      _seen.add(entry.key);
    }
    if (_seen.length > maxSeen) _seen.removeRange(0, _seen.length - maxSeen);
    final previous = _open;
    final crash = evidence;
    _last = null;
    // Дамп без записи прошлого запуска (датчика тогда не было) — от какой-то
    // старой сборки: в метрику этой его приписывать нельзя, уходит в GlitchTip.
    if (previous.isNotEmpty) {
      _pending.add(
        _last = {
          'outcome': _classify(previous, crash),
          'stage': previous['stage'] as String? ?? 'boot',
          'exit_build': previous['build'] as int? ?? build,
          'module': crash?.moduleClass ?? 'none',
          if (previous['boot_ms'] != null) 'boot_ms': previous['boot_ms'],
        },
      );
      if (_pending.length > maxPending) {
        _pending.removeRange(0, _pending.length - maxPending);
      }
    }
    _open = {'build': build, 'stage': 'boot', 'fg': true};
    _boot
      ..reset()
      ..start();
    _write();
  }

  static String _classify(
    Map<String, Object?> previous,
    CrashEvidence? evidence,
  ) {
    if (evidence != null) return 'crash_confirmed';
    if (previous['failed'] == true) return 'startup_failure';
    if (previous['clean'] == true) return 'clean';
    return previous['fg'] == false ? 'unknown_bg' : 'unknown_fg';
  }

  void stage(String value, {bool timed = true}) {
    if (timed && value == 'running' && _boot.isRunning) {
      _boot.stop();
      _set('boot_ms', _boot.elapsedMilliseconds);
    }
    _set('stage', value);
  }

  /// Уход в фон и обратно. Отметку выхода отменяет только [resumed]: при
  /// закрытии окна на десктопе после сигнала выхода приходит `inactive`.
  void foreground(bool value, {bool resumed = false}) {
    final removedClean = resumed && _open.remove('clean') != null;
    if (removedClean) {
      if (_open.isEmpty) return;
      _open['fg'] = value;
      _write();
      return;
    }
    _set('fg', value);
  }

  void startupFailed() => _set('failed', true);

  /// Клиент восстановился сам, до того как человек что-то заметил.
  void startupRecovered() {
    if (_open.remove('failed') != null) _write();
  }

  void clean() => _set('clean', true);

  void _set(String key, Object value) {
    if (_open.isEmpty) return;
    if (_open[key] == value && !_dirty) return;
    _open[key] = value;
    _write();
  }

  /// Нативный Sentry подтвердил, что прошлый запуск упал (iOS, macOS): там
  /// это узнаётся уже после инициализации SDK, позже [begin].
  void confirmCrash() {
    final last = _last;
    if (last == null || !_pending.contains(last)) return;
    last['outcome'] = 'crash_confirmed';
    _write();
  }

  /// Отдать накопленные итоги в [deliver]; снимаются только принятые.
  void drain(bool Function(Map<String, Object?> exit) deliver) {
    if (_pending.isEmpty) return;
    _pending = [
      for (final exit in _pending)
        if (!deliver(exit)) exit,
    ];
    _write();
  }

  void _read() {
    try {
      if (!file.existsSync()) return;
      final json = jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
      _open = Map<String, Object?>.from(json['open'] as Map? ?? {});
      _pending = [
        for (final e in json['pending'] as List? ?? [])
          Map<String, Object?>.from(e as Map),
      ];
      _seen = [...(json['seen'] as List? ?? []).cast<String>()];
    } catch (_) {
      _open = {};
      _pending = [];
      _seen = [];
    }
  }

  bool _dirty = false;

  void _write() {
    try {
      file.parent.createSync(recursive: true);
      // Через временный файл: убитый на середине записи процесс не должен
      // оставить обрезанный JSON — вместе с ним пропала бы очередь итогов.
      File('${file.path}.tmp')
        ..writeAsStringSync(
          jsonEncode({'open': _open, 'pending': _pending, 'seen': _seen}),
          flush: true,
        )
        ..renameSync(file.path);
      _dirty = false;
    } catch (_) {
      _dirty = true;
    }
  }
}

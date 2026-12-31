import 'dart:async';
import 'dart:io';
import 'dart:ui';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider/path_provider.dart';

import 'package:liza/utils/file_logger.dart';
import 'package:liza/utils/platform_infos.dart';
import 'package:liza/utils/ui_responsiveness_monitor.dart';
import 'app_exit_tracker.dart';
import 'minidump.dart';

const _maxEnvelopeBytes = 32 * 1024 * 1024;

/// Каталог базы sentry-native на Windows. Без явного пути SDK берёт
/// `.sentry-native` от текущего каталога процесса, а он зависит от того, чем
/// запустили приложение (ярлык, `liza://`, установщик).
Future<String> sentryNativeDatabasePath() async =>
    '${(await getApplicationSupportDirectory()).path}${Platform.pathSeparator}sentry-native';

/// Конверты с дампом от прошлого запуска. Читать ДО инициализации Sentry:
/// она отправляет старые прогоны и удаляет их.
Map<String, CrashEvidence> findCrashEnvelopes(List<String> directories) {
  final found = <String, CrashEvidence>{};
  for (final path in directories) {
    try {
      final dir = Directory(path);
      if (!dir.existsSync()) continue;
      for (final entity in dir.listSync(recursive: true)) {
        if (entity is! File || !entity.path.endsWith('.envelope')) continue;
        if (entity.lengthSync() > _maxEnvelopeBytes) continue;
        final evidence = evidenceFromEnvelope(entity.readAsBytesSync());
        if (evidence == null) continue;
        found[entity.uri.pathSegments.last] = evidence;
      }
    } catch (_) {}
  }
  return found;
}

/// Спросить у нативного Sentry, падал ли прошлый запуск. Звать после
/// инициализации мониторинга; без неё ответ всегда «нет».
Future<void> confirmNativeCrash() async {
  final tracker = AppExitTracker.instance;
  if (tracker == null || !(PlatformInfos.isIOS || PlatformInfos.isMacOS)) {
    return;
  }
  final crashed = await const MethodChannel(
    'liza/native_crash',
  ).invokeMethod<bool>('crashedLastRun').timeout(const Duration(seconds: 1));
  if (crashed == true) tracker.confirmCrash();
}

/// Прочитать и удалить маркер чистого выхода Windows (`liza_clean_exit.pid`),
/// который C++ runner записывает ПОСЛЕ разрушения окна и `CoUninitialize()`.
int? consumeWindowsCleanExitPid(File marker) {
  try {
    if (!marker.existsSync()) return null;
    final raw = marker.readAsStringSync().trim();
    marker.deleteSync();
    return int.tryParse(raw);
  } catch (_) {
    try {
      if (marker.existsSync()) marker.deleteSync();
    } catch (_) {}
    return null;
  }
}

/// Начать учёт запуска. Зовётся в самом начале `main()`; фоновый режим Android
/// (без интерфейса) запуском не считается.
Future<void> beginAppExitTracking() async {
  // Сборки разработчиков и автотесты в знаменатель не входят: их процесс
  // убивают снаружи на каждом перезапуске.
  if (kIsWeb || !kReleaseMode || AppExitTracker.instance != null) return;
  if (PlatformInfos.isAndroid &&
      WidgetsBinding.instance.lifecycleState == AppLifecycleState.detached) {
    return;
  }
  try {
    final support = await getApplicationSupportDirectory();
    final package = await PackageInfo.fromPlatform();
    final tracker = AppExitTracker(
      File('${support.path}${Platform.pathSeparator}liza_app_exit.json'),
    );
    final cleanMarkerFile = File(
      '${support.path}${Platform.pathSeparator}liza_clean_exit.pid',
    );
    final cleanExitPid = PlatformInfos.isWindows
        ? consumeWindowsCleanExitPid(cleanMarkerFile)
        : null;
    tracker.begin(
      build: int.tryParse(package.buildNumber) ?? 0,
      cleanExitPid: cleanExitPid,
      currentPid: PlatformInfos.isWindows ? pid : null,
      found: PlatformInfos.isWindows
          ? findCrashEnvelopes([
              await sentryNativeDatabasePath(),
              '.sentry-native',
              '${File(Platform.resolvedExecutable).parent.path}'
                  '${Platform.pathSeparator}.sentry-native',
            ])
          : const {},
    );
    AppExitTracker.instance = tracker;
    if (PlatformInfos.isWindows) {
      // Передаём нативному runner путь и PID текущего процесса: файл будет
      // записан только в самом конце wWinMain после разрушения окна и COM.
      unawaited(
        const MethodChannel('liza/app_exit')
            .invokeMethod<void>('armCleanExitMarker', {
              'path': cleanMarkerFile.path,
              'pid': pid,
            })
            .catchError((_) {}),
      );
    }
    AppLifecycleListener(
      // На десктопе окно без фокуса (`inactive`) остаётся на экране.
      onStateChange: (state) {
        tracker.foreground(
          state == AppLifecycleState.resumed ||
              (PlatformInfos.isDesktop && state == AppLifecycleState.inactive),
          resumed: state == AppLifecycleState.resumed,
        );
        if (state == AppLifecycleState.paused ||
            state == AppLifecycleState.hidden) {
          unawaited(FileLogger.instance.flush());
          unawaited(UiResponsivenessMonitor.instance.persistMetrics());
        }
      },
      onDetach: () {
        tracker.clean();
        unawaited(FileLogger.instance.flush());
        unawaited(UiResponsivenessMonitor.instance.persistMetrics());
      },
      onExitRequested: () async {
        tracker.clean();
        try {
          await Future.wait([
            FileLogger.instance.flush(),
            UiResponsivenessMonitor.instance.persistMetrics(),
          ]).timeout(const Duration(milliseconds: 500));
        } catch (_) {}
        return AppExitResponse.exit;
      },
    );
  } catch (_) {}
}

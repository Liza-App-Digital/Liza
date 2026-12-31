import 'dart:async';
import 'dart:isolate';
import 'dart:ui';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'package:collection/collection.dart';
import 'package:flutter_vodozemac/flutter_vodozemac.dart' as vod;
import 'package:http/http.dart' as http;
import 'package:matrix/matrix.dart';
import 'package:just_audio_media_kit/just_audio_media_kit.dart';
import 'package:media_kit/media_kit.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/config/app_config.dart';
import 'package:liza/pages/chat/mini_app_manager.dart';
import 'package:liza/pages/chat/mini_app_window.dart';
import 'package:liza/utils/adaptive_orientation.dart';
import 'package:liza/utils/apns_push_service.dart';
import 'package:liza/utils/client_manager.dart';
import 'package:liza/utils/custom_http_client.dart';
import 'package:liza/utils/e2ee_streaming_fallback.dart';
import 'package:liza/utils/failover_routing_http_client.dart';
import 'package:liza/utils/file_logger.dart';
import 'package:liza/utils/http_stack.dart';
import 'package:liza/utils/mirror_manifest.dart';
import 'package:liza/utils/monitoring.dart';
import 'package:liza/utils/push_journal.dart';
import 'package:liza/utils/notification_background_handler.dart';
import 'package:liza/utils/orphan_keyboard_guard.dart';
import 'package:liza/utils/platform_infos.dart';
import 'package:liza/utils/app_restart.dart';
import 'package:liza/utils/browser_context_menu.dart';
import 'package:liza/utils/secure_storage.dart';
import 'config/setting_keys.dart';
import 'pages/init_error/startup_failure_app.dart';
import 'utils/app_exit/app_exit_boot.dart';
import 'utils/app_exit/app_exit_tracker.dart';
import 'utils/background_push.dart';
import 'utils/startup_gate.dart';
import 'utils/web_drop_guard.dart';
import 'widgets/liza_app.dart';

ReceivePort? mainIsolateReceivePort;

/// Дольше самых долгих повторов чтения Keychain.
const _slowBootAfter = Duration(seconds: 30);

/// Вспомогательная инициализация: без неё Лиза хуже, но открывается.
Future<void> _optional(String name, FutureOr<void> Function() init) async {
  try {
    await init();
  } catch (e, s) {
    Logs().e('[BOOT] $name failed', e, s);
    FileLogger.instance.log('BOOT_ERROR', '$name failed', e, s);
    Monitoring.capture(e, s);
  }
}

/// Все `http.Client()` и `http.get` вне Matrix-клиента («Эталон»,
/// auth-proxy, version-gate, Bot API, статус пушей…) идут тем же стеком, что и
/// sync ([HttpStackState]), и через контурный роутер белого режима
/// ([FailoverRoutingHttpClient]). Вне iOS/macOS базовый клиент обычный
/// (фабрика вызывается во внешней зоне, рекурсии нет).
http.Client _appHttpClient() {
  final inner = HttpStackState.nativeSupported
      ? CustomHttpClient.appleOrDesktopTransport()
      : http.Client();
  return FailoverRoutingHttpClient(inner);
}

void main([List<String> args = const []]) async {
  // Движок отдельного окна mini App (desktop_multi_window): свой лёгкий
  // MaterialApp, а не вторая Лиза — до любой инициализации ниже.
  if (args.firstOrNull == kMiniAppWindowEntryArg) {
    await miniAppWindowMain(args);
    return;
  }
  runZonedGuarded(
    () => http.runWithClient(() async {
      if (PlatformInfos.isAndroid) {
        final port = mainIsolateReceivePort = ReceivePort();
        IsolateNameServer.removePortNameMapping(AppConfig.mainIsolatePortName);
        IsolateNameServer.registerPortWithName(
          port.sendPort,
          AppConfig.mainIsolatePortName,
        );
        await _optional('push isolate', waitForPushIsolateDone);
      }

      // Our background push shared isolate accesses flutter-internal things very early in the startup proccess
      // To make sure that the parts of flutter needed are started up already, we need to ensure that the
      // widget bindings are initialized already.
      WidgetsFlutterBinding.ensureInitialized();
      debugPrint('[BOOT] WidgetsBinding initialized');

      // До всего остального: падение на старте должно остаться на диске.
      await beginAppExitTracking();
      ApnsPushService.installEarlyScreenLockObserver();

      await _optional(
        'context menu',
        () => configureBrowserContextMenu(
          isWeb: kIsWeb,
          disable: BrowserContextMenu.disableContextMenu,
        ),
      );

      await _optional('web drop', installWebDropGuard);

      // Initialize file logger early to capture all startup logs
      await _optional('FileLogger', FileLogger.instance.init);
      // До первого HTTP-запроса: стек выбирается по прошлому удачному sync.
      await _optional('http stack', HttpStackState.load);

      // Инициализируем libmpv-бэкенд для media_kit (видео-плеер в чате)
      // и регистрируем его же как backend для just_audio на Windows/Linux.
      await _optional('MediaKit', MediaKit.ensureInitialized);
      await _optional('JustAudioMediaKit', JustAudioMediaKit.ensureInitialized);
      if (!kIsWeb) {
        E2eeStreamingFallback.installNativeDiskSpaceProvider();
        unawaited(E2eeStreamingFallback.cleanupStaleFiles());
      }
      debugPrint('[BOOT] FileLogger initialized');
      // Журнал пути уведомлений (только главный изолят — единственный писатель
      // файла). Старт не ждёт чтения файла: записи до готовности держатся в
      // памяти и уходят на диск после init.
      unawaited(PushJournal.instance.init());

      // Мониторинг ошибок. No-op без build-флагов (обычная разработка/hot-reload).
      await _optional('Monitoring', Monitoring.init);
      await _optional('native crash', confirmNativeCrash);
      debugPrint('[BOOT] Monitoring active=${Monitoring.isActive}');
      final crash = AppExitTracker.instance?.evidence;
      if (crash != null) {
        Monitoring.reportWindowsCrash(
          crash,
          lastScreen: AppExitTracker.instance?.lastScreen,
          stage: AppExitTracker.instance?.lastStage,
        );
      }
      // Heartbeat живости флота — fire-and-forget (не блокирует старт). No-op без
      // мониторинга; троттлится по номеру сборки (см. Monitoring.reportHealthHeartbeat).
      unawaited(Monitoring.reportHealthHeartbeat());

      // Capture Flutter framework errors
      FlutterError.onError = (details) {
        Logs().e(
          'Flutter framework error: ${details.exceptionAsString()}',
          details.exception,
          details.stack,
        );
        FileLogger.instance.log(
          'FLUTTER_ERROR',
          details.exceptionAsString(),
          details.exception,
          details.stack,
        );
        Monitoring.capture(details.exception, details.stack);
      };

      // Capture platform dispatcher errors (e.g. errors in callbacks)
      PlatformDispatcher.instance.onError = (error, stack) {
        Logs().e('Platform dispatcher error', error, stack);
        FileLogger.instance.log(
          'PLATFORM_ERROR',
          'Platform dispatcher error',
          error,
          stack,
        );
        Monitoring.capture(error, stack);
        return true;
      };

      // Политика ориентаций по типу устройства: телефон — только портрет,
      // планшет — поворот вслед за устройством. Это boot-window дефолт;
      // финальный авторитет — реактивный `AdaptiveOrientation` в дереве
      // (он же ловит split-screen/трансформеры). Если экран ещё не измерен,
      // хелпер деградирует к строгому портрету.
      if (PlatformInfos.isMobile) {
        await _optional(
          'orientations',
          () => SystemChrome.setPreferredOrientations(
            allowedOrientationsForCurrentView(),
          ),
        );
      }

      List<Client>? created;
      final runner = StartupRunner(() async {
        debugPrint('[BOOT] Initializing AppSettings...');
        final store = await AppSettings.init();
        debugPrint('[BOOT] AppSettings done');
        Logs().i('Welcome to ${AppSettings.applicationName.value} <3');

        debugPrint('[BOOT] Initializing Vodozemac...');
        try {
          await vod.init(wasmPath: './assets/assets/vodozemac/');
        } catch (e) {
          // Already initialized (e.g. after auto-recovery retry) — safe to ignore.
          if (!e.toString().contains('twice')) rethrow;
        }
        debugPrint('[BOOT] Vodozemac done');

        // Белый контур (LABA-3210/3213/3214): загружаем кэш подписанного
        // mirrors.json и debug-режим до первых сетевых запросов клиентов;
        // обновление с version-gate / bootstrap S3 — фоном.
        await _optional('mirrors load', MirrorManifestStore.instance.load);
        await _optional('contour mode', FailoverState.loadModeOverride);
        FailoverState.bootstrapWebOrigin();
        unawaited(MirrorManifestStore.instance.refresh());

        // Временная диагностика «🔒 encrypted»: verbose-логи SDK,
        // чтобы видеть причины fail decrypt (no inbound session, ratchet, и т. п.).
        // Удалить после диагностики.
        Logs().level = Level.verbose;

        Logs().nativeColors = !PlatformInfos.isIOS;
        debugPrint('[BOOT] Getting clients...');
        AppExitTracker.instance?.stage('clients');
        final List<Client> clients;
        try {
          clients = created ??= await ClientManager.getClients(
            store: store,
            observePushContractStartup: true,
          );
        } catch (e, s) {
          Logs().e(
            'Fatal: getClients failed, starting with empty client list',
            e,
            s,
          );
          FileLogger.instance.log(
            'BOOT_ERROR',
            'getClients failed, starting with empty client list',
            e,
            s,
          );
          Monitoring.capture(e, s, fatal: true);
          // Экран «не запустилось» с повтором показывает обработчик зоны.
          ClientManager.initializationError ??= e;
          ClientManager.initializationErrorStack ??= s;
          rethrow;
        }
        debugPrint('[BOOT] Clients ready: ${clients.length}');
        // Клиент не восстановился — человек увидит /init-error, это тот же
        // сбой старта; восстановление снимает отметку (init_error_page).
        if (ClientManager.initializationError != null) {
          AppExitTracker.instance?.startupFailed();
        }

        // If the app starts in detached mode, we assume that it is in
        // background fetch mode for processing push notifications. This is
        // currently only supported on Android.
        if (PlatformInfos.isAndroid &&
            AppLifecycleState.detached ==
                WidgetsBinding.instance.lifecycleState) {
          if (ClientManager.initializationError != null) {
            // Cannot do background push with a broken client — fall through
            // to start the GUI so the error page is shown when user opens the app.
            Logs().w(
              'Client initialization failed, skipping background push mode',
            );
          } else {
            // Do not send online presences when app is in background fetch mode.
            for (final client in clients) {
              client.backgroundSync = false;
              client.syncPresence = PresenceType.offline;
            }

            // In the background fetch mode we do not want to waste ressources with
            // starting the Flutter engine but process incoming push notifications.
            BackgroundPush.clientOnly(clients);
            // To start the flutter engine afterwards we add an custom observer.
            WidgetsBinding.instance.addObserver(
              AppStarter(clients, store, _startupGate),
            );
            Logs().i(
              '${AppSettings.applicationName.value} started in background-fetch mode. No GUI will be created unless the app is no longer detached.',
            );
            return;
          }
        }

        // Started in foreground mode.
        Logs().i(
          '${AppSettings.applicationName.value} started in foreground mode. Rendering GUI...',
        );
        debugPrint('[BOOT] Starting GUI...');
        AppExitTracker.instance?.stage('gui');
        await startGui(clients, store);
        await _startupGate.guiShown(
          hasInitError: ClientManager.initializationError != null,
        );
        debugPrint('[BOOT] GUI started');
      });
      final bootZone = Zone.current;
      _startupGate.retry = () => bootZone.run(() async {
        try {
          await runner.run();
        } catch (e, s) {
          Logs().e('Startup retry failed', e, s);
          FileLogger.instance.log('BOOT_ERROR', 'Startup retry failed', e, s);
          Monitoring.capture(e, s);
          rethrow;
        }
      });
      final slowBoot = Timer(
        _slowBootAfter,
        () => _startupGate.slowBoot(
          waitingForActivity:
              PlatformInfos.isAndroid &&
              WidgetsBinding.instance.lifecycleState ==
                  AppLifecycleState.detached,
        ),
      );
      try {
        await runner.run();
      } catch (e, s) {
        _startupGate.bootFailure(e, s);
      } finally {
        slowBoot.cancel();
      }
    }, _appHttpClient),
    (error, stackTrace) {
      debugPrint('[ZONE_ERROR] $error');
      debugPrint('[ZONE_ERROR] $stackTrace');
      // Сюда приходят только посторонние ошибки: сбой самого старта ловится
      // вокруг `runner.run()`. Приложение из-за них не закрываем.
      _startupGate.strayError(error, stackTrace);
    },
  );
}

final _startupGate = StartupGate(
  markFailed: () => AppExitTracker.instance?.startupFailed(),
  markRunning: () async {
    // Android после фонового старта: учёт начинается только сейчас, и мерить
    // длительность старта не от чего.
    final late = AppExitTracker.instance == null;
    await beginAppExitTracking();
    AppExitTracker.instance?.stage('running', timed: !late);
  },
  markRecovered: () => AppExitTracker.instance?.startupRecovered(),
  markInitError: () async {
    await beginAppExitTracking();
    AppExitTracker.instance?.stage('init_error', timed: false);
  },
  showFailure: _showStartupFailure,
  showSlow: () => runApp(const StartupFailureApp.waiting()),
  report: (error, stack, {required fatal}) {
    Logs().e('Uncaught error', error, stack);
    FileLogger.instance.log('ZONE_ERROR', 'Uncaught error', error, stack);
    Monitoring.capture(error, stack, fatal: fatal);
  },
);

/// Android пересоздаёт Activity, поэтому там прежнее поведение: спиннер и
/// закрытие. На остальных `exit(0)` выглядел как самопроизвольное закрытие
/// (LABA-3005) — показываем экран с повтором в том же процессе.
void _showStartupFailure() {
  try {
    WidgetsFlutterBinding.ensureInitialized();
    if (!PlatformInfos.isAndroid) {
      runApp(
        StartupFailureApp(onRetry: () async => _startupGate.retry?.call()),
      );
      return;
    }
    runApp(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        home: Scaffold(
          body: Center(
            child: CircularProgressIndicator(color: AppConfig.primaryColor),
          ),
        ),
      ),
    );
    Future.delayed(const Duration(seconds: 2), AppRestart.restart);
  } catch (_) {
    if (PlatformInfos.isAndroid) AppRestart.restart();
  }
}

/// Fetch the pincode for the applock and start the flutter engine.
Future<void> startGui(List<Client> clients, SharedPreferences store) async {
  // Fetch the pin for the applock if existing for mobile applications.
  String? pin;
  if (PlatformInfos.isMobile) {
    try {
      pin = await flutterSecureStorage.read(key: 'chat.fluffy.app_lock');
    } catch (e, s) {
      Logs().d('Unable to read PIN from Secure storage', e, s);
    }
  }

  // Preload first client
  final firstClient = clients.firstOrNull;
  await firstClient?.roomsLoading;
  await firstClient?.accountDataLoading;

  // mini App отдельным окном ОС — на десктопах, где есть WebView (на Linux
  // flutter_inappwebview не работает).
  final miniApps = MiniAppManager.instance;
  miniApps.windowsSupported = PlatformInfos.isMacOS || PlatformInfos.isWindows;
  if (miniApps.windowsSupported) {
    miniApps.loadPlacement(store);
    MiniAppWindows.instance.start();
  }

  OrphanKeyboardGuard.install();
  runApp(LizaApp(clients: clients, pincode: pin, store: store));
}

/// Watches the lifecycle changes to start the application when it
/// is no longer detached.
class AppStarter with WidgetsBindingObserver {
  final List<Client> clients;
  final SharedPreferences store;
  final StartupGate gate;
  bool _starting = false;

  AppStarter(this.clients, this.store, this.gate);

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (_starting || gate.guiStarted) return;
    if (state == AppLifecycleState.detached) return;

    Logs().i(
      '${AppSettings.applicationName.value} switches from the detached background-fetch mode to ${state.name} mode. Rendering GUI...',
    );
    // Switching to foreground mode needs to reenable send online sync presence.
    for (final client in clients) {
      client.backgroundSync = true;
      client.syncPresence = PresenceType.online;
    }
    unawaited(_start());
  }

  Future<void> _start() async {
    // We must make sure that the GUI is only started once.
    _starting = true;
    try {
      await startGui(clients, store);
      await gate.guiShown();
    } catch (e, s) {
      gate.retry = _start;
      gate.bootFailure(e, s);
    } finally {
      _starting = false;
    }
  }
}

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart'
    show ValueNotifier, kIsWeb, visibleForTesting;
import 'package:flutter/widgets.dart' show AppLifecycleState, WidgetsBinding;

import 'package:http/http.dart' as http show ClientException;
import 'package:package_info_plus/package_info_plus.dart';
import 'package:matrix/matrix.dart' show Client;
import 'package:liza/utils/session_health_metrics.dart';
import 'package:liza/utils/avatar_stats.dart';
import 'package:liza/utils/push_rule_defaults.dart';
import 'package:sentry_flutter/sentry_flutter.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/config/app_config.dart';
import 'package:liza/utils/app_exit/app_exit_boot.dart';
import 'package:liza/utils/app_exit/app_exit_tracker.dart';
import 'package:liza/utils/keychain_locked.dart';
import 'package:liza/utils/platform_infos.dart';
import 'package:liza/utils/push_report_outbox.dart';
import 'package:liza/utils/push_journal.dart';
import 'package:liza/utils/push_incident_exporter.dart';
import 'package:liza/utils/push_subscription_manager.dart';
import 'package:liza/utils/notification_health.dart';
import 'package:liza/utils/ui_responsiveness_monitor.dart';

/// Мониторинг ошибок клиента Liza поверх Sentry-совместимого бэкенда (GlitchTip).
///
/// Полностью инертен, пока не переданы build-флаги (см. [AppConfig]
/// `monitoringEnabled` / `monitoringDsn`): при обычной разработке и hot-reload
/// SDK не инициализируется и ничего не шлёт.
///
/// Захват ошибок добавлен в уже существующие глобальные хендлеры `main.dart`
/// (`FlutterError.onError`, `PlatformDispatcher.onError`, `runZonedGuarded`) —
/// собственную error-зону SDK не создаёт, чтобы не ломать порядок
/// инициализации (`FileLogger`, `Vodozemac`, `ClientManager`).
enum PushReportStatus { idle, pending, httpAccepted, error, disabled }

abstract final class Monitoring {
  static bool _active = false;

  /// Включён ли мониторинг в текущей сборке.
  static bool get isActive => _active;

  /// Сетевые ошибки не отправляем: это не баги клиента. `is`-проверки вместо
  /// сравнения имён типов: http >=1.2 кидает приватный `_ClientSocketException`,
  /// который строковый фильтр не ловил (а sentry потом переименовывал его
  /// обратно в «ClientException» в отображении). Намеренно НЕ `is IOException`:
  /// он покрыл бы и file-system ошибки (PathNotFoundException, disk full),
  /// которые репортить нужно.
  static bool _isNetworkError(Object error) =>
      error is SocketException ||
      error is TlsException ||
      error is OSError ||
      error is http.ClientException;

  /// Дедуп моста [captureSdkError] против явных [capture] из `main.dart`:
  /// одно и то же исключение, уже отправленное через глобальный хендлер,
  /// не дублируем, когда оно же всплывёт в логах SDK.
  static const int _recentThrowableMax = 32;
  static final List<int> _recentThrowableIds = [];

  static void _rememberThrowable(Object error) {
    final id = identityHashCode(error);
    if (_recentThrowableIds.contains(id)) return;
    _recentThrowableIds.add(id);
    if (_recentThrowableIds.length > _recentThrowableMax) {
      _recentThrowableIds.removeAt(0);
    }
  }

  /// Анти-лавина для моста: одну и ту же сигнатуру `тип:заголовок` шлём не
  /// чаще одного раза в окно (обрыв сети рождает поток sync-таймаутов).
  static const Duration _throttleWindow = Duration(minutes: 2);
  static final Map<String, DateTime> _lastSentBySignature = {};

  /// Инициализация. Вызывать один раз на старте, до запуска приложения.
  /// Без build-флагов или с пустым DSN — no-op.
  static Future<void> init() async {
    if (!AppConfig.monitoringEnabled || AppConfig.monitoringDsn.isEmpty) {
      pushReportStatus.value = PushReportStatus.disabled;
      return;
    }
    String? nativeDatabase;
    if (PlatformInfos.isWindows) {
      try {
        nativeDatabase = await sentryNativeDatabasePath();
      } catch (_) {}
    }
    await SentryFlutter.init((options) {
      // Абсолютный путь: по нему следующий запуск читает дамп (LABA-3005).
      if (nativeDatabase != null) options.nativeDatabasePath = nativeDatabase;
      options.dsn = AppConfig.monitoringDsn;
      options.environment = AppConfig.monitoringEnv;
      // Performance-трейсинг не в скоупе — собираем только ошибки.
      options.tracesSampleRate = 0.0;
      // PII, скриншоты и дерево виджетов в мониторинг не уходят.
      options.sendDefaultPii = false;
      options.attachScreenshot = false;
      // ignore: experimental_member_use
      options.attachViewHierarchy = false;
      // release SDK определяет сам из package_info (version+build) —
      // регрессии считаются по номеру сборки.
      // Зависания интерфейса от 5 с — единственная метрика «Лиза висит».
      // Стеки без символов (GlitchTip не принимает dSYM): важны число, версия
      // и устройство (LABA-3005).
      options.enableAppHangTracking =
          PlatformInfos.isIOS || PlatformInfos.isMacOS;
      options.appHangTimeoutInterval = const Duration(seconds: 5);
      // GlitchTip НЕ принимает Sentry sessions/release-health (session-endpoint
      // отвечает 4xx) — авто-трекинг сессий только шумит и не даёт liveness.
      // Живость флота меряем отдельным heartbeat-событием (см.
      // [reportHealthHeartbeat]), а не sessions. Явный false, т.к. дефолт SDK —
      // true (deep-research 2026-08-31).
      options.enableAutoSessionTracking = false;
      options.beforeSend = _beforeSend;
      // «Последние шаги» перед сбоем для справки поддержки (спека
      // 2026-10-19-support-client-diagnostics): только allowlist-категорий, см.
      // [filterBreadcrumb]. Нативные крошки идут мимо beforeBreadcrumb (подмешиваются
      // в событие нативным SDK) и несут http-URL с room id — выключены; жизненный
      // цикл берём Dart-наблюдателем. Клики несут подписи виджетов — выключены.
      options.maxBreadcrumbs = 50;
      options.enableAutoNativeBreadcrumbs = false;
      options.enableAppLifecycleBreadcrumbs = true;
      options.enableUserInteractionBreadcrumbs = false;
      options.beforeBreadcrumb = filterBreadcrumb;
    });
    _active = true;
    if (PlatformInfos.isIOS || PlatformInfos.isMacOS) {
      UiResponsivenessMonitor.instance
        ..onPauseRecorded = (record) {
          breadcrumb(
            'app.lifecycle',
            'ui_pause:${record.classification.name}:${record.durationMs}ms',
          );
        }
        ..start(desktop: PlatformInfos.isMacOS);
    }
    AvatarStats.instance.onBurst = (reason) =>
        reportAvatarIssue(reason: reason);
    try {
      _pushProducerInfo = await PackageInfo.fromPlatform();
      PushJournal.instance.configureObservedBuild(
        _pushProducerInfo!.buildNumber,
      );
    } catch (_) {
      // Отсутствие сведений о сборке остаётся unknown у записи.
    }
  }

  /// Отправить пойманное исключение. No-op, если мониторинг выключен.
  ///
  /// [fatal] — пометить событие как фатальное (краш на старте), иначе `error`.
  static void capture(
    Object error,
    StackTrace? stack, {
    bool fatal = false,
    Map<String, Object>? videoFlight,
  }) {
    if (!_active) return;
    if (_isNetworkError(error)) return;
    if (isTransientKeychainLock(error)) return;
    if (isWebIndexedDbLifecycleNoise(error, stack: stack)) return;
    _rememberThrowable(error);
    Sentry.captureException(
      error,
      stackTrace: stack,
      withScope: (scope) {
        scope.level = fatal ? SentryLevel.fatal : SentryLevel.error;
        if (videoFlight != null) scope.setContexts('video_flight', videoFlight);
      },
    );
  }

  /// Мост из `Logs()` SDK (см. [FileLogger]): ошибки уровня error/wtf, которые
  /// SDK ловит внутри себя и НЕ пробрасывает в глобальные хендлеры `main.dart`
  /// (sync-логика, decrypt, парсинг). Иначе они невидимы для мониторинга.
  ///
  /// Фильтры: сеть/IO ([_ignoredTypes]); уже отправленное через [capture]
  /// (дедуп по identity); одинаковые сигнатуры троттлятся ([_throttleWindow]),
  /// чтобы обрыв сети не залил мониторинг потоком sync-таймаутов.
  static void captureSdkError(Object? error, StackTrace? stack, String title) {
    if (!_active || error == null) return;
    if (_isNetworkError(error)) return;
    if (isTransientKeychainLock(error)) return;
    if (isWebIndexedDbLifecycleNoise(error, stack: stack)) return;
    // Таймаут /sync — симптом среды (заморозка процесса iOS, сеть, медленный
    // сервер), а не баг клиента: копим в агрегат вместо потока error-событий.
    if (error is TimeoutException && title == _sdkSyncErrorTitle) {
      _countSyncTimeout();
      return;
    }
    if (_recentThrowableIds.contains(identityHashCode(error))) return;

    final signature = '${error.runtimeType}:$title';
    final now = DateTime.now();
    final last = _lastSentBySignature[signature];
    if (last != null && now.difference(last) < _throttleWindow) return;
    _lastSentBySignature[signature] = now;
    if (_lastSentBySignature.length > 128) {
      // Чистим только протухшие записи: полный clear() стирал бы и только
      // что вставленную сигнатуру, ломая троттл для неё.
      _lastSentBySignature.removeWhere(
        (_, t) => now.difference(t) >= _throttleWindow,
      );
    }

    _rememberThrowable(error);
    Sentry.captureException(
      error,
      stackTrace: stack,
      withScope: (scope) => scope.level = SentryLevel.error,
    );
  }

  /// Отправить агрегированное предупреждение (не исключение). No-op, если
  /// мониторинг выключен. Для метрик-симптомов вроде всплеска неудачных
  /// загрузок медиа, которые сами по себе не бросают исключений.
  static void captureMessage(String message) {
    if (!_active) return;
    Sentry.captureMessage(message, level: SentryLevel.warning);
  }

  /// Безопасные теги Windows-краша (LABA-3369): закрытый allowlist модулей,
  /// без путей, содержимого памяти и PII.
  @visibleForTesting
  static Map<String, String> windowsCrashTags(
    CrashEvidence crash, {
    String? lastScreen,
    String? stage,
  }) {
    final rawStack = crash.stackCandidates.join(',');
    final stack = rawStack.isEmpty
        ? 'none'
        : (rawStack.length <= 180 ? rawStack : rawStack.substring(0, 180));
    return {
      'liza.category': 'win-crash',
      'win.module_class': crash.moduleClass,
      'win.throw_meta': crash.throwMetadataModule ?? 'none',
      'win.stack': stack,
      'win.last_screen': lastScreen ?? 'unknown',
      'win.stage': stage ?? 'unknown',
    };
  }

  /// Отправить нативный Windows-дамп в GlitchTip: title `[win-crash] ...`
  /// сохраняет прежнюю группировку, а диагностика throw/стека идёт в теги.
  static void reportWindowsCrash(
    CrashEvidence crash, {
    String? lastScreen,
    String? stage,
  }) {
    if (!_active) return;
    final tags = windowsCrashTags(
      crash,
      lastScreen: lastScreen,
      stage: stage,
    );
    Sentry.captureMessage(
      '[win-crash] ${crash.signature}',
      level: SentryLevel.warning,
      withScope: (scope) => tags.forEach(scope.setTag),
    );
  }

  /// ⚠️ GlitchTip физически РЕЖЕТ `issue.title` на 100 символов (99 + «…») —
  /// проверено на прод-БД 2026-09-10 (`select max(char_length(title))` = 100,
  /// ровно на пределе лежали ВСЕ наши контекстные медиа-алёрты). Notifier постит
  /// в чат именно этот обрезанный title (webhook несёт только его), поэтому
  /// хвост контекста до дежурного НЕ доезжал: алёрт приходил как
  /// `… host=synapse.liza.laba.prodamus.tech e2ee=t…` — без `mime`/`size`/`kind`,
  /// то есть без единого поля, по которому инцидент можно триажить.
  /// Бюджет держим сами ([buildAlertTitle]): 99 — последний символ, который
  /// доезжает целым.
  static const int maxAlertTitleLength = 99;

  /// Короткая форма хоста для title: первые ДВА лейбла. `host=` съедал 36 из 99
  /// символов бюджета при почти нулевой различающей ценности — общий суффикс
  /// (`.laba.prodamus.tech`, `.ru`) одинаков у всех инстансов. Первые два лейбла
  /// различают весь наш парк однозначно (`synapse.liza`, `liza.cyber-agro`,
  /// `user.liza`, `dev.liza`, `nadezhda.liza`), а дедуп notifier'а `room|title`
  /// продолжает различать инциденты по хосту.
  ///
  /// ⚠️ Различимость держится на том, что ПЕРВЫЙ лейбл поддомена уникален для
  /// каждого инстанса — это гарантирует процесс онбординга (`liza-new-server`),
  /// а НЕ структура кода. Проверяется снимком всего парка `server_name` в
  /// страже `AC:RL-media-monitoring-audio-signal/9`: заводя инстанс с уже
  /// занятым первым лейблом, обнови список — иначе дедуп notifier'а `room|title`
  /// молча схлопнет два разных хоста в один инцидент.
  static String shortHost(String? host) {
    if (host == null || host.isEmpty) return 'unknown';
    final labels = host.split('.');
    return labels.length <= 2 ? host : labels.take(2).join('.');
  }

  /// Собирает title алёрта ПО БЮДЖЕТУ [maxAlertTitleLength]: `prefix`, `reason`
  /// и `host` неприкосновенны (маркер роутинга notifier + ось дедупа), а поля
  /// [context] идут в порядке УБЫВАНИЯ диагностической ценности и отбрасываются
  /// с хвоста, пока title не влезет. Так теряется наименее ценное поле целиком,
  /// а не произвольная середина слова, как при обрезке GlitchTip'ом.
  ///
  /// Секретов не кладём (пин `RL-mediadiag-no-secret`): [reason] и значения
  /// [context] — из ЗАКРЫТЫХ перечислений вызывающей стороны, не `e.toString()`.
  @visibleForTesting
  static String buildAlertTitle({
    required String prefix,
    required String reason,
    String? host,
    Map<String, String> context = const {},
  }) {
    final head = '$prefix reason=$reason host=${shortHost(host)}';
    final tail = context.entries.map((e) => '${e.key}=${e.value}').toList();
    while (tail.isNotEmpty &&
        '$head ${tail.join(' ')}'.length > maxAlertTitleLength) {
      tail.removeLast();
    }
    final title = tail.isEmpty ? head : '$head ${tail.join(' ')}';
    // Голова длиннее бюджета (аномально длинный reason) — режем сами, чтобы
    // граница была наша и детерминированная, а не «где придётся» у GlitchTip.
    return title.length <= maxAlertTitleLength
        ? title
        : title.substring(0, maxAlertTitleLength);
  }

  /// Префиксы title видео-сигналов. Notifier роутит в отдельную комнату
  /// «Liza · Видео» ПО ЭТОМУ ПРЕФИКСУ (Sentry-тег через Slack-webhook GlitchTip
  /// до notifier НЕ доезжает — доказано комиссией). Контракт префикса запинен
  /// с обеих сторон: клиент здесь + `servers/monitoring-notifier/test_notifier.py`.
  static const String videoFailurePrefix = '[video-fail]';
  static const String videoSwapPrefix = '[video-swap]';
  static const String videoRebufferPrefix = '[video-rebuffer]';

  /// Собирает title видео-сигнала. host+reason кладутся В TITLE (низкая
  /// кардинальность: ~3 хоста × несколько reason) — так дедуп notifier
  /// `room|title` РАЗЛИЧАЕТ инциденты по хосту сам, без eventId (иначе GlitchTip
  /// расклеит на тысячи issue и утечёт локатор контента). Никаких секретов
  /// (пин `RL-mediadiag-no-secret`): только префикс/reason/host.
  static String videoIssueTitle(String prefix, String reason, String? host) =>
      buildAlertTitle(prefix: prefix, reason: reason, host: host);

  /// Симптом воспроизведения видео (свап на скачивание / устойчивый ребуферинг)
  /// — НЕ исключение. Оконно/сессионно агрегируется на СТОРОНЕ ВЫЗОВА (один
  /// сигнал на сессию плеера, см. `VideoRebufferAggregator` и флаг
  /// `_swapReported` в `video_player.dart`), поэтому здесь троттла нет.
  ///
  /// [prefix] задаёт видео-комнату (роутинг notifier по маркеру); [reason]/[host]
  /// уходят в title (дедуп notifier по инциденту). [context] — НИЗКОкардинальный
  /// контекст (e2ee/mime/size-бакет), тоже в TITLE: только через title он
  /// доезжает и до чата (notifier читает body из title/text), и до дедуп-ключа.
  /// В теги класть бесполезно — Slack-webhook GlitchTip их до notifier не несёт.
  /// Кардинальность контекста держать низкой (бакеты, не сырой size), иначе
  /// GlitchTip расклеит message-issue. Секретов не кладём (пин `RL-mediadiag-no-secret`).
  /// [videoFlight] — «чёрный ящик» сессии (`VideoFlightRecorder.toContext`): уходит
  /// контекстом события и читается только через API GlitchTip, в чат не едет.
  static void reportVideoIssue({
    required String prefix,
    required String reason,
    String? host,
    Map<String, String> context = const {},
    Map<String, Object>? videoFlight,
  }) {
    if (!_active) return;
    Sentry.captureMessage(
      buildAlertTitle(
        prefix: prefix,
        reason: reason,
        host: host,
        context: context,
      ),
      level: SentryLevel.warning,
      withScope: (scope) {
        scope.setTag('liza.category', 'video');
        if (videoFlight != null) scope.setContexts('video_flight', videoFlight);
      },
    );
  }

  /// Префиксы title аудио-сигналов. Notifier роутит их в тот же чат «Liza ·
  /// Медиа» ПО ПРЕФИКСУ `[audio-*]` (как и `[video-*]`; Sentry-тег через
  /// Slack-webhook GlitchTip до notifier не доезжает — доказано комиссией).
  /// Отдельный метод от `reportVideoIssue`, а НЕ общий funnel: у аудио своя
  /// троттл-политика (per-reason окно, [audioIssueThrottleAllows]) — проект
  /// осознанно держит параллельные `reportVideoIssue`/`reportPushIssue`.
  static const String audioFailurePrefix = '[audio-fail]';
  static const String audioTranscriptionFailurePrefix =
      '[audio-transcription-fail]';

  /// Рекордер отдал пустой/битый файл, отправка отменена
  /// (RL-voice-empty-recording-guard). Префикс `[media-` — notifier роутит в
  /// «Liza · Медиа»; reason — `codec-<fourcc>` (закрытое множество fourcc).
  static const String voiceRecordBrokenPrefix = '[media-voice-record-broken]';

  /// Строит стабильный low-cardinality title аудио-сигнала. host+reason в TITLE
  /// (как у видео) — дедуп notifier `room|title` различает инциденты по хосту
  /// сам. Никаких секретов/локаторов контента: [reason] обязан быть из
  /// ЗАКРЫТОГО перечисления вызывающей стороны (`download-fail`/`source-error`/
  /// `transcription-<kind>`/`autoplay-next-fail`), НЕ `e.toString()` (пин
  /// `RL-mediadiag-no-secret` — иначе в title утёк бы путь temp-файла с mxc id).
  static String audioIssueTitle(String prefix, String reason, String? host) =>
      buildAlertTitle(prefix: prefix, reason: reason, host: host);

  /// Троттл аудио-сигнала per-reason. Обрыв сети рождает поток одинаковых
  /// download/source ошибок по всем открытым аудио-пузырям — без троттла это
  /// лавина в чат «Liza · Медиа». Окно 5 минут per-reason (как
  /// [pushIssueThrottleAllows], но короче — аудио-инциденты чаще). Чистый
  /// (принимает `now`, состояние в статике) — тестируется без `_active`/Sentry.
  static const Duration _audioIssueWindow = Duration(minutes: 5);
  static final Map<String, DateTime> _lastAudioIssueByReason = {};

  @visibleForTesting
  static bool audioIssueThrottleAllows(String reason, DateTime now) {
    final last = _lastAudioIssueByReason[reason];
    if (last != null && now.difference(last) < _audioIssueWindow) return false;
    _lastAudioIssueByReason[reason] = now;
    return true;
  }

  @visibleForTesting
  static void resetAudioIssueThrottle() => _lastAudioIssueByReason.clear();

  /// Симптом сбоя воспроизведения/транскрибации аудио, который видит только
  /// устройство (сервер медиа отдал 200, а плеер не смог). Парный сигнал к
  /// пользовательскому SnackBar'у (принцип «где показана ошибка — там сигнал»).
  ///
  /// [prefix] задаёт семейство ([audioFailurePrefix]/[audioTranscriptionFailurePrefix]);
  /// [reason] — из ЗАКРЫТОГО перечисления (НЕ сырой `e.toString()` — PII);
  /// [host] — хост хоумсервера (не PII); [context] — низкокардинальный контекст
  /// (mime/size-бакет), тоже в TITLE. Троттлится per-reason ([audioIssueThrottleAllows]).
  static void reportAudioIssue({
    required String prefix,
    required String reason,
    String? host,
    Map<String, String> context = const {},
  }) {
    if (!_active) return;
    if (!audioIssueThrottleAllows(reason, DateTime.now())) return;
    Sentry.captureMessage(
      buildAlertTitle(
        prefix: prefix,
        reason: reason,
        host: host,
        context: context,
      ),
      level: SentryLevel.warning,
      withScope: (scope) => scope.setTag('liza.category', 'audio'),
    );
  }

  /// Категории шагов, которые доезжают до справки поддержки. Всё прочее (http с
  /// URL комнат, консоль с текстами, клики с подписями) режется: справку читает
  /// сотрудник, а владелец исключил тексты, имена файлов и собеседников.
  static const Set<String> breadcrumbCategories = {
    // Диагностика mpv из `video_player.dart` — в контекст видео-событий; в
    // справку поддержки не идёт (там свой allowlist сборщика).
    'media_kit',
    'app.lifecycle',
    'nav',
    'send',
    'net',
  };

  @visibleForTesting
  static Breadcrumb? filterBreadcrumb(Breadcrumb? crumb, Hint hint) =>
      crumb != null && breadcrumbCategories.contains(crumb.category)
      ? crumb
      : null;

  /// Шаг пользователя для справки: [category] из [breadcrumbCategories],
  /// [message] — из закрытого перечисления (шаблон маршрута, стадия отправки).
  static void breadcrumb(String category, String message) {
    if (!_active) return;
    Sentry.addBreadcrumb(Breadcrumb(category: category, message: message));
  }

  /// Провал отправки вложений. До 2026-10-19 такие провалы оставались в
  /// `Logs().w` и SnackBar'е — сервер не видел ничего (заявка №54: видео не
  /// уходило, в GlitchTip ноль событий). Префикс `[media-` — notifier роутит его в
  /// «Liza · Медиа» без правки маркеров. Через `captureMessage`, не [capture]:
  /// `_beforeSend` выбрасывает сетевые исключения, а сеть — главный класс провала.
  static const String mediaSendFailurePrefix = '[media-send-fail]';

  static const Duration _mediaSendWindow = Duration(minutes: 5);
  static final Map<String, DateTime> _lastMediaSendByReason = {};

  @visibleForTesting
  static bool mediaSendThrottleAllows(String reason, DateTime now) {
    final last = _lastMediaSendByReason[reason];
    if (last != null && now.difference(last) < _mediaSendWindow) return false;
    _lastMediaSendByReason[reason] = now;
    return true;
  }

  @visibleForTesting
  static void resetMediaSendThrottle() => _lastMediaSendByReason.clear();

  /// Тип набора по mime: `image`/`video`/`audio`/`file`, разнородный — `mixed`.
  static String mediaTypeOf(Iterable<String?> mimes) {
    final types = mimes.map((m) {
      final top = m?.split('/').first;
      return const {'image', 'video', 'audio'}.contains(top) ? top! : 'file';
    }).toSet();
    if (types.isEmpty) return 'file';
    return types.length == 1 ? types.single : 'mixed';
  }

  /// [reason] — стадия (`upload`/`prepare`/`dialog`/`share`), [kind] — класс
  /// причины из `classifySendErrorCause`, [error] — только ради имени типа при
  /// `kind=unknown` (тип, не текст: в тексте пути и mxid).
  @visibleForTesting
  static String mediaSendTitle({
    required String reason,
    required String kind,
    required String media,
    String? host,
    Object? error,
    int? notSent,
    int? total,
  }) => buildAlertTitle(
    prefix: mediaSendFailurePrefix,
    reason: reason,
    host: host,
    context: {
      'kind': kind,
      // При неизвестном классе тип ошибки ценнее типа набора — раньше в бюджете.
      if (kind == 'unknown' && error != null) 'err': _errorTypeName(error),
      'media': media,
      if (notSent != null && total != null) 'n': '$notSent/$total',
    },
  );

  static String _errorTypeName(Object error) {
    final name = error.runtimeType.toString().replaceAll(
      RegExp(r'[^A-Za-z0-9_]'),
      '',
    );
    return name.length > 30 ? name.substring(0, 30) : name;
  }

  static void reportMediaSendFailure({
    required String reason,
    required String kind,
    required String media,
    String? host,
    Object? error,
    int? notSent,
    int? total,
  }) {
    if (!_active) return;
    if (!mediaSendThrottleAllows(reason, DateTime.now())) return;
    Sentry.captureMessage(
      mediaSendTitle(
        reason: reason,
        kind: kind,
        media: media,
        host: host,
        error: error,
        notSent: notSent,
        total: total,
      ),
      level: SentryLevel.warning,
      withScope: (scope) => scope.setTag('liza.category', 'send'),
    );
  }

  /// Префикс title сигналов о сбое пушей КЛИЕНТСКОГО слоя (вторичный к серверному
  /// детектору `analytics.pusher_app_id_dist`, который ловит класс unknown-app-id
  /// из БД Synapse и покрывает killed-app). Notifier роутит `[push-*]` в общий
  /// `ALERT_ROOM` — маркер НЕ зарегистрирован в `route_room` (как `[llm-credits]`).
  /// Контракт префикса запинен с обеих сторон: клиент здесь +
  /// `deploy/grafana/analytics/pusher-health-poller.py` + `monitoring-notifier`.
  static const String pushFailurePrefix = '[push-fail]';

  /// Строит стабильный low-cardinality title клиентского push-сигнала. Только
  /// префикс + reason (техническая метка) — без токена/pushkey/mxid (пин
  /// `RL-mediadiag-no-secret`). Выделено для страж-теста контракта.
  static String pushIssueTitle(String reason) =>
      '$pushFailurePrefix reason=$reason';

  /// Троттл push-сигнала per-reason. `fcm_token_unavailable` иначе повторялся бы
  /// на КАЖДЫЙ resume (>5с) при устройстве без FCM → счётчик issue в GlitchTip
  /// растёт (Matrix-чат защищён дедупом notifier'а 30м, но не GlitchTip). Окно 10м
  /// per-reason: транзиентный `post_pusher_exhausted` тоже не флудит. Чистый
  /// (принимает now, состояние в статике) — тестируется без `_active`/Sentry.
  static const Duration _pushIssueWindow = Duration(minutes: 10);
  static final Map<String, DateTime> _lastPushIssueByReason = {};

  @visibleForTesting
  static bool pushIssueThrottleAllows(String reason, DateTime now) {
    final last = _lastPushIssueByReason[reason];
    if (last != null && now.difference(last) < _pushIssueWindow) return false;
    _lastPushIssueByReason[reason] = now;
    return true;
  }

  /// Симптом сбоя пушей, который знает ТОЛЬКО само устройство (сервер не видит):
  /// [reason] — низкокардинальная техническая метка (`fcm_token_unavailable`,
  /// `post_pusher_exhausted`), БЕЗ токена/pushkey/mxid. Не агрегируется оконно —
  /// события редки (не поток), дедуп notifier'а (`room|title`, 30м) достаточно.
  ///
  /// Honest-gap: работает ТОЛЬКО когда Dart жив (foreground). При убитом
  /// приложении / фоновом FCM-изоляте (`_active` статичен per-isolate → там
  /// всегда false) сигнал слеп — полноту даёт серверный слой, не зависящий от
  /// живости клиента. Звать ТОЛЬКО из foreground-путей.
  ///
  /// [tags] — низкокардинальные детали в теги (latency/decision), НЕ в title:
  /// title — ключ дедупа notifier'а и порога GlitchTip, детали в нём взорвали бы
  /// кардинальность issue.
  static void reportPushIssue(String reason, {Map<String, String>? tags}) {
    if (!_active) return;
    if (!pushIssueThrottleAllows(reason, DateTime.now())) return;
    Sentry.captureMessage(
      pushIssueTitle(reason),
      level: SentryLevel.warning,
      withScope: (scope) {
        scope.setTag('liza.category', 'push');
        tags?.forEach(scope.setTag);
      },
    );
  }

  /// Префикс КОНФИГ-сигнала: пуши не сломаны, их выключили настройками
  /// (Matrix push-правила аккаунта / системные настройки ОС). Тот же маркер у
  /// серверного `pusher-health-poller.py`; notifier роутит в общий `ALERT_ROOM`.
  static const String pushConfigPrefix = '[push-config]';

  static String pushConfigTitle(String reason) =>
      '$pushConfigPrefix reason=$reason';

  static const Duration _pushConfigWindow = Duration(hours: 24);

  /// Троттл персистентный (SharedPreferences), а не in-memory, как у
  /// [pushIssueThrottleAllows]: состояние хроническое, а мобильная ОС убивает
  /// процесс — in-memory окно обнулялось бы на каждом холодном старте.
  @visibleForTesting
  static bool pushConfigDue({
    required DateTime? lastSent,
    required DateTime now,
  }) => lastSent == null || now.difference(lastSent) >= _pushConfigWindow;

  /// [reason] — закрытый перечень: `default_rule_disabled` (выключено дефолтное
  /// notify-правило, часть чатов без пуша и счётчика), `os_denied` (ОС запретила
  /// уведомления приложению). Инцидент 2026-09-14: оба состояния были у
  /// пользователя, а мониторинг о них не знал. Без PII; кто — видно по
  /// `setUserIdentity` в GlitchTip.
  static Future<void> reportPushConfig(String reason) async {
    if (!_active) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      final key = 'monitoring.push_config_last_ms.$reason';
      final lastMs = prefs.getInt(key);
      final now = DateTime.now();
      final lastSent = lastMs == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch(lastMs);
      if (!pushConfigDue(lastSent: lastSent, now: now)) return;
      await prefs.setInt(key, now.millisecondsSinceEpoch);
      Sentry.captureMessage(
        pushConfigTitle(reason),
        level: SentryLevel.warning,
        withScope: (scope) => scope.setTag('liza.category', 'push'),
      );
    } catch (_) {
      // Сигнал диагностический: ошибка персиста не должна мешать resume.
    }
  }

  /// Префикс алёрта «аватарка не показана». Роутится notifier'ом в «Liza · Медиа»
  /// по общему маркеру `[media-` без правки notifier (RL-seen-by-strip-avatar-resolution).
  static const String avatarMissPrefix = '[media-avatar-miss]';

  /// Закрытый перечень причин для title: из него и только из него. Без MXID и
  /// текстов ошибок (пин `RL-mediadiag-no-secret`).
  static const Set<String> avatarReasons = {'profile-error'};

  static const Duration _avatarThrottle = Duration(minutes: 30);
  static final Map<String, DateTime> _avatarLastSent = {};

  /// Чистый троттл «не чаще раза в 30 мин на причину» — без `_active`/Sentry.
  @visibleForTesting
  static bool avatarIssueThrottleAllows(String reason, DateTime now) {
    final last = _avatarLastSent[reason];
    if (last != null && now.difference(last) < _avatarThrottle) return false;
    _avatarLastSent[reason] = now;
    return true;
  }

  @visibleForTesting
  static String avatarIssueTitle(String reason, String? host) =>
      buildAlertTitle(prefix: avatarMissPrefix, reason: reason, host: host);

  /// Всплеск сбоев догрузки профилей читателей (GS-B). Не исключение — симптом.
  static void reportAvatarIssue({required String reason, String? host}) {
    if (!_active || !avatarReasons.contains(reason)) return;
    if (!avatarIssueThrottleAllows(reason, DateTime.now())) return;
    Sentry.captureMessage(
      avatarIssueTitle(reason, host),
      level: SentryLevel.warning,
      withScope: (scope) => scope.setTag('liza.category', 'avatar'),
    );
  }

  /// Title суточного отчёта об аватарках. Под `[health]` (notifier глушит),
  /// без `env=` — как у push-report: иначе замаскирует пропажу heartbeat флота.
  @visibleForTesting
  static String avatarReportTitle(int build) =>
      '$healthPrefix avatar-report build=$build';

  /// Отправляет накопленные счётчики исходов догрузки профилей одним событием
  /// (GS-A: знаменатель считается на устройстве, GlitchTip считает события, а
  /// не доли). Зовётся при уходе приложения в фон; без данных ничего не шлёт.
  static Future<void> flushAvatarReport() async {
    if (!_active || AvatarStats.instance.isEmpty) return;
    try {
      final info = await PackageInfo.fromPlatform();
      final build = int.tryParse(info.buildNumber) ?? 0;
      final counts = AvatarStats.instance.takeSnapshot();
      Sentry.captureMessage(
        avatarReportTitle(build),
        level: SentryLevel.info,
        withScope: (scope) {
          scope.setTag('liza.category', 'avatar-report');
          scope.setTag('liza.env', AppConfig.monitoringEnv);
          scope.setTag('liza.build', '$build');
          scope.setContexts('avatar_report', counts);
        },
      );
    } catch (_) {
      // Диагностика не должна мешать уходу в фон.
    }
  }

  /// События локальной БД и сессии — нулевой уровень стоп-крана обновления
  /// matrix SDK (`howItWoks/CheckListToDo/updateMatrix/01-plan.md` §4). [reason]
  /// — из закрытых перечней (`DbStorageEvent`, `LogoutReason`): ни путей, ни
  /// имён клиентов, ни текстов ошибок.
  static const String dbStoragePrefix = '[db-storage]';
  static const String sessionPrefix = '[session]';

  static const Duration _storageWindow = Duration(minutes: 5);
  static final Map<String, DateTime> _lastStorageByKey = {};

  @visibleForTesting
  static bool storageThrottleAllows(String key, DateTime now) {
    final last = _lastStorageByKey[key];
    if (last != null && now.difference(last) < _storageWindow) return false;
    _lastStorageByKey[key] = now;
    return true;
  }

  @visibleForTesting
  static void resetStorageThrottle() => _lastStorageByKey.clear();

  static final RegExp _wireReason = RegExp(r'^[a-z_-]{1,32}$');

  @visibleForTesting
  static String? dbStorageTitle(String reason) =>
      _wireReason.hasMatch(reason) ? '$dbStoragePrefix reason=$reason' : null;

  @visibleForTesting
  static String? sessionLogoutTitle(String reason) =>
      _wireReason.hasMatch(reason)
      ? '$sessionPrefix logout reason=$reason'
      : null;

  static void reportDbStorage(String reason) =>
      _reportStorage(dbStorageTitle(reason), 'db');

  static void reportSessionLogout(String reason) =>
      _reportStorage(sessionLogoutTitle(reason), 'session');

  static void _reportStorage(String? title, String category) {
    if (!_active || title == null) return;
    if (!storageThrottleAllows(title, DateTime.now())) return;
    Sentry.captureMessage(
      title,
      level: SentryLevel.warning,
      withScope: (scope) => scope.setTag('liza.category', category),
    );
  }

  /// Префикс title heartbeat живости флота. Notifier ПОДАВЛЯЕТ этот маркер
  /// (в чат не постит) — heartbeat нужен как СЧЁТЧИК живых репортеров в самом
  /// GlitchTip (сколько устройств какой сборки шлют события), а не как алёрт.
  /// Контракт запинен с обеих сторон: клиент здесь + `test_notifier.py`.
  static const String healthPrefix = '[health]';

  /// Пороговый интервал повторного heartbeat в пределах ОДНОЙ сборки. Ключ
  /// троттла — номер сборки: смена сборки эмитит heartbeat НЕМЕДЛЕННО (иначе
  /// liveness молчал бы ровно после раската нового релиза, где он критичнее
  /// всего — прокурорский KILLER-5). В пределах той же сборки — не чаще окна.
  static const Duration _healthWindow = Duration(hours: 20);

  /// Ключи персиста троттла heartbeat в SharedPreferences.
  static const String _healthLastBuildKey = 'monitoring.health_last_build';
  static const String _healthLastSentKey = 'monitoring.health_last_sent_ms';

  /// Чистый детектор «пора ли слать heartbeat»: другая сборка → всегда да;
  /// та же сборка → только если прошло окно. Тестируется без SharedPreferences.
  @visibleForTesting
  static bool healthHeartbeatDue({
    required int? lastBuild,
    required DateTime? lastSent,
    required int currentBuild,
    required DateTime now,
  }) {
    if (lastBuild != currentBuild) return true;
    if (lastSent == null) return true;
    return now.difference(lastSent) >= _healthWindow;
  }

  /// ВТОРИЧНЫЙ liveness-сигнал: раз в сборку/окно шлёт `[health] build=N env=E`.
  /// Первичный liveness — серверный поллер, не зависящий от раскатки сборки.
  /// Персист троттла — SharedPreferences ЛЕНИВО (НЕ в `init()`, чтобы не
  /// блокировать инициализацию). No-op без мониторинга. Ошибки персиста глотаем
  /// (heartbeat — не критичный путь).
  static Future<void> reportHealthHeartbeat() async {
    if (!_active) return;
    try {
      final info = await PackageInfo.fromPlatform();
      final currentBuild = int.tryParse(info.buildNumber) ?? 0;
      final prefs = await SharedPreferences.getInstance();
      final lastBuild = prefs.getInt(_healthLastBuildKey);
      final lastSentMs = prefs.getInt(_healthLastSentKey);
      final lastSent = lastSentMs == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch(lastSentMs);
      final now = DateTime.now();
      if (!healthHeartbeatDue(
        lastBuild: lastBuild,
        lastSent: lastSent,
        currentBuild: currentBuild,
        now: now,
      )) {
        return;
      }
      // Счётчики шифрования — тегами, не в title: title — ключ группировки,
      // числа в нём размножили бы heartbeat на тысячи issue.
      final e2ee = await SessionHealthMetrics.take(prefs);
      final ui = await UiResponsivenessMonitor.takePersisted(prefs);
      Sentry.captureMessage(
        '$healthPrefix build=$currentBuild env=${AppConfig.monitoringEnv}',
        level: SentryLevel.info,
        withScope: (scope) {
          scope.setTag('liza.category', 'health');
          scope.setTag('liza.e2ee_received', '${e2ee.received}');
          scope.setTag('liza.e2ee_utd', '${e2ee.utd}');
          scope.setTag('liza.ui_active_ms', '${ui.activeUsageMs}');
          scope.setTag('liza.ui_active_hangs', '${ui.activeHangCount}');
          scope.setTag('liza.ui_max_active_pause_ms', '${ui.maxActivePauseMs}');
          scope.setTag(
            'liza.ui_sleep_bg_pauses',
            '${ui.sleepOrBackgroundCount}',
          );
        },
      );
      await prefs.setInt(_healthLastBuildKey, currentBuild);
      await prefs.setInt(_healthLastSentKey, now.millisecondsSinceEpoch);
    } catch (e) {
      // Heartbeat не критичен: сбой package_info/prefs не должен ронять старт.
      return;
    }
  }

  /// Title суточного отчёта о пушах с устройства. Под маркером `[health]` —
  /// notifier его глушит (`is_health`), в чат он не идёт: это данные для
  /// сравнения когорт, а не алёрт.
  ///
  /// ⚠️ В title НЕЛЬЗЯ писать `env=`: `fleet-health-poller.py` ищет живость
  /// флота как `title LIKE '[health]%' AND title LIKE '%env=prod%'`, и
  /// ежедневный отчёт замаскировал бы пропажу heartbeat. Окружение — тегом
  /// `liza.env`. Страж — `RL-push-health-report` (обе стороны).
  @visibleForTesting
  static String pushReportTitle(String platform) =>
      '$healthPrefix push-report platform=$platform';

  static const Duration _pushReportWindow = Duration(hours: 24);
  static final pushReportStatus = ValueNotifier<PushReportStatus>(
    PushReportStatus.idle,
  );
  static PushReportOutbox? _pushOutbox;
  static PackageInfo? _pushProducerInfo;

  /// Независимый от daily/manual gate сборщик на том же outbox/transport.
  static PushIncidentExporter? createPushIncidentExporter({
    required List<Map<String, Object?>> Function() accounts,
    required String platform,
    bool Function()? canSend,
  }) {
    if (!_active && _pushOutbox == null) return null;
    return PushIncidentExporter(
      journal: PushJournal.instance,
      outbox: _outbox,
      canSend: () => _pushNetworkAllowed() && (canSend?.call() ?? true),
      readNative: NativePushDiagnostics.readJournal,
      nativeStatus: () => NativePushDiagnostics.lastReadStatus,
      payload: () {
        final snapshot = accounts();
        final info = _pushProducerInfo;
        final tags = <String, String>{
          'liza.category': 'push-report',
          'liza.env': AppConfig.monitoringEnv,
          'liza.accounts': '${snapshot.length}',
          if (info != null) 'liza.build': info.buildNumber,
          if (info != null) 'liza.bundle': info.packageName,
          if (snapshot.firstOrNull?['device_id'] case final String device)
            'liza.device_id': device,
          'liza.lifecycle':
              WidgetsBinding.instance.lifecycleState?.name ?? 'unknown',
        };
        return {
          'title': pushReportTitle(platform),
          'tags': tags,
          if (info != null)
            'release':
                '${info.packageName}@${info.version}+${info.buildNumber}',
          'context': pushReportContext(
            counters: const {},
            journalTail: '',
            settings: const {},
            accounts: snapshot,
            nativeJournal: const [],
            platform: platform,
          ),
        };
      },
    );
  }

  @visibleForTesting
  static void setPushReportOutboxForTest(PushReportOutbox? outbox) {
    _pushOutbox = outbox;
    pushReportStatus.value = PushReportStatus.idle;
  }

  static PushReportOutbox get _outbox => _pushOutbox ??= PushReportOutbox(
    store: FilePushReportStore(),
    transport: () => SentryPushReportTransport(
      dsn: AppConfig.monitoringDsn,
      environment: AppConfig.monitoringEnv,
    ),
  );

  static void _syncPushStatus() {
    pushReportStatus.value = switch (_outbox.status) {
      PushReportDelivery.idle => PushReportStatus.idle,
      PushReportDelivery.pending => PushReportStatus.pending,
      PushReportDelivery.httpAccepted => PushReportStatus.httpAccepted,
      PushReportDelivery.failed => PushReportStatus.error,
    };
  }

  static bool _pushNetworkAllowed() {
    final state = WidgetsBinding.instance.lifecycleState;
    return state != AppLifecycleState.paused &&
        state != AppLifecycleState.detached;
  }

  static Future<bool> retryPushReports({bool Function()? canSend}) async {
    if (!_active || !_pushNetworkAllowed()) return false;
    try {
      final accepted = await _outbox.drain(
        DateTime.now(),
        canSend: () => _pushNetworkAllowed() && (canSend?.call() ?? true),
      );
      _syncPushStatus();
      return accepted;
    } catch (_) {
      pushReportStatus.value = PushReportStatus.error;
      return false;
    }
  }

  /// Потолок хвоста журнала в `extra`: события GlitchTip до ~56 КБ лежат целиком,
  /// но отчёт шлётся с каждого устройства — держим запас.
  static const int pushReportTailBytes = 24 * 1024;

  static const String pushReportContextKey = 'push_report';

  /// Ключи тегов когорты — закрытый словарь (AC-11): по ним сервер группирует
  /// устройства «версия ОС × модель × стиль баннера × копии приложения».
  static const Set<String> pushReportTagKeys = {
    'liza.env',
    'liza.build',
    'liza.bundle',
    'liza.device_id',
    'liza.accounts',
    'liza.os_version',
    'liza.lifecycle',
    'liza.auth',
    'liza.alert',
    'liza.alert_style',
    'liza.badge_setting',
    'liza.sound_setting',
    'liza.nc_setting',
    'liza.app_copies',
    'liza.legacy_copies',
    'liza.running_copies',
    'liza.install_location',
    'liza.lock_screen',
    'liza.time_sensitive',
    'liza.scheduled_delivery',
    'liza.channel_importance',
    'liza.battery_optimization',
    'liza.native_auto_display',
    // Разрешение на уведомления (`NotificationAuthTracker`).
    'liza.auth_first',
    'liza.auth_first_session',
    'liza.auth_prompt',
    'liza.auth_prompt_source',
    'liza.auth_prompt_ms',
    'liza.auth_req',
    'liza.auth_req_source',
    'liza.auth_req_before',
    'liza.auth_req_after',
    'liza.auth_req_err',
    'liza.auth_req_active',
    'liza.auth_req_window',
    'liza.auth_req_ms',
    'liza.auth_change',
    'liza.auth_change_gap_s',
  };

  static const int _tagValueMax = 32;

  /// Оставить только ключи словаря и обрезать значения — свободный текст в
  /// теги не просочится, кардинальность ограничена.
  @visibleForTesting
  static Map<String, String> sanitizePushReportTags(Map<String, String> raw) =>
      {
        for (final e in raw.entries)
          if (pushReportTagKeys.contains(e.key) && e.value.isNotEmpty)
            e.key: e.value.length > _tagValueMax
                ? e.value.substring(0, _tagValueMax)
                : e.value,
      };

  @visibleForTesting
  static bool pushReportDue({
    required DateTime? lastSent,
    required DateTime now,
  }) => lastSent == null || now.difference(lastSent) >= _pushReportWindow;

  /// Суточный сбор независим от повторов уже сохранённых снимков.
  static Future<bool> pushReportIsDue({bool manual = false}) async {
    if (!_active) {
      pushReportStatus.value = PushReportStatus.disabled;
      return false;
    }
    try {
      return await _outbox.isDue(DateTime.now(), manual: manual);
    } catch (_) {
      pushReportStatus.value = PushReportStatus.error;
      return false;
    }
  }

  /// Синхронная копия logged clients до native/network await. Содержимое
  /// custom правил (room id, display name, pattern) никогда не экспортируется.
  /// [subscriptions] — аддитивные статусы восстановления подписки (LABA-3363 AC #4).
  static List<Map<String, Object?>> collectPushAccounts(
    Iterable<Client> clients, {
    Map<String, bool> registrations = const {},
    Map<String, Map<String, Object?>> subscriptions = const {},
  }) => [
    for (final c in List<Client>.of(clients))
      if (c.isLogged())
        {
          'user_id': c.userID,
          'device_id': c.deviceID,
          'homeserver': c.homeserver?.toString(),
          if (c.clientName.isNotEmpty)
            'account_hash128': PushJournal.hash128(c.clientName),
          'registration': registrations[c.clientName] == true
              ? 'client_registered'
              : 'unknown',
          if (PushSubscriptionManager.sanitizeSubscriptionForReport(
                subscriptions[c.clientName],
              )
              case final sub?)
            'subscription': sub,
          'push_rules': {
            'status': PushRuleDefaults.deviations(c.globalPushRules) == null
                ? 'unknown'
                : 'observed',
            if (PushRuleDefaults.deviations(c.globalPushRules)
                case final deviations?)
              'default_deviations': deviations.length,
            if (c.globalPushRules?.override
                    ?.where((r) => r.ruleId == '.m.rule.master')
                    .firstOrNull
                case final master?)
              'master_enabled': master.enabled,
          },
        },
  ];

  /// Точные идентификаторы живут только в contexts. Ограничение числа/байтов
  /// явное: аккаунт не режется посередине, неполнота отражается в coverage.
  @visibleForTesting
  static Map<String, dynamic> pushReportContext({
    required Map<String, num> counters,
    required String journalTail,
    required Map<String, String> settings,
    required List<Map<String, Object?>> accounts,
    required List<Map<String, Object>> nativeJournal,
    required String platform,
    DateTime? settingsObservedAt,
    String nativeJournalStatus = 'unknown',
    Map<String, Object>? acks,
    Map<String, Object> journalCoverage = const {},
  }) {
    final bounded = <Map<String, Object?>>[];
    var bytes = 0;
    for (final account in accounts) {
      final clean = <String, Object?>{
        for (final key in [
          'user_id',
          'device_id',
          'homeserver',
          'push_rules',
          'registration',
        ])
          if (account.containsKey(key)) key: account[key],
        if (account['account_hash128'] case final String hash
            when RegExp(r'^[0-9a-f]{32}$').hasMatch(hash))
          'account_hash128': hash,
        if (PushSubscriptionManager.sanitizeSubscriptionForReport(
              account['subscription'],
            )
            case final sub?)
          'subscription': sub,
      };
      final size = utf8.encode(jsonEncode(clean)).length;
      if (bounded.length >= 16 || bytes + size > 32 * 1024) break;
      bytes += size;
      bounded.add(clean);
    }
    // Потери spool — cumulative gauge, не число потерь в текущие сутки.
    // Даже при успешном чтении такой журнал не доказывает полноту окна.
    var nativeLoss = 0;
    for (final entry in nativeJournal) {
      if (entry['s'] == 'diagnosticLoss' && entry['value'] is int) {
        final value = entry['value'] as int;
        if (value > nativeLoss) nativeLoss = value;
      }
    }
    final boundedNative = <Map<String, Object>>[];
    var nativeBytes = 0;
    for (final entry in nativeJournal.reversed) {
      final size = utf8.encode(jsonEncode(entry)).length;
      if (boundedNative.length >= 256 || nativeBytes + size > 128 * 1024) break;
      nativeBytes += size;
      boundedNative.add(entry);
    }
    final nativeTruncated = boundedNative.length != nativeJournal.length;
    final nativePartial =
        nativeLoss > 0 || nativeTruncated || nativeJournalStatus == 'partial';
    return {
      ...counters,
      'counters': counters,
      'native_loss': nativeLoss,
      'native_report_dropped': nativeJournal.length - boundedNative.length,
      'journal': journalTail,
      'settings': sanitizePushReportTags(settings),
      'settings_observed_at': settingsObservedAt?.toUtc().toIso8601String(),
      'accounts': bounded,
      'native_journal': boundedNative.reversed.toList(),
      'acks': ?acks,
      'coverage': {
        'accounts_total': accounts.length,
        'accounts_included': bounded.length,
        'truncated': bounded.length != accounts.length,
        'any_source_truncated':
            bounded.length != accounts.length ||
            nativeTruncated ||
            journalCoverage['tail_truncated'] == true,
        'counter_scope': 'installation',
        'journal_account_binding': 'per_record_when_present',
        'account_mapping_scope': 'report_snapshot_only',
        'record_event_hash': 'sha256-128_when_present',
        'dart_journal': {
          'status': journalCoverage.isEmpty
              ? 'unknown'
              : 'bounded_observations',
          for (final key in const [
            'retained_entries',
            'exported_entries',
            'first_exported_ms',
            'last_exported_ms',
            'ring_evictions_since_start',
            'pending_evictions_since_start',
            'disk_evictions_since_start',
            'persistence_failures_since_start',
          ])
            if (journalCoverage[key] case final int value when value >= 0)
              key: value,
          if (journalCoverage['tail_truncated'] case final bool truncated)
            'tail_truncated': truncated,
          'counter_scope': 'process_lifetime',
          'prior_process_losses': 'unknown',
          'crash_tail': 'best_effort_5s',
        },
        'legacy_event_hash': 'sha256-32',
        'legacy_hash_correlation': 'approximate',
        'local_shown_semantics': 'submitted_to_os',
        'native_journal': nativePartial ? 'partial' : nativeJournalStatus,
        'native_truncated': nativeTruncated,
        'native_loss_semantics': 'cumulative_unknown_window',
        'native_persistence': 'best_effort',
        'native_crash_tail': 'async_pending_unknown_after_process_exit',
        'native_window': nativePartial ? 'unknown' : 'bounded_observations',
        'native_received':
            boundedNative.any(
              (r) => const {'nseReceived', 'fcmReceived'}.contains(r['s']),
            )
            ? 'observed'
            : 'unknown',
        'os_display': 'unknown',
        'android_auto_display': platform == 'android'
            ? 'unknown'
            : 'unsupported',
      },
    };
  }

  /// bool означает HTTP ACK. Пустой/чужой ACK и ошибка оставляют pending.
  /// Тесты используют outbox с транспортом, возвращающим expected event_id.
  static Future<bool> reportPushHealth({
    required String platform,
    required Map<String, String> tags,
    required Map<String, num> counters,
    required String journalTail,
    List<Map<String, Object?>> accounts = const [],
    List<Map<String, Object>> nativeJournal = const [],
    String? release,
    DateTime? settingsObservedAt,
    String nativeJournalStatus = 'unknown',
    DateTime? now,
    bool force = false,
    bool Function()? canSend,
    Map<String, Object>? acks,
    Map<String, Object> journalCoverage = const {},
  }) async {
    if (!_active && _pushOutbox == null) {
      pushReportStatus.value = PushReportStatus.disabled;
      return false;
    }
    try {
      final at = now ?? DateTime.now();
      final cleanTags = sanitizePushReportTags(tags);
      final enqueued = await _outbox.enqueue(
        {
          'title': pushReportTitle(platform),
          'tags': {'liza.category': 'push-report', ...cleanTags},
          if (release != null) 'release': release,
          'context': pushReportContext(
            counters: counters,
            journalTail: journalTail,
            settings: cleanTags,
            accounts: accounts,
            nativeJournal: nativeJournal,
            nativeJournalStatus: nativeJournalStatus,
            settingsObservedAt: settingsObservedAt,
            platform: platform,
            acks: acks,
            journalCoverage: journalCoverage,
          ),
        },
        at,
        manual: force,
      );
      _syncPushStatus();
      if (!enqueued && _outbox.status == PushReportDelivery.failed) {
        return false;
      }
      final accepted = await _outbox.drain(
        at,
        canSend: () => _pushNetworkAllowed() && (canSend?.call() ?? true),
      );
      _syncPushStatus();
      return accepted;
    } catch (_) {
      pushReportStatus.value = PushReportStatus.error;
      return false;
    }
  }

  /// Оконный агрегатор дрейфа бейджа — один сигнал за окно (captureMessage без
  /// троттла залил бы GlitchTip потоком на каждый sync).
  static final BadgeDriftAggregator _badgeDrift = BadgeDriftAggregator();

  /// Оконный агрегатор РАСХОЖДЕНИЯ РЕНДЕРА бейджа — зеркало [_badgeDrift].
  static final BadgeMismatchAggregator _badgeMismatch =
      BadgeMismatchAggregator();

  /// Префикс title сигнала о расхождении рендера бейджа. Отдельный маркер от
  /// `[video-/audio-/media-]` — своя комната «Liza · Бейдж» (notifier роутит по
  /// `[badge-mismatch]`). Платформа — В TITLE (низкая кардинальность ios/macos
  /// для дедупа `room|title`), числа expected/shown — в теги (PII нет). Контракт
  /// запинен с обеих сторон: клиент здесь + `servers/monitoring-notifier`.
  static const String badgeMismatchPrefix = '[badge-mismatch]';

  /// Стабильный low-cardinality title: префикс + платформа. Числа НЕ в title
  /// (иначе GlitchTip расклеит issue по каждому значению) — они в тегах.
  static String badgeMismatchTitle(String platform) =>
      '$badgeMismatchPrefix platform=$platform';

  /// Итог чистки комнат-призраков (`ghost_room_prune.dart`). Шлётся только
  /// когда кандидаты были: ноль удалений при кандидатах тоже сигнал, а
  /// `aborted` = сработал предохранитель — смотреть руками. Только числа:
  /// id комнат — ПД переписки.
  static void reportGhostRooms({
    required int candidates,
    required int probed,
    required int removed,
    required bool aborted,
    bool resynced = false,
  }) {
    if (!_active) return;
    Sentry.captureMessage(
      '[ghost-room] removed=$removed aborted=$aborted resync=$resynced',
      level: SentryLevel.warning,
      withScope: (scope) {
        scope.setTag('ghost_candidates', '$candidates');
        scope.setTag('ghost_probed', '$probed');
        scope.setTag('ghost_removed', '$removed');
        scope.setTag('ghost_aborted', '$aborted');
        scope.setTag('ghost_resync', '$resynced');
      },
    );
  }

  /// Наблюдение дрейфа бейджа (ВТОРИЧНЫЙ, human-facing сигнал): серверное
  /// push-payload `counts.unread` против пост-sync СЫРОГО серверного числа
  /// непрочитанных комнат ([postSyncRaw] = комнаты с notificationCount>0 +
  /// приглашения, НЕ topology-filtered — иначе поймали бы штатный зазор скрытых
  /// комнат). Расхождение = симптом серверной грязи `event_push_summary` (корень
  /// накопительной инфляции бейджа). Только числа — PII не уходит. Оконно
  /// агрегируется (как sync-таймауты). No-op без мониторинга / при drift < порога.
  ///
  /// Honest-gap: ловится только когда Dart жив (foreground/alive-push). При
  /// полностью закрытом приложении бейдж пишет NSE/native и сигнал слеп —
  /// первичный источник полноты — серверный view `analytics.push_summary_drift`.
  static void reportBadgeDrift({
    required int pushUnread,
    required int postSyncRaw,
    DateTime? now,
  }) {
    if (!_active) return;
    final flushed = _badgeDrift.observe(
      pushUnread,
      postSyncRaw,
      now ?? DateTime.now(),
    );
    if (flushed == null || flushed.count == 0) return;
    Sentry.captureMessage(
      'Badge count drift',
      level: SentryLevel.warning,
      withScope: (scope) {
        scope.setTag('drift_events', '${flushed.count}');
        scope.setTag('drift_max', '${flushed.maxDrift}');
      },
    );
  }

  /// Наблюдение РАСХОЖДЕНИЯ РЕНДЕРА бейджа (симптом, который знает ТОЛЬКО
  /// устройство): [expected] — клиент-авторитетное `AppBadge.visibleUnreadCount`;
  /// [shown] — то, что платформа реально держит на иконке (`FlutterNewBadger
  /// .getBadge()` = applicationIconBadgeNumber на iOS, dockTile-слой на macOS).
  /// Расхождение = бейдж на иконке разъехался с клиентским счётом (залипшая «N»,
  /// не снявшийся badge, или наоборот пусто при непрочитанных). Только числа —
  /// PII не уходит. Оконно агрегируется.
  ///
  /// [shown] == null (getBadge вернул null / бейдж запрещён) → НЕ сигнал:
  /// read-back невозможен, расхождение неизмеримо. Вызывающая сторона обязана
  /// пропускать null-read (см. background_push.updateBadgeCount).
  ///
  /// Honest-gap: ловится только когда Dart жив (foreground). При закрытом
  /// приложении иконку двигает NSE/native — сигнал слеп. Первичная полнота у
  /// серверного view `analytics.push_summary_drift`.
  static void reportBadgeRenderMismatch({
    required int expected,
    required int? shown,
    DateTime? now,
  }) {
    if (!_active) return;
    if (shown == null) return;
    final flushed = _badgeMismatch.observe(
      expected,
      shown,
      now ?? DateTime.now(),
    );
    if (flushed == null || flushed.count == 0) return;
    final platform = Platform.isIOS
        ? 'ios'
        : (Platform.isMacOS ? 'macos' : 'other');
    Sentry.captureMessage(
      badgeMismatchTitle(platform),
      level: SentryLevel.warning,
      withScope: (scope) {
        scope.setTag('liza.category', 'badge');
        scope.setTag('mismatch_events', '${flushed.count}');
        scope.setTag('mismatch_max_delta', '${flushed.maxDelta}');
        scope.setTag('mismatch_last_expected', '${flushed.lastExpected}');
        scope.setTag('mismatch_last_shown', '${flushed.lastShown}');
      },
    );
  }

  /// Заголовок generic-catch sync-цикла matrix SDK 4.1.0 (client.dart:2496),
  /// под которым TimeoutException из `/sync` доходит до моста. При апгрейде
  /// SDK сверить, что строка не изменилась — иначе агрегация молча отвалится.
  static const String _sdkSyncErrorTitle = 'Error during processing events';

  /// Агрегат sync-таймаутов: одно warning-сообщение за окно с разбивкой
  /// foreground/background вместо потока error-событий. Деградация Synapse
  /// выглядит как высокий foreground-счёт у многих устройств одновременно;
  /// фоновые — штатная заморозка процесса iOS. Хвост последнего окна при
  /// убийстве процесса теряется — приемлемо для warning-телеметрии.
  static const Duration _syncTimeoutWindow = Duration(minutes: 10);
  static DateTime? _syncTimeoutWindowStart;
  static int _syncTimeoutFg = 0;
  static int _syncTimeoutBg = 0;

  static void _countSyncTimeout() {
    final now = DateTime.now();
    final start = _syncTimeoutWindowStart;
    if (start != null && now.difference(start) >= _syncTimeoutWindow) {
      _flushSyncTimeouts();
    }
    _syncTimeoutWindowStart ??= now;
    final state = WidgetsBinding.instance.lifecycleState;
    // null = lifecycle ещё неизвестен (ранний старт) — считаем foreground,
    // чтобы не занижать «подозрительную» часть сигнала.
    if (state == null || state == AppLifecycleState.resumed) {
      _syncTimeoutFg++;
    } else {
      _syncTimeoutBg++;
    }
  }

  static void _flushSyncTimeouts() {
    final fg = _syncTimeoutFg;
    final bg = _syncTimeoutBg;
    _syncTimeoutFg = 0;
    _syncTimeoutBg = 0;
    _syncTimeoutWindowStart = null;
    if (fg + bg == 0) return;
    // Текст константный: GlitchTip группирует message-события по тексту,
    // вся вариативность — только в тегах.
    Sentry.captureMessage(
      'Sync timeouts in 10m window',
      level: SentryLevel.warning,
      withScope: (scope) {
        scope.setTag('timeout_total', '${fg + bg}');
        scope.setTag('timeout_foreground', '$fg');
        scope.setTag('timeout_background', '$bg');
      },
    );
  }

  /// Строит `SentryUser` из Matrix ID пострадавшего. ЧИСТАЯ функция (тестируется
  /// без Sentry/`_active`): `id` = полный mxid (@localpart:server), `username` =
  /// localpart (синхронный разбор, без сетевого fetchOwnProfile — логин не
  /// блокируем), `name` = display name (best-effort, обычно null на этом слое).
  ///
  /// localpart из `@localpart:server`: берём между `@` и первым `:`. Для
  /// невалидного mxid (нет `@`/`:`) — как есть, чтобы не терять идентификатор.
  @visibleForTesting
  static SentryUser buildSentryUser(
    String matrixUserId, {
    String? displayName,
  }) {
    var localpart = matrixUserId;
    if (localpart.startsWith('@')) localpart = localpart.substring(1);
    final colon = localpart.indexOf(':');
    if (colon >= 0) localpart = localpart.substring(0, colon);
    return SentryUser(id: matrixUserId, username: localpart, name: displayName);
  }

  /// Прикрепляет ЛИЧНОСТЬ пользователя к событиям в self-hosted GlitchTip, чтобы
  /// владелец мог узнать, КОМУ писать «перепроверь» по медиа-сбою (`[video-*]`/
  /// `[audio-*]`/`[media-*]`). Кладёт реальный mxid + localpart в scope-user.
  ///
  /// ⚠️ Осознанное снятие прежнего инварианта hash-only (был `setUserHash` →
  /// sha256): личность НУЖНА для контакта с пострадавшим. Безопасно, потому что:
  /// (1) GlitchTip self-hosted (за auth, периметр владельца); (2) `SentryUser`
  /// живёт в scope события, а НЕ в `captureMessage(title)` — а в чат «Liza ·
  /// Медиа» notifier перекладывает ТОЛЬКО title/body/url/env (webhook GlitchTip),
  /// scope-user туда физически не доезжает. То есть mxid виден в GlitchTip UI
  /// (секция Users), но в чат НЕ утекает. `sendDefaultPii=false` явный setUser НЕ
  /// режет — это намеренно. Причина снятия инварианта — реестр
  /// `RL-video-playback-monitoring-signal` + `howItWoks/monitoring/videoMonitoring.md`.
  ///
  /// Глобальный scope (как было у `setUserHash`): при типичном одном аккаунте
  /// корректно. Мультиаккаунт (последний логин перебивает scope-user) —
  /// per-event атрибуция через `withScope` вынесена в FU-3.
  static void setUserIdentity(String matrixUserId, {String? displayName}) {
    if (!_active) return;
    Sentry.configureScope(
      (scope) => scope.setUser(
        buildSentryUser(matrixUserId, displayName: displayName),
      ),
    );
  }

  static void clearUser() {
    if (!_active) return;
    Sentry.configureScope((scope) => scope.setUser(null));
  }

  /// Что выставить в scope по списку залогиненных аккаунтов. ЧИСТАЯ функция
  /// для стража: `user` — первый аккаунт (основной), остальное — теги.
  @visibleForTesting
  static ({SentryUser? user, Map<String, String> tags}) identityFor(
    List<({String userId, String? deviceId})> accounts,
  ) {
    if (accounts.isEmpty) return (user: null, tags: const {});
    final primary = accounts.first;
    return (
      user: buildSentryUser(primary.userId),
      tags: {
        'liza.accounts': '${accounts.length}',
        if (primary.deviceId != null) 'liza.device_id': primary.deviceId!,
      },
    );
  }

  /// Идемпотентная атрибуция: зовётся на старте для ВСЕХ восстановленных
  /// сессий и на каждую смену состава аккаунтов.
  ///
  /// Почему не через `handleLoginStateChange`: подписка восстановленных
  /// клиентов идёт с `replayCachedLoggedIn=false` (go_router не переносит
  /// спонтанный redirect на старте), поэтому `loggedIn` у них не приходит
  /// никогда — и до 2026-10-16 у 98% событий GlitchTip не было пользователя
  /// (61 из 3650 за 14 дней).
  static void syncIdentity(List<({String userId, String? deviceId})> accounts) {
    if (!_active) return;
    final identity = identityFor(accounts);
    Sentry.configureScope((scope) {
      scope.setUser(identity.user);
      for (final key in const ['liza.accounts', 'liza.device_id']) {
        if (!identity.tags.containsKey(key)) scope.removeTag(key);
      }
      for (final e in identity.tags.entries) {
        scope.setTag(e.key, e.value);
      }
    });
  }

  /// Фильтрация события перед отправкой: отбрасываем сетевые/IO-исключения
  /// и шумные ошибки файлового кэша (matrix SDK TOCTOU race).
  static FutureOr<SentryEvent?> _beforeSend(SentryEvent event, Hint hint) {
    // Геттер throwable сам разворачивает ThrowableMechanism до исходного
    // исключения — `is`-проверки работают без доппреобразований.
    final throwable = event.throwable;
    if (throwable == null) return event;

    if (_isNetworkError(throwable)) return null;

    if (isTransientKeychainLock(throwable)) return null;

    if (_isFileCacheNoise(throwable, event)) return null;

    if (isWebIndexedDbLifecycleNoise(throwable, event: event)) return null;

    return event;
  }

  /// Временная блокировка системного Keychain iOS/macOS (#2416): пока экран
  /// заблокирован, экран повтора старта сам перепроверяет чтение по таймеру
  /// (до `_maxKeychainLockedBoots`). Не шлём десятки/сотни fatal-событий в
  /// GlitchTip с одного заблокированного устройства.
  @visibleForTesting
  static bool isTransientKeychainLock(Object throwable) =>
      isKeychainLockedError(throwable);

  /// Web-артефакты IndexedDB при сворачивании/закрытии вкладки браузера
  /// (#2401, #2402, #2403): Chrome обрывает активные IDBTransaction и закрывает
  /// IDBDatabase, из-за чего `IndexedDBBox` внутри `package:matrix` бросает
  /// `AbortError`, `InvalidStateError (... connection is closing)` и двойной
  /// колбэк `IDBTransaction` → `Bad state: Future already completed`.
  /// Настоящие `Future already completed` вне `IDBTransaction` не подавляются.
  @visibleForTesting
  static bool isWebIndexedDbLifecycleNoise(
    Object throwable, {
    SentryEvent? event,
    StackTrace? stack,
    bool isWeb = kIsWeb,
  }) {
    if (!isWeb) return false;
    final msg = throwable.toString();
    if (msg.contains('[IndexedDBBox]') && msg.contains('AbortError')) {
      return true;
    }
    if (msg.contains('InvalidStateError') &&
        msg.contains('IDBDatabase') &&
        msg.contains('closing')) {
      return true;
    }
    if (msg.contains('Future already completed')) {
      if (stack != null && stack.toString().contains('IDBTransaction')) {
        return true;
      }
      final frames = event?.exceptions?.expand(
        (e) => e.stackTrace?.frames ?? <SentryStackFrame>[],
      );
      if (frames != null &&
          frames.any((f) => f.function?.contains('IDBTransaction') ?? false)) {
        return true;
      }
    }
    return false;
  }

  /// [PathNotFoundException] (iOS чистит Library/Caches/ между dir.list() и
  /// file.delete()) и [PathAccessException] (Windows: файл кэша залочен другим
  /// процессом, errno 32) из deleteOldFiles/deleteFile/getFile/storeFile —
  /// шумовой TOCTOU-класс файл-кэша. SafeDatabaseApi перехватывает оба, но на
  /// случай если исключение пролетит мимо — фильтруем и здесь.
  static bool _isFileCacheNoise(Object throwable, SentryEvent event) {
    if (throwable is! PathNotFoundException &&
        throwable is! PathAccessException) {
      return false;
    }
    final frames = event.exceptions?.expand(
      (e) => e.stackTrace?.frames ?? <SentryStackFrame>[],
    );
    if (frames == null) return false;
    return frames.any(
      (f) =>
          f.function != null &&
          (f.function!.contains('deleteOldFiles') ||
              f.function!.contains('deleteFile') ||
              f.function!.contains('getFile') ||
              f.function!.contains('storeFile')) &&
          (f.absPath?.contains('database_file_storage') ?? false),
    );
  }
}

/// Оконный агрегатор дрейфа бейджа — ЧИСТЫЙ и тестируемый (принимает `now`,
/// состояние держит сам, эмит — через возвращаемое значение, без зависимости от
/// Sentry). Один сигнал за окно вместо потока на каждый sync.
///
/// Порог 2: диагностика 2026-08-14 нашла 13 застрявших комнат — реальный дрейф
/// исчисляется единицами-десятками, а не «1»; ниже порога — штатная
/// рассинхронизация момента открытия приложения. Хвост последнего окна при
/// убийстве процесса теряется — приемлемо для warning-телеметрии (как sync-таймауты).
class BadgeDriftAggregator {
  BadgeDriftAggregator({
    this.threshold = 2,
    this.window = const Duration(minutes: 10),
  });

  final int threshold;
  final Duration window;

  DateTime? _windowStart;
  int _count = 0;
  int _maxDrift = 0;

  /// Сколько наблюдений дрейфа накоплено в текущем (ещё не сброшенном) окне.
  @visibleForTesting
  int get pendingCount => _count;

  /// Чистый детектор: величина дрейфа = серверное − клиентское сырое. ≤0 — дрейфа
  /// нет (клиент считающий МЕНЬШЕ сервера — не патология, это и есть цель фикса).
  static int amount(int pushUnread, int postSyncRaw) =>
      pushUnread - postSyncRaw;

  /// Зарегистрировать наблюдение. Возвращает payload `(count, maxDrift)`, когда
  /// истёкшее окно надо ЭМИТИТЬ (первое наблюдение нового окна сбрасывает
  /// предыдущее), иначе null. Наблюдение с `drift < threshold` игнорируется, но
  /// сброс истёкшего окна всё равно происходит.
  ({int count, int maxDrift})? observe(
    int pushUnread,
    int postSyncRaw,
    DateTime now,
  ) {
    ({int count, int maxDrift})? flushed;
    final start = _windowStart;
    if (start != null && now.difference(start) >= window) {
      flushed = (count: _count, maxDrift: _maxDrift);
      _count = 0;
      _maxDrift = 0;
      _windowStart = null;
    }
    final drift = amount(pushUnread, postSyncRaw);
    if (drift < threshold) return flushed;
    _windowStart ??= now;
    _count++;
    if (drift > _maxDrift) _maxDrift = drift;
    return flushed;
  }
}

/// Оконный агрегатор РАСХОЖДЕНИЯ РЕНДЕРА бейджа — ЧИСТЫЙ и тестируемый (принимает
/// `now`, состояние держит сам, эмит через возвращаемое значение). Зеркало
/// [BadgeDriftAggregator]. Один сигнал за окно вместо потока на каждый sync.
/// threshold=1: любое подтверждённое расхождение iconBadge↔expected — уже дефект
/// (в отличие от серверного drift, где ниже 2 — штатный зазор момента открытия;
/// read-back-расхождение штатного зазора не имеет).
class BadgeMismatchAggregator {
  BadgeMismatchAggregator({
    this.threshold = 1,
    this.window = const Duration(minutes: 20),
  });

  final int threshold;
  final Duration window;

  DateTime? _windowStart;
  int _count = 0;
  int _maxDelta = 0;
  int _lastExpected = 0;
  int _lastShown = 0;

  @visibleForTesting
  int get pendingCount => _count;

  /// |expected − shown|: величина расхождения рендера. 0 — рендер совпал.
  static int delta(int expected, int shown) => (expected - shown).abs();

  /// Зарегистрировать наблюдение. Возвращает payload, когда истёкшее окно надо
  /// ЭМИТИТЬ (первое наблюдение нового окна сбрасывает предыдущее), иначе null.
  /// Наблюдение с `delta < threshold` (совпало) игнорируется, но сброс истёкшего
  /// окна всё равно происходит.
  ({int count, int maxDelta, int lastExpected, int lastShown})? observe(
    int expected,
    int shown,
    DateTime now,
  ) {
    ({int count, int maxDelta, int lastExpected, int lastShown})? flushed;
    final start = _windowStart;
    if (start != null && now.difference(start) >= window) {
      flushed = (
        count: _count,
        maxDelta: _maxDelta,
        lastExpected: _lastExpected,
        lastShown: _lastShown,
      );
      _count = 0;
      _maxDelta = 0;
      _windowStart = null;
    }
    final d = delta(expected, shown);
    if (d < threshold) return flushed;
    _windowStart ??= now;
    _count++;
    if (d > _maxDelta) _maxDelta = d;
    _lastExpected = expected;
    _lastShown = shown;
    return flushed;
  }
}

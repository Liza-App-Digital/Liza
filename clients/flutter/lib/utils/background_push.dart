import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:ui';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'package:collection/collection.dart';
import 'package:fcm_shared_isolate/fcm_shared_isolate.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_new_badger/flutter_new_badger.dart';
import 'package:http/http.dart' as http;
import 'package:matrix/matrix.dart';

import 'package:liza/utils/journey.dart';
import 'package:unifiedpush/unifiedpush.dart';
import 'package:unifiedpush_ui/unifiedpush_ui.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/main.dart';
import 'package:liza/utils/android_room_notification.dart';
import 'package:liza/utils/apns_push_service.dart';
import 'package:liza/utils/app_badge.dart';
import 'package:liza/utils/monitoring.dart';
import 'package:liza/utils/news_audience.dart';
import 'package:liza/utils/notification_background_handler.dart';
import 'package:liza/utils/notification_health.dart';
import 'package:liza/utils/push_client_resolver.dart';
import 'package:liza/utils/push_event_metadata.dart';
import 'package:liza/utils/push_helper.dart';
import 'package:liza/utils/push_acks.dart';
import 'package:liza/utils/push_journal.dart';
import 'package:liza/utils/push_probe_api.dart';
import 'package:liza/utils/push_subscription_manager.dart';
import 'package:liza/utils/push_tap_navigation.dart';
import 'package:liza/utils/unseen_messages.dart';
import 'package:liza/widgets/liza_app.dart';
import '../config/app_config.dart';
import '../config/setting_keys.dart';
import '../widgets/matrix.dart';
import 'platform_infos.dart';

class _LocalBannerObservation {
  _LocalBannerObservation({
    this.originServerTs,
    this.clientName,
    required this.mediaKind,
    required this.relationKind,
    this.relationTargetId,
  });

  final DateTime? originServerTs;
  final String? clientName;
  final PushMediaKind mediaKind;
  final PushRelationKind relationKind;
  final String? relationTargetId;
  DateTime? submittedAt;
}

typedef _BannerEvent = (String? clientName, String eventId);

class _SystemBannerAccount {
  int misses = 0;
  DateTime? nextProbe;
  int waiting = 0;
  bool burstMissCounted = false;
  final pendingEvents = <String, int>{};

  void resetMisses() {
    misses = 0;
    nextProbe = null;
    burstMissCounted = false;
  }
}

class NoTokenException implements Exception {
  String get cause => 'Cannot get firebase token';
}

/// Нарисует ли система баннер по этому APNs-payload. Без `aps` в сообщении
/// судить не по чему — считаем, что да (прежнее поведение).
bool apnsPayloadHasBanner(Map<String, dynamic> raw) {
  final aps = raw['aps'];
  return aps is! Map || aps['alert'] != null;
}

class BackgroundPush {
  static BackgroundPush? _instance;
  final FlutterLocalNotificationsPlugin _flutterLocalNotificationsPlugin =
      FlutterLocalNotificationsPlugin();

  /// Все залогиненные клиенты устройства (мультиаккаунт). Pusher регистрируется
  /// для КАЖДОГО, входящий пуш/тап маршрутизируется по `client_name`
  /// (`push_client_resolver.dart`). Живой список — из `MatrixState`, в
  /// background-fetch режиме — снимок из `ClientManager`.
  final List<Client> _clients;
  List<Client> get clients => matrix?.widget.clients ?? _clients;

  /// Бейдж-клиент: ОДИН фиксированный писатель числа на иконке/App Group
  /// (первый в списке), чтобы при мультиаккаунте бейдж не мигал между
  /// аккаунтами. Сохраняет имя `client` для единственного аккаунта.
  Client get client => clients.first;
  MatrixState? matrix;
  String? _fcmToken;
  void Function(String errorMsg, {Uri? link})? onFcmError;
  L10n? l10n;

  Future<void> loadLocale() async {
    final context = matrix?.context;
    // inspired by _lookupL10n in .dart_tool/flutter_gen/gen_l10n/l10n.dart
    l10n ??=
        (context != null ? L10n.of(context) : null) ??
        (await L10n.delegate.load(PlatformDispatcher.instance.locale));
  }

  final pendingTests = <String, Completer<void>>{};
  bool firebaseEnabled = false;

  /// Сериализованный менеджер подписок per-client (LABA-3363): поколения,
  /// ротация токенов, изоляция logout/os_denied и учёт эпизодов восстановления.
  final PushSubscriptionManager subscriptionManager = PushSubscriptionManager();

  /// Монотонное поколение источника токена устройства (P0-2): синхронно
  /// увеличивается в `onApnsTokenRefresh`/`onFcmTokenRefresh`, чтобы поздний
  /// ответ `getToken()` не перетёр более новый токен.
  int _tokenEpoch = 0;

  /// Отменяемые таймеры отложенного восстановления (cooldown, P1-1) и
  /// отложенной серверной сверки после неоднозначного POST (P1-3).
  final Map<String, Timer> _recoveryTimers = {};
  final Map<String, Timer> _reconcileTimers = {};
  int _upEpoch = 0;

  /// Задержки повторных серверных сверок после неоднозначного таймаута POST
  /// (P1-3): 2 шага покрывают поздний commit сервера > 5 с.
  @visibleForTesting
  List<Duration> delayedReconcileDelays = const [
    Duration(seconds: 5),
    Duration(seconds: 30),
  ];

  /// Подмена проверки запрета уведомлений ОС (для host-тестов).
  @visibleForTesting
  Future<bool> Function()? osDeniedCheckOverride;

  /// Подмена получения токена устройства (для host-тестов восстановления).
  @visibleForTesting
  Future<String?> Function()? tokenFetcherOverride;

  /// Подмена репортера `[push-fail]` (для host-тестов).
  @visibleForTesting
  void Function(String reason)? pushIssueReporterOverride;

  /// Признак того, что слушатель Android `liza/push_tap` уже установлен
  /// (только в UI-процессе, НЕ в background-only изоляте).
  bool _androidPushTapListening = false;

  /// Дедуп `tap_id` из очереди `MainActivity` (защита от двойной навигации).
  final List<String> _handledAndroidTapIds = [];
  static const int _maxHandledTapIds = 64;

  /// Признак того, что пушер успешно зарегистрирован на homeserver-е (либо был
  /// уже корректно настроен ранее) — per-client (ключ `clientName`), т.к. при
  /// мультиаккаунте pusher у каждого аккаунта свой. Используется hook-ом на
  /// resume в `MatrixState.didChangeAppLifecycleState`, чтобы не дёргать
  /// `setupPush()` после холодного старта, где регистрация уже прошла.
  final Map<String, bool> pusherRegisteredByClient = {};

  /// Снимок состояния подписок для суточного отчёта `push-report` (AC #4).
  Map<String, Map<String, Object?>> subscriptionReportSnapshots() =>
      subscriptionManager.reportSnapshots();

  /// Последний pushkey, с которым шла регистрация pusher'а. Нужен только
  /// для `pushkey_hash` в подтверждениях Ф1.1 — сырым никуда не уходит.
  String? lastPushkey;

  /// Все залогиненные клиенты зарегистрированы (агрегат для мониторинга
  /// `[push-config] no_pusher` и resume-хука).
  bool get pusherRegistered => clients
      .where((c) => c.isLogged())
      .every((c) => pusherRegisteredByClient[c.clientName] == true);
  set pusherRegistered(bool value) {
    for (final c in clients) {
      pusherRegisteredByClient[c.clientName] = value;
    }
  }

  /// Время последнего вызова `setupPush()`. Защита от частых повторных
  /// вызовов из lifecycle-хука (например, быстрые resume/pause).
  DateTime? _lastSetupPushAt;

  // On iOS/macOS use native APNs/no-FCM, on Android keep FCM
  final firebase = (Platform.isIOS || Platform.isMacOS)
      ? null
      : FcmSharedIsolate();
  final apns = (Platform.isIOS || Platform.isMacOS) ? ApnsPushService() : null;

  DateTime? lastReceivedPush;

  bool upAction = false;

  void _init() async {
    firebaseEnabled = true;
    try {
      mainIsolateReceivePort?.listen((message) async {
        try {
          await notificationTap(
            NotificationResponseJson.fromJsonString(message),
            clients: clients,
            onClientResolved: _activateClient,
            router: LizaApp.router,
            l10n: l10n,
          );
        } catch (e, s) {
          Logs().wtf('Main Notification Tap crashed', e, s);
        }
      });
      if (PlatformInfos.isAndroid) {
        final port = ReceivePort();
        IsolateNameServer.removePortNameMapping('background_tab_port');
        IsolateNameServer.registerPortWithName(
          port.sendPort,
          'background_tab_port',
        );
        port.listen((message) async {
          try {
            await notificationTap(
              NotificationResponseJson.fromJsonString(message),
              clients: clients,
              onClientResolved: _activateClient,
              router: LizaApp.router,
              l10n: l10n,
            );
          } catch (e, s) {
            Logs().wtf('Main Notification Tap crashed', e, s);
          }
        });
      }
      // Снимок статуса разрешения ДО и ПОСЛЕ запроса flutter_local_notifications
      // (на свежей установке это первый и единственный запрос — до входа в
      // аккаунт `setupPusher`/`setupFirebase` не зовутся). «До» читается строго
      // раньше `initialize`, иначе «запрет уже был» и «система отказала на
      // запросе» неотличимы (reliability-plan.md §1a, H-A/H-G). Только
      // наблюдение: таймаут 500 мс, в local/E2E не трогаем.
      final flnAuthProbe =
          (Platform.isIOS || Platform.isMacOS) &&
          !AppConfig.isLocal &&
          apns != null;
      final flnStarted = DateTime.now();
      final flnBefore = flnAuthProbe
          ? await apns!.authorizationStatus(
              timeout: const Duration(milliseconds: 500),
              hasSession: clients.any((c) => c.isLogged()),
            )
          : null;
      final flnGranted = await _flutterLocalNotificationsPlugin.initialize(
        InitializationSettings(
          android: const AndroidInitializationSettings('notifications_icon'),
          iOS: DarwinInitializationSettings(
            // В E2E/local (`APP_ENV=local`) НЕ запрашиваем разрешение на
            // уведомления — иначе `initialize()` показывает нативный iOS-диалог
            // «разрешение на уведомления» на старте, а device-flow (flutter
            // tester/simctl/AX) его не тапает и прогон виснет на онбординге.
            // В проде `isLocal` — compile-time false → поведение байт-в-байт
            // прежнее (push не затрагивается).
            requestSoundPermission: !AppConfig.isLocal,
            requestAlertPermission: !AppConfig.isLocal,
            requestBadgePermission: !AppConfig.isLocal,
            defaultPresentSound: true,
            defaultPresentAlert: true,
            defaultPresentBadge: true,
            defaultPresentBanner: true,
            defaultPresentList: true,
          ),
          macOS: DarwinInitializationSettings(
            // Тот же гейт, что iOS: в E2E/local не показываем нативный
            // notif-диалог (вешает `flutter run -d macos --APP_ENV=local` и
            // device-flow). Прод — isLocal compile-time false.
            requestSoundPermission: !AppConfig.isLocal,
            requestAlertPermission: !AppConfig.isLocal,
            requestBadgePermission: !AppConfig.isLocal,
            defaultPresentSound: true,
            defaultPresentAlert: true,
            defaultPresentBadge: true,
            defaultPresentBanner: true,
            defaultPresentList: true,
          ),
          windows: WindowsInitializationSettings(
            appName: AppSettings.applicationName.value,
            appUserModelId: AppConfig.appId,
            guid: 'a1b2c3d4-e5f6-7890-abcd-ef1234567890',
          ),
        ),
        onDidReceiveNotificationResponse: (response) => notificationTap(
          response,
          clients: clients,
          onClientResolved: _activateClient,
          router: LizaApp.router,
          l10n: l10n,
        ),
        onDidReceiveBackgroundNotificationResponse: notificationTapBackground,
      );
      if (flnAuthProbe) {
        final elapsedMs = DateTime.now().difference(flnStarted).inMilliseconds;
        final after = await apns!.authorizationStatus(
          timeout: const Duration(milliseconds: 500),
        );
        unawaited(
          NotificationAuthTracker.noteRequest(
            AuthRequestResult(
              granted: flnGranted == true,
              before: flnBefore,
              after: after,
              elapsedMs: elapsedMs,
            ),
            source: AuthRequestSource.fln,
            state: WidgetsBinding.instance.lifecycleState,
          ),
        );
      }
      Logs().v('Flutter Local Notifications initialized');
      if (Platform.isIOS || Platform.isMacOS) {
        apns!.setListeners(
          onMessage: (message) => unawaited(handleApnsMessage(message)),
          nativeBannerGate: nativeBannerGate,
          onNotificationTap: (Platform.isIOS || Platform.isMacOS)
              ? (roomId, eventId, clientName) => nativeNotificationTap(
                  roomId: roomId,
                  eventId: eventId,
                  clientName: clientName,
                )
              : null,
          onToken: (token) => unawaited(onApnsTokenRefresh(token)),
        );
      } else if (Platform.isAndroid) {
        firebase?.setListeners(
          onMessage: (message) {
            final raw = Map<String, dynamic>.from(message['data'] ?? message);
            unawaited(
              pushHelper(
                PushNotification.fromJson(raw),
                clients: clients,
                clientName: pushClientNameFromRaw(raw),
                l10n: l10n,
                activeRoomId: matrix?.activeRoomId,
                activeClientName: matrix?.client.clientName,
                flutterLocalNotificationsPlugin:
                    _flutterLocalNotificationsPlugin,
              ),
            );
          },
          onNewToken: onFcmTokenRefresh,
        );
      }
      if (Platform.isAndroid) {
        await UnifiedPush.initialize(
          onNewEndpoint: _newUpEndpoint,
          onRegistrationFailed: (_, i) => _upUnregistered(i),
          onUnregistered: _upUnregistered,
          onMessage: _onUpMessage,
        );
      }
    } catch (e, s) {
      Logs().e('Unable to initialize Flutter local notifications', e, s);
    }
  }

  BackgroundPush._(this._clients) {
    _init();
  }

  /// Экземпляр БЕЗ платформенной инициализации (плагин уведомлений, порты
  /// изолята, listeners) — для host-тестов регистрации pusher-ов
  /// (`RL-push-multiaccount-pusher-per-client`). Не singleton.
  @visibleForTesting
  BackgroundPush.forTest(this._clients);

  factory BackgroundPush.clientOnly(List<Client> clients) {
    return _instance ??= BackgroundPush._(clients);
  }

  factory BackgroundPush(
    MatrixState matrix, {
    final void Function(String errorMsg, {Uri? link})? onFcmError,
  }) {
    final instance = BackgroundPush.clientOnly(matrix.widget.clients);
    instance.matrix = matrix;
    // ignore: prefer_initializing_formals
    instance.onFcmError = onFcmError;
    // Android tap-канал слушаем сразу при появлении UI (не в background-only
    // изоляте и не откладывая до setupPush), чтобы не терять холодный/тёплый тап.
    if (!kIsWeb && Platform.isAndroid) {
      unawaited(instance._listenAndroidPushTap());
    }
    return instance;
  }

  /// Exposes the initialized [FlutterLocalNotificationsPlugin] for use by
  /// other parts of the app (e.g. macOS local notifications).
  FlutterLocalNotificationsPlugin get localNotificationsPlugin =>
      _flutterLocalNotificationsPlugin;

  /// Тап по уведомлению чужого (неактивного) аккаунта: переключаем активный
  /// клиент ДО навигации — экраны чата/StoryViewer читают
  /// `Matrix.of(context).client` (образец `local_notifications_extension.dart`).
  void _activateClient(Client target) {
    final m = matrix;
    if (m == null) return;
    if (identical(m.client, target)) return;
    m.setActiveClient(target);
  }

  /// Recalculates and updates the app icon badge count from current room state.
  /// Called after sync to keep badge in sync across devices.
  ///
  /// [measure] — сверка через 2 с после возврата в приложение: её итог уходит
  /// в Эталон (`unread_badge`, проблема UNREAD-BADGE). Остальные вызовы (каждый
  /// sync) не пишут — иначе журнал залило бы одинаковыми `ok`.
  Future<void> updateBadgeCount({bool measure = false}) async {
    if (!Platform.isIOS && !Platform.isMacOS && !Platform.isAndroid) return;
    // После выхода последнего аккаунта список пуст, а resume всё равно зовёт
    // пересчёт — `client` (= clients.first) бросал StateError (#508).
    final primary = clients.firstOrNull;
    if (primary == null) {
      await AppBadge.clearWithoutAccounts();
      return;
    }
    if (primary.prevBatch == null) return;
    await UnseenOrderCache.reconcile(primary);
    final unreadCount = AppBadge.visibleUnreadCount(primary);
    if (unreadCount == null || !identical(clients.firstOrNull, primary)) return;
    final before = AppBadge.writeSeq;
    await AppBadge.trySetPrimary(
      unreadCount,
      owner: primary,
      primary: () => clients.firstOrNull,
    );
    if (!(Platform.isIOS || Platform.isMacOS) ||
        !identical(primary, clients.firstOrNull)) {
      return;
    }
    if (AppBadge.writeSeq == before + 1) {
      unawaited(
        _reportBadgeRenderMismatch(primary, unreadCount, measure: measure),
      );
    } else if (measure && AppBadge.isWriteSuppressed) {
      _recordUnreadBadge(primary, 'platform_limit', unreadCount);
    }
  }

  /// Сверяет ожидаемый бейдж с фактическим applicationIconBadgeNumber (iOS) /
  /// dockTile (macOS) через read-back и репортит расхождение в мониторинг.
  /// getBadge()==null или бейдж запрещён юзером — пропуск (read-back невозможен).
  /// macOS: dockTile выставляется через DispatchQueue.main.async — read-back в
  /// том же кадре гоняется с ним, поэтому откладываем на кадр. iOS —
  /// applicationIconBadgeNumber синхронен. Best-effort: ошибки канала не критичны.
  Future<void> _reportBadgeRenderMismatch(
    Client owner,
    int expected, {
    bool measure = false,
  }) async {
    // isWriteSuppressed, а не isDenied: до permission-латча на iOS `trySet`
    // выходит молча, оставляя `_denied == false` — сравнивать было бы не с чем.
    if (AppBadge.isWriteSuppressed) {
      if (measure) _recordUnreadBadge(owner, 'platform_limit', expected);
      return;
    }
    // Снимок счётчика записей ДО ожидания: если за время read-back бейдж переписал
    // другой писатель ЭТОГО изолята (onSync-подписка на каждый клиент, resume,
    // cancelNotification), измеренное расхождение
    // — наша собственная гонка, а не залипший бейдж. Прод-факт 2026-09-08: 87%
    // событий имели delta==1, а у одного юзера расхождение ходило в ОБЕ стороны
    // (0→1, 1→2, 2→1) — залипание так себя не ведёт.
    // Граница: `_writeSeq` статичен ПО ИЗОЛЯТУ, поэтому запись из фонового
    // push-изолята (push_helper) им не видна. Пути не пересекаются — read-back
    // живёт вместе с onSync-подпиской UI-изолята, — но полноты гард не даёт.
    final seqBefore = AppBadge.writeSeq;
    try {
      if (Platform.isMacOS) {
        await Future.delayed(Duration.zero);
      }
      final shown = await FlutterNewBadger.getBadge();
      if (AppBadge.writeSeq != seqBefore ||
          !identical(clients.firstOrNull, owner) ||
          AppBadge.visibleUnreadCount(owner) != expected) {
        return;
      }
      Monitoring.reportBadgeRenderMismatch(expected: expected, shown: shown);
      if (shown == null || shown == expected) {
        if (measure) {
          _recordUnreadBadge(
            owner,
            shown == null ? 'platform_limit' : 'ok',
            expected,
            shown: shown,
          );
        }
        return;
      }
      // Самопочинка (LABA-3009, диагностика длительности и стойкости LABA-3365):
      // ОС держит чужое число — чаще всего его поставил запоздалый пуш. Одна
      // перезапись тем же клиентским числом; замеряем время коррекции и
      // фактический итог после неё (отделяя мгновенную гонку от стойкого сбоя).
      var healed = false;
      int? postHealShown;
      final healWatch = Stopwatch()..start();
      if (AppBadge.writeSeq == seqBefore &&
          identical(clients.firstOrNull, owner)) {
        await AppBadge.trySetPrimary(
          expected,
          owner: owner,
          primary: () => clients.firstOrNull,
        );
        if (Platform.isMacOS) await Future.delayed(Duration.zero);
        postHealShown = await FlutterNewBadger.getBadge();
        healed = postHealShown == expected;
      }
      healWatch.stop();
      if (measure) {
        _recordUnreadBadge(
          owner,
          'icon_mismatch',
          expected,
          shown: shown,
          healed: healed,
          healMs: healWatch.elapsedMilliseconds,
          postHealShown: postHealShown,
        );
      }
    } on PlatformException {
      // best-effort: канал бейджа недоступен
    } on MissingPluginException {
      // фон-изолят без зарегистрированного плагина
    }
  }

  /// Итог сверки иконки для Эталона (UNREAD-BADGE). `x_*` — непрочитанные по
  /// счётчику сервера, которые иконка законно не считает: так видно, откуда
  /// у сервера «лишнее» (компании, каналы чужой роли, Stories, прочитанные
  /// квитанцией), не отправляя ни одного идентификатора комнаты.
  void _recordUnreadBadge(
    Client owner,
    String outcome,
    int expected, {
    int? shown,
    bool? healed,
    int? healMs,
    int? postHealShown,
  }) {
    unawaited(() async {
      try {
        final native = outcome == 'platform_limit'
            ? null
            : await AppBadge.nativeDiagnostics();
        if (outcome == 'icon_mismatch') {
          final preAt = native?['pre_at'];
          final nowS = DateTime.now().millisecondsSinceEpoch / 1000;
          final observedSincePreMs = preAt is num && nowS >= preAt
              ? ((nowS - preAt) * 1000).round()
              : null;
          Logs().i(
            '[Badge] icon_mismatch expected=$expected shown=$shown '
            'healed=$healed postHealShown=$postHealShown '
            'healMs=$healMs observedSincePreMs=$observedSincePreMs '
            'lastWriter=${native?['last_writer']} '
            'nseReason=${native?['nse_reason']} '
            'eventReadStatus=${native?['event_read_status']}',
          );
        }
        Journey.record('unread_badge', outcome, {
          'expected': expected.clamp(0, 999),
          if (shown != null) 'shown': shown.clamp(0, 999),
          for (final e in AppBadge.excludedBreakdown(owner).entries)
            e.key: e.value.clamp(0, 999),
          if (healed != null) 'healed': healed,
          ...unreadBadgeNativeFields(native),
        });
      } catch (_) {
        // датчик не влияет на бейдж
      }
    }());
  }

  /// События, по которым баннер уже нарисовал КЛИЕНТ (macOS-путь из /sync).
  /// Нужен, чтобы опоздавший APNs-пуш того же события не дал второй баннер.
  /// Ограничен по размеру: держать всю историю незачем, дубль возможен только
  /// в окне «локально показали → приехал пуш».
  final _locallyShownEventIds = <_BannerEvent, _LocalBannerObservation>{};
  static const _locallyShownLimit = 200;

  String? _bannerClientName(String? clientName) =>
      clientName?.isNotEmpty == true
      ? clientName
      : clients.singleOrNull?.clientName;

  _BannerEvent _bannerEvent(String eventId, String? clientName) =>
      (_bannerClientName(clientName), eventId);

  Object? markLocallyShown(
    String eventId, {
    DateTime? originServerTs,
    String? clientName,
    String? msgtype,
    bool isVoice = false,
    PushRelationKind relationKind = PushRelationKind.unknown,
    String? relationTargetId,
  }) {
    if (eventId.isEmpty) return null;
    final key = _bannerEvent(eventId, clientName);
    _locallyShownEventIds.remove(key);
    final reservation = _LocalBannerObservation(
      originServerTs: originServerTs,
      clientName: key.$1,
      mediaKind: pushMediaKind(msgtype, isVoice: isVoice),
      relationKind: relationKind,
      relationTargetId: relationTargetId,
    );
    _locallyShownEventIds[key] = reservation;
    if (_locallyShownEventIds.length > _locallyShownLimit) {
      _locallyShownEventIds.remove(_locallyShownEventIds.keys.first);
    }
    return reservation;
  }

  /// Отдельно от раннего резерва: только успешный ответ API уведомлений ОС.
  /// Это не свидетельство видимого баннера или звука.
  void markLocalSubmitted(
    String eventId, {
    required Object? reservation,
    DateTime? now,
  }) {
    if (reservation is _LocalBannerObservation &&
        identical(
          _locallyShownEventIds[(reservation.clientName, eventId)],
          reservation,
        )) {
      reservation.submittedAt = now ?? DateTime.now();
    }
  }

  bool isLocallyShown(String eventId, {String? clientName}) =>
      _locallyShownEventIds.containsKey(_bannerEvent(eventId, clientName));

  /// События, по которым APNs-пуш УЖЕ дошёл до этого процесса (`onMessage`;
  /// на macOS его зовёт `willPresent`, на iOS — `didReceiveRemoteNotification`,
  /// но там читателя нет: локальный путь `onNotification` на iOS не подписан).
  /// Обратная сторона `isLocallyShown`: когда пуш
  /// обгоняет /sync (Мак проснулся — apsd отдаёт сохранённое мгновенно, догоняющий
  /// sync идёт дольше), баннер уже нарисовал натив, и локальное уведомление из
  /// sync дало бы второй баннер и второй звук — инвариант «ровно один
  /// показывающий» (LABA-2354, `RL-macos-push-background-banner`).
  final _nativelyReceivedEventIds = <_BannerEvent>{};

  void markNativelyReceived(String eventId, {String? clientName}) {
    if (eventId.isEmpty) return;
    _markNativelyReceived(_bannerEvent(eventId, clientName));
  }

  void _markNativelyReceived(_BannerEvent key) {
    _nativelyReceivedEventIds.remove(key);
    _nativelyReceivedEventIds.add(key);
    if (_nativelyReceivedEventIds.length > _locallyShownLimit) {
      _nativelyReceivedEventIds.remove(_nativelyReceivedEventIds.first);
    }
  }

  bool isNativelyReceived(String eventId, {String? clientName}) =>
      _nativelyReceivedEventIds.contains(_bannerEvent(eventId, clientName));

  /// macOS: баннер события уже в Центре уведомлений, хотя
  /// `didReceiveRemoteNotification` до процесса ещё не дошёл. У скрытого окна
  /// (App Nap) он приходит с опозданием, [isNativelyReceived] молчит, и
  /// догоняющий /sync рисовал второй баннер того же сообщения через минуту-две
  /// (DM в фоне, 2026-11-06). Поэтому спрашиваем шторку напрямую; найден —
  /// отмечаем как нативно полученное, чтобы опоздавший onMessage ушёл в дубль.
  /// После `await` перепроверяем отметку: onMessage мог прийти, пока ждали.
  /// [lookup] — точка подмены для тестов.
  Future<bool> isDeliveredByOs(
    String eventId, {
    String? clientName,
    Future<bool> Function(String eventId)? lookup,
  }) async {
    if (eventId.isEmpty) return false;
    final key = _bannerEvent(eventId, clientName);
    if (key.$1 == null && clients.length > 1) return false;
    if (_nativelyReceivedEventIds.contains(key)) return true;
    final state = _bannerAccount(key.$1);
    final found = lookup != null
        ? await lookup(eventId)
        : await (apns?.isEventDelivered(
                eventId,
                clientName: key.$1,
                singleAccount: clients.length <= 1,
              ) ??
              Future.value(false));
    if (!_isCurrentBannerAccount(key.$1, state)) return false;
    if (found) _markNativelyReceived(key);
    return found || _nativelyReceivedEventIds.contains(key);
  }

  /// Сколько локальный путь macOS ждёт системный APNs-баннер того же события.
  /// Замер 14 дней (LABA-3008): APNs отстаёт от /sync на 0,8–2 с; за 3 с
  /// укладывалась лишь половина у части Маков, после 5 с доля почти не растёт.
  static const systemBannerWait = Duration(seconds: 5);
  static const _systemBannerPoll = Duration(milliseconds: 250);

  /// Столько промахов подряд — временно не ждём для ЭТОГО аккаунта: на части
  /// Маков APNs опаздывает на минуты, ожидание задерживало бы каждый баннер.
  /// Через [systemBannerMissProbeInterval] делаем контрольную попытку, чтобы
  /// аккаунт не застревал в `miss_limit` навсегда (P-08).
  static const systemBannerMissLimit = 5;
  static const systemBannerMissProbeInterval = Duration(minutes: 5);
  final _systemBannerAccounts = <String?, _SystemBannerAccount>{};
  // Окно APNs считается от начала ожидания, а не от локального показа: тот
  // случается уже после ожидания, и опоздание в 5–13 с обнуляло бы промахи.
  final _systemWaitStartedAt = <_BannerEvent, DateTime>{};
  // Событие уже отдано системе: поздний `willPresent` не должен его глушить.
  final _yieldedToSystem = <_BannerEvent>{};
  // Почему ожидание системного баннера пропущено: без причины дубль нельзя
  // отнести ни к промахам, ни к незарегистрированному pusher, ни к активному окну.
  final _waitSkipReasons = <_BannerEvent, String>{};

  _SystemBannerAccount _bannerAccount(String? clientName) =>
      _systemBannerAccounts.putIfAbsent(clientName, _SystemBannerAccount.new);

  bool _isCurrentBannerAccount(
    String? clientName,
    _SystemBannerAccount state,
  ) => identical(_systemBannerAccounts[clientName], state);

  void _resetSystemBannerWait(String clientName) {
    // Поздние результаты проверки шторки не должны попадать в новое состояние.
    _systemBannerAccounts.remove(clientName);
    _systemWaitStartedAt.removeWhere((key, _) => key.$1 == clientName);
    _waitSkipReasons.removeWhere((key, _) => key.$1 == clientName);
  }

  /// Выход: удалить наблюдения и отменить ожидания этого аккаунта.
  void clearSystemBannerState(String clientName) {
    _resetSystemBannerWait(clientName);
    pusherRegisteredByClient.remove(clientName);
    _yieldedToSystem.removeWhere((key) => key.$1 == clientName);
    _locallyShownEventIds.removeWhere((key, _) => key.$1 == clientName);
    _nativelyReceivedEventIds.removeWhere((key) => key.$1 == clientName);
  }

  void _noteWaitSkip(_BannerEvent key, String reason) {
    _waitSkipReasons.remove(key);
    _waitSkipReasons[key] = reason;
    if (_waitSkipReasons.length > _locallyShownLimit) {
      _waitSkipReasons.remove(_waitSkipReasons.keys.first);
    }
  }

  /// Причина пропуска ожидания для события (`encrypted`, `miss_limit`,
  /// `no_pusher`, `active`); `null` — ждали сколько положено.
  @visibleForTesting
  String? waitSkipReason(String eventId, {String? clientName}) =>
      _waitSkipReasons[_bannerEvent(eventId, clientName)];
  static const _confirmDelay = Duration(seconds: 2);

  /// macOS: уступить показ системному APNs-баннеру. У неактивной Лизы
  /// `willPresent` не зовётся, система рисует APNs сама — локальный баннер,
  /// показанный раньше, давал второй баннер и второй звук (снимать оригинал
  /// приходилось уже после звука). `true` — баннер показала система, локальный
  /// не нужен. Ждём для любого неактивного чата с живым pusher, **включая
  /// E2EE** (P-08: один системный баннер приоритетнее второго дубля поверх
  /// системного; 146/258 дублей 23–25.12 были ровно из-за пропуска E2EE).
  Future<bool> awaitSystemBanner(
    String eventId, {
    required String clientName,
    required bool encrypted,
    DateTime? now,
    @visibleForTesting Future<bool> Function()? appActive,
    @visibleForTesting Future<bool> Function(String eventId)? lookup,
  }) async {
    if (eventId.isEmpty) return false;
    final currentTime = now ?? DateTime.now();
    final key = _bannerEvent(eventId, clientName);
    final state = _bannerAccount(clientName);
    bool isCurrent() => _isCurrentBannerAccount(clientName, state);
    Future<bool> delivered() =>
        isDeliveredByOs(eventId, clientName: clientName, lookup: lookup);
    var waited = Duration.zero;
    bool yielded() {
      if (!isCurrent()) return false;
      state.resetMisses();
      _yieldedToSystem.add(key);
      if (_yieldedToSystem.length > _locallyShownLimit) {
        _yieldedToSystem.remove(_yieldedToSystem.first);
      }
      unawaited(
        _confirmSystemBanner(
          eventId,
          clientName: clientName,
          state: state,
          encrypted: encrypted,
          waited: waited,
          lookup: lookup,
        ),
      );
      return true;
    }

    if (pusherRegisteredByClient[clientName] != true) {
      if (await delivered()) return yielded();
      if (isCurrent()) _noteWaitSkip(key, 'no_pusher');
      return false;
    }

    bool inCooldown() =>
        state.misses >= systemBannerMissLimit &&
        state.nextProbe?.isAfter(currentTime) == true;
    if (inCooldown()) {
      if (await delivered()) return yielded();
      if (!isCurrent()) return false;
      if (inCooldown()) {
        _noteWaitSkip(key, 'miss_limit');
        return false;
      }
    }
    // Регистрируем до первого await: пока ждём, Лизу могут активировать, и
    // тогда гейт `willPresent` обязан отдать этому событию баннер.
    state.pendingEvents.update(
      eventId,
      (count) => count + 1,
      ifAbsent: () => 1,
    );
    var startedWait = false;
    try {
      if (await delivered()) return yielded();
      if (!isCurrent()) return false;
      final active = appActive != null
          ? await appActive()
          : await (apns?.isAppActive() ?? Future.value(true));
      if (!isCurrent()) return false;
      if (active) {
        if (await delivered()) return yielded();
        if (isCurrent()) _noteWaitSkip(key, 'active');
        return false;
      }
      if (inCooldown()) {
        _noteWaitSkip(key, 'miss_limit');
        return false;
      }
      if (state.misses >= systemBannerMissLimit) {
        // Резервируем пробу только после проверки фокуса. Конкурентный вызов
        // увидит следующий срок и не задержит всю пачку.
        state.nextProbe = currentTime.add(systemBannerMissProbeInterval);
      }
      startedWait = true;
      state.waiting++;
      _waitSkipReasons.remove(key);
      _systemWaitStartedAt.remove(key);
      _systemWaitStartedAt[key] = currentTime;
      if (_systemWaitStartedAt.length > _locallyShownLimit) {
        _systemWaitStartedAt.remove(_systemWaitStartedAt.keys.first);
      }
      while (waited < systemBannerWait) {
        await Future<void>.delayed(_systemBannerPoll);
        if (!isCurrent()) return false;
        waited += _systemBannerPoll;
        if (await delivered()) return yielded();
        if (!isCurrent()) return false;
      }
      if (!state.burstMissCounted) {
        // Пачка одновременных ожиданий при пробуждении — один промах.
        state.burstMissCounted = true;
        if (++state.misses >= systemBannerMissLimit) {
          state.nextProbe = (now ?? DateTime.now()).add(
            systemBannerMissProbeInterval,
          );
        }
      }
      PushAckLog.instance.record(
        eventId,
        PushAckOutcome.waitTimeout,
        waitedMs: waited.inMilliseconds,
        encrypted: encrypted,
      );
      return false;
    } finally {
      final remaining = state.pendingEvents[eventId]! - 1;
      if (remaining == 0) {
        state.pendingEvents.remove(eventId);
      } else {
        state.pendingEvents[eventId] = remaining;
      }
      if (startedWait && --state.waiting == 0) state.burstMissCounted = false;
    }
  }

  /// Датчик: отличить «система показала» от «уступили только по callback».
  /// Показ не меняет и не задерживает.
  Future<void> _confirmSystemBanner(
    String eventId, {
    required String clientName,
    required _SystemBannerAccount state,
    required bool encrypted,
    required Duration waited,
    Future<bool> Function(String eventId)? lookup,
  }) async {
    final service = apns;
    if (lookup == null && service == null) return;
    Future<bool> inCenter() => lookup != null
        ? lookup(eventId)
        : service!.isEventDelivered(
            eventId,
            clientName: clientName,
            singleAccount: clients.length <= 1,
          );
    var found = await inCenter();
    if (!found) {
      await Future<void>.delayed(_confirmDelay);
      if (!_isCurrentBannerAccount(clientName, state)) return;
      found = await inCenter();
    }
    if (!_isCurrentBannerAccount(clientName, state)) return;
    PushAckLog.instance.record(
      eventId,
      found ? PushAckOutcome.systemShown : PushAckOutcome.yieldedUnconfirmed,
      waitedMs: waited.inMilliseconds,
      encrypted: encrypted,
    );
  }

  /// Нативный слой (NSE/AppDelegate) спрашивает ПЕРЕД показом баннера. Отвечаем
  /// «подавить», только когда это ДОКАЗУЕМО лишний баннер:
  ///   1. событие уже показано локальным уведомлением этого же клиента;
  ///   2. событие клиенту УЖЕ ИЗВЕСТНО (sync его принёс) и комната при этом не
  ///      числится непрочитанной — значит пользователь его прочитал, в том числе
  ///      на другом устройстве.
  ///
  /// ⚠️ Проверка «событие известно» обязательна. Без неё штатный случай «пуш
  /// обогнал sync» выглядел бы как «комната прочитана» и глушил бы НОВЫЕ
  /// сообщения. Прочитанность берём из [Room.isUnreadOrInvited] (тот же
  /// инвариант, что у бейджа), а НЕ из `notificationCount` — он server-stuck в
  /// федеративных и mentions-only комнатах.
  Future<bool> shouldSuppressNativeBanner(
    Map<String, dynamic> userInfo,
  ) async => (await classifyNativeBanner(userInfo)).suppress;

  /// Ответ `willPresent` (его macOS зовёт ТОЛЬКО у активного приложения).
  /// Активная ветка натива по неоткрытому чату баннер не рисует — считает, что
  /// его нарисует локальный путь из /sync. Но если пуш обогнал sync
  /// (`unknownEvent`), локальный путь потом упрётся в «APNs already handled», и
  /// баннера не будет ни одного — только звук (разбор 2026-09-28, `pushes.md` §22).
  /// Поэтому при `unknownEvent` баннер отдаём нативу, а локальный путь по этому
  /// событию закрываем.
  ///
  /// Перепроверка `isLocallyShown` и отметка идут в одном синхронном такте после
  /// последнего `await`: sync не может вклиниться между ними и дать второй баннер.
  /// `.banner` — ТОЛЬКО при `unknownEvent`: вердикт `show` значит, что локальный
  /// путь событие видел и сознательно промолчал (старше 5 мин, скрытая комната,
  /// Liza News другой платформы) — баннер там дал бы шквал старых после сна.
  Future<NativeBannerGate> nativeBannerGate(
    Map<String, dynamic> userInfo,
  ) async {
    final eventId = userInfo['event_id'] as String?;
    final accountName = pushClientNameFromRaw(userInfo);
    if (accountName != null &&
        !clients.any((client) => client.clientName == accountName)) {
      _journalGate(PushReason.suppress, eventId, observation: userInfo);
      return NativeBannerGate.suppress;
    }
    final clientName = _bannerClientName(accountName);
    final state = _bannerAccount(clientName);
    final verdict = await classifyNativeBanner(userInfo);
    if (!_isCurrentBannerAccount(clientName, state)) {
      _journalGate(PushReason.suppress, eventId, observation: userInfo);
      return NativeBannerGate.suppress;
    }
    return nativeBannerGateFor(
      verdict.decision,
      eventId,
      observation: userInfo,
      clientName: clientName,
    );
  }

  @visibleForTesting
  NativeBannerGate nativeBannerGateFor(
    ApnsBannerDecision decision,
    String? eventId, {
    Map<String, dynamic>? observation,
    String? clientName,
  }) {
    final key = _bannerEvent(
      eventId ?? '',
      clientName ?? pushClientNameFromRaw(observation ?? const {}),
    );
    void note(PushReason reason) =>
        _journalGate(reason, eventId, observation: observation);
    switch (decision) {
      case ApnsBannerDecision.suppressLocal:
      case ApnsBannerDecision.suppressRead:
        note(PushReason.suppress);
        return NativeBannerGate.suppress;
      case ApnsBannerDecision.unknownEvent:
        if (eventId == null || eventId.isEmpty) {
          note(PushReason.silent);
          return NativeBannerGate.silent;
        }
        if (_locallyShownEventIds.containsKey(key)) {
          note(PushReason.suppress);
          return NativeBannerGate.suppress;
        }
        _markNativelyReceived(key);
        Logs().v('[Push] Native banner: push ahead of sync', eventId);
        note(PushReason.banner);
        return NativeBannerGate.banner;
      case ApnsBannerDecision.show:
        // Локальный путь стоит в ожидании системного баннера
        // ([awaitSystemBanner]) и сам уже не нарисует — баннер отдаёт натив.
        if (eventId != null &&
            (_systemBannerAccounts[key.$1]?.pendingEvents.containsKey(
                      eventId,
                    ) ==
                    true ||
                _yieldedToSystem.contains(key))) {
          _markNativelyReceived(key);
          note(PushReason.banner);
          return NativeBannerGate.banner;
        }
        note(PushReason.silent);
        return NativeBannerGate.silent;
      case ApnsBannerDecision.noEvent:
        note(PushReason.silent);
        return NativeBannerGate.silent;
    }
  }

  static PushReason _journalReason(ApnsBannerDecision d) => switch (d) {
    ApnsBannerDecision.suppressLocal => PushReason.suppressLocal,
    ApnsBannerDecision.suppressRead => PushReason.suppressRead,
    ApnsBannerDecision.show => PushReason.show,
    ApnsBannerDecision.unknownEvent => PushReason.unknownEvent,
    ApnsBannerDecision.noEvent => PushReason.noEvent,
  };

  void _journalGate(
    PushReason reason,
    String? eventId, {
    Map<String, dynamic>? observation,
  }) {
    final account = observation?['client_name'];
    PushJournal.instance.record(
      PushStage.gate,
      reason: reason,
      eventId: eventId,
      accountName: account is String && account.isNotEmpty ? account : null,
      mediaKind: pushApnsMediaKind(observation ?? const {}),
      relationKind: PushRelationKind.unknown,
      source: PushObservationSource.apnsPreview,
      state: WidgetsBinding.instance.lifecycleState,
    );
  }

  /// Тот же предикат, но с именем причины и временем известного события —
  /// для решения на приходе пуша ([handleApnsMessage]) и телеметрии.
  Future<ApnsBannerVerdict> classifyNativeBanner(
    Map<String, dynamic> userInfo,
  ) async {
    final roomId = userInfo['room_id'] as String?;
    final eventId = userInfo['event_id'] as String?;
    final clientName = pushClientNameFromRaw(userInfo);
    final local =
        _locallyShownEventIds[_bannerEvent(eventId ?? '', clientName)];
    if (local != null) {
      Logs().v('[Push] Suppress native banner: already shown locally', eventId);
      return ApnsBannerVerdict(
        ApnsBannerDecision.suppressLocal,
        originServerTs: clientName != null ? local.originServerTs : null,
      );
    }
    if (roomId == null ||
        roomId.isEmpty ||
        eventId == null ||
        eventId.isEmpty ||
        clients.isEmpty) {
      return const ApnsBannerVerdict(ApnsBannerDecision.noEvent);
    }
    if (clientName != null &&
        !clients.any((client) => client.clientName == clientName)) {
      return const ApnsBannerVerdict(ApnsBannerDecision.noEvent);
    }
    final target = clientForPush(
      clients: clients,
      clientName: clientName,
      roomId: roomId,
      senderId: userInfo['sender'] as String?,
    );
    final room = target.getRoomById(roomId);
    if (room == null) {
      return const ApnsBannerVerdict(ApnsBannerDecision.unknownEvent);
    }
    // ТОЛЬКО локальная база: `Room.getEventById` при промахе идёт в сеть
    // (`/rooms/../event/..`), а это синхронный участок показа баннера — сетевой
    // запрос здесь означал бы задержку и лишний трафик на каждый пуш.
    final known = await target.database.getEventById(eventId, room);
    if (known == null) {
      return const ApnsBannerVerdict(ApnsBannerDecision.unknownEvent);
    }
    if (room.isUnreadOrInvited) {
      return ApnsBannerVerdict(
        ApnsBannerDecision.show,
        originServerTs: known.originServerTs,
      );
    }
    Logs().v('[Push] Suppress native banner: already read', roomId);
    return ApnsBannerVerdict(
      ApnsBannerDecision.suppressRead,
      originServerTs: known.originServerTs,
    );
  }

  /// Латентность APNs, с которой пуш считается опоздавшим и уходит в мониторинг.
  static const apnsLateThreshold = Duration(seconds: 120);

  /// Низкокардинальный бакет для title GlitchTip (`[push-fail] reason=…`);
  /// `null` — не опоздал. Чистая функция — страж без Sentry.
  static String? apnsLateReason(Duration latency) {
    if (latency < apnsLateThreshold) return null;
    if (latency < const Duration(minutes: 5)) return 'apns_late_2m';
    if (latency < const Duration(minutes: 15)) return 'apns_late_5m';
    return 'apns_late_15m';
  }

  /// APNs-пуш дошёл до ЖИВОГО процесса. На macOS это
  /// `application(_:didReceiveRemoteNotification:)` — он приходит на КАЖДЫЙ пуш
  /// за ~0,3 с, независимо от того, активно ли окно; `willPresent` (и гейт
  /// `shouldSuppressBanner` в нём) система зовёт только у активного приложения
  /// (заявка №31, 2026-09-17). Поэтому решение «лишний ли баннер» принимаем
  /// здесь, а показанный системой оригинал снимаем вдогонку
  /// (`retractDelivered`). Остаток: вспышка баннера и звук — помешать показу у
  /// неактивного приложения нечем.
  ///
  /// iOS оставлен как был (haptic через [pushHelper]): спящее приложение пуш не
  /// видит вовсе, а foreground рисует NSE/willPresent.
  ///
  /// [retract]/[deliver]/[report]/[now] — точки подмены для host-стражей
  /// (`RL-macos-push-late-apns-retract`); `BackgroundPush.forTest` platform-
  /// listeners не ставит, поэтому логика живёт в именованном методе.
  Future<ApnsMessageOutcome> handleApnsMessage(
    Map<dynamic, dynamic> message, {
    DateTime? now,
    Future<int?> Function(String eventId)? retract,
    Future<void> Function(Map<String, dynamic> raw)? deliver,
    void Function(String reason, Map<String, String> tags)? report,
    Future<void> Function(Map<String, dynamic> raw)? clearing,
    PushJournal? journal,
    @visibleForTesting Future<bool> Function()? appActive,
  }) async {
    // Возраст до callback Dart, а не время транспорта APNs до ОС.
    // Ожидание retract не должно искусственно увеличивать эту величину.
    final receivedAt = now ?? DateTime.now();
    final callbackState = WidgetsBinding.instance.lifecycleState;
    final appState = callbackState?.name ?? 'unknown';
    final raw = Map<String, dynamic>.from(message['data'] ?? message);
    final jr = journal ?? PushJournal.instance;
    // Диагностическая принадлежность только из payload, без routing fallback.
    final accountName = pushClientNameFromRaw(raw);
    final apnsMediaKind = pushApnsMediaKind(raw);
    // Журнал — наблюдатель: его сбой не трогает решение и retract
    // (RL-macos-push-late-apns-retract AC-7, RL-push-health-report AC-7).
    void note(
      PushReason reason, {
      String? eventId,
      int? latencyS,
      DateTime? at,
    }) {
      try {
        jr.record(
          PushStage.apns,
          reason: reason,
          eventId: eventId,
          roomId: raw['room_id'] as String?,
          accountName: accountName,
          mediaKind: apnsMediaKind,
          relationKind: PushRelationKind.unknown,
          source: PushObservationSource.apnsPreview,
          state: callbackState,
          value: latencyS,
          now: at ?? receivedAt,
        );
      } catch (_) {}
    }

    // Поздний callback вышедшего аккаунта нельзя передавать fallback-клиенту.
    if (Platform.isMacOS &&
        (clients.isEmpty ||
            (accountName != null &&
                !clients.any((client) => client.clientName == accountName)))) {
      return const ApnsMessageOutcome(ApnsBannerDecision.noEvent);
    }

    // Тихий «почисти шторку» — не уведомление: мимо pushHelper (там counts-only
    // при одном аккаунте = cancelAll плагина), мимо гейта баннера и дедупа.
    if (isClearingPush(raw)) {
      note(PushReason.clearing);
      await (clearing ?? handleClearingPush)(raw);
      return const ApnsMessageOutcome(ApnsBannerDecision.noEvent);
    }
    final eventId = raw['event_id'] as String? ?? '';
    final key = _bannerEvent(eventId, accountName);
    final state = _bannerAccount(key.$1);
    final local = _locallyShownEventIds[key];
    // Снимок ДО await: завершение local show во время retract не доказывает,
    // что ОС приняла локальное уведомление до этого callback.
    final submittedAt = local?.submittedAt;
    final localAccountMatches =
        accountName != null && local?.clientName == accountName;
    final skip = _waitSkipReasons[key];
    final deliverFn =
        deliver ??
        (Map<String, dynamic> r) => pushHelper(
          PushNotification.fromJson(r),
          clients: clients,
          clientName: pushClientNameFromRaw(r),
          l10n: l10n,
          activeRoomId: matrix?.activeRoomId,
          activeClientName: matrix?.client.clientName,
          flutterLocalNotificationsPlugin: _flutterLocalNotificationsPlugin,
        );
    // Дубль того же пуша (второй делегат при активном окне, ретрай APNs) —
    // одно решение и один pushHelper.
    if (eventId.isNotEmpty && _nativelyReceivedEventIds.contains(key)) {
      Logs().v('[Push] apns duplicate onMessage ignored', eventId);
      note(PushReason.duplicate, eventId: eventId);
      return const ApnsMessageOutcome(
        ApnsBannerDecision.noEvent,
        duplicate: true,
      );
    }
    // Payload без `alert` (Sygnal урезает пуш > 4 КБ до event_id) система не
    // рисует: отметка «натив получил» заглушила бы и локальный — звук без
    // баннера.
    if (Platform.isMacOS && !apnsPayloadHasBanner(raw)) {
      note(PushReason.silent, eventId: eventId);
      return const ApnsMessageOutcome(ApnsBannerDecision.noEvent);
    }
    // Учитываем приход APNs в своём окне только для нового пуша с баннером.
    // Активное окно не проверяет работоспособность системного показа в фоне.
    final waitedSince =
        _systemWaitStartedAt[key] ??
        (localAccountMatches && skip != 'active' ? submittedAt : null);
    if (waitedSince != null &&
        !receivedAt.isBefore(waitedSince) &&
        receivedAt.difference(waitedSince) <= systemBannerWait) {
      state.resetMisses();
    }
    // До всего остального: `showLocalNotification` из догоняющего sync смотрит
    // на эту отметку (RL-macos-push-banner-read-suppress AC-10).
    if (eventId.isNotEmpty) _markNativelyReceived(key);
    if (!Platform.isMacOS) {
      note(PushReason.noEvent, eventId: eventId);
      await deliverFn(raw);
      return const ApnsMessageOutcome(ApnsBannerDecision.noEvent);
    }
    final verdict = await classifyNativeBanner(raw);
    if (!_isCurrentBannerAccount(key.$1, state)) {
      return const ApnsMessageOutcome(ApnsBannerDecision.noEvent);
    }
    final origin = verdict.originServerTs;
    final latency = origin == null ? null : receivedAt.difference(origin);
    note(
      _journalReason(verdict.decision),
      eventId: eventId,
      latencyS: latency?.inSeconds,
      at: receivedAt,
    );
    final hasCollision =
        verdict.decision == ApnsBannerDecision.suppressLocal &&
        local != null &&
        localAccountMatches &&
        submittedAt != null &&
        !submittedAt.isAfter(receivedAt);
    if (hasCollision) {
      // Самодостаточная улика ДО await retract и любого report/throttle.
      // Даже ошибка/зависание снятия не уничтожит известную цепочку.
      try {
        jr.record(
          PushStage.collision,
          reason: PushReason.suppressLocal,
          eventId: eventId,
          roomId: raw['room_id'] as String?,
          accountName: accountName,
          mediaKind: local.mediaKind,
          relationKind: local.relationKind,
          relationTargetId: local.relationTargetId,
          source: PushObservationSource.localEvent,
          state: callbackState,
          value: receivedAt.difference(submittedAt).inMilliseconds,
          now: receivedAt,
        );
      } catch (_) {}
    }
    var retractResult = 'n/a';
    final retractOwner = key.$1;
    if (verdict.suppress &&
        retractOwner != null &&
        clients.any((c) => c.clientName == retractOwner)) {
      // Проверяем фокус перед retract: опрос Центра может занять до 10 с.
      final activeAtCollision = hasCollision
          ? await (appActive?.call() ??
                apns?.isAppActive() ??
                Future.value(false))
          : null;
      if (!_isCurrentBannerAccount(key.$1, state)) {
        return const ApnsMessageOutcome(ApnsBannerDecision.noEvent);
      }
      final ms = retract != null
          ? await retract(eventId)
          : await apns?.retractDelivered(
              eventId,
              clientName: retractOwner,
              singleAccount: clients.length == 1,
            );
      if (!_isCurrentBannerAccount(key.$1, state)) {
        return const ApnsMessageOutcome(ApnsBannerDecision.noEvent);
      }
      retractResult = ms == null ? 'not-found' : 'found:${ms}ms';
      try {
        jr.record(
          PushStage.retract,
          reason: ms == null
              ? PushReason.retractMissed
              : PushReason.retractFound,
          eventId: eventId,
          roomId: raw['room_id'] as String?,
          accountName: accountName,
          mediaKind: apnsMediaKind,
          relationKind: PushRelationKind.unknown,
          source: PushObservationSource.apnsPreview,
          state: WidgetsBinding.instance.lifecycleState,
          value: ms,
        );
      } catch (_) {}
      // Исторический doubleBanner на проводе означает коллизию с записью APNs
      // в Центре. Видимость двух баннеров и звук этим не подтверждаются.
      if (activeAtCollision == false) {
        PushAckLog.instance.record(
          eventId,
          ms != null
              ? PushAckOutcome.doubleBanner
              : PushAckOutcome.retractMissed,
          encrypted: clients
              .firstWhereOrNull((c) => c.clientName == retractOwner)
              ?.getRoomById(raw['room_id'] as String? ?? '')
              ?.encrypted,
          skip: ms != null ? skip : null,
        );
      }
    } else {
      await deliverFn(raw);
    }
    final outcome = ApnsMessageOutcome(
      verdict.decision,
      latency: latency,
      retract: retractResult,
    );
    try {
      final state = appState;
      Logs().v(
        '[Push] apns latency=${latency == null ? 'unknown' : '${latency.inSeconds}s'} '
        'decision=${verdict.decision.name} retract=$retractResult state=$state',
      );
      final reason = latency == null ? null : apnsLateReason(latency);
      if (reason != null) {
        final tags = <String, String>{
          'push.latency_s': '${latency!.inSeconds}',
          'push.decision': verdict.decision.name,
          'push.retract': retractResult,
          'push.app_state': state,
        };
        if (report != null) {
          report(reason, tags);
        } else {
          Monitoring.reportPushIssue(reason, tags: tags);
        }
      }
      if (hasCollision) {
        final tags = <String, String>{
          'push.observation': 'collision_risk',
          'push.media_kind': local.mediaKind.name,
          'push.local_to_callback_ms':
              '${receivedAt.difference(submittedAt).inMilliseconds}',
          'push.retract': retractResult,
          'push.app_state': state,
        };
        // Успех API local show + callback APNs — риск пересечения, а не
        // свидетельство двух видимых баннеров/звуков. Частоту ограничивает
        // существующий Monitoring.reportPushIssue (10 мин per-reason).
        if (report != null) {
          report('apns_local_collision', tags);
        } else {
          Monitoring.reportPushIssue('apns_local_collision', tags: tags);
        }
      }
    } catch (e, s) {
      // Телеметрия — наблюдатель: решение уже принято, баннер уже снят/показан.
      Logs().w('[Push] apns telemetry failed', e, s);
    }
    return outcome;
  }

  /// Снять нативные баннеры комнат, которые уже не числятся непрочитанными.
  /// Закрывает кросс-устройственный случай: прочитал на Маке — на телефоне
  /// баннер висел, потому что снять его мог только сам телефон, а он спал.
  /// Комнату, неизвестную клиенту, НЕ трогаем (консервативно — может быть
  /// свежее приглашение, ещё не доехавшее в sync).
  ///
  /// Квитанция с другого устройства приезжает только следующим /sync — на
  /// самом `resumed` локальная модель ещё считает комнату непрочитанной, и без
  /// ожидания баннер снимался лишь со ВТОРОГО пробуждения (заявка №19).
  /// Ждём первый sync после вызова, не дольше [resumeSyncWait]; молчание →
  /// проверяем по текущему состоянию (fail-open, лишний баннер безопаснее).
  static const resumeSyncWait = Duration(seconds: 3);

  Future<void> cancelDeliveredForReadRooms() async {
    if (!Platform.isIOS && !Platform.isMacOS) return;
    await Future.wait(
      clients.map(
        (c) => c.onSync.stream.first
            .timeout(resumeSyncWait)
            .then<void>((_) {}, onError: (_) {}),
      ),
    );
    await cancelDeliveredOfReadRooms();
  }

  /// Р2 L2 на запуске: баннеры, прочитанные на другом устройстве, пока
  /// приложение было выгружено. В отличие от resume, по таймауту НЕ чистим:
  /// до первого sync локальный стор не знает о свежем событии и счёл бы его
  /// комнату прочитанной — сняли бы новый баннер.
  /// По умолчанию ждём без таймаута: таймер на 30 с пережил бы dispose
  /// `Matrix` (в host-тестах sync выключен) и ничего не дал бы — первый sync
  /// и через минуту даёт свежий стор, а не пришёл — снимать нечего.
  Future<List<String>> cancelDeliveredAfterFirstSync({
    Duration? wait,
    Future<List<DeliveredPush>> Function()? delivered,
    RemoveReadPushes? cancel,
  }) async {
    if (!Platform.isIOS && !Platform.isMacOS && delivered == null) {
      return const [];
    }
    try {
      final firstSyncs = Future.wait(
        List<Client>.of(clients).map((c) => c.onSync.stream.first),
      );
      await (wait == null ? firstSyncs : firstSyncs.timeout(wait));
    } catch (_) {
      return const [];
    }
    return cancelDeliveredOfReadRooms(delivered: delivered, cancel: cancel);
  }

  Future<List<String>> cancelDeliveredOfReadRooms({
    Client? owner,
    Set<String>? roomIds,
    Future<List<DeliveredPush>> Function()? delivered,
    RemoveReadPushes? cancel,
  }) => ApnsPushService.clearReadBanners(
    clients: () => clients,
    owner: owner,
    roomIds: roomIds,
    delivered: delivered,
    cancel: cancel,
  );

  static const clearingSyncTimeout = Duration(seconds: 8);

  /// Тихий пуш «почисти шторку» (Sygnal шлёт его на свою квитанцию с другого
  /// устройства, howItWoks/pushes.md §21): догнать квитанции sync'ом → снять
  /// прочитанное → отпустить нативный `completionHandler` (iOS держит фоновое
  /// окно до этого ответа, не дольше 25 с). Ответ уходит при ЛЮБОМ исходе.
  Future<List<String>> handleClearingPush(
    Map<String, dynamic> raw, {
    Future<void> Function(Client client)? sync,
    Future<List<DeliveredPush>> Function()? delivered,
    RemoveReadPushes? cancel,
    Future<void> Function(String? clearingId)? done,
    Duration syncTimeout = clearingSyncTimeout,
  }) async {
    var dropped = const <String>[];
    try {
      final clientName = pushClientNameFromRaw(raw);
      final owner = clientName == null
          ? clients.singleOrNull
          : clients.where((c) => c.clientName == clientName).singleOrNull;
      if (owner != null) {
        await (sync ?? _clearingSync)(
          owner,
        ).timeout(syncTimeout).then<void>((_) {}, onError: (_) {});
        dropped = await cancelDeliveredOfReadRooms(
          owner: owner,
          delivered: delivered,
          cancel: cancel,
        );
      }
      Logs().v('[Push] Clearing push: dropped ${dropped.length} room(s)');
    } catch (e, s) {
      Logs().w('[Push] Clearing push failed', e, s);
    } finally {
      await (done ?? _clearingDone)(raw[pushClearIdKey] as String?);
    }
    return dropped;
  }

  static Future<void> _clearingSync(Client client) async {
    await client.roomsLoading;
    await client.oneShotSync();
  }

  Future<void> _clearingDone(String? id) async => apns?.clearingDone(id);

  final _appleReceiptRooms = Expando<Set<String>>();

  /// Сохраняем собственные public/private receipts до фонового пересчёта:
  /// при частичном чтении комната может остаться непрочитанной.
  void rememberAppleReadReceipts(Client client, SyncUpdate update) {
    final user = client.userID;
    final joined = update.rooms?.join;
    if (update.nextBatch.isEmpty || user == null || joined == null) return;
    for (final entry in joined.entries) {
      final hasOwn =
          entry.value.ephemeral?.any((event) {
            if (event.type != 'm.receipt') return false;
            return event.content.values.whereType<Map>().any((types) {
              final public = types['m.read'];
              final private = types['m.read.private'];
              return (public is Map && public.containsKey(user)) ||
                  (private is Map && private.containsKey(user));
            });
          }) ??
          false;
      if (hasOwn) (_appleReceiptRooms[client] ??= {}).add(entry.key);
    }
  }

  /// Комнаты, непрочитанные на прошлом sync, — по аккаунтам.
  final _unreadOnLastSync = <String, Set<String>>{};

  /// Живой клиент: квитанция с ДРУГОГО устройства приходит sync'ом — снять
  /// уведомления комнат, которые с прошлого sync перестали быть непрочитанными
  /// (нативные баннеры iOS/macOS и уведомления плагина этого аккаунта). Без
  /// этого баннер на работающем Маке висел до активации окна. Сравниваем
  /// СОСТОЯНИЕ, а не события: пропущенный rate-limit'ом sync не теряет переход.
  Future<List<String>> clearNotificationsOfRoomsReadSinceLastSync(
    Client client, {
    Future<void> Function(Client client, String roomId)? cancel,
  }) async {
    final unread = {
      for (final room in client.rooms)
        if (room.isUnreadOrInvited) room.id,
    };
    final previous = _unreadOnLastSync[client.clientName];
    _unreadOnLastSync[client.clientName] = unread;
    final read = {
      ...?previous?.difference(unread),
      ...?_appleReceiptRooms[client],
    }.toList();
    _appleReceiptRooms[client] = null;
    if (read.isEmpty) return const [];
    if (cancel == null && (Platform.isIOS || Platform.isMacOS)) {
      await cancelDeliveredOfReadRooms(owner: client, roomIds: read.toSet());
      return read;
    }
    for (final roomId in read) {
      try {
        await (cancel ?? _cancelRoomNotifications)(client, roomId);
      } catch (e, s) {
        Logs().w('[Push] Dropping notifications of read room failed', e, s);
      }
    }
    return read;
  }

  /// Аккаунт вышел: снимок его непрочитанного живёт по жизни клиента, иначе
  /// повторный вход под тем же clientName сравнивался бы со старой сессией.
  void forgetReadSnapshot(String clientName) {
    _unreadOnLastSync.remove(clientName);
    for (final client in clients.where((c) => c.clientName == clientName)) {
      _appleReceiptRooms[client] = null;
    }
  }

  Future<void> _cancelRoomNotifications(Client client, String roomId) async {
    Logs().v('[Push] Room read elsewhere, dropping its notifications', roomId);
    if (Platform.isIOS || Platform.isMacOS) {
      await cancelDeliveredOfReadRooms(owner: client, roomIds: {roomId});
    } else if (Platform.isAndroid) {
      await _cancelAndroidRoom(client, roomId);
    } else {
      await _flutterLocalNotificationsPlugin.cancel(
        pushNotificationId(client.clientName, roomId),
      );
      if (clients.length == 1) {
        await _flutterLocalNotificationsPlugin.cancel(roomId.hashCode);
      }
    }
  }

  /// Android: id уведомления — хэш события, тег — комната (Р5), поэтому снятие
  /// идёт по тегу/payload активных уведомлений, включая баннер Play Services.
  /// Баннер без владельца при нескольких аккаунтах снимаем, только если
  /// комната не принадлежит другому аккаунту.
  Future<void> _cancelAndroidRoom(Client client, String roomId) async {
    try {
      final active = await _flutterLocalNotificationsPlugin
          .getActiveNotifications();
      final ownerlessIsOurs = clients
          .where((c) => c.clientName != client.clientName)
          .every((c) => c.getRoomById(roomId) == null);
      for (final n in androidRoomNotificationsToCancel(
        active: active,
        ownClientName: client.clientName,
        roomId: roomId,
        ownUserId: client.userID,
        ownerlessIsOurs: ownerlessIsOurs,
      )) {
        await _flutterLocalNotificationsPlugin.cancel(n.id, tag: n.tag);
      }
    } catch (e, s) {
      Logs().w('[Push] Android room notifications cancel failed', e, s);
    }
  }

  /// Тап по НАТИВНОМУ баннеру (iOS NSE / macOS AppDelegate) — тёплый старт и
  /// cold-start через `getInitialNotificationTap`. Навигация — общий
  /// `navigatePushTap`, как у `notificationTap` для локальных уведомлений:
  /// сторис-комната → просмотрщик, invite → `/rooms`, обычная → `/rooms/$id`.
  /// Раньше здесь была своя прямая навигация в `/rooms/$roomId` — тап по пушу
  /// сторис открывал скрытый технический чат (`RL-push-tap-stories-opens-viewer`).
  static const androidPushTapChannel = MethodChannel('liza/push_tap');

  /// Тап по системному FCM-баннеру: extras его intent отдаёт `MainActivity`.
  ///
  /// Считает КАЖДОЕ нажатие ДО выбора комнаты (LABA-3363 / LABA-3233),
  /// различает холодный (`cold`) и тёплый (`warm`) старт, дедуплицирует по
  /// `tap_id` и фиксирует потерянные нажатия (`missing_room`, `no_client`,
  /// `room_timeout`, `error`).
  @visibleForTesting
  Future<void> openAndroidPushTap(
    Object? tap, {
    Future<void> Function({
      required String roomId,
      String? eventId,
      String? clientName,
    })?
    open,
    PushJournal? journal,
    Future<void> Function(String tapId)? ack,
  }) async {
    if (tap is! Map) return;
    final tapId = tap['tap_id'] is String ? tap['tap_id'] as String : null;
    if (tapId != null && tapId.isNotEmpty) {
      if (_handledAndroidTapIds.contains(tapId)) {
        await _ackAndroidTap(tapId, ack: ack);
        return;
      }
      _handledAndroidTapIds.add(tapId);
      if (_handledAndroidTapIds.length > _maxHandledTapIds) {
        _handledAndroidTapIds.removeAt(0);
      }
    }
    final jr = journal ?? PushJournal.instance;
    final launchMode = tap['launch_mode'] as String?;
    final eventId = tap['event_id'] as String?;
    final clientName = tap[pushClientNameKey] as String?;
    final rawRoomId = tap['room_id'];
    final roomId = rawRoomId is String ? rawRoomId : '';
    void noteTap(PushReason reason) {
      try {
        jr.record(
          PushStage.tap,
          reason: reason,
          eventId: eventId,
          roomId: roomId.isEmpty ? null : roomId,
          accountName: clientName,
        );
      } catch (_) {}
    }

    // Фиксируем нажатие ДО проверки и выбора комнаты.
    noteTap(launchMode == 'warm' ? PushReason.tapWarm : PushReason.tapCold);
    if (tapId != null && tapId.isNotEmpty) {
      await _ackAndroidTap(tapId, ack: ack);
    }
    if (roomId.isEmpty) {
      noteTap(PushReason.tapMissingRoom);
      return;
    }
    if (isTestPushEvent(eventId)) {
      noteTap(PushReason.tapTestPush);
      return;
    }
    Client? exactTargetClient;
    if (open == null) {
      exactTargetClient = _resolveExactPushTapClient(
        clientName: clientName,
        roomId: roomId,
      );
      if (exactTargetClient == null) {
        noteTap(PushReason.tapNoClient);
        return;
      }
    }
    _wentToRoomOnStartup = true;
    try {
      if (open != null) {
        await open(
          roomId: roomId,
          eventId: eventId,
          clientName: clientName,
        );
        noteTap(PushReason.tapOpened);
      } else {
        await nativeNotificationTap(
          roomId: roomId,
          eventId: eventId,
          clientName: clientName,
          resolvedClient: exactTargetClient,
          onOutcome: (ok) =>
              noteTap(ok ? PushReason.tapOpened : PushReason.tapError),
        );
      }
    } on TimeoutException {
      noteTap(PushReason.tapRoomTimeout);
    } catch (e, s) {
      Logs().w('[Push] android push tap open failed', e, s);
      noteTap(PushReason.tapError);
    }
  }

  /// Явная проверка целевого клиента ДО `clientForPush` (который иначе молча
  /// отдаст `clients.first` при вышедшем или отсутствующем аккаунте).
  Client? _resolveExactPushTapClient({
    required String? clientName,
    required String roomId,
  }) {
    final logged = clients.where((c) => c.isLogged()).toList();
    if (logged.isEmpty) return null;
    if (clientName != null && clientName.isNotEmpty) {
      return logged.firstWhereOrNull((c) => c.clientName == clientName);
    }
    if (logged.length == 1) return logged.single;
    final withRoom = logged.where((c) => c.getRoomById(roomId) != null).toList();
    return withRoom.length == 1 ? withRoom.single : null;
  }

  Future<void> _ackAndroidTap(
    String tapId, {
    Future<void> Function(String tapId)? ack,
  }) async {
    try {
      if (ack != null) {
        await ack(tapId);
      } else if (!kIsWeb && Platform.isAndroid) {
        await androidPushTapChannel.invokeMethod<void>('ackNotificationTap', {
          'tap_id': tapId,
        });
      }
    } catch (_) {}
  }

  Future<void> _listenAndroidPushTap() async {
    // В Android background-only изоляте (`matrix == null`) НЕ забираем initial
    // tap из MainActivity — иначе нажатие потеряется до появления UI.
    if (matrix == null) return;
    if (!_androidPushTapListening) {
      _androidPushTapListening = true;
      androidPushTapChannel.setMethodCallHandler((call) async {
        if (call.method == 'notificationTap') {
          await openAndroidPushTap(call.arguments);
        }
      });
    }
    try {
      // Забираем всю накопленную очередь (холодный старт и быстрые тёплые тапы).
      final batch = await androidPushTapChannel.invokeMethod<Object?>(
        'takeNotificationTaps',
      );
      if (batch is List) {
        for (final item in batch) {
          await openAndroidPushTap(item);
        }
        return;
      }
      // Fallback для старого/тестового канала.
      await openAndroidPushTap(
        await androidPushTapChannel.invokeMethod<Object?>(
          'takeNotificationTap',
        ),
      );
    } catch (e) {
      Logs().w('[Push] android notification tap failed', e);
    }
  }

  Future<void> nativeNotificationTap({
    required String roomId,
    String? eventId,
    String? clientName,
    Client? resolvedClient,
    void Function(bool opened)? onOutcome,
  }) async {
    Logs().v(
      '[Push] Native notification tap for room#${PushJournal.hash8(roomId)}',
    );
    // Тестовый пуш (Р8): комната синтетическая, открывать нечего.
    if (isTestPushEvent(eventId)) {
      onOutcome?.call(false);
      return;
    }
    final client =
        resolvedClient ??
        clientForPush(
          clients: clients,
          clientName: clientName,
          roomId: roomId,
        );
    _activateClient(client);
    await client.roomsLoading;
    await client.accountDataLoading;
    if (client.getRoomById(roomId) == null) {
      await client
          .waitForRoomInSync(roomId)
          .timeout(const Duration(seconds: 30));
    }
    navigatePushTap(
      client: client,
      router: LizaApp.router,
      roomId: roomId,
      eventId: eventId,
      onResult: onOutcome,
    );
  }

  Future<void> cancelNotification(Client owner, String roomId) async {
    if (!clients.contains(owner)) return;
    await _cancelRoomNotifications(owner, roomId);
    await updateBadgeCount();
  }

  /// Паузы между попытками `postPusher`. Суммарно ~45 с — дольше рестарта
  /// прод-Synapse (15–45 с, carve-restart): прежние 2+4 с целиком укладывались
  /// в простой, и пушер не регистрировался до следующего resume (#2040).
  @visibleForTesting
  static List<Duration> postPusherRetryDelays = const [
    Duration(seconds: 3),
    Duration(seconds: 12),
    Duration(seconds: 30),
  ];

  /// Явное открытие новой залогиненной сессии (вызывается на подтверждённом
  /// `LoginState.loggedIn`, P0-1): только так снимается `loggedOut`.
  void onClientLoggedIn(Client client) {
    subscriptionManager.beginSession(client);
  }

  /// Синхронная инвалидация подписки при выходе или soft-logout аккаунта
  /// (LABA-3363): вызывается ДО первого `await`, мгновенно останавливая любые
  /// in-flight ретраи и отменяя отложенные таймеры восстановления/сверки.
  void invalidateClientForLogout(Client client) {
    _recoveryTimers.remove(client.clientName)?.cancel();
    _reconcileTimers.remove(client.clientName)?.cancel();
    subscriptionManager.invalidateForLogout(client);
    pusherRegisteredByClient.remove(client.clientName);
  }

  Future<bool> _isOsNotificationsDenied() async {
    if (osDeniedCheckOverride != null) {
      return osDeniedCheckOverride!();
    }
    if (kIsWeb ||
        (!Platform.isIOS && !Platform.isMacOS && !Platform.isAndroid)) {
      return false;
    }
    final wasDenied = NotificationHealth.instance.snapshot.isDenied;
    try {
      final snap = await NotificationHealth.instance.refresh(
        hasSession: clients.any((c) => c.isLogged()),
      );
      if (snap.isDenied) return true;
      // P0-3: если настройки ОС ранее уже были `denied`, а текущее чтение
      // упало/таймаутнулось (`observedAt == null` / `unknown`), НЕ открываем
      // fail-open ретрай до явного подтверждения от ОС.
      if (wasDenied && snap.observedAt == null) return true;
      return false;
    } catch (_) {
      return wasDenied || NotificationHealth.instance.snapshot.isDenied;
    }
  }

  Future<void> setupPusher({
    required Client client,
    String? gatewayUrl,
    String? token,
    Set<String?>? oldTokens,
    Set<String>? retiredTokens,
    bool useDeviceSpecificAppId = false,
    bool allowPermissionPrompt = true,
  }) async {
    await subscriptionManager.loadPersistedEpisode(client);
    // Захватываем поколение ДО постановки в очередь, чтобы смена токена/выход
    // во время ожидания очереди или HTTP-ретрая отсекала устаревшую операцию.
    int? capturedGen;
    if (token != null && token.isNotEmpty) {
      if (subscriptionManager.isLoggedOutSession(client)) {
        return;
      }
      capturedGen = subscriptionManager.setDesiredToken(
        client,
        token,
        extraRetiredTokens: retiredTokens ?? const {},
        gatewayUrl: gatewayUrl,
        useDeviceSpecificAppId: useDeviceSpecificAppId,
      );
      if (capturedGen == -1) return;
    }
    final state = subscriptionManager.stateFor(client);
    await subscriptionManager.runSerialized(client.clientName, () async {
      state.inFlight = true;
      try {
        await _setupPusherSerialized(
          client: client,
          gatewayUrl: gatewayUrl,
          token: token,
          oldTokens: oldTokens,
          retiredTokens: retiredTokens,
          useDeviceSpecificAppId: useDeviceSpecificAppId,
          allowPermissionPrompt: allowPermissionPrompt,
          expectedGeneration: capturedGen,
        );
      } finally {
        state.inFlight = false;
      }
    });
    // Если сигнал сети пришёл во время активного POST/backoff (даже ДО
    // `markExhausted`), выполняем или планируем отложенное восстановление (P1-1).
    final st = subscriptionManager.existingState(client.clientName);
    if (st != null &&
        st.pendingRecovery &&
        st.needsRecovery &&
        !subscriptionManager.isLoggedOutSession(client)) {
      unawaited(recoverFailedSubscriptions(onlyClient: client));
    }
  }

  Future<void> _setupPusherSerialized({
    required Client client,
    String? gatewayUrl,
    String? token,
    Set<String?>? oldTokens,
    Set<String>? retiredTokens,
    required bool useDeviceSpecificAppId,
    required bool allowPermissionPrompt,
    required int? expectedGeneration,
  }) async {
    final state = subscriptionManager.stateFor(client);
    bool isStale() =>
        subscriptionManager.isLoggedOutSession(client) ||
        (expectedGeneration != null && state.generation != expectedGeneration);

    if (isStale()) return;

    if (allowPermissionPrompt &&
        (PlatformInfos.isIOS || PlatformInfos.isMacOS) &&
        !AppConfig.isLocal &&
        apns != null) {
      // В E2E/local не дёргаем APNs-диалог (см. DarwinInitializationSettings) —
      // иначе device-flow виснет на нативном окне разрешения. Прод — isLocal
      // compile-time false → путь неизменен.
      await apns!.requestPermission(source: AuthRequestSource.setupPusher);
      AppBadge.markPermissionRequested();
    }
    if (allowPermissionPrompt && PlatformInfos.isAndroid) {
      final permFuture = _flutterLocalNotificationsPlugin
          .resolvePlatformSpecificImplementation<
            AndroidFlutterLocalNotificationsPlugin
          >()
          ?.requestNotificationsPermission();
      if (permFuture != null) {
        try {
          await permFuture.timeout(
            const Duration(seconds: 30),
            onTimeout: () => null,
          );
        } catch (e, s) {
          Logs().w('[Push] requestNotificationsPermission failed', e, s);
        }
      }
    }
    if (isStale()) return;

    // Если уведомления явно запрещены на уровне ОС — прекращаем самовольную
    // повторную подписку ВСЕГДА, включая обычный `setupPusher` (AC #3 / P0-3).
    if (token != null && gatewayUrl != null) {
      if (await _isOsNotificationsDenied()) {
        if (isStale()) return;
        subscriptionManager.markOsDenied(client);
        pusherRegisteredByClient[client.clientName] = false;
        Logs().i(
          '[Push] OS notifications denied — skipping pusher registration '
          'client=${client.clientName}',
        );
        return;
      }
      if (isStale()) return;
      subscriptionManager.clearOsDenied(client);
    }
    if (isStale()) return;

    final clientName = PlatformInfos.clientName;
    final legacyDeleteTokens = <String>{
      for (final t in oldTokens ?? const <String?>{})
        if (t != null && t.isNotEmpty) t,
    };
    final postConfirmDeleteTokens = <String>{
      ...?retiredTokens,
      ...state.pendingDeleteTokens,
    }..remove(token);

    // Отличаем сетевой сбой getPushers() (null) от реально пустого списка ([]):
    // при ошибке GET нельзя сносить текущую подписку и нельзя лгать о списке.
    List<Pusher>? fetchedPushers;
    try {
      fetchedPushers = await client.getPushers();
    } catch (e) {
      Logs().w('[Push] Unable to request pushers', e);
      fetchedPushers = null;
    }
    if (isStale()) return;

    final pushers = fetchedPushers ?? const <Pusher>[];
    var setNewPusher = false;
    var deleteCurrentBeforePost = false;
    // Just the plain app id, we add the .data_message suffix later
    var appId = AppConfig.pushNotificationsAppId;
    // we need the deviceAppId to remove potential legacy UP pusher
    var deviceAppId = '$appId.${client.deviceID}';
    if (deviceAppId.length > 64) {
      deviceAppId = deviceAppId.substring(0, 64);
    }
    if (!useDeviceSpecificAppId && PlatformInfos.isAndroid) {
      appId = androidDataMessageAppId(appId);
    }
    final thisAppId = useDeviceSpecificAppId ? deviceAppId : appId;

    if (gatewayUrl != null && token != null) {
      lastPushkey = token;
      if (fetchedPushers == null) {
        // Ошибка GET: если подписка уже подтверждена на этот токен и не
        // требуется принудительная сверка — не устраиваем лишний POST/DELETE.
        if (state.status == PushSubscriptionStatus.registered &&
            state.confirmedToken == token &&
            !state.needsServerReconcile &&
            postConfirmDeleteTokens.isEmpty) {
          state.needsServerReconcile = true;
          return;
        }
        state.needsServerReconcile = true;
        if (client.isLogged()) setNewPusher = true;
      } else {
        final currentPushers = pushers.where((p) => p.pushkey == token);
        final mismatchReason = currentPushers.length == 1
            ? pusherMismatchReason(
                pusher: currentPushers.single,
                expectedAppId: thisAppId,
                expectedAppDisplayName: clientName,
                expectedDeviceDisplayName: client.deviceName,
                expectedGatewayUrl: gatewayUrl,
                expectedFormat:
                    AppSettings.pushNotificationsPusherFormat.value.isEmpty
                    ? null
                    : AppSettings.pushNotificationsPusherFormat.value,
                expectedAdditionalProperties: pusherAdditionalPropertiesFor(
                  client,
                ),
              )
            : 'pusherCount=${currentPushers.length}';
        if (mismatchReason == null) {
          Logs().i(
            '[Push] Pusher already set (kind=http appId=$thisAppId '
            'client=${client.clientName})',
          );
          pusherRegisteredByClient[client.clientName] = true;
          state.needsServerReconcile = false;
          subscriptionManager.markRegistered(
            client,
            token,
            generation: expectedGeneration ?? state.generation,
          );
        } else {
          Logs().i(
            '[Push] Need to set new pusher (mismatch: $mismatchReason '
            'client=${client.clientName})',
          );
          pusherRegisteredByClient[client.clientName] = false;
          _systemBannerAccounts[client.clientName]?.resetMisses();
          if (pusherUpsertNeedsDelete(mismatchReason)) {
            deleteCurrentBeforePost = true;
          }
          if (client.isLogged()) {
            setNewPusher = true;
          }
        }
      }
    } else {
      Logs().w('[Push] Missing required push credentials');
    }

    // 1. Удаление ДО POST: только несовместимые строки текущего токена (смена
    //    app_id/kind/дубль) или явное снятие legacy/UnifiedPush (`token == null`).
    //    При ротации `T1 -> T2` и при ротации UnifiedPush старый пушер здесь
    //    НЕ удаляем (P1-4), чтобы при сбое POST устройство не осталось без пушей.
    if (fetchedPushers != null) {
      for (final pusher in pushers) {
        final removeIncompatibleCurrent =
            deleteCurrentBeforePost && token != null && pusher.pushkey == token;
        final removeExplicitOldWithoutNew =
            token == null && legacyDeleteTokens.contains(pusher.pushkey);
        if (removeIncompatibleCurrent || removeExplicitOldWithoutNew) {
          try {
            await client.deletePusher(pusher);
            Logs().i('[Push] Removed incompatible/explicit old pusher');
          } catch (err) {
            Logs().w('[Push] Failed to remove old pusher', err);
          }
        }
      }
    }

    var postSucceeded = !setNewPusher;
    if (setNewPusher) {
      if (isStale()) return;
      final tokenHash = PushJournal.hash8(token!);
      final pusher = Pusher(
        pushkey: token,
        appId: thisAppId,
        appDisplayName: clientName,
        deviceDisplayName: client.deviceName!,
        lang: 'en',
        data: PusherData(
          url: Uri.parse(gatewayUrl!),
          format: AppSettings.pushNotificationsPusherFormat.value.isEmpty
              ? null
              : AppSettings.pushNotificationsPusherFormat.value,
          additionalProperties: pusherAdditionalPropertiesFor(client),
        ),
        kind: 'http',
      );
      final maxAttempts = postPusherRetryDelays.length + 1;
      for (var attempt = 1; attempt <= maxAttempts; attempt++) {
        if (isStale()) return;
        // Проверяем реальный запрет ОС перед КАЖДОЙ попыткой (в т.ч. в проде, P0-3).
        if (await _isOsNotificationsDenied()) {
          if (isStale()) return;
          subscriptionManager.markOsDenied(client);
          pusherRegisteredByClient[client.clientName] = false;
          return;
        }
        if (isStale()) return;
        // Пересчитываем append перед каждым POST: список аккаунтов мог
        // измениться во время backoff.
        final append = pusherAppendFor(client, clients);
        try {
          Logs().i(
            '[Push] Posting new pusher tokenHash=$tokenHash '
            'appId=$thisAppId client=${client.clientName} append=$append '
            '(attempt $attempt)',
          );
          await client.postPusher(pusher, append: append);
          if (isStale()) {
            // Запрос ушёл на сервер уже после смены токена или выхода:
            // требуем обязательную сверку сервера, чтобы не оставить дубль.
            subscriptionManager.markAmbiguousPost(client, token);
            return;
          }
          pusherRegisteredByClient[client.clientName] = true;
          state.needsServerReconcile = false;
          subscriptionManager.markRegistered(
            client,
            token,
            generation: expectedGeneration ?? state.generation,
          );
          postSucceeded = true;
          break;
        } catch (e, s) {
          if (isStale()) {
            subscriptionManager.markAmbiguousPost(client, token);
            return;
          }
          final kind = PushSubscriptionManager.classifyError(
            e,
            clientLoggedIn: client.isLogged(),
            isTransientNetworkOrServer: isTransientServerOrNetworkError,
          );
          if (kind == PusherErrorKind.sessionRevoked) {
            Logs().w('[Push] Pusher not set: access token revoked', e);
            invalidateClientForLogout(client);
            break;
          }
          if (kind == PusherErrorKind.permanent) {
            Logs().e('[Push] Server rejected pusher registration', e, s);
            subscriptionManager.markPermanentFailure(
              client,
              generation: expectedGeneration ?? state.generation,
            );
            pusherRegisteredByClient[client.clientName] = false;
            Monitoring.capture(e, s);
            break;
          }
          if (kind == PusherErrorKind.unknown) {
            // Непредвиденная программная ошибка: не маскируем под сетевой
            // `post_pusher_exhausted` (P2-3).
            Logs().e('[Push] Unexpected error while setting pusher', e, s);
            pusherRegisteredByClient[client.clientName] = false;
            Monitoring.capture(e, s);
            break;
          }
          // Временный сбой (сеть / таймаут / 5xx / 429): сервер мог успеть
          // записать пушер, помечаем токен неоднозначным для последующей сверки (P1-3).
          subscriptionManager.markAmbiguousPost(client, token);
          if (attempt == maxAttempts) {
            Logs().w('[Push] Unable to set pusher (attempt $attempt)', e, s);
            pusherRegisteredByClient[client.clientName] = false;
            subscriptionManager.markExhausted(
              client,
              generation: expectedGeneration ?? state.generation,
            );
            if (pushIssueReporterOverride != null) {
              pushIssueReporterOverride!('post_pusher_exhausted');
            } else {
              Monitoring.reportPushIssue('post_pusher_exhausted');
            }
          } else {
            Logs().w('[Push] Unable to set pusher (attempt $attempt)', e, s);
            final baseDelay = postPusherRetryDelays[attempt - 1];
            final serverRetryAfter = PushSubscriptionManager.retryAfter(e);
            final delay =
                serverRetryAfter != null && serverRetryAfter > baseDelay
                ? serverRetryAfter
                : baseDelay;
            await Future.delayed(delay);
          }
        }
      }
    }

    // 2. Удаление ПОСЛЕ подтверждённой регистрации нового токена (AC #2 / P1-3 / P1-4):
    //    - снимаем устаревшие токены этой установки (`retiredTokens` /
    //      `pendingDeleteTokens` / `oldTokens` != token);
    //    - снимаем сохранённые с прошлого запуска `pendingDeleteHashes`;
    //    - снимаем legacy UnifiedPush пушеры (`deviceAppId` с другим pushkey).
    //    При этом ВСЕГДА делаем свежий `GET /pushers` после POST (не опираемся
    //    на до-POST снимок), а для неоднозначных токенов (таймаут POST T1)
    //    планируем отложенную повторную сверку, чтобы убрать поздний commit T1.
    final cleanupTargets = <String>{
      ...postConfirmDeleteTokens,
      for (final old in legacyDeleteTokens)
        if (old != token) old,
      for (final amb in state.ambiguousTokens)
        if (amb != token) amb,
    };
    final hasDeviceAppLegacy =
        fetchedPushers != null &&
        token != null &&
        fetchedPushers.any((p) => p.pushkey != token && p.appId == deviceAppId);
    if (postSucceeded &&
        token != null &&
        (cleanupTargets.isNotEmpty ||
            state.pendingDeleteHashes.isNotEmpty ||
            hasDeviceAppLegacy) &&
        !isStale()) {
      await _reconcileStalePushers(
        client: client,
        currentToken: token,
        thisAppId: thisAppId,
        baseAppId: appId,
        deviceAppId: deviceAppId,
        cleanupTargets: cleanupTargets,
        isStale: isStale,
        remainingDelays: List<Duration>.of(delayedReconcileDelays),
        expectedGeneration: expectedGeneration ?? state.generation,
      );
    }
  }

  Future<void> _reconcileStalePushers({
    required Client client,
    required String currentToken,
    required String thisAppId,
    required String baseAppId,
    required String deviceAppId,
    required Set<String> cleanupTargets,
    required bool Function() isStale,
    required List<Duration> remainingDelays,
    required int expectedGeneration,
  }) async {
    final state = subscriptionManager.stateFor(client);
    List<Pusher>? latestPushers;
    try {
      latestPushers = await client.getPushers();
    } catch (e) {
      Logs().w('[Push] Post-confirm reconcile getPushers failed', e);
      state.needsServerReconcile = true;
      return;
    }
    if (latestPushers == null || isStale()) return;

    final currentHash128 = PushJournal.hash128(currentToken);
    final pendingHashes = Set<String>.of(state.pendingDeleteHashes)
      ..remove(currentHash128);
    final seenTargetKeys = <String>{};
    var anyDeleteFailed = false;

    // B1: на Android FCM-пушер зарегистрирован с суффиксом `.data_message`,
    // тогда как при переходе на UnifiedPush `baseAppId` остаётся без суффикса.
    // Включаем `.data_message` независимо от целевого транспорта.
    final androidDataAppId = androidDataMessageAppId(
      AppConfig.pushNotificationsAppId,
    );
    for (final p in latestPushers) {
      if (p.pushkey == currentToken) continue;
      // P1-4: включаем `baseAppId` и Android `.data_message`, чтобы при
      // переходе FCM ↔ UnifiedPush удалялся старый пушер другого транспорта.
      final sameApp =
          p.appId == thisAppId ||
          p.appId == baseAppId ||
          p.appId == deviceAppId ||
          p.appId == androidDataAppId;
      if (!sameApp) continue;
      final pkHash = PushJournal.hash128(p.pushkey);
      final isExplicitTarget = cleanupTargets.contains(p.pushkey);
      final isPersistedHashTarget = pendingHashes.contains(pkHash);
      final isLegacyDeviceApp = p.appId == deviceAppId;
      if (!isExplicitTarget && !isPersistedHashTarget && !isLegacyDeviceApp) {
        continue;
      }
      seenTargetKeys.add(p.pushkey);
      try {
        await client.deletePusher(p);
        Logs().i('[Push] Removed retired pusher after confirmation');
        state.pendingDeleteTokens.remove(p.pushkey);
        state.pendingDeleteHashes.remove(pkHash);
        state.ambiguousTokens.remove(p.pushkey);
      } catch (err) {
        anyDeleteFailed = true;
        state.pendingDeleteTokens.add(p.pushkey);
        state.pendingDeleteHashes.add(pkHash);
        Logs().w('[Push] Failed to remove retired pusher', err);
      }
    }

    // Токены, которые НЕ были неоднозначными и отсутствуют в свежем GET,
    // считаем уже очищенными. Неоднозначные токены (чей POST упал по таймауту
    // и мог ещё обрабатываться сервером) держим на протяжении всех шагов
    // отложенной сверки (P1-3).
    var needsDeferredAmbiguousCheck = false;
    final hasMoreSteps = remainingDelays.isNotEmpty;
    for (final targetKey in List<String>.of(cleanupTargets)) {
      if (targetKey == currentToken || seenTargetKeys.contains(targetKey)) {
        continue;
      }
      final hash128 = PushJournal.hash128(targetKey);
      if (state.ambiguousTokens.contains(targetKey) && hasMoreSteps) {
        needsDeferredAmbiguousCheck = true;
        state.pendingDeleteTokens.add(targetKey);
        state.pendingDeleteHashes.add(hash128);
      } else {
        state.pendingDeleteTokens.remove(targetKey);
        state.pendingDeleteHashes.remove(hash128);
        state.ambiguousTokens.remove(targetKey);
      }
    }

    if (!hasMoreSteps && !anyDeleteFailed) {
      // Все шаги отложенной сверки завершены — оставшиеся хэши, которых нет на
      // сервере, можно безопасно очистить.
      state.pendingDeleteHashes.removeWhere((h) {
        return !latestPushers!.any(
          (p) => p.pushkey != currentToken && PushJournal.hash128(p.pushkey) == h,
        );
      });
    }

    state.needsServerReconcile =
        anyDeleteFailed || needsDeferredAmbiguousCheck;
    unawaited(subscriptionManager.persistEpisode(client, state));

    if (needsDeferredAmbiguousCheck && hasMoreSteps && !isStale()) {
      final nextDelay = remainingDelays.first;
      final tailDelays = remainingDelays.sublist(1);
      _reconcileTimers.remove(client.clientName)?.cancel();
      _reconcileTimers[client.clientName] = Timer(nextDelay, () {
        _reconcileTimers.remove(client.clientName);
        if (subscriptionManager.isLoggedOutSession(client)) return;
        unawaited(
          subscriptionManager.runSerialized(client.clientName, () async {
            final cur = subscriptionManager.stateFor(client);
            bool staleNow() =>
                subscriptionManager.isLoggedOutSession(client) ||
                cur.generation != expectedGeneration ||
                cur.confirmedToken != currentToken;
            if (staleNow()) return;
            await _reconcileStalePushers(
              client: client,
              currentToken: currentToken,
              thisAppId: thisAppId,
              baseAppId: baseAppId,
              deviceAppId: deviceAppId,
              cleanupTargets: {
                ...cur.pendingDeleteTokens,
                ...cur.ambiguousTokens,
              }..remove(currentToken),
              isStale: staleNow,
              remainingDelays: tailDelays,
              expectedGeneration: expectedGeneration,
            );
          }),
        );
      });
    }
  }

  // On iOS we keep data_message as "ios" — Sygnal sends a silent push
  // (content-available:1) which is forwarded to Flutter via didReceiveRemoteNotification.
  // Flutter's pushHelper then shows a local notification with appropriate sound/haptic.
  // On Android we use "android" for FCM data-only messages.
  final pusherDataMessageFormat = Platform.isAndroid ? 'android' : 'ios';

  // mutable-content=1 запускает NSE на iOS (расшифровка loc-keys, аватар, звук).
  // macOS-пушам Sygnal его снимает (NSE там не встраивается, pushes.md §24).
  // sound=liza_ding.aiff — звук на macOS.
  // Sygnal читает default_payload из pusher.data и мержит его в top-level FCM data /
  // APNs payload → `client_name` приезжает в каждом пуше и маршрутизирует его к
  // аккаунту-адресату при мультиаккаунте (см. push_client_resolver.dart).
  // Смена формы = разовая перерегистрация у всего парка (1 POST, без DELETE).
  // `platform` — для адресных постов Liza News: по нему Sygnal не шлёт пуш
  // устройству вне аудитории. У второго аккаунта client_name = «Liza-<ms>», а
  // app_id и topic у iOS и macOS общие — без явного поля они неразличимы.
  Map<String, dynamic> pusherAdditionalPropertiesFor(Client client) =>
      pusherAdditionalProperties(
        client.clientName,
        dataMessage: pusherDataMessageFormat,
        apple: Platform.isIOS || Platform.isMacOS,
        platform: currentNewsPlatform,
      );

  @visibleForTesting
  static Map<String, dynamic> pusherAdditionalProperties(
    String clientName, {
    required String dataMessage,
    required bool apple,
    String? platform,
    bool nseFiltering = nseFilteringEnabled,
  }) => {
    "data_message": dataMessage,
    "default_payload": {
      pushClientNameKey: clientName,
      if (platform != null) "platform": platform,
      // Умеем тихий clearing-пуш «почисти шторку» (howItWoks/pushes.md §21):
      // без этого ключа Sygnal его не шлёт — старые сборки зря не будятся.
      // v2 (этап 3): видимый пуш снятия, который NSE подавляет, — только
      // iOS-сборке с filtering entitlement (LIZA_NSE_FILTERING).
      if (apple)
        pushClearCapabilityKey: nseFiltering && platform == 'ios' ? 2 : 1,
      if (apple) "aps": {"mutable-content": 1, "sound": "liza_ding.aiff"},
    },
  };

  /// Нужен ли DELETE перед POST при расхождении pusher-а: только когда меняется
  /// идентичность строки (app_id/kind) или pushers по токену не ровно один;
  /// расхождение по `data.*`/именам закрывается upsert-ом одним POST.
  @visibleForTesting
  static bool pusherUpsertNeedsDelete(String mismatchReason) =>
      mismatchReason == 'appId' ||
      mismatchReason == 'kind' ||
      mismatchReason.startsWith('pusherCount=');

  /// Регистрировать ли pusher в Sygnal для этой сборки.
  ///
  /// Отладочная (не release) сборка на iOS/macOS получает от APNs SANDBOX-токен,
  /// а Sygnal ходит только в production APNs: каждый пуш отвергается
  /// `400 BadDeviceToken`, Synapse по отказу сам удаляет pusher, клиент на
  /// ближайшем resume ставит его снова. Итог — ни одного доставленного пуша и
  /// петля в `deleted_pushers`, будящая детектор `pusher_rechurn` (алёрт
  /// 2026-09-15 по `Liza macosDebug`; тот же токен APNs-пробой признан sandbox
  /// ещё в разборе `a24589c2`). Глушить петлю в поллере нельзя надёжно: между
  /// удалением и resume строки pusher'а нет, и признак отладочной сборки не
  /// прочитать. Локальный стек и Android (FCM-токен от типа сборки не зависит) —
  /// без изменений.
  ///
  /// ⚠️ Исключение для локального стенда считается по хоумсерверу КОНКРЕТНОГО
  /// клиента, а НЕ по режиму сборки (`AppConfig.isLocal`). Причина найдена живым
  /// прогоном 2026-09-16: в одном приложении рядом живут локальный и ПРОД
  /// аккаунт (штатная ситуация — `lizaBotApiBaseForHomeserver` уже её
  /// учитывает). Гейт по режиму сборки пропускал sandbox-токен на ПРОД-аккаунт:
  /// local-сборка зарегистрировала pusher на `synapse.liza.laba.prodamus.tech`
  /// → production-Sygnal отвечает `BadDeviceToken` → Synapse удаляет pusher →
  /// клиент ставит снова. Это ровно петля `pusher_rechurn`, от которой и
  /// защищались.
  @visibleForTesting
  static bool shouldRegisterPusher({
    required bool apple,
    required bool releaseMode,
    required bool localHomeserver,
  }) => !apple || releaseMode || localHomeserver;

  /// Смотрит ли клиент на локальный стенд. Только по адресу хоумсервера —
  /// режим сборки о конкретном аккаунте ничего не говорит. Предикат общий с
  /// Bot API и @support (`AppConfig.isLocalHost`), включая LAN-IP физического
  /// телефона против стенда.
  @visibleForTesting
  static bool isLocalHomeserver(Uri? homeserver) =>
      AppConfig.isLocalHost(homeserver?.host);

  /// Сверяет существующий серверный pusher с ожидаемым для этого устройства.
  /// Возвращает имя ПЕРВОГО несовпавшего поля, либо `null` если pusher уже
  /// идентичен ожидаемому (перерегистрировать не нужно).
  ///
  /// `additionalProperties` сравниваются ГЛУБОКО (`DeepCollectionEquality`): на
  /// iOS/macOS они содержат вложенную карту `default_payload.aps`, а
  /// поверхностный `mapEquals` сравнивал бы вложенный `Map` по ссылке (у `Map`
  /// нет value-`==`) → расхождение репортилось ВСЕГДА, хотя payload идентичен →
  /// pusher бесконечно пересоздавался на каждый `setupPush`/resume (петля
  /// delete+post, теряющая пуши в окне «удалён → ещё не создан»). Android
  /// иммунен: там карта плоская. См. `howItWoks/pushes.md`,
  /// `RL-pusher-dedup-nested-payload`. Остальные поля — скаляры, сравниваются
  /// прямым `==`; их несовпадение (напр. `deviceDisplayName`) тоже должно вести
  /// к перерегистрации — но теперь причина видна в логе.
  /// app_id, под которым Android регистрирует pusher в Sygnal: базовый
  /// `AppConfig.pushNotificationsAppId` + суффикс `.data_message` (отдельный ключ
  /// FCM-pushkin). Базовый app_id ОБЯЗАН совпадать с ключом в `apps:` Sygnal —
  /// иначе пуши молча дохнут (`unknown app ID`, инцидент сборки 3734: миграция
  /// Apple `cd01dca8` увела дефолт на `ru.prodamus.liza`, а `build-android.sh` не
  /// переопределял `PUSH_APP_ID`). Вынесено чистой функцией ради стража
  /// `RL-android-push-app-id` (`AppConfig.pushNotificationsAppId` —
  /// compile-time-константа, в тесте не подменить).
  @visibleForTesting
  static String androidDataMessageAppId(String base) => '$base.data_message';

  @visibleForTesting
  static String? pusherMismatchReason({
    required Pusher pusher,
    required String expectedAppId,
    required String expectedAppDisplayName,
    required String? expectedDeviceDisplayName,
    required String expectedGatewayUrl,
    required String? expectedFormat,
    required Map<String, Object?> expectedAdditionalProperties,
  }) {
    if (pusher.kind != 'http') return 'kind';
    if (pusher.appId != expectedAppId) return 'appId';
    if (pusher.appDisplayName != expectedAppDisplayName) {
      return 'appDisplayName';
    }
    if (pusher.deviceDisplayName != expectedDeviceDisplayName) {
      return 'deviceDisplayName';
    }
    if (pusher.lang != 'en') return 'lang';
    if (pusher.data.url.toString() != expectedGatewayUrl) return 'data.url';
    if (pusher.data.format != expectedFormat) return 'data.format';
    if (!const DeepCollectionEquality().equals(
      pusher.data.additionalProperties,
      expectedAdditionalProperties,
    )) {
      return 'additionalProperties';
    }
    return null;
  }

  static bool _wentToRoomOnStartup = false;

  Future<void> setupPush() async {
    Logs().d("SetupPush");
    if (!clients.any(
          (c) => c.onLoginStateChanged.value == LoginState.loggedIn,
        ) ||
        (!PlatformInfos.isMobile && !PlatformInfos.isMacOS) ||
        matrix == null) {
      return;
    }
    // До сети и троттла: регистрация pusher на медленном канале тянется
    // секундами, и тап по баннеру открывал чат поздно или не открывал.
    if (Platform.isAndroid) unawaited(_listenAndroidPushTap());
    if (Platform.isIOS || Platform.isMacOS) {
      await apns?.saveClientNames(clients.map((c) => c.clientName).toList());
    }
    // Защита от частых повторных вызовов из lifecycle-хука: если меньше 5 сек
    // назад уже стартовали setupPush, пропускаем. Не мешает первому вызову
    // (поле начинается с null).
    final now = DateTime.now();
    final last = _lastSetupPushAt;
    if (last != null && now.difference(last) < const Duration(seconds: 5)) {
      Logs().v('[Push] setupPush throttled (called <5s ago)');
      return;
    }
    _lastSetupPushAt = now;
    // Do not setup unifiedpush if this has been initialized by
    // an unifiedpush action
    if (upAction) {
      return;
    }
    if (!PlatformInfos.isIOS &&
        !PlatformInfos.isMacOS &&
        (await UnifiedPush.getDistributors()).isNotEmpty) {
      await setupUp();
    } else {
      // Pusher — КАЖДОМУ залогиненному аккаунту (мультиаккаунт): иначе второй/
      // третий аккаунт на устройстве не получает ни пушей, ни внутренних
      // уведомлений (инцидент 2026-09-03, сторис Нади).
      // Снимок списка: `clients` — живой `matrix.widget.clients`, во время
      // `await` в него добавляет/убирает клиента логин/логаут → без снимка
      // ConcurrentModificationError (поймано iOS e2e 2026-09-03).
      for (final c in List<Client>.of(clients)) {
        if (!c.isLogged()) continue;
        await setupFirebase(c);
      }
    }

    // ignore: unawaited_futures
    _flutterLocalNotificationsPlugin.getNotificationAppLaunchDetails().then((
      details,
    ) {
      if (details == null ||
          !details.didNotificationLaunchApp ||
          _wentToRoomOnStartup) {
        return;
      }
      _wentToRoomOnStartup = true;
      final response = details.notificationResponse;
      if (response != null) {
        notificationTap(
          response,
          clients: clients,
          onClientResolved: _activateClient,
          router: LizaApp.router,
          l10n: l10n,
        );
      }
    });

    // Cold-start тап по нативному баннеру (iOS — NSE, macOS — AppDelegate до
    // регистрации плагина). flutter_local_notifications такие тапы не видит —
    // спрашиваем свой плагин.
    if ((Platform.isIOS || Platform.isMacOS) && !_wentToRoomOnStartup) {
      apns?.getInitialNotificationTap().then((tap) async {
        if (tap == null || _wentToRoomOnStartup) return;
        final roomId = tap['room_id'] ?? '';
        if (roomId.isEmpty) return;
        _wentToRoomOnStartup = true;
        Logs().v(
          '[Push] Cold-start notification tap for room#${PushJournal.hash8(roomId)}',
        );
        await nativeNotificationTap(
          roomId: roomId,
          eventId: tap['event_id'],
          clientName: tap[pushClientNameKey],
        );
      });
    }

    // Share credentials with the NSE so it can download avatars (iOS only).
    if (Platform.isIOS) {
      for (final cred in nseCredentials(clients, client)) {
        apns?.saveCredentials(
          homeserverUrl: cred.homeserverUrl,
          accessToken: cred.accessToken,
          clientName: cred.clientName,
          legacy: cred.legacy,
        );
      }
    }
  }

  /// Явно удаляет pusher этого устройства у аккаунта ДО logout: не полагаемся
  /// только на серверную цепочку «отзыв токена → удаление pusher'ов». Ошибка не
  /// блокирует выход — токен всё равно отзывается сервером.
  Future<void> removeOwnPusher(Client client) async {
    // Снимаем ключи ДО invalidateClientForLogout (он переносит confirmedToken
    // в pendingDeleteTokens и обнуляет desiredToken/confirmedToken).
    final prevState = subscriptionManager.existingState(client.clientName);
    final keysToDelete = <String>{
      if (lastPushkey != null && lastPushkey!.isNotEmpty) lastPushkey!,
      if (prevState?.confirmedToken != null) prevState!.confirmedToken!,
      if (prevState?.desiredToken != null) prevState!.desiredToken!,
      ...?prevState?.pendingDeleteTokens,
    };
    // Инвалидируем поколение синхронно ДО первого await, даже если ключей нет.
    invalidateClientForLogout(client);
    if (keysToDelete.isEmpty || !client.isLogged()) return;
    await subscriptionManager.runSerialized(client.clientName, () async {
      try {
        final pushers = await client.getPushers().timeout(
          const Duration(seconds: 5),
        );
        for (final pusher in (pushers ?? const <Pusher>[]).where(
          (p) => keysToDelete.contains(p.pushkey),
        )) {
          await client.deletePusher(pusher).timeout(const Duration(seconds: 5));
          Logs().i('[Push] Pusher removed on logout');
        }
      } catch (e) {
        Logs().w('[Push] Failed to remove pusher on logout', e);
      }
    });
  }

  @visibleForTesting
  static List<Pusher> pushersWithPushkey(List<Pusher>? pushers, String key) =>
      (pushers ?? const <Pusher>[]).where((p) => p.pushkey == key).toList();

  /// Аккаунт вышел: его токен не должен оставаться в App Group для NSE.
  Future<void> forgetNseCredentials(String clientName) async {
    if (Platform.isMacOS) {
      await apns?.saveClientNames(nseRemainingClientNames(clients, clientName));
      return;
    }
    if (!Platform.isIOS) return;
    await apns?.removeCredentials(
      clientName,
      remaining: nseRemainingClientNames(clients, clientName),
    );
  }

  @visibleForTesting
  static List<String> nseRemainingClientNames(
    List<Client> clients,
    String loggedOut,
  ) => [
    for (final c in clients)
      if (c.clientName != loggedOut) c.clientName,
  ];

  /// Р2 L1: креды КАЖДОГО залогиненного аккаунта для NSE (ключ по
  /// client_name); legacy-ключи без суффикса — только у текущего [current].
  @visibleForTesting
  static List<
    ({String homeserverUrl, String accessToken, String clientName, bool legacy})
  >
  nseCredentials(List<Client> clients, Client current) => [
    for (final c in List<Client>.of(clients))
      if (c.homeserver != null && (c.accessToken ?? '').isNotEmpty)
        (
          homeserverUrl: c.homeserver.toString(),
          accessToken: c.accessToken!,
          clientName: c.clientName,
          legacy: identical(c, current),
        ),
  ];

  Future<void> _noFcmWarning() async {
    if (matrix == null) {
      return;
    }
    if (AppSettings.showNoGoogle.value) {
      return;
    }
    await loadLocale();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (PlatformInfos.isAndroid) {
        onFcmError?.call(
          l10n!.noGoogleServicesWarning,
          link: Uri.parse(AppConfig.faqUrl),
        );
        return;
      }
      onFcmError?.call(l10n!.oopsPushError);
    });
  }

  /// Получить push-токен с экспоненциальным backoff (1s, 2s, 4s).
  ///
  /// На холодном старте native-слой APNs/FCM может ещё не успеть зарегистрировать
  /// устройство, и `getToken()` вернёт `null` либо бросит исключение. Раньше
  /// одна неудачная попытка отключала пушер до полного перезапуска приложения.
  ///
  /// Возвращает первый непустой токен, либо `null` после 3 неудач.
  /// Выделено в статическую функцию, чтобы было удобно покрыть unit-тестом.
  @visibleForTesting
  static Future<String?> getTokenWithRetry(
    Future<String?> Function() fetch, {
    int maxAttempts = 3,
    Duration initialDelay = const Duration(seconds: 1),
    Future<void> Function(Duration) sleep = Future.delayed,
  }) async {
    var delay = initialDelay;
    for (var attempt = 1; attempt <= maxAttempts; attempt++) {
      final stopwatch = Stopwatch()..start();
      try {
        final token = await fetch();
        stopwatch.stop();
        final ms = stopwatch.elapsedMilliseconds;
        Logs().i(
          '[Push] getToken took ${ms}ms, success=${token != null} '
          '(attempt $attempt/$maxAttempts)',
        );
        if (token != null && token.isNotEmpty) {
          return token;
        }
      } catch (e, s) {
        stopwatch.stop();
        final ms = stopwatch.elapsedMilliseconds;
        Logs().w(
          '[Push] getToken failed after ${ms}ms (attempt $attempt/$maxAttempts)',
          e,
          s,
        );
      }
      if (attempt < maxAttempts) {
        await sleep(delay);
        delay *= 2;
      }
    }
    return null;
  }

  Future<void> setupFirebase(
    Client client, {
    bool allowPermissionPrompt = true,
  }) async {
    Logs().v('Setup push notifications for ${client.clientName}');
    if (allowPermissionPrompt &&
        (PlatformInfos.isIOS || PlatformInfos.isMacOS) &&
        !AppConfig.isLocal &&
        apns != null) {
      // В E2E/local не дёргаем APNs-диалог (см. DarwinInitializationSettings) —
      // иначе device-flow виснет на нативном окне разрешения. Прод — isLocal
      // compile-time false → путь неизменен.
      await apns!.requestPermission(source: AuthRequestSource.setupFirebase);
      AppBadge.markPermissionRequested();
    }
    // Гейт здесь, в пути получения APNs/FCM-токена, а не в общем `setupPusher`:
    // ротация FCM и UnifiedPush регистрируют не APNs-токен.
    if (!shouldRegisterPusher(
      apple: PlatformInfos.isIOS || PlatformInfos.isMacOS,
      releaseMode: kReleaseMode,
      localHomeserver: isLocalHomeserver(client.homeserver),
    )) {
      Logs().i(
        '[Push] Debug build on Apple: sandbox APNs token is rejected by '
        'production Sygnal — pusher not registered (client=${client.clientName}, '
        'homeserver=${client.homeserver?.host})',
      );
      return;
    }
    final epochBefore = _tokenEpoch;
    final previousToken = _fcmToken;
    Set<String>? retired;
    if (tokenFetcherOverride != null) {
      final fresh = await getTokenWithRetry(tokenFetcherOverride!);
      if (fresh == null || fresh.isEmpty) return;
      // P0-2: если пока мы ждали getToken(), уже пришёл свежий callback
      // ротации токена — отбрасываем устаревший результат!
      if (_tokenEpoch != epochBefore) {
        Logs().i('[Push] Discarding stale getToken() result after rotation');
        return;
      }
      if (previousToken != null && previousToken != fresh) {
        retired = {previousToken};
      }
      if (_fcmToken != fresh) {
        _tokenEpoch++;
        _fcmToken = fresh;
      }
    } else if (_fcmToken?.isEmpty ?? true) {
      final token = await getTokenWithRetry(() async {
        if (Platform.isIOS || Platform.isMacOS) {
          return apns!.getToken();
        }
        return firebase?.getToken();
      });
      if (token == null || token.isEmpty) {
        if (_tokenEpoch != epochBefore) return;
        Logs().w('[Push] cannot get token after retries');
        // Транспорт пушей мёртв на этом устройстве (FCM/APNs не отдали токен —
        // напр. нет google-services в сборке / нет служб Google). Знает только
        // само устройство; foreground-путь (setupFirebase ← setupPush), Dart жив.
        if (pushIssueReporterOverride != null) {
          pushIssueReporterOverride!('fcm_token_unavailable');
        } else {
          Monitoring.reportPushIssue('fcm_token_unavailable');
        }
        await _noFcmWarning();
        return;
      }
      if (_tokenEpoch != epochBefore) {
        Logs().i('[Push] Discarding stale initial token after rotation');
        return;
      }
      _tokenEpoch++;
      _fcmToken = token;
    } else if ((Platform.isIOS || Platform.isMacOS) && apns != null) {
      // На Apple проверяем актуальный pendingToken натива: если токен обновился
      // пока шёл реконнект, не застреваем на устаревшем кэше.
      try {
        final latest = await apns!.getToken();
        if (_tokenEpoch != epochBefore) return;
        if (latest != null && latest.isNotEmpty && latest != _fcmToken) {
          retired = {_fcmToken!};
          _tokenEpoch++;
          _fcmToken = latest;
        }
      } catch (_) {}
    }
    await setupPusher(
      client: client,
      gatewayUrl: AppSettings.pushNotificationsGatewayUrl.value,
      token: _fcmToken,
      retiredTokens: retired,
      allowPermissionPrompt: allowPermissionPrompt,
    );
  }

  /// Тихий сигнал возврата сети или восстановления `/sync` (LABA-3363 AC #1):
  /// не вызывает `setupPush()`, не показывает диалогов разрешений и не трогает
  /// UnifiedPush/тапы — перепроверяет только клиентов с незавершённым отказом,
  /// незавершённой очисткой старого токена или флагом сверки.
  Future<void> onNetworkRecovered({Client? onlyClient}) =>
      recoverFailedSubscriptions(onlyClient: onlyClient);

  void _scheduleCooldownRecovery(
    Client client,
    Duration delay, {
    bool? releaseModeOverride,
  }) {
    if (_recoveryTimers.containsKey(client.clientName)) return;
    _recoveryTimers[client.clientName] = Timer(delay, () {
      _recoveryTimers.remove(client.clientName);
      if (subscriptionManager.isLoggedOutSession(client)) return;
      unawaited(
        recoverFailedSubscriptions(
          onlyClient: client,
          releaseModeOverride: releaseModeOverride,
        ),
      );
    });
  }

  /// Ограниченное автоматическое восстановление подписки действующей установки
  /// после `post_pusher_exhausted` (без повторного входа, iOS/Android/macOS).
  /// Атомарно резервирует попытку ДО первого `await` (P1-2) и планирует
  /// отменяемый таймер при попадании в cooldown (P1-1).
  @visibleForTesting
  Future<void> recoverFailedSubscriptions({
    Client? onlyClient,
    bool ignoreCooldown = false,
    bool? releaseModeOverride,
  }) async {
    final targets = onlyClient != null ? [onlyClient] : List<Client>.of(clients);
    final reserved = <Client>[];
    for (final c in targets) {
      if (subscriptionManager.isLoggedOutSession(c)) continue;
      final res = subscriptionManager.tryReserveRecovery(
        c,
        ignoreCooldown: ignoreCooldown,
      );
      if (res.reserved) {
        _recoveryTimers.remove(c.clientName)?.cancel();
        reserved.add(c);
      } else if (res.retryAfter != null) {
        _scheduleCooldownRecovery(
          c,
          res.retryAfter!,
          releaseModeOverride: releaseModeOverride,
        );
      }
    }
    if (reserved.isEmpty) return;

    try {
      if (await _isOsNotificationsDenied()) {
        for (final c in reserved) {
          if (subscriptionManager.isLoggedOutSession(c)) continue;
          subscriptionManager.markOsDenied(c);
          pusherRegisteredByClient[c.clientName] = false;
        }
        return;
      }

      final isRelease = releaseModeOverride ?? kReleaseMode;
      for (final c in reserved) {
        if (subscriptionManager.isLoggedOutSession(c)) continue;
        final st = subscriptionManager.stateFor(c);
        final isUnifiedPush = st.useDeviceSpecificAppId;
        if (!isUnifiedPush &&
            !shouldRegisterPusher(
              apple: PlatformInfos.isIOS || PlatformInfos.isMacOS,
              releaseMode: isRelease,
              localHomeserver: isLocalHomeserver(c.homeserver),
            )) {
          continue;
        }
        // P1-4: сохраняем параметры исходного транспорта (UnifiedPush / APNs / FCM).
        final gateway =
            st.desiredGatewayUrl ?? AppSettings.pushNotificationsGatewayUrl.value;
        String? token;
        Set<String>? retired;
        if (isUnifiedPush) {
          token = st.desiredToken;
          if (token == null || token.isEmpty) {
            final saved = AppSettings.unifiedPushEndpoint.value;
            if (AppSettings.unifiedPushRegistered.value && saved.isNotEmpty) {
              token = saved;
            }
          }
        } else {
          final epochBefore = _tokenEpoch;
          final prevToken = _fcmToken ?? st.desiredToken;
          String? fetched;
          try {
            fetched = tokenFetcherOverride != null
                ? await getTokenWithRetry(tokenFetcherOverride!)
                : (_fcmToken == null
                      ? (Platform.isIOS || Platform.isMacOS
                            ? await apns?.getToken()
                            : await firebase?.getToken())
                      : null);
          } catch (_) {
            fetched = null;
          }
          if (_tokenEpoch != epochBefore) {
            // За время ожидания getToken() уже пришёл свежий callback ротации.
            continue;
          }
          token = (fetched != null && fetched.isNotEmpty) ? fetched : prevToken;
          if (token != null &&
              token.isNotEmpty &&
              prevToken != null &&
              prevToken.isNotEmpty &&
              prevToken != token) {
            retired = {prevToken};
          }
          if (token != null && token.isNotEmpty && _fcmToken != token) {
            _tokenEpoch++;
            _fcmToken = token;
          }
        }
        if (token == null || token.isEmpty) continue;
        await setupPusher(
          client: c,
          gatewayUrl: gateway,
          token: token,
          retiredTokens: retired,
          useDeviceSpecificAppId: isUnifiedPush,
          allowPermissionPrompt: false,
        );
      }
    } finally {
      for (final c in reserved) {
        subscriptionManager.releaseRecovery(c);
        final st = subscriptionManager.existingState(c.clientName);
        if (st != null &&
            st.pendingRecovery &&
            st.needsRecovery &&
            !subscriptionManager.isLoggedOutSession(c)) {
          final rem = subscriptionManager.recoveryCooldownRemaining(c);
          if (rem != null) {
            _scheduleCooldownRecovery(
              c,
              rem,
              releaseModeOverride: releaseModeOverride,
            );
          } else {
            unawaited(
              recoverFailedSubscriptions(
                onlyClient: c,
                releaseModeOverride: releaseModeOverride,
              ),
            );
          }
        }
      }
    }
  }

  /// Смена APNs device token на iOS/macOS (LABA-3363 AC #2): синхронно
  /// повышает `_tokenEpoch` ДО первого `await` (P0-2), сохраняет sandbox-гейт
  /// `shouldRegisterPusher` и перерегистрирует всех залогиненных клиентов с
  /// удалением старого токена только ПОСЛЕ подтверждения нового.
  @visibleForTesting
  Future<void> onApnsTokenRefresh(
    String newToken, {
    bool? releaseModeOverride,
  }) async {
    if (newToken.isEmpty) return;
    final oldToken = _fcmToken;
    if (oldToken == newToken) return;
    _tokenEpoch++;
    _fcmToken = newToken;
    Logs().i('[Push] APNs token refreshed — re-registering pushers');
    final isRelease = releaseModeOverride ?? kReleaseMode;
    for (final c in List<Client>.of(clients)) {
      if (subscriptionManager.isLoggedOutSession(c)) continue;
      if (!shouldRegisterPusher(
        apple: true,
        releaseMode: isRelease,
        localHomeserver: isLocalHomeserver(c.homeserver),
      )) {
        continue;
      }
      await setupPusher(
        client: c,
        gatewayUrl: AppSettings.pushNotificationsGatewayUrl.value,
        token: newToken,
        retiredTokens: oldToken != null ? {oldToken} : null,
        allowPermissionPrompt: false,
      );
    }
  }

  /// FCM ротирует токен в любой момент: синхронно повышает `_tokenEpoch` ДО
  /// первого `await` (P0-2), старый токен удаляется ПОСЛЕ подтверждения нового.
  @visibleForTesting
  Future<void> onFcmTokenRefresh(String newToken) async {
    if (newToken.isEmpty) return;
    final oldToken = _fcmToken;
    if (oldToken == newToken) return;
    _tokenEpoch++;
    _fcmToken = newToken;
    Logs().i('[Push] FCM token refreshed — re-registering pushers');
    for (final c in List<Client>.of(clients)) {
      if (subscriptionManager.isLoggedOutSession(c)) continue;
      await setupPusher(
        client: c,
        gatewayUrl: AppSettings.pushNotificationsGatewayUrl.value,
        token: newToken,
        retiredTokens: oldToken != null ? {oldToken} : null,
        allowPermissionPrompt: false,
      );
    }
  }

  Future<void> setupUp() async {
    await UnifiedPushUi(
      context: matrix!.context,
      instances: ["default"],
      unifiedPushFunctions: UPFunctions(),
      showNoDistribDialog: false,
      onNoDistribDialogDismissed: () {}, // TODO: Implement me
    ).registerAppWithDialog();
  }

  Future<void> _newUpEndpoint(PushEndpoint newPushEndpoint, String i) async {
    final newEndpoint = newPushEndpoint.url;
    final upEpoch = ++_upEpoch;
    upAction = true;
    if (newEndpoint.isEmpty) {
      await _upUnregistered(i);
      return;
    }
    var endpoint =
        'https://matrix.gateway.unifiedpush.org/_matrix/push/v1/notify';
    try {
      final url = Uri.parse(newEndpoint)
          .replace(path: '/_matrix/push/v1/notify', query: '')
          .toString()
          .split('?')
          .first;
      final res = json.decode(
        utf8.decode((await http.get(Uri.parse(url))).bodyBytes),
      );
      if (_upEpoch != upEpoch) return;
      if (res['gateway'] == 'matrix' ||
          (res['unifiedpush'] is Map &&
              res['unifiedpush']['gateway'] == 'matrix')) {
        endpoint = url;
      }
    } catch (e) {
      if (_upEpoch != upEpoch) return;
      Logs().i(
        '[Push] No self-hosted unified push gateway present '
        '(endpointHash=${PushJournal.hash8(newEndpoint)})',
      );
    }
    if (_upEpoch != upEpoch) return;
    Logs().i('[Push] UnifiedPush using gateway $endpoint');
    final retiredUpTokens = <String>{};
    final prevUp = AppSettings.unifiedPushEndpoint.value;
    if (prevUp.isNotEmpty && prevUp != newEndpoint) {
      retiredUpTokens.add(prevUp);
    }
    try {
      final fcmToken = (Platform.isIOS || Platform.isMacOS)
          ? await apns?.getToken()
          : await firebase?.getToken();
      if (_upEpoch != upEpoch) return;
      if (fcmToken != null && fcmToken.isNotEmpty) {
        retiredUpTokens.add(fcmToken);
      }
    } catch (_) {}
    if (_upEpoch != upEpoch) return;
    for (final c in List<Client>.of(clients)) {
      if (_upEpoch != upEpoch) return;
      if (subscriptionManager.isLoggedOutSession(c)) continue;
      await setupPusher(
        client: c,
        gatewayUrl: endpoint,
        token: newEndpoint,
        retiredTokens: retiredUpTokens,
        useDeviceSpecificAppId: true,
      );
    }
    if (_upEpoch != upEpoch) return;
    await AppSettings.unifiedPushEndpoint.setItem(newEndpoint);
    if (_upEpoch != upEpoch) return;
    await AppSettings.unifiedPushRegistered.setItem(true);
  }

  Future<void> _upUnregistered(String i) async {
    _upEpoch++;
    upAction = true;
    Logs().i('[Push] Removing UnifiedPush endpoint...');
    final oldEndpoint = AppSettings.unifiedPushEndpoint.value;
    // B2: синхронно ДО первого await инвалидируем поколение, очищаем
    // desiredToken и отменяем таймеры восстановления, чтобы отозванный
    // UnifiedPush endpoint никогда не перерегистрировался на смене сети.
    for (final c in List<Client>.of(clients)) {
      _recoveryTimers.remove(c.clientName)?.cancel();
      _reconcileTimers.remove(c.clientName)?.cancel();
      subscriptionManager.clearUnifiedPushDesired(
        c,
        revokedEndpoint: oldEndpoint,
      );
    }
    await AppSettings.unifiedPushEndpoint.setItem(
      AppSettings.unifiedPushEndpoint.defaultValue,
    );
    await AppSettings.unifiedPushRegistered.setItem(false);
    if (oldEndpoint.isNotEmpty) {
      // remove the old pusher
      for (final c in List<Client>.of(clients)) {
        if (!c.isLogged()) continue;
        await setupPusher(client: c, oldTokens: {oldEndpoint});
      }
    }
  }

  Future<void> _onUpMessage(PushMessage pushMessage, String i) async {
    Logs().wtf('Push Notification from UP received', pushMessage);
    final message = pushMessage.content;
    upAction = true;
    final data = Map<String, dynamic>.from(
      json.decode(utf8.decode(message))['notification'],
    );
    // UP may strip the devices list
    data['devices'] ??= [];
    await pushHelper(
      PushNotification.fromJson(data),
      clients: clients,
      clientName: pushClientNameFromRaw(data),
      l10n: l10n,
      activeRoomId: matrix?.activeRoomId,
      activeClientName: matrix?.client.clientName,
      flutterLocalNotificationsPlugin: _flutterLocalNotificationsPlugin,
      useNotificationActions:
          false, // Buggy with UP: https://codeberg.org/UnifiedPush/flutter-connector/issues/34
    );
  }
}

class UPFunctions extends UnifiedPushFunctions {
  final List<String> features = [
    /*list of features*/
  ];

  @override
  Future<String?> getDistributor() async {
    return await UnifiedPush.getDistributor();
  }

  @override
  Future<List<String>> getDistributors() async {
    return await UnifiedPush.getDistributors(features);
  }

  @override
  Future<void> registerApp(String instance) async {
    await UnifiedPush.register(instance: instance, features: features);
  }

  @override
  Future<void> saveDistributor(String distributor) async {
    await UnifiedPush.saveDistributor(distributor);
  }
}

/// Решение живого клиента по APNs-пушу (см. [BackgroundPush.classifyNativeBanner]).
enum ApnsBannerDecision {
  /// Показать: событие известно, комната непрочитана.
  show,

  /// Лишний: баннер уже нарисован локальным уведомлением из /sync.
  suppressLocal,

  /// Лишний: событие известно и комната прочитана (в т.ч. на другом устройстве).
  suppressRead,

  /// Пуш обогнал sync (события/комнаты в локальной базе нет) — показать.
  unknownEvent,

  /// Без event_id (counts-only / clearing) — гейт не касается.
  noEvent,
}

class ApnsBannerVerdict {
  const ApnsBannerVerdict(this.decision, {this.originServerTs});

  final ApnsBannerDecision decision;

  /// Время известного события — для латентности; `null`, если события в базе нет.
  final DateTime? originServerTs;

  bool get suppress =>
      decision == ApnsBannerDecision.suppressLocal ||
      decision == ApnsBannerDecision.suppressRead;
}

/// Итог [BackgroundPush.handleApnsMessage] — для стражей и лога.
class ApnsMessageOutcome {
  const ApnsMessageOutcome(
    this.decision, {
    this.latency,
    this.retract = 'n/a',
    this.duplicate = false,
  });

  final ApnsBannerDecision decision;

  /// `now − originServerTs` известного события; `null` — измерить нечем.
  final Duration? latency;

  /// `n/a` (не подавляли) / `found:<ms>` / `not-found`.
  final String retract;

  /// Повторный `onMessage` по тому же event_id — проигнорирован.
  final bool duplicate;
}

/// Поля разбора расхождения иконки (`unread_badge`, сборки > 3829) из ответа
/// нативного `badgeDiagnostics`. Чистая функция — проверяется на host-VM.
/// `pre_shown` берётся, только если снят не раньше 60 с назад (иначе это
/// число прошлого возврата, а не того, что человек увидел сейчас).
@visibleForTesting
Map<String, Object> unreadBadgeNativeFields(
  Map<String, Object?>? native, {
  DateTime? now,
}) {
  if (native == null) return const {};
  final nowS = (now ?? DateTime.now()).millisecondsSinceEpoch / 1000;
  int? count(Object? v) => v is num && v >= 0 ? v.toInt().clamp(0, 999) : null;
  const reasons = {
    'in_rooms',
    'excluded',
    'story',
    'seen',
    'new_room',
    'floor',
    'no_snapshot',
    'legacy',
  };
  final preAt = native['pre_at'];
  final pre = count(native['pre_shown']);
  final nseAt = native['nse_at'];
  final rawReason = native['nse_reason'];
  final reason = rawReason is String && reasons.contains(rawReason)
      ? rawReason
      : null;
  final writer = native['last_writer'];
  final server = count(native['server_unread']);
  return {
    if (pre != null && preAt is num && nowS - preAt <= 60 && nowS >= preAt)
      'pre_shown': pre,
    if (reason != null) 'nse_reason': reason,
    if (reason != null && nseAt is num && nowS >= nseAt)
      'nse_age_s': (nowS - nseAt).floor().clamp(0, 9999999),
    if (reason != null && native['nse_capped'] is bool)
      'nse_capped': native['nse_capped']! as bool,
    if (reason != null && server != null) 'server_unread': server,
    if (writer == 'dart' || writer == 'nse') 'last_writer': writer! as String,
  };
}

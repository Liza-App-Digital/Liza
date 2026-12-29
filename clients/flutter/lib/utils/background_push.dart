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
import 'package:liza/utils/push_client_resolver.dart';
import 'package:liza/utils/push_event_metadata.dart';
import 'package:liza/utils/push_helper.dart';
import 'package:liza/utils/push_acks.dart';
import 'package:liza/utils/push_journal.dart';
import 'package:liza/utils/push_probe_api.dart';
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

  /// Признак того, что пушер успешно зарегистрирован на homeserver-е (либо был
  /// уже корректно настроен ранее) — per-client (ключ `clientName`), т.к. при
  /// мультиаккаунте pusher у каждого аккаунта свой. Используется hook-ом на
  /// resume в `MatrixState.didChangeAppLifecycleState`, чтобы не дёргать
  /// `setupPush()` после холодного старта, где регистрация уже прошла.
  final Map<String, bool> pusherRegisteredByClient = {};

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
      // Самопочинка (LABA-3009): ОС держит чужое число — чаще всего его
      // поставил запоздалый пуш уже после нашей записи. Одна перезапись тем же
      // клиентским числом; повтора по кругу нет — следующая сверка только на
      // следующем sync/resume.
      var healed = false;
      if (AppBadge.writeSeq == seqBefore &&
          identical(clients.firstOrNull, owner)) {
        await AppBadge.trySetPrimary(
          expected,
          owner: owner,
          primary: () => clients.firstOrNull,
        );
        if (Platform.isMacOS) await Future.delayed(Duration.zero);
        healed = await FlutterNewBadger.getBadge() == expected;
      }
      if (measure) {
        _recordUnreadBadge(
          owner,
          'icon_mismatch',
          expected,
          shown: shown,
          healed: healed,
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
  }) {
    unawaited(() async {
      try {
        final native = outcome == 'platform_limit'
            ? null
            : await AppBadge.nativeDiagnostics();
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
  @visibleForTesting
  Future<void> openAndroidPushTap(
    Object? tap, {
    Future<void> Function({
      required String roomId,
      String? eventId,
      String? clientName,
    })?
    open,
  }) async {
    if (tap is! Map) return;
    final roomId = tap['room_id'];
    if (roomId is! String || roomId.isEmpty) return;
    _wentToRoomOnStartup = true;
    await (open ?? nativeNotificationTap)(
      roomId: roomId,
      eventId: tap['event_id'] as String?,
      clientName: tap[pushClientNameKey] as String?,
    );
  }

  Future<void> _listenAndroidPushTap() async {
    androidPushTapChannel.setMethodCallHandler((call) async {
      if (call.method == 'notificationTap') {
        await openAndroidPushTap(call.arguments);
      }
    });
    try {
      // Холодный старт: intent пришёл раньше Dart.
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
  }) async {
    Logs().v('[Push] Native notification tap for room: $roomId');
    // Тестовый пуш (Р8): комната синтетическая, открывать нечего.
    if (isTestPushEvent(eventId)) return;
    final client = clientForPush(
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

  Future<void> setupPusher({
    required Client client,
    String? gatewayUrl,
    String? token,
    Set<String?>? oldTokens,
    bool useDeviceSpecificAppId = false,
  }) async {
    if ((PlatformInfos.isIOS || PlatformInfos.isMacOS) && !AppConfig.isLocal) {
      // В E2E/local не дёргаем APNs-диалог (см. DarwinInitializationSettings) —
      // иначе device-flow виснет на нативном окне разрешения. Прод — isLocal
      // compile-time false → путь неизменен.
      await apns!.requestPermission(source: AuthRequestSource.setupPusher);
      AppBadge.markPermissionRequested();
    }
    if (PlatformInfos.isAndroid) {
      // Fire-and-forget: не блокируем регистрацию pusher на системном диалоге.
      // НО с обработкой ошибки — иначе reject этого floating future становится
      // unhandled async error (шумит в проде, роняет integration-прогон). Результат
      // в v1 не читаем (детекция perm_denied — follow-up, см.
      // RL-push-health-signal-client).
      final permFuture = _flutterLocalNotificationsPlugin
          .resolvePlatformSpecificImplementation<
            AndroidFlutterLocalNotificationsPlugin
          >()
          ?.requestNotificationsPermission();
      if (permFuture != null) {
        unawaited(
          permFuture.catchError((Object e, StackTrace s) {
            Logs().w('[Push] requestNotificationsPermission failed', e, s);
            return null;
          }),
        );
      }
    }
    final clientName = PlatformInfos.clientName;
    oldTokens ??= <String>{};
    final pushers =
        await (client.getPushers().catchError((e) {
          Logs().w('[Push] Unable to request pushers', e);
          return <Pusher>[];
        })) ??
        [];
    var setNewPusher = false;
    // Just the plain app id, we add the .data_message suffix later
    var appId = AppConfig.pushNotificationsAppId;
    // we need the deviceAppId to remove potential legacy UP pusher
    var deviceAppId = '$appId.${client.deviceID}';
    // appId may only be up to 64 chars as per spec
    if (deviceAppId.length > 64) {
      deviceAppId = deviceAppId.substring(0, 64);
    }
    if (!useDeviceSpecificAppId && PlatformInfos.isAndroid) {
      appId = androidDataMessageAppId(appId);
    }
    final thisAppId = useDeviceSpecificAppId ? deviceAppId : appId;
    if (gatewayUrl != null && token != null) {
      lastPushkey = token;
      final currentPushers = pushers.where((pusher) => pusher.pushkey == token);
      // Ровно один существующий pusher с этим токеном — сверяем поля; иначе
      // (0 или >1) регистрируем заново. mismatchReason == null ⇔ pusher уже
      // идентичен ожидаемому, ничего не трогаем.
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
      } else {
        // Логируем ИМЯ разошедшегося поля: без него ложное расхождение
        // (поверхностное сравнение вложенного default_payload) превращалось в
        // невидимую петлю delete+post на каждый resume — ловили её на проде по
        // тысячам удалений. См. RL-pusher-dedup-nested-payload.
        Logs().i(
          '[Push] Need to set new pusher (mismatch: $mismatchReason '
          'client=${client.clientName})',
        );
        // Серверный пушер отсутствует/расходится (удалён после reject, ротация
        // токена) — флаг перестаёт лгать до успешного повторного постинга.
        pusherRegisteredByClient[client.clientName] = false;
        _systemBannerAccounts[client.clientName]?.resetMisses();
        // Synapse `add_pusher` = upsert по (app_id, pushkey, user_name): при
        // расхождении только по данным (data.*, имена) достаточно POST — без
        // предварительного DELETE нет окна «удалён → ещё не создан», а разовая
        // перерегистрация флота при смене default_payload = 1 POST, 0 DELETE.
        // Delete остаётся для смены app_id/kind и дублей по токену.
        if (pusherUpsertNeedsDelete(mismatchReason)) {
          oldTokens.add(token);
        }
        if (client.isLogged()) {
          setNewPusher = true;
        }
      }
    } else {
      Logs().w('[Push] Missing required push credentials');
    }
    for (final pusher in pushers) {
      if ((token != null &&
              pusher.pushkey != token &&
              deviceAppId == pusher.appId) ||
          oldTokens.contains(pusher.pushkey)) {
        try {
          await client.deletePusher(pusher);
          Logs().i('[Push] Removed legacy pusher for this device');
        } catch (err) {
          Logs().w('[Push] Failed to remove old pusher', err);
        }
      }
    }
    if (setNewPusher) {
      final pushkeyPreview = token!.length >= 12
          ? '${token.substring(0, 12)}...'
          : '$token...';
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
      // append: см. pusherAppendFor — true ТОЛЬКО при ≥2 своих аккаунтов на одном
      // хоумсервере (иначе Synapse снёс бы pusher соседа с тем же pushkey).
      final append = pusherAppendFor(client, clients);
      // Сбой регистрации = пользователь молча остаётся без пушей до
      // следующего setupPush (resume/рестарт). Поэтому: ретрай на сетевых
      // ошибках + репорт финального провала в мониторинг.
      final maxAttempts = postPusherRetryDelays.length + 1;
      for (var attempt = 1; attempt <= maxAttempts; attempt++) {
        try {
          Logs().i(
            '[Push] Posting new pusher pushkey=$pushkeyPreview '
            'appId=$thisAppId client=${client.clientName} append=$append '
            '(attempt $attempt)',
          );
          await client.postPusher(pusher, append: append);
          pusherRegisteredByClient[client.clientName] = true;
          break;
        } on MatrixException catch (e, s) {
          // Ответ сервера (4xx и пр.) — повтор с теми же данными бессмыслен.
          if (e.error == MatrixError.M_UNKNOWN_TOKEN) {
            // Сессию отозвали на сервере: это не сбой пушей, а выход из
            // аккаунта. Его штатно доводит sync-цикл SDK (`_innerSync`:
            // soft_logout → onSoftLogout, иначе clear() → loggedOut), а
            // capture здесь давал error-issue на каждый такой выход (#2100).
            Logs().w('[Push] Pusher not set: access token revoked', e);
            break;
          }
          Logs().e('[Push] Server rejected pusher registration', e, s);
          Monitoring.capture(e, s);
          break;
        } catch (e, s) {
          // Промежуточные попытки — warning: до моста в мониторинг доходят
          // только error/wtf, а сетевой сбой до исчерпания ретраев — не ошибка.
          if (attempt == maxAttempts) {
            // Сеть/5xx после всех ретраев — сигнал ТОЛЬКО маркером [push-fail]
            // ниже: Logs().e ещё и слал сырой HTML 502 отдельным error-issue
            // (#2040). Неизвестный тип ошибки — дефект кода, его репортим.
            if (isTransientServerOrNetworkError(e)) {
              Logs().w('[Push] Unable to set pusher (attempt $attempt)', e, s);
            } else {
              Logs().e('[Push] Unable to set pusher (attempt $attempt)', e, s);
            }
            // Стабильный маркер [push-fail] (роутинг notifier + дедуп), вместо
            // прежнего свободного captureMessage — чтобы этот класс сбоя пушей
            // попадал в мониторинг-комнату наравне с серверным детектором.
            Monitoring.reportPushIssue('post_pusher_exhausted');
          } else {
            Logs().w('[Push] Unable to set pusher (attempt $attempt)', e, s);
            await Future.delayed(postPusherRetryDelays[attempt - 1]);
          }
        }
      }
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
        Logs().v('[Push] Cold-start notification tap for room: $roomId');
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
    final key = lastPushkey;
    if (key == null || !client.isLogged()) return;
    try {
      final pushers = await client.getPushers().timeout(
        const Duration(seconds: 5),
      );
      for (final pusher in pushersWithPushkey(pushers, key)) {
        await client.deletePusher(pusher).timeout(const Duration(seconds: 5));
        Logs().i('[Push] Pusher removed on logout');
      }
    } catch (e) {
      Logs().w('[Push] Failed to remove pusher on logout', e);
    }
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

  Future<void> setupFirebase(Client client) async {
    Logs().v('Setup push notifications for ${client.clientName}');
    if ((PlatformInfos.isIOS || PlatformInfos.isMacOS) && !AppConfig.isLocal) {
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
    if (_fcmToken?.isEmpty ?? true) {
      final token = await getTokenWithRetry(() async {
        if (Platform.isIOS || Platform.isMacOS) {
          return apns!.getToken();
        }
        return firebase?.getToken();
      });
      if (token == null || token.isEmpty) {
        Logs().w('[Push] cannot get token after retries');
        // Транспорт пушей мёртв на этом устройстве (FCM/APNs не отдали токен —
        // напр. нет google-services в сборке / нет служб Google). Знает только
        // само устройство; foreground-путь (setupFirebase ← setupPush), Dart жив.
        Monitoring.reportPushIssue('fcm_token_unavailable');
        await _noFcmWarning();
        return;
      }
      _fcmToken = token;
    }
    await setupPusher(
      client: client,
      gatewayUrl: AppSettings.pushNotificationsGatewayUrl.value,
      token: _fcmToken,
    );
  }

  /// FCM ротирует токен в любой момент: после установки НОВОЙ сборки (для нас —
  /// sideload'ом, .apk напрямую, не через Play), обновления Google Play
  /// Services, очистки данных, восстановления из бэкапа. `setupFirebase`
  /// кэширует `_fcmToken` и на resume НЕ перезапрашивает его — поэтому ротацию
  /// «на живом приложении» ловим ТОЛЬКО здесь. `onNewToken` приходит из
  /// `FirebaseMessagingService` и будит isolate даже при убитом приложении
  /// (тот же механизм, что onMessage), так что перерегистрация проходит без
  /// ожидания, пока пользователь откроет приложение. Старый токен на сервере
  /// удаляем (`oldTokens`), новый регистрируем. Работает и в фоновом isolate:
  /// `setupPusher` требует только `client`, не `matrix`.
  @visibleForTesting
  Future<void> onFcmTokenRefresh(String newToken) async {
    if (newToken.isEmpty) return;
    final oldToken = _fcmToken;
    if (oldToken == newToken) return;
    Logs().i('[Push] FCM token refreshed — re-registering pushers');
    _fcmToken = newToken;
    // Токен один на устройство → перерегистрируем pusher КАЖДОГО аккаунта, иначе
    // остальные остались бы на мёртвом pushkey. Снимок списка — см. setupPush.
    for (final c in List<Client>.of(clients)) {
      if (!c.isLogged()) continue;
      await setupPusher(
        client: c,
        gatewayUrl: AppSettings.pushNotificationsGatewayUrl.value,
        token: newToken,
        oldTokens: oldToken != null ? {oldToken} : null,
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
      if (res['gateway'] == 'matrix' ||
          (res['unifiedpush'] is Map &&
              res['unifiedpush']['gateway'] == 'matrix')) {
        endpoint = url;
      }
    } catch (e) {
      Logs().i(
        '[Push] No self-hosted unified push gateway present: $newEndpoint',
      );
    }
    Logs().i('[Push] UnifiedPush using endpoint $endpoint');
    final oldTokens = <String?>{};
    try {
      final fcmToken = (Platform.isIOS || Platform.isMacOS)
          ? await apns?.getToken()
          : await firebase?.getToken();
      oldTokens.add(fcmToken);
    } catch (_) {}
    for (final c in List<Client>.of(clients)) {
      if (!c.isLogged()) continue;
      await setupPusher(
        client: c,
        gatewayUrl: endpoint,
        token: newEndpoint,
        oldTokens: oldTokens,
        useDeviceSpecificAppId: true,
      );
    }
    await AppSettings.unifiedPushEndpoint.setItem(newEndpoint);
    await AppSettings.unifiedPushRegistered.setItem(true);
  }

  Future<void> _upUnregistered(String i) async {
    upAction = true;
    Logs().i('[Push] Removing UnifiedPush endpoint...');
    final oldEndpoint = AppSettings.unifiedPushEndpoint.value;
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

// ignore_for_file: depend_on_referenced_packages

// Регрессионные стражи LABA-3363:
// AC #1 — автоматическое восстановление подписки действующего устройства после
//         `post_pusher_exhausted` и возврата сети/sync без повторного входа;
// AC #2 — безопасная ротация токена (APNs/FCM): старый удаляется только ПОСЛЕ
//         подтверждения нового, поздний отказ/успех старого поколения не ломает
//         новый пушер и не оставляет дубль;
// AC #3 — после выхода или запрета уведомлений ОС нет самовольной подписки,
//         второй аккаунт на том же устройстве продолжает работать;
// AC #4 — санитизированное состояние `subscription` в push-отчёте без токенов/PII;
// AC #5 — Android push-tap фиксируется ДО выбора комнаты (cold/warm/lost/dedup).

import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show SizedBox;
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:http/http.dart' show Request, Response;
import 'package:matrix/matrix.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/config/app_config.dart';
import 'package:liza/utils/apns_push_service.dart';
import 'package:liza/utils/background_push.dart';
import 'package:liza/utils/monitoring.dart';
import 'package:liza/utils/notification_background_handler.dart';
import 'package:liza/utils/notification_health.dart';
import 'package:liza/utils/push_journal.dart';
import 'package:liza/utils/push_subscription_manager.dart';
import 'package:liza/utils/push_tap_navigation.dart';

import 'per_user_fake_api.dart';
import 'test_client.dart';

const _gateway = 'https://push.tech.liza.ru/_matrix/push/v1/notify';
const _host = 'synapse.liza.laba.prodamus.tech';

/// Расширение `PerUserFakeMatrixApi` с управляемыми ошибками и барьерами
/// (`Completer`) для проверки гонок поколений, ретраев и сбоев `GET /pushers`.
class _ControllablePushApi extends PerUserFakeMatrixApi {
  _ControllablePushApi({
    required super.userId,
    super.homeserverHost = _host,
  });

  int getPushersFailCount = 0;
  int postPusherFailCount = 0;
  int postFailStatus = 503;
  String? postFailMatrixError;

  /// Задерживает `POST /pushers/set` для указанного pushkey до завершения
  /// переданного `Completer`, позволяя детерминированно воспроизвести гонку.
  final Map<String, Completer<void>> postGates = {};
  final Map<String, Completer<void>> postStarted = {};
  final Set<String> failSpecificPushkeys = {};

  /// Хронология операций для проверки порядка (сначала POST T2, потом DELETE T1).
  final List<String> ops = [];

  @override
  Future<Response> mockIntercept(Request request) async {
    final path = request.url.path;
    if (path.endsWith('/client/v3/pushers') && request.method == 'GET') {
      ops.add('GET');
      if (getPushersFailCount > 0) {
        getPushersFailCount--;
        return Response('{"errcode":"M_UNKNOWN","error":"down"}', 503);
      }
    }
    if (path.endsWith('/client/v3/pushers/set') && request.method == 'POST') {
      final body = jsonDecode(request.body) as Map<String, dynamic>;
      final pk = body['pushkey'] as String? ?? '';
      final isDelete = body['kind'] == null;
      ops.add('${isDelete ? 'DELETE' : 'POST'}:$pk');
      if (!isDelete) {
        final started = postStarted[pk];
        if (started != null && !started.isCompleted) started.complete();
        final gate = postGates[pk];
        if (gate != null && !gate.isCompleted) {
          await gate.future;
        }
        if (failSpecificPushkeys.contains(pk)) {
          return Response(
            jsonEncode({
              'errcode': postFailMatrixError ?? 'M_UNKNOWN',
              'error': 'transient',
            }),
            postFailStatus,
          );
        }
        if (postPusherFailCount > 0) {
          postPusherFailCount--;
          return Response(
            jsonEncode({
              'errcode': postFailMatrixError ?? 'M_UNKNOWN',
              'error': 'transient',
            }),
            postFailStatus,
          );
        }
      }
    }
    return super.mockIntercept(request);
  }
}

class _Env {
  _Env(this.client, this.api);
  final Client client;
  final _ControllablePushApi api;
}

Future<_Env> _makeClient(
  String clientName,
  String userId, {
  String host = _host,
}) async {
  final api = _ControllablePushApi(userId: userId, homeserverHost: host);
  final client = await prepareTestClient(
    loggedIn: true,
    clientName: clientName,
    userId: userId,
    homeserver: Uri.parse('https://$host'),
    httpClient: api,
  );
  return _Env(client, api);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final origDelays = BackgroundPush.postPusherRetryDelays;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    BackgroundPush.postPusherRetryDelays = const [
      Duration(milliseconds: 1),
      Duration(milliseconds: 1),
    ];
  });

  tearDown(() {
    BackgroundPush.postPusherRetryDelays = origDelays;
  });

  group('AC #1: восстановление подписки после post_pusher_exhausted', () {
    test('исчерпание 503 → возврат сети восстанавливает пушер без релогина '
        'и фиксирует эпизод recovery', () async {
      final env = await _makeClient('Liza ios', '@user1:$_host');
      addTearDown(env.client.dispose);
      env.api.postPusherFailCount = 10;

      final reported = <String>[];
      final push = BackgroundPush.forTest([env.client]);
      push.osDeniedCheckOverride = () async => false;
      push.pushIssueReporterOverride = reported.add;
      push.tokenFetcherOverride = () async => 'token-v1';

      // 1. Первичная регистрация падает на всех попытках → exhausted.
      await push.setupPusher(
        client: env.client,
        gatewayUrl: _gateway,
        token: 'token-v1',
        allowPermissionPrompt: false,
      );
      final st = push.subscriptionManager.stateFor(env.client);
      expect(st.status, PushSubscriptionStatus.failedTransient);
      expect(st.exhaustedCount, 1);
      expect(st.recoveredCount, 0);
      expect(st.lastFailedAtMs, isNotNull);
      expect(st.lastEpisodeId, isNotNull);
      expect(reported, ['post_pusher_exhausted']);
      expect(env.api.pushers, isEmpty);
      expect(push.pusherRegisteredByClient[env.client.clientName], isFalse);

      // 2. Сеть вернулась — тихое восстановление без повторного входа.
      env.api.postPusherFailCount = 0;
      await push.recoverFailedSubscriptions(
        ignoreCooldown: true,
        releaseModeOverride: true,
      );

      expect(st.status, PushSubscriptionStatus.registered);
      expect(st.confirmedToken, 'token-v1');
      expect(st.recoveredCount, 1);
      expect(st.lastRecoveredAtMs, isNotNull);
      expect(st.lastRecoveredAtMs!, greaterThanOrEqualTo(st.lastFailedAtMs!));
      expect(env.api.pushers.length, 1);
      expect(env.api.pushers.single['pushkey'], 'token-v1');
      expect(push.pusherRegisteredByClient[env.client.clientName], isTrue);
    });

    test('бюджет авто-восстановления ограничен 3 циклами на эпизод и '
        'уважает cooldown', () async {
      final env = await _makeClient('Liza android', '@budget:$_host');
      addTearDown(env.client.dispose);

      var now = 1_700_000_000_000;
      final mgr = PushSubscriptionManager(clock: () => now);
      final gen = mgr.setDesiredToken(env.client, 'tok-a');
      mgr.markExhausted(env.client, generation: gen);

      // 1-й цикл разрешён.
      expect(mgr.canAttemptRecovery(env.client), isTrue);
      mgr.noteRecoveryStarted(env.client);

      // Через 5 с (< 15 с cooldown) — отказ с pendingRecovery = true.
      now += 5000;
      expect(mgr.canAttemptRecovery(env.client), isFalse);
      expect(mgr.stateFor(env.client).pendingRecovery, isTrue);

      // Через 16 с — 2-й цикл разрешён.
      now += 11000;
      expect(mgr.canAttemptRecovery(env.client), isTrue);
      mgr.noteRecoveryStarted(env.client);

      // 3-й цикл разрешён после cooldown.
      now += 16000;
      expect(mgr.canAttemptRecovery(env.client), isTrue);
      mgr.noteRecoveryStarted(env.client);

      // 4-й цикл в том же эпизоде — запрещён бюджетом.
      now += 60000;
      expect(mgr.canAttemptRecovery(env.client), isFalse);
    });

    test('эпизод отказа и восстановления переживает перезапуск через '
        'SharedPreferences', () async {
      final env = await _makeClient('Liza macos', '@persist:$_host');
      addTearDown(env.client.dispose);

      var now = 1_700_000_100_000;
      final mgr1 = PushSubscriptionManager(clock: () => now);
      final g = mgr1.setDesiredToken(env.client, 'tok-p');
      mgr1.markExhausted(env.client, generation: g);
      await mgr1.persistEpisode(env.client, mgr1.stateFor(env.client));

      // Имитация холодного перезапуска приложения.
      now += 30_000;
      final mgr2 = PushSubscriptionManager(clock: () => now);
      await mgr2.loadPersistedEpisode(env.client);
      final restored = mgr2.stateFor(env.client);
      expect(restored.status, PushSubscriptionStatus.failedTransient);
      expect(restored.exhaustedCount, 1);
      expect(restored.lastEpisodeId, isNotNull);

      final g2 = mgr2.setDesiredToken(env.client, 'tok-p');
      mgr2.markRegistered(env.client, 'tok-p', generation: g2);
      expect(restored.status, PushSubscriptionStatus.registered);
      expect(restored.recoveredCount, 1);
      expect(restored.lastRecoveredAtMs, now);
    });

    test('ApnsPushService буферизует onToken до setListeners и доставляет '
        'при подписке; onApnsTokenRefresh уважает sandbox-гейт', () async {
      const channel = MethodChannel('com.prodamus.laba.liza/apns');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (_) async => null);
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null);
      });

      final service = ApnsPushService();
      // Имитируем приход нативного события `onToken` (Swift шлёт String token)
      // до подключения `setListeners`.
      final codec = const StandardMethodCodec();
      final msg = codec.encodeMethodCall(
        const MethodCall('onToken', 'apns-hex-token-01'),
      );
      await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .handlePlatformMessage(
            'com.prodamus.laba.liza/apns',
            msg,
            (_) {},
          );

      final received = <String>[];
      service.setListeners(onMessage: (_) {}, onToken: received.add);
      expect(received, ['apns-hex-token-01']);

      // Проверяем sandbox-гейт в `onApnsTokenRefresh`:
      // debug-сборка на prod-HS НЕ регистрирует пушер; release-сборка — да.
      final env = await _makeClient('Liza macos', '@apple:$_host');
      addTearDown(env.client.dispose);
      final push = BackgroundPush.forTest([env.client])
        ..osDeniedCheckOverride = () async => false;

      await push.onApnsTokenRefresh(
        'apns-tok-1',
        releaseModeOverride: false,
      );
      expect(env.api.posted, isEmpty, reason: 'debug+prod должен быть заблокирован');

      await push.onApnsTokenRefresh(
        'apns-tok-2',
        releaseModeOverride: true,
      );
      expect(env.api.posted.length, 1);
      expect(env.api.pushers.single['pushkey'], 'apns-tok-2');
    });
  });

  group('AC #2: безопасная ротация токена и защита от гонок поколений', () {
    test('ротация T1 → T2: старый T1 удаляется только ПОСЛЕ подтверждения T2; '
        'при сбое POST T2 старый T1 сохраняется', () async {
      final env = await _makeClient('Liza android', '@rot:$_host');
      addTearDown(env.client.dispose);
      final push = BackgroundPush.forTest([env.client])
        ..osDeniedCheckOverride = () async => false;

      // Регистрируем T1.
      await push.onFcmTokenRefresh('tok-T1');
      expect(env.api.pushers.map((p) => p['pushkey']), ['tok-T1']);

      // При сбое POST T2 старый T1 НЕ должен удаляться!
      env.api.ops.clear();
      env.api.failSpecificPushkeys.add('tok-T2');
      await push.onFcmTokenRefresh('tok-T2');
      expect(
        env.api.ops.where((op) => op == 'DELETE:tok-T1'),
        isEmpty,
        reason: 'нельзя удалять T1, пока T2 не подтверждён сервером',
      );
      expect(env.api.pushers.map((p) => p['pushkey']), ['tok-T1']);

      // Когда T2 проходит: сначала POST T2, и ТОЛЬКО ПОТОМ DELETE T1.
      env.api.failSpecificPushkeys.clear();
      env.api.ops.clear();
      await push.recoverFailedSubscriptions(
        ignoreCooldown: true,
        releaseModeOverride: true,
      );
      final postIdx = env.api.ops.indexOf('POST:tok-T2');
      final delIdx = env.api.ops.indexOf('DELETE:tok-T1');
      expect(postIdx, greaterThanOrEqualTo(0));
      expect(delIdx, greaterThan(postIdx));
      expect(env.api.pushers.map((p) => p['pushkey']), ['tok-T2']);
    });

    test('ротация T1 → T2 → T1 не удаляет вернувшийся T1', () async {
      final env = await _makeClient('Liza android', '@flip:$_host');
      addTearDown(env.client.dispose);
      final push = BackgroundPush.forTest([env.client])
        ..osDeniedCheckOverride = () async => false;

      await push.onFcmTokenRefresh('tok-T1');
      await push.onFcmTokenRefresh('tok-T2');
      env.api.deleted.clear();
      await push.onFcmTokenRefresh('tok-T1');

      expect(env.api.pushers.map((p) => p['pushkey']), ['tok-T1']);
      expect(
        env.api.deleted.where((d) => d['pushkey'] == 'tok-T1'),
        isEmpty,
      );
    });

    test('гонка: медленный POST T1 падает ПОСЛЕ смены на T2 — '
        'T2 остаётся активным, ложного post_pusher_exhausted нет', () async {
      final env = await _makeClient('Liza ios', '@race1:$_host');
      addTearDown(env.client.dispose);

      final t1Started = Completer<void>();
      final t1Gate = Completer<void>();
      env.api.postStarted['tok-T1'] = t1Started;
      env.api.postGates['tok-T1'] = t1Gate;
      env.api.failSpecificPushkeys.add('tok-T1');

      final reported = <String>[];
      final push = BackgroundPush.forTest([env.client]);
      push.osDeniedCheckOverride = () async => false;
      push.pushIssueReporterOverride = reported.add;

      final f1 = push.setupPusher(
        client: env.client,
        gatewayUrl: _gateway,
        token: 'tok-T1',
        allowPermissionPrompt: false,
      );
      await t1Started.future;

      // Пока POST T1 висит, приходит смена токена на T2.
      final f2 = push.setupPusher(
        client: env.client,
        gatewayUrl: _gateway,
        token: 'tok-T2',
        retiredTokens: const {'tok-T1'},
        allowPermissionPrompt: false,
      );

      // Отпускаем упавший POST T1.
      t1Gate.complete();
      await Future.wait([f1, f2]);

      final st = push.subscriptionManager.stateFor(env.client);
      expect(st.status, PushSubscriptionStatus.registered);
      expect(st.confirmedToken, 'tok-T2');
      expect(reported, isEmpty, reason: 'устаревший T1 не должен слать exhausted');
      expect(env.api.pushers.map((p) => p['pushkey']), ['tok-T2']);
    });

    test('гонка: медленный POST T1 успевает ПОСЛЕ смены на T2 — '
        'T2 вычищает запоздалый T1, на сервере ровно 1 пушер', () async {
      final env = await _makeClient('Liza ios', '@race2:$_host');
      addTearDown(env.client.dispose);

      final t1Started = Completer<void>();
      final t1Gate = Completer<void>();
      env.api.postStarted['tok-T1'] = t1Started;
      env.api.postGates['tok-T1'] = t1Gate;

      final push = BackgroundPush.forTest([env.client])
        ..osDeniedCheckOverride = () async => false;

      final f1 = push.setupPusher(
        client: env.client,
        gatewayUrl: _gateway,
        token: 'tok-T1',
        allowPermissionPrompt: false,
      );
      await t1Started.future;

      final f2 = push.setupPusher(
        client: env.client,
        gatewayUrl: _gateway,
        token: 'tok-T2',
        retiredTokens: const {'tok-T1'},
        allowPermissionPrompt: false,
      );

      // Медленный POST T1 всё же возвращает 200.
      t1Gate.complete();
      await Future.wait([f1, f2]);

      expect(
        env.api.pushers.map((p) => p['pushkey']).toList(),
        ['tok-T2'],
        reason: 'запоздалый T1 должен быть удалён после регистрации T2',
      );
    });

    test('сбой GET /pushers (503) сохраняет уже действующий пушер и не '
        'вызывает ложного удаления', () async {
      final env = await _makeClient('Liza android', '@getfail:$_host');
      addTearDown(env.client.dispose);

      final push = BackgroundPush.forTest([env.client]);
      push.osDeniedCheckOverride = () async => false;

      // Сначала регистрируем живой пушер.
      await push.setupPusher(
        client: env.client,
        gatewayUrl: _gateway,
        token: 'tok-live',
        allowPermissionPrompt: false,
      );
      expect(env.api.pushers.map((p) => p['pushkey']), ['tok-live']);

      // Теперь GET /pushers падает с 503 — действующий пушер остаётся нетронутым.
      env.api.getPushersFailCount = 1;
      env.api.deleted.clear();
      await push.setupPusher(
        client: env.client,
        gatewayUrl: _gateway,
        token: 'tok-live',
        allowPermissionPrompt: false,
      );
      expect(env.api.deleted, isEmpty);
      expect(env.api.pushers.map((p) => p['pushkey']), ['tok-live']);
    });

    test('P0-2: поздний getToken() с T1 после callback T2 отбрасывается и '
        'не уничтожает подписку T2', () async {
      final env = await _makeClient('Liza android', '@lateget:$_host');
      addTearDown(env.client.dispose);

      final getTokenGate = Completer<String?>();
      final push = BackgroundPush.forTest([env.client]);
      push.osDeniedCheckOverride = () async => false;
      push.tokenFetcherOverride = () => getTokenGate.future;

      // Начальный setupFirebase ждёт медленный getToken().
      final initialSetup = push.setupFirebase(
        env.client,
        allowPermissionPrompt: false,
      );
      await Future<void>.delayed(const Duration(milliseconds: 5));

      // Пока getToken() висит, приходит callback ротации T2.
      await push.onFcmTokenRefresh('tok-T2');
      expect(env.api.pushers.map((p) => p['pushkey']), ['tok-T2']);

      // Поздно завершается первоначальный getToken() со старым T1.
      getTokenGate.complete('tok-T1');
      await initialSetup;

      expect(
        env.api.pushers.map((p) => p['pushkey']).toList(),
        ['tok-T2'],
        reason: 'поздний T1 не должен перетирать актуальный T2',
      );
    });

    test('P1-3: таймаут POST T1 → успешный T2 → поздняя серверная запись T1 '
        '(даже ПОСЛЕ 1-й сверки) вычищается 2-м шагом сверки, на сервере ровно 1 пушер', () async {
      final env = await _makeClient('Liza ios', '@ambig:$_host');
      addTearDown(env.client.dispose);

      env.api.failSpecificPushkeys.add('tok-T1');
      final push = BackgroundPush.forTest([env.client]);
      push.osDeniedCheckOverride = () async => false;
      push.delayedReconcileDelays = const [
        Duration(milliseconds: 25),
        Duration(milliseconds: 40),
      ];

      // 1. POST T1 падает по временной ошибке (помечается ambiguous).
      await push.setupPusher(
        client: env.client,
        gatewayUrl: _gateway,
        token: 'tok-T1',
        allowPermissionPrompt: false,
      );
      expect(
        push.subscriptionManager.stateFor(env.client).ambiguousTokens,
        contains('tok-T1'),
      );

      // 2. Смена на T2: POST T2 проходит; на момент 1-й сверки T1 ещё нет.
      await push.setupPusher(
        client: env.client,
        gatewayUrl: _gateway,
        token: 'tok-T2',
        retiredTokens: const {'tok-T1'},
        allowPermissionPrompt: false,
      );
      await Future<void>.delayed(const Duration(milliseconds: 35));
      expect(env.api.pushers.map((p) => p['pushkey']).toList(), ['tok-T2']);

      // 3. Сервер дописывает запоздалый POST T1 уже ПОСЛЕ 1-й сверки.
      final copyT1 = Map<String, dynamic>.from(env.api.pushers.single);
      copyT1['pushkey'] = 'tok-T1';
      env.api.pushers.add(copyT1);
      expect(env.api.pushers.length, 2);

      // 4. Срабатывает 2-й шаг отложенной сверки и удаляет запоздалый T1.
      await Future<void>.delayed(const Duration(milliseconds: 70));
      expect(
        env.api.pushers.map((p) => p['pushkey']).toList(),
        ['tok-T2'],
        reason: '2-й шаг отложенной сверки должен вычистить запоздалый T1',
      );
    });

    test('P1-4: переход FCM → UnifiedPush удаляет старый FCM-пушер (baseAppId) '
        'ПОСЛЕ подтверждения UnifiedPush', () async {
      final env = await _makeClient('Liza android', '@fcm2up:$_host');
      addTearDown(env.client.dispose);

      final push = BackgroundPush.forTest([env.client]);
      push.osDeniedCheckOverride = () async => false;

      // Сначала активен обычный FCM/APNs пушер с базовым appId.
      await push.setupPusher(
        client: env.client,
        gatewayUrl: _gateway,
        token: 'fcm-tok-1',
        allowPermissionPrompt: false,
      );
      expect(env.api.pushers.map((p) => p['pushkey']), ['fcm-tok-1']);

      // Переход на UnifiedPush (deviceAppId): старый fcm-tok-1 удаляется ПОСЛЕ POST.
      env.api.ops.clear();
      await push.setupPusher(
        client: env.client,
        gatewayUrl: 'https://up.example.org/_matrix/push/v1/notify',
        token: 'https://up.example.org/ep-new',
        retiredTokens: const {'fcm-tok-1'},
        useDeviceSpecificAppId: true,
        allowPermissionPrompt: false,
      );
      expect(
        env.api.pushers.map((p) => p['pushkey']).toList(),
        ['https://up.example.org/ep-new'],
      );
      expect(
        env.api.ops.indexOf('DELETE:fcm-tok-1'),
        greaterThan(env.api.ops.indexOf('POST:https://up.example.org/ep-new')),
      );
    });

    test('P1-4: ротация UnifiedPush сохраняет gateway/appId и удаляет старый '
        'endpoint только ПОСЛЕ подтверждения нового', () async {
      final env = await _makeClient('Liza android', '@up:$_host');
      addTearDown(env.client.dispose);

      final push = BackgroundPush.forTest([env.client]);
      push.osDeniedCheckOverride = () async => false;

      const upGateway = 'https://up.example.org/_matrix/push/v1/notify';
      await push.setupPusher(
        client: env.client,
        gatewayUrl: upGateway,
        token: 'https://up.example.org/ep-1',
        useDeviceSpecificAppId: true,
        allowPermissionPrompt: false,
      );
      expect(env.api.pushers.length, 1);
      final origAppId = env.api.pushers.single['app_id'] as String;

      // Падение POST ep-2 не должно удалять ep-1!
      env.api.failSpecificPushkeys.add('https://up.example.org/ep-2');
      await push.setupPusher(
        client: env.client,
        gatewayUrl: upGateway,
        token: 'https://up.example.org/ep-2',
        retiredTokens: const {'https://up.example.org/ep-1'},
        useDeviceSpecificAppId: true,
        allowPermissionPrompt: false,
      );
      expect(
        env.api.pushers.map((p) => p['pushkey']),
        ['https://up.example.org/ep-1'],
      );

      // Восстановление после возврата сети повторяет UnifiedPush с тем же
      // gateway и deviceAppId и удаляет ep-1 только ПОСЛЕ POST ep-2.
      env.api.failSpecificPushkeys.clear();
      env.api.ops.clear();
      await push.recoverFailedSubscriptions(
        ignoreCooldown: true,
        releaseModeOverride: true,
      );
      expect(env.api.pushers.map((p) => p['pushkey']), [
        'https://up.example.org/ep-2',
      ]);
      expect(env.api.pushers.single['app_id'], origAppId);
      expect(
        (env.api.pushers.single['data'] as Map)['url'],
        upGateway,
      );
      expect(
        env.api.ops.indexOf('DELETE:https://up.example.org/ep-1'),
        greaterThan(env.api.ops.indexOf('POST:https://up.example.org/ep-2')),
      );
    });
  });

  group('P0/P1/P2 дополнительные регрессии Astra', () {
    test('P0-1: logout → callback нового токена до завершения удаления '
        'НЕ перерегистрирует пушер, пока не вызван явный onClientLoggedIn', () async {
      final env = await _makeClient('Liza ios', '@logout_cb:$_host');
      addTearDown(env.client.dispose);

      final push = BackgroundPush.forTest([env.client]);
      push.osDeniedCheckOverride = () async => false;

      await push.onFcmTokenRefresh('tok-old');
      expect(env.api.pushers.length, 1);

      // Начат logout: клиент SDK ещё isLogged() == true, но поколение инвалидировано.
      push.invalidateClientForLogout(env.client);
      env.api.posted.clear();

      // Приходит callback нового токена до завершения logout.
      await push.onFcmTokenRefresh('tok-new-during-logout');
      await push.onApnsTokenRefresh(
        'tok-apns-during-logout',
        releaseModeOverride: true,
      );
      expect(
        env.api.posted,
        isEmpty,
        reason: 'callback во время logout не должен сбрасывать loggedOut',
      );
      expect(
        push.subscriptionManager.stateFor(env.client).status,
        PushSubscriptionStatus.loggedOut,
      );
    });

    test('P0-3: запрет ОС между 1-й и 2-й попытками POST БЕЗ '
        'osDeniedCheckOverride останавливает ретраи через реальный NotificationHealth', () async {
      const apnsChannel = MethodChannel('com.prodamus.laba.liza/apns');
      var denied = false;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(apnsChannel, (call) async {
            if (call.method == 'getNotificationSettings') {
              return {'authorization': denied ? 1 : 2};
            }
            return null;
          });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(apnsChannel, null);
      });

      final env = await _makeClient('Liza macos', '@osmid:$_host');
      addTearDown(env.client.dispose);

      final firstStarted = Completer<void>();
      final firstGate = Completer<void>();
      env.api.postStarted['tok-os-mid'] = firstStarted;
      env.api.postGates['tok-os-mid'] = firstGate;
      env.api.postPusherFailCount = 1;

      final push = BackgroundPush.forTest([env.client]);
      // ВАЖНО: osDeniedCheckOverride НЕ задан — работает production-путь!
      BackgroundPush.postPusherRetryDelays = const [
        Duration(milliseconds: 20),
        Duration(milliseconds: 20),
      ];

      final setupFuture = push.setupPusher(
        client: env.client,
        gatewayUrl: _gateway,
        token: 'tok-os-mid',
        allowPermissionPrompt: false,
      );
      await firstStarted.future;

      // Пользователь запрещает уведомления ОС пока идёт 1-я попытка.
      denied = true;
      firstGate.complete();
      await setupFuture;

      expect(
        push.subscriptionManager.stateFor(env.client).status,
        PushSubscriptionStatus.osDenied,
      );
      expect(
        env.api.ops.where((o) => o == 'POST:tok-os-mid').length,
        1,
        reason: '2-я попытка POST должна быть заблокирована запретом ОС',
      );
      expect(env.api.pushers, isEmpty);
    });

    test('P1-1: возврат сети ДО exhaustion и во время cooldown не теряется', () async {
      final env = await _makeClient('Liza android', '@netmid:$_host');
      addTearDown(env.client.dispose);

      final postStarted = Completer<void>();
      final postGate = Completer<void>();
      env.api.postStarted['tok-net'] = postStarted;
      env.api.postGates['tok-net'] = postGate;
      env.api.postPusherFailCount = 3; // все 3 попытки первого цикла падают

      final push = BackgroundPush.forTest([env.client]);
      push.osDeniedCheckOverride = () async => false;

      final firstSetup = push.setupPusher(
        client: env.client,
        gatewayUrl: _gateway,
        token: 'tok-net',
        allowPermissionPrompt: false,
      );
      await postStarted.future;

      // Сеть вернулась ДО exhaustion (пока setupPusher в полёте)!
      await push.onNetworkRecovered(onlyClient: env.client);
      expect(
        push.subscriptionManager.stateFor(env.client).pendingRecovery,
        isTrue,
      );

      // Завершается первый неуспешный цикл → pendingRecovery должен сам
      // запустить восстановление, когда сервер уже доступен.
      env.api.postGates.clear();
      postGate.complete();
      await firstSetup;
      // Даём микротаску отложенного recovery завершить POST.
      await Future<void>.delayed(const Duration(milliseconds: 50));

      // На macOS host-тесте `kReleaseMode == false`, поэтому на prod-HS
      // автоматический recovery после setupPusher может быть отфильтрован
      // Apple sandbox-гейтом — проверяем дополнительно через local HS.
      final localEnv = await _makeClient(
        'Liza local',
        '@netlocal:localhost',
        host: 'localhost',
      );
      addTearDown(localEnv.client.dispose);
      final lStarted = Completer<void>();
      final lGate = Completer<void>();
      localEnv.api.postStarted['tok-local'] = lStarted;
      localEnv.api.postGates['tok-local'] = lGate;
      localEnv.api.postPusherFailCount = 3;

      final localPush = BackgroundPush.forTest([localEnv.client]);
      localPush.osDeniedCheckOverride = () async => false;

      final lf = localPush.setupPusher(
        client: localEnv.client,
        gatewayUrl: _gateway,
        token: 'tok-local',
        allowPermissionPrompt: false,
      );
      await lStarted.future;
      await localPush.onNetworkRecovered(onlyClient: localEnv.client);
      localEnv.api.postGates.clear();
      lGate.complete();
      await lf;
      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(
        localPush.subscriptionManager.stateFor(localEnv.client).status,
        PushSubscriptionStatus.registered,
        reason: 'сигнал сети, пришедший до exhaustion, не должен потеряться',
      );
      expect(localEnv.api.pushers.length, 1);
    });

    test('P1-2: конкурентные recovery-триггеры не пробивают бюджет в 1 цикл', () async {
      final env = await _makeClient('Liza android', '@conc:$_host');
      addTearDown(env.client.dispose);
      env.api.postPusherFailCount = 20;

      final push = BackgroundPush.forTest([env.client]);
      // Искусственная задержка в _isOsNotificationsDenied для моделирования гонки.
      push.osDeniedCheckOverride = () async {
        await Future<void>.delayed(const Duration(milliseconds: 20));
        return false;
      };

      await push.setupPusher(
        client: env.client,
        gatewayUrl: _gateway,
        token: 'tok-conc',
        allowPermissionPrompt: false,
      );
      final st = push.subscriptionManager.stateFor(env.client);
      // Оставляем ровно 1 цикл в бюджете (2 из 3 уже израсходовано).
      st.recoveryCyclesInEpisode =
          PushSubscriptionManager.maxRecoveryCyclesPerEpisode - 1;
      env.api.ops.clear();

      // Запускаем 5 параллельных триггеров одновременно!
      await Future.wait([
        for (var i = 0; i < 5; i++)
          push.recoverFailedSubscriptions(
            ignoreCooldown: true,
            releaseModeOverride: true,
          ),
      ]);

      expect(
        st.recoveryCyclesInEpisode,
        PushSubscriptionManager.maxRecoveryCyclesPerEpisode,
        reason: 'конкурентные триггеры не должны превышать лимит бюджета',
      );
      // Один цикл = 3 попытки (1 + 2 retry), не 15!
      expect(env.api.ops.where((o) => o == 'POST:tok-conc').length, 3);
    });

    test('P2-2: смена пользователя на том же clientName сбрасывает всю '
        'историю отказов/восстановлений', () async {
      final u1 = await _makeClient('Liza', '@userA:$_host');
      final u2 = await _makeClient('Liza', '@userB:$_host');
      addTearDown(() async {
        await u1.client.dispose();
        await u2.client.dispose();
      });

      final mgr = PushSubscriptionManager();
      final g1 = mgr.setDesiredToken(u1.client, 'tok-A');
      mgr.markExhausted(u1.client, generation: g1);
      mgr.markRegistered(u1.client, 'tok-A', generation: g1);
      expect(mgr.stateFor(u1.client).exhaustedCount, 1);
      expect(mgr.stateFor(u1.client).recoveredCount, 1);
      expect(mgr.stateFor(u1.client).lastEpisodeId, isNotNull);

      // На тот же clientName заходит другой пользователь.
      final st2 = mgr.stateFor(u2.client);
      expect(st2.exhaustedCount, 0);
      expect(st2.recoveredCount, 0);
      expect(st2.lastEpisodeId, isNull);
      expect(st2.lastFailedAtMs, isNull);
      expect(st2.lastRecoveredAtMs, isNull);
      expect(st2.status, PushSubscriptionStatus.unknown);
    });

    test('P1-7: локальный Android-тап без клиента, с неоднозначным аккаунтом '
        'и без смонтированного навигатора не даёт ложный tapOpened', () async {
      final acc1 = await _makeClient('Liza A', '@a:$_host');
      final acc2 = await _makeClient('Liza B', '@b:$_host');
      addTearDown(() async {
        await acc1.client.dispose();
        await acc2.client.dispose();
      });

      final journal = PushJournal.forTest();
      final respMissingClient = NotificationResponse(
        notificationResponseType: NotificationResponseType.selectedNotification,
        payload: jsonEncode({
          'room_id': '!r1:$_host',
          'event_id': r'$e1',
          'client_name': 'UnknownClient',
        }),
      );
      await notificationTap(
        respMissingClient,
        clients: [acc1.client, acc2.client],
        journal: journal,
        isAndroidOverride: true,
      );

      // Неоднозначный мультиаккаунт (client_name пуст, комнаты нет ни у кого).
      final respAmbiguous = NotificationResponse(
        notificationResponseType: NotificationResponseType.selectedNotification,
        payload: jsonEncode({'room_id': '!r2:$_host', 'event_id': r'$e2'}),
      );
      await notificationTap(
        respAmbiguous,
        clients: [acc1.client, acc2.client],
        journal: journal,
        isAndroidOverride: true,
      );

      // Валидный клиент, но router == null (фоновый режим) → tapError, НЕ tapOpened.
      final respNoRouter = NotificationResponse(
        notificationResponseType: NotificationResponseType.selectedNotification,
        payload: jsonEncode({
          'room_id': '!r3:$_host',
          'event_id': r'$e3',
          'client_name': 'Liza A',
        }),
      );
      await notificationTap(
        respNoRouter,
        clients: [acc1.client],
        router: null,
        journal: journal,
        isAndroidOverride: true,
      );

      final stats = PushJournalStats.compute(
        journal.entries,
        since: DateTime.now().subtract(const Duration(hours: 1)),
      );
      expect(stats['tap_received'], 3);
      expect(stats['tap_local'], 3);
      expect(stats['tap_opened'] ?? 0, 0);
      expect(stats['tap_lost'], 3);

      // navigatePushTap при несмонтированном GoRouter (navigatorContext == null)
      // возвращает false и не врёт об открытии.
      final unmountedRouter = GoRouter(
        routes: [
          GoRoute(path: '/', builder: (_, _) => const SizedBox()),
          GoRoute(path: '/rooms', builder: (_, _) => const SizedBox()),
        ],
      );
      addTearDown(unmountedRouter.dispose);
      expect(
        navigatePushTap(
          client: acc1.client,
          router: unmountedRouter,
          roomId: '!r3:$_host',
        ),
        isFalse,
      );
    });
  });

  group('AC #3: logout, запрет ОС и независимость второго аккаунта', () {
    test('выход первого аккаунта посреди ретраев останавливает подписку '
        'и не мешает восстановлению второго аккаунта', () async {
      final acc1 = await _makeClient('Liza acc1', '@acc1:$_host');
      final acc2 = await _makeClient('Liza acc2', '@acc2:$_host');
      addTearDown(() async {
        await acc1.client.dispose();
        await acc2.client.dispose();
      });
      acc1.api.peers.add(acc2.api);
      acc2.api.peers.add(acc1.api);

      final gate1 = Completer<void>();
      final started1 = Completer<void>();
      acc1.api.postStarted['tok-shared'] = started1;
      acc1.api.postGates['tok-shared'] = gate1;
      acc1.api.failSpecificPushkeys.add('tok-shared');

      // Второй аккаунт сначала получает отказ, чтобы потом восстановиться.
      acc2.api.postPusherFailCount = 10;

      final push = BackgroundPush.forTest([acc1.client, acc2.client]);
      push.osDeniedCheckOverride = () async => false;
      push.tokenFetcherOverride = () async => 'tok-shared';

      final f1 = push.setupPusher(
        client: acc1.client,
        gatewayUrl: _gateway,
        token: 'tok-shared',
        allowPermissionPrompt: false,
      );
      await started1.future;

      await push.setupPusher(
        client: acc2.client,
        gatewayUrl: _gateway,
        token: 'tok-shared',
        allowPermissionPrompt: false,
      );
      expect(
        push.subscriptionManager.stateFor(acc2.client).status,
        PushSubscriptionStatus.failedTransient,
      );

      // Пользователь выходит из acc1 во время in-flight POST.
      push.invalidateClientForLogout(acc1.client);
      gate1.complete();
      await f1;

      expect(
        push.subscriptionManager.stateFor(acc1.client).status,
        PushSubscriptionStatus.loggedOut,
      );

      // Возврат сети: acc1 НЕ подписывается, acc2 успешно восстанавливается.
      acc1.api.failSpecificPushkeys.clear();
      acc1.api.posted.clear();
      acc2.api.postPusherFailCount = 0;

      await push.recoverFailedSubscriptions(
        ignoreCooldown: true,
        releaseModeOverride: true,
      );

      expect(acc1.api.posted, isEmpty, reason: 'вышедший acc1 не должен переподписываться');
      expect(
        push.subscriptionManager.stateFor(acc2.client).status,
        PushSubscriptionStatus.registered,
      );
      expect(acc2.api.pushers.length, 1);
    });

    test('запрет уведомлений ОС переводит подписку в osDenied и блокирует '
        'самовольную повторную регистрацию до возврата разрешения', () async {
      final env = await _makeClient('Liza ios', '@denied:$_host');
      addTearDown(env.client.dispose);

      var denied = true;
      final push = BackgroundPush.forTest([env.client]);
      push.osDeniedCheckOverride = () async => denied;
      push.tokenFetcherOverride = () async => 'tok-os';

      await push.setupPusher(
        client: env.client,
        gatewayUrl: _gateway,
        token: 'tok-os',
        allowPermissionPrompt: false,
      );
      final st = push.subscriptionManager.stateFor(env.client);
      expect(st.status, PushSubscriptionStatus.osDenied);
      expect(env.api.posted, isEmpty);

      // Повторный триггер сети при всё ещё запрещённых уведомлениях — 0 POST.
      await push.recoverFailedSubscriptions(
        ignoreCooldown: true,
        releaseModeOverride: true,
      );
      expect(env.api.posted, isEmpty);

      // Пользователь снова разрешил уведомления ОС — явный setupPusher работает.
      denied = false;
      await push.setupPusher(
        client: env.client,
        gatewayUrl: _gateway,
        token: 'tok-os',
        allowPermissionPrompt: false,
      );
      expect(st.status, PushSubscriptionStatus.registered);
      expect(env.api.pushers.length, 1);
    });
  });

  group('AC #4: санитизированное состояние subscription в push-отчёте', () {
    test('collectPushAccounts и pushReportContext сохраняют subscription без '
        'токенов, pushkey и PII', () async {
      final env = await _makeClient('Liza ios', '@report:$_host');
      addTearDown(env.client.dispose);

      final push = BackgroundPush.forTest([env.client])
        ..osDeniedCheckOverride = () async => false;

      env.api.postPusherFailCount = 10;
      await push.setupPusher(
        client: env.client,
        gatewayUrl: _gateway,
        token: 'SECRET_PUSH_TOKEN_DO_NOT_LEAK',
        allowPermissionPrompt: false,
      );
      env.api.postPusherFailCount = 0;
      await push.recoverFailedSubscriptions(
        ignoreCooldown: true,
        releaseModeOverride: true,
      );

      final accounts = Monitoring.collectPushAccounts(
        [env.client],
        subscriptions: push.subscriptionReportSnapshots(),
      );
      expect(accounts.length, 1);
      final sub = accounts.single['subscription'] as Map<String, Object?>?;
      expect(sub, isNotNull);
      expect(sub!['status'], 'registered');
      expect(sub['exhausted_count'], 1);
      expect(sub['recovered_count'], 1);
      expect(sub['last_episode_id'], isA<String>());

      final ctx = Monitoring.pushReportContext(
        platform: 'ios',
        settings: const {'liza.auth': 'authorized'},
        counters: const {},
        journalTail: '',
        accounts: accounts,
        nativeJournal: const [],
      );
      final rawJson = jsonEncode(ctx);
      expect(rawJson.contains('SECRET_PUSH_TOKEN_DO_NOT_LEAK'), isFalse);
      expect(rawJson.contains('pushkey'), isFalse);

      // Невалидный status или мусорные поля отбрасываются.
      expect(
        PushSubscriptionManager.sanitizeSubscriptionForReport({
          'status': 'evil_status',
        }),
        isNull,
      );
      final cleaned = PushSubscriptionManager.sanitizeSubscriptionForReport({
        'status': 'registered',
        'generation': 2,
        'token': 'LEAK',
        'last_episode_id': 'bad-id!',
      });
      expect(cleaned, {'status': 'registered', 'generation': 2});
    });
  });

  group('AC #5: Android push-tap фиксируется ДО выбора комнаты (cold/warm/lost)', () {
    test('считает cold/warm/missingRoom/noClient/roomTimeout/opened и '
        'дедуплицирует по tap_id с ack', () async {
      final env = await _makeClient('Liza android', '@tap:$_host');
      addTearDown(env.client.dispose);

      final journal = PushJournal.forTest();
      final push = BackgroundPush.forTest([env.client]);
      final acked = <String>[];
      final opened = <String>[];

      Future<void> okOpen({
        required String roomId,
        String? eventId,
        String? clientName,
      }) async => opened.add(roomId);

      // 1. Cold tap с комнатой → tapCold + tapOpened, ACK отправлен.
      await push.openAndroidPushTap(
        {
          'tap_id': 'tap-1',
          'launch_mode': 'cold',
          'room_id': '!r1:$_host',
          'event_id': r'$e1',
          'client_name': 'Liza android',
        },
        open: okOpen,
        ack: (id) async => acked.add(id),
        journal: journal,
      );
      // Повтор того же tap_id — дедуп, повторного открытия нет.
      await push.openAndroidPushTap(
        {
          'tap_id': 'tap-1',
          'launch_mode': 'cold',
          'room_id': '!r1:$_host',
        },
        open: okOpen,
        ack: (id) async => acked.add(id),
        journal: journal,
      );
      expect(opened, ['!r1:$_host']);
      expect(acked, ['tap-1', 'tap-1']);

      // 2. Warm tap без room_id → tapWarm + tapMissingRoom (считается до комнаты!).
      await push.openAndroidPushTap(
        {
          'tap_id': 'tap-2',
          'launch_mode': 'warm',
          'room_id': '',
        },
        open: okOpen,
        ack: (id) async => acked.add(id),
        journal: journal,
      );

      // 3. Warm tap с таймаутом комнаты → tapWarm + tapRoomTimeout.
      await push.openAndroidPushTap(
        {
          'tap_id': 'tap-3',
          'launch_mode': 'warm',
          'room_id': '!slow:$_host',
        },
        open: ({required roomId, eventId, clientName}) =>
            Future.error(TimeoutException('sync timeout')),
        ack: (id) async => acked.add(id),
        journal: journal,
      );

      // 4. Cold tap для вышедшего/несуществующего аккаунта (open == null) → tapNoClient.
      await push.openAndroidPushTap(
        {
          'tap_id': 'tap-4',
          'launch_mode': 'cold',
          'room_id': '!r2:$_host',
          'client_name': 'LoggedOutAccount',
        },
        ack: (id) async => acked.add(id),
        journal: journal,
      );

      final stats = PushJournalStats.compute(
        journal.entries,
        since: DateTime.now().subtract(const Duration(hours: 1)),
      );
      expect(stats['tap_received'], 4);
      expect(stats['tap_cold'], 2);
      expect(stats['tap_warm'], 2);
      expect(stats['tap_opened'], 1);
      expect(stats['tap_lost'], 3);
    });

    test('NativePushDiagnostics.sanitize принимает pushTap с cold/warm/overflow '
        'без деградации статуса в partial', () {
      final now = DateTime.now().millisecondsSinceEpoch;
      final entries = NativePushDiagnostics.sanitize([
        {
          'id': '11111111-1111-1111-1111-111111111111',
          't': now - 1000,
          's': 'pushTap',
          'reason': 'cold_with_room',
        },
        {
          'id': '22222222-2222-2222-2222-222222222222',
          't': now - 500,
          's': 'pushTap',
          'reason': 'warm_no_room',
        },
        {
          'id': '33333333-3333-3333-3333-333333333333',
          't': now - 100,
          's': 'pushTap',
          'reason': 'queue_overflow',
        },
      ]);
      expect(entries.length, 3);
      expect(entries.map((e) => e['reason']), [
        'cold_with_room',
        'warm_no_room',
        'queue_overflow',
      ]);
    });

    test('B1: переход Android FCM (.data_message) → UnifiedPush удаляет '
        'старый пушер с суффиксом .data_message ПОСЛЕ подтверждения UP', () async {
      final env = await _makeClient('Liza android', '@fcm_dm2up:$_host');
      addTearDown(env.client.dispose);

      final push = BackgroundPush.forTest([env.client]);
      push.osDeniedCheckOverride = () async => false;

      // Эмулируем существующий Android FCM-пушер с суффиксом `.data_message`.
      env.api.pushers.add({
        'pushkey': 'fcm-dm-tok-1',
        'kind': 'http',
        'app_id': BackgroundPush.androidDataMessageAppId(
          AppConfig.pushNotificationsAppId,
        ),
        'app_display_name': 'Liza android',
        'device_display_name': 'dev',
        'lang': 'ru',
        'data': {'url': _gateway},
      });

      await push.setupPusher(
        client: env.client,
        gatewayUrl: 'https://up.example.org/_matrix/push/v1/notify',
        token: 'https://up.example.org/ep-dm-new',
        retiredTokens: const {'fcm-dm-tok-1'},
        useDeviceSpecificAppId: true,
        allowPermissionPrompt: false,
      );
      expect(
        env.api.pushers.map((p) => p['pushkey']).toList(),
        ['https://up.example.org/ep-dm-new'],
        reason: 'старый Android .data_message пушер обязан удалиться',
      );
      expect(
        env.api.ops.indexOf('DELETE:fcm-dm-tok-1'),
        greaterThan(env.api.ops.indexOf('POST:https://up.example.org/ep-dm-new')),
      );
    });

    test('B2: clearUnifiedPushDesired предотвращает восстановление отозванного '
        'UnifiedPush endpoint после временной ошибки', () async {
      final env = await _makeClient('Liza android', '@up_revoke:$_host');
      addTearDown(env.client.dispose);

      final push = BackgroundPush.forTest([env.client]);
      push.osDeniedCheckOverride = () async => false;
      env.api.failSpecificPushkeys.add('https://up.example.org/ep-revoked');

      await push.setupPusher(
        client: env.client,
        gatewayUrl: 'https://up.example.org/_matrix/push/v1/notify',
        token: 'https://up.example.org/ep-revoked',
        useDeviceSpecificAppId: true,
        allowPermissionPrompt: false,
      );
      expect(
        push.subscriptionManager.stateFor(env.client).needsRecovery,
        isTrue,
      );

      // Пользователь/система отзывает UnifiedPush endpoint:
      push.subscriptionManager.clearUnifiedPushDesired(
        env.client,
        revokedEndpoint: 'https://up.example.org/ep-revoked',
      );

      // Сеть восстановилась — отозванный endpoint НЕ должен регистрироваться!
      env.api.failSpecificPushkeys.clear();
      env.api.ops.clear();
      await push.recoverFailedSubscriptions(onlyClient: env.client);
      expect(env.api.pushers, isEmpty);
      expect(
        env.api.ops.where((op) => op.startsWith('POST:')),
        isEmpty,
      );
    });
  });
}

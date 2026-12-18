// Страж реестра регрессии: ledger:RL-sdk-secure-mirror (см. tests/registry/).
//
// D6 (перенос из FluffyChat, matrix ≥14): сессия зеркалится в хранилище
// ключей ОС и поднимается из него, когда база ушла в карантин. Проверяется
// на настоящем LizaSdkDatabase и настоящем Client.init; хранилище ключей —
// словарь в памяти (тот же контракт read/write/delete, что у
// flutter_secure_storage).
// ignore_for_file: depend_on_referenced_packages

import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:matrix/matrix.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/utils/liza_client.dart';
import 'package:liza/utils/matrix_sdk_extensions/flutter_matrix_dart_sdk_database/liza_sdk_database.dart';
import 'package:liza/utils/matrix_sdk_extensions/flutter_matrix_dart_sdk_database/secure_mirror.dart';
import 'package:liza/utils/push_helper.dart';

import 'test_client.dart';

const _name = 'Liza-mirror-test';
final _homeserver = Uri.parse('https://fakeserver.notexisting');

/// Хранилище ключей «устройства»: переживает пересоздание базы.
class _Keychain {
  final values = <String, String>{};
  Object? readError;
  Object? writeError;
  Object? deleteError;
  bool hangReads = false;

  SecureStorageRecord get record => (
    read: (key) async {
      if (hangReads) return Completer<String?>().future;
      if (readError != null) throw readError!;
      return values[key];
    },
    write: (key, value) async {
      if (writeError != null) throw writeError!;
      values[key] = value;
    },
    delete: (key) async {
      if (deleteError != null) throw deleteError!;
      values.remove(key);
    },
  );

  SecureSessionMirror mirror() =>
      SecureSessionMirror(record, timeout: const Duration(milliseconds: 200));
}

Future<Database> _openRaw() => databaseFactoryFfi.openDatabase(
  inMemoryDatabasePath,
  options: OpenDatabaseOptions(singleInstance: false),
);

Future<LizaSdkDatabase> _db(
  _Keychain keychain, {
  String name = _name,
  bool restoreAllowed = false,
  void Function()? onRestored,
}) async => LizaSdkDatabase.init(
  name,
  database: await _openRaw(),
  mirror: keychain.mirror(),
  mirrorRestoreAllowed: restoreAllowed,
  onMirrorRestored: onRestored,
);

Client _client(DatabaseApi db, {String name = _name}) {
  final api = FakeMatrixApi()..servers.add(_homeserver.origin);
  api.api['GET']!['/.well-known/matrix/client'] = (req) => {};
  return LizaClient(
    name,
    httpClient: api,
    database: db,
    supportedLoginTypes: {AuthenticationTypes.password},
  );
}

Future<Client> _loggedIn(_Keychain keychain, {String name = _name}) async {
  final client = _client(await _db(keychain, name: name), name: name);
  await client.checkHomeserver(_homeserver);
  await client.login(
    LoginType.mLoginPassword,
    identifier: AuthenticationUserIdentifier(user: '@alice:example.invalid'),
    password: '1234',
  );
  return client;
}

Future<void> _init(Client client) =>
    client.init(waitForFirstSync: false, waitUntilLoadCompletedLoaded: true);

class _RecordingNotifications extends FlutterLocalNotificationsPlatform
    with MockPlatformInterfaceMixin {
  final shown = <String?>[];

  @override
  Future<void> show(
    int id,
    String? title,
    String? body, {
    String? payload,
  }) async => shown.add(title);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(sqfliteFfiInit);

  group('подъём сессии после карантина [AC:RL-sdk-secure-mirror/1]', () {
    test('пустая база + копия в карантине: тот же аккаунт, устройство и '
        'токен, без нового входа', () async {
      final keychain = _Keychain();
      final before = await _loggedIn(keychain);
      expect(keychain.values.keys, contains('client_data_$_name'));
      final userId = before.userID;
      final deviceId = before.deviceID;
      final token = before.accessToken;
      await before.dispose(closeDatabase: true);

      var restored = 0;
      final after = _client(
        await _db(keychain, restoreAllowed: true, onRestored: () => restored++),
      );
      await _init(after);

      expect(after.isLogged(), isTrue);
      expect(after.userID, userId);
      expect(after.deviceID, deviceId);
      expect(after.accessToken, token);
      expect(restored, 1, reason: 'событие mirror-restored — для мониторинга');
      await after.dispose(closeDatabase: true);
    });
  });

  // AC:RL-sdk-secure-mirror/8
  test('параллельный getClient во время подъёма (пуш на холодном старте) '
      'не теряет olm-аккаунт', () async {
    final keychain = _Keychain();
    final before = await _loggedIn(keychain);
    await before.dispose(closeDatabase: true);
    // Тестовый клиент без vodozemac olm не пишет — кладём pickle сами.
    const olm = 'olm-pickle';
    keychain.values['olm_account_$_name'] = olm;

    var restored = 0;
    final db = await _db(
      keychain,
      restoreAllowed: true,
      onRestored: () => restored++,
    );
    final results = await Future.wait([
      db.getClient(_name),
      db.getClient(_name),
      db.getClient(_name),
    ]);
    for (final map in results) {
      expect(map?['token'], isNotNull);
      expect(map?['olm_account'], olm);
    }
    expect(restored, 1);
    expect(
      db.mirror!.readsEnabled,
      isTrue,
      reason: 'после подъёма кэш SSSS тоже читается из зеркала',
    );
    await db.close();
  });

  // AC:RL-sdk-secure-mirror/2
  test('без копии в карантине (переустановка) зеркало не воскрешает '
      'аккаунт', () async {
    final keychain = _Keychain();
    final before = await _loggedIn(keychain);
    await before.dispose(closeDatabase: true);

    var restored = 0;
    final after = _client(await _db(keychain, onRestored: () => restored++));
    await _init(after);

    expect(after.isLogged(), isFalse);
    expect(restored, 0);
    await after.dispose(closeDatabase: true);
  });

  // AC:RL-sdk-secure-mirror/3
  test('живая база важнее отставшего зеркала', () async {
    final keychain = _Keychain();
    final client = await _loggedIn(keychain);
    final token = client.accessToken;
    final db = client.database as LizaSdkDatabase;
    final stale = jsonDecode(keychain.values['client_data_$_name']!) as Map;
    keychain.values['client_data_$_name'] = jsonEncode({
      ...stale,
      'token': 'stale-token',
      'device_id': 'STALEDEVICE',
    });
    keychain.values['olm_account_$_name'] = 'stale-olm-pickle';

    final map = await db.getClient(_name);
    expect(map?['token'], token);
    expect(map?['device_id'], isNot('STALEDEVICE'));
    expect(map?['olm_account'], isNot('stale-olm-pickle'));
    await client.dispose(closeDatabase: true);
  });

  // AC:RL-sdk-secure-mirror/4
  test('явный выход стирает зеркало', () async {
    final keychain = _Keychain();
    final client = await _loggedIn(keychain);
    await client.logout();
    expect(
      keychain.values.keys.where((k) => k.contains(_name)),
      isEmpty,
      reason: 'после выхода токен не должен оставаться в хранилище ключей',
    );
    await client.dispose(closeDatabase: true);
  });

  // AC:RL-sdk-secure-mirror/4
  test('keysFor покрывает все ключи, которые пишет SDK', () async {
    final keychain = _Keychain();
    final client = await _loggedIn(keychain);
    final written = keychain.values.keys.where((k) => k.contains(_name));
    expect(written, isNotEmpty);
    expect(SecureSessionMirror.keysFor(_name), containsAll(written));
    await client.dispose(closeDatabase: true);
  });

  group(
    'сбой хранилища ключей не ломает старт [AC:RL-sdk-secure-mirror/5]',
    () {
      for (final (label, arm) in <(String, void Function(_Keychain))>[
        ('чтение бросает', (k) => k.readError = Exception('keychain locked')),
        ('чтение висит', (k) => k.hangReads = true),
        ('битый JSON', (k) => k.values['client_data_$_name'] = '{"token": 42'),
        (
          'JSON не той формы',
          (k) => k.values['client_data_$_name'] = '{"token": 42}',
        ),
      ]) {
        test('$label: пустая база остаётся пустой, без исключения', () async {
          final keychain = _Keychain();
          final before = await _loggedIn(keychain);
          await before.dispose(closeDatabase: true);
          arm(keychain);

          final db = await _db(keychain, restoreAllowed: true);
          expect(await db.getClient(_name), isNull);
          final after = _client(db);
          await _init(after);
          expect(after.isLogged(), isFalse);
          await after.dispose(closeDatabase: true);
        });
      }

      test('запись и удаление бросают: вход и выход проходят', () async {
        final keychain = _Keychain()
          ..writeError = Exception('keychain full')
          ..deleteError = Exception('keychain locked');
        final client = await _loggedIn(keychain);
        expect(client.isLogged(), isTrue);
        await client.logout();
        expect(client.isLogged(), isFalse);
        await client.dispose(closeDatabase: true);
      });
    },
  );

  // AC:RL-sdk-secure-mirror/6
  test('мультиаккаунт: каждая база поднимает свою сессию', () async {
    final keychain = _Keychain();
    final a = await _loggedIn(keychain, name: 'Liza-a');
    final b = await _loggedIn(keychain, name: 'Liza-b');
    keychain.values['client_data_Liza-b'] = jsonEncode({
      ...(jsonDecode(keychain.values['client_data_Liza-b']!) as Map),
      'token': 'token-b',
    });
    await a.dispose(closeDatabase: true);
    await b.dispose(closeDatabase: true);

    final db = await _db(keychain, name: 'Liza-a', restoreAllowed: true);
    final map = await db.getClient('Liza-a');
    expect(map?['token'], isNot('token-b'));
    expect(map?['token'], isNotNull);
    await db.close();
  });

  // AC:RL-sdk-secure-mirror/7
  test('пуш клиенту без сессии: общий баннер есть, исключение не летит '
      '(не «падение» в GlitchTip)', () async {
    final notifications = _RecordingNotifications();
    FlutterLocalNotificationsPlatform.instance = notifications;
    final l10n = await lookupL10n(const Locale('en'));
    final client = await prepareTestClient(clientName: 'Liza-no-session');
    expect(client.isLogged(), isFalse);
    // Fuchsia: плагин отдаёт show базовой платформе — её и записываем.
    debugDefaultTargetPlatformOverride = TargetPlatform.fuchsia;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);

    await pushHelper(
      PushNotification(
        devices: const [],
        eventId: r'$event',
        roomId: '!room:example.invalid',
        counts: const PushNotificationCounts(unread: 1),
      ),
      client: client,
      l10n: l10n,
      flutterLocalNotificationsPlugin: FlutterLocalNotificationsPlugin(),
    );
    await pumpEventQueue();

    expect(notifications.shown, [l10n.newMessageInLiza]);

    // AC:RL-macos-push-wait-system-banner/15 — на Apple баннер уже нарисовала
    // система (APNs/NSE), аварийный был бы вторым.
    for (final platform in [TargetPlatform.iOS, TargetPlatform.macOS]) {
      final plugin = _CountingPlugin();
      debugDefaultTargetPlatformOverride = platform;
      await pushHelper(
        PushNotification(
          devices: const [],
          eventId: r'$apple',
          roomId: '!room:example.invalid',
        ),
        client: client,
        l10n: l10n,
        flutterLocalNotificationsPlugin: plugin,
      );
      await pumpEventQueue();
      expect(plugin.shows, 0, reason: '$platform');
    }
    debugDefaultTargetPlatformOverride = null;
    await client.dispose(closeDatabase: true);
  });
}

/// Считает `show` на самом плагине: под iOS/macOS-override он не доходит до
/// записывающей платформенной заглушки.
class _CountingPlugin extends Fake implements FlutterLocalNotificationsPlugin {
  int shows = 0;

  @override
  Future<void> show(
    int id,
    String? title,
    String? body,
    NotificationDetails? notificationDetails, {
    String? payload,
  }) async => shows++;
}

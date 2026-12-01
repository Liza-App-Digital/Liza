// Страж реестра регрессии: ledger:RL-sdk-secure-mirror (AC-9, D6).
//
// На устройстве (iOS-сим / Android-эмулятор, настоящее хранилище ключей ОС):
// войти, получить зашифрованное сообщение, испортить заголовок файла базы и
// «перезапускать» Лизу тем же путём, что при старте (`ClientManager.getClients`),
// пока база не уйдёт в карантин (3-й запуск подряд «file is not a database»).
// Ожидаем: тот же аккаунт без входа, то же устройство, на сервере нового
// устройства нет, история читается после первой синхронизации.
//
// Запуск (стек `make local-up` + `make local-seed-e2e`):
//   flutter test integration_test/sdk_upgrade/secure_mirror_restore_test.dart -d <сим> --dart-define=APP_ENV=local
// На macOS не запускать: debug-сборка делит Keychain с прод-сессией владельца
// (и зеркало на macOS выключено).
import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:matrix/matrix.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart' as ffi;

import 'package:liza/utils/client_manager.dart';
import 'package:liza/utils/custom_http_client.dart';
import '../liza/e2e_config.dart';
import 'golden_common.dart';

const _clientName = 'liza_ac9_mirror';

Future<void> _wait(
  FutureOr<bool> Function() cond,
  String what, {
  Duration timeout = const Duration(seconds: 90),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!await cond()) {
    if (DateTime.now().isAfter(deadline)) {
      throw TimeoutException('не дождались: $what');
    }
    await Future.delayed(const Duration(milliseconds: 300));
  }
}

Future<Client> _peer() async {
  final name = 'ac9_peer_${DateTime.now().microsecondsSinceEpoch}';
  final dbPath = p.join((await getTemporaryDirectory()).path, '$name.sqlite');
  final factory = ffi.createDatabaseFactoryFfi();
  final db = await factory.openDatabase(
    dbPath,
    options: ffi.OpenDatabaseOptions(singleInstance: false),
  );
  final client = Client(
    name,
    database: await MatrixSdkDatabase.init(name, database: db),
    httpClient: CustomHttpClient.createHTTPClient(),
    supportedLoginTypes: {AuthenticationTypes.password},
  );
  await client.checkHomeserver(E2eConfig.homeserver);
  await client.login(
    LoginType.mLoginPassword,
    identifier: AuthenticationUserIdentifier(user: E2eConfig.userC.name),
    password: E2eConfig.userC.password,
    initialDeviceDisplayName: 'Liza ac9 peer',
  );
  await _wait(() => client.prevBatch != null, 'первый sync peer');
  return client;
}

Future<Event?> _decrypted(Client c, String roomId, String eventId) async {
  final room = c.getRoomById(roomId);
  if (room == null) return null;
  final e = await room.getEventById(eventId);
  if (e == null) return null;
  if (e.type != EventTypes.Encrypted) return e;
  final d = await c.encryption!.decryptRoomEvent(e);
  return d.type == EventTypes.Encrypted ? null : d;
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('AC-9: порча базы → тот же аккаунт и устройство без входа', (
    tester,
  ) async {
    refuseUnsafeDesktop();
    await goldenInitOnce();
    final store = await SharedPreferences.getInstance();
    final dbPath = await goldenDatabasePath(_clientName);
    await deleteDatabaseFiles(dbPath);
    await store.setStringList(ClientManager.clientNamespace, [_clientName]);

    final peer = await _peer();
    Client? restored;
    try {
      // 1. Обычный вход, как в приложении.
      final first = await ClientManager.createClient(_clientName, store);
      await first.checkHomeserver(E2eConfig.homeserver);
      await first.login(
        LoginType.mLoginPassword,
        identifier: AuthenticationUserIdentifier(user: E2eConfig.userB.name),
        password: E2eConfig.userB.password,
        initialDeviceDisplayName: 'Liza ac9 mirror',
      );
      await _wait(() => first.prevBatch != null, 'первый sync');
      final userId = first.userID!;
      final deviceId = first.deviceID!;

      final roomId = await peer.createRoom(
        invite: [userId],
        initialState: [
          StateEvent(
            type: EventTypes.Encryption,
            content: {'algorithm': AlgorithmTypes.megolmV1AesSha2},
          ),
        ],
      );
      await _wait(
        () => first.getRoomById(roomId)?.membership == Membership.invite,
        'приглашение',
      );
      await first.getRoomById(roomId)!.join();
      await _wait(() async {
        final m = await peer.getRoomById(roomId)?.requestParticipants();
        return m?.any(
              (u) => u.id == userId && u.membership == Membership.join,
            ) ??
            false;
      }, 'peer видит вступление');
      final eventId = await peer
          .getRoomById(roomId)!
          .sendTextEvent('ac9-история');
      await _wait(
        () async =>
            (await _decrypted(first, roomId, eventId!))?.body == 'ac9-история',
        'сообщение расшифровано до порчи',
      );
      final devicesBefore = (await first.getDevices())!.length;
      await first.dispose(closeDatabase: true);

      // 2. Порча: обнулённый заголовок — «file is not a database».
      final raf = await File(dbPath).open(mode: FileMode.writeOnlyAppend);
      await raf.setPosition(0);
      await raf.writeFrom(List.filled(4096, 0));
      await raf.close();
      for (final s in ['-wal', '-shm']) {
        final f = File('$dbPath$s');
        if (await f.exists()) await f.delete();
      }

      // 3. Запуски Лизы, пока база не уйдёт в карантин и сессия не поднимется.
      for (var launch = 1; launch <= 5 && restored == null; launch++) {
        // До карантина getClients бросает — в приложении это экран /init-error.
        final List<Client> clients;
        try {
          clients = await ClientManager.getClients(store: store);
        } catch (e) {
          Logs().i('AC9 запуск $launch: ошибка старта ($e)');
          continue;
        }
        final c = clients.firstOrNull;
        if (c != null && c.isLogged()) {
          restored = c;
        } else {
          for (final x in clients) {
            await x.dispose(closeDatabase: true);
          }
        }
        Logs().i('AC9 запуск $launch: logged=${restored != null}');
      }

      expect(restored, isNotNull, reason: 'сессия поднялась без входа');
      final r = restored!;
      expect(r.userID, userId);
      expect(r.deviceID, deviceId, reason: 'то же устройство');
      expect(
        Directory(p.dirname(dbPath)).listSync().any(
          (f) => p.basename(f.path).startsWith('$_clientName.sqlite.bak-'),
        ),
        isTrue,
        reason: 'испорченная база в карантине, а не удалена',
      );
      await _wait(() => r.prevBatch != null, 'первый sync после подъёма');
      expect(
        (await r.getDevices())!.length,
        devicesBefore,
        reason: 'на сервере нет нового устройства',
      );
      await _wait(
        () async =>
            (await _decrypted(r, roomId, eventId!))?.body == 'ac9-история',
        'история расшифрована после подъёма',
        timeout: const Duration(seconds: 120),
      );
    } finally {
      for (final c in [restored, peer]) {
        if (c == null) continue;
        try {
          await c.logout();
        } catch (_) {}
        await c.dispose(closeDatabase: true);
      }
      await store.remove(ClientManager.clientNamespace);
      await deleteDatabaseFiles(dbPath);
      for (final f in Directory(p.dirname(dbPath)).listSync()) {
        if (p.basename(f.path).startsWith('$_clientName.sqlite.bak-')) {
          await f.delete();
        }
      }
    }
  });
}

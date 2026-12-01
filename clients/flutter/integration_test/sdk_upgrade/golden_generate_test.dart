// Генератор golden-БД (задача 20 доски updateMatrix, AC-1…AC-5
// `RL-matrix-sdk-upgrade`). Снимает НАСТОЯЩИЕ файлы БД, записанные текущей
// сборкой, чтобы следующая ступень SDK доказала «старая база открывается без
// релогина» на реальных данных, а не на фейке.
//
// Гонять ТОЛЬКО через `scripts/sdk-upgrade/golden-run.sh generate <ios|android>`
// против локального стека `liza.local` (синтетические аккаунты g<схема>_<платф>_*,
// заводятся тут же через admin API локального Synapse). На прод отказ.
//
// Что попадает в снимок каждого варианта (`backup` — SSSS + cross-signing +
// онлайн-бэкап ключей; `nobackup` — без них):
//   - E2EE-комната с ≥24 сообщениями от двух участников; 4 контрольных с
//     известным текстом (3 входящих — это входящие megolm-сессии, 1 своё);
//   - неотправленное сообщение (сеть «выключена» подменой HTTP-клиента);
//   - комната-призрак: в БД мы участник, а на сервере комната удалена;
//   - DM с черновиком (черновик — в SharedPreferences, `draft_<roomId>`);
//   - файл БД + `-wal` снимаются при живом коннекте (как у пользователя,
//     которого ОС убила без checkpoint), пароль БД из secure storage, метаданные.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:integration_test/integration_test.dart';
import 'package:matrix/encryption.dart';
import 'package:matrix/matrix.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:liza/config/app_config.dart';
import 'package:liza/config/setting_keys.dart';
import 'package:liza/utils/client_manager.dart';
import 'package:liza/utils/custom_http_client.dart';
import 'package:liza/utils/secure_storage.dart';

import '../liza/e2e_config.dart';
import 'golden_common.dart';

const _adminUser = String.fromEnvironment(
  'GOLDEN_ADMIN_USER',
  defaultValue: 'liza',
);
const _adminPass = String.fromEnvironment(
  'GOLDEN_ADMIN_PASS',
  defaultValue: 'localbotpass',
);
const _userPass = 'goldenpass';
const _variantsDefine = String.fromEnvironment('GOLDEN_VARIANTS');

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  final variants = _variantsDefine.isEmpty
      ? goldenVariants
      : _variantsDefine.split(',');

  for (final variant in variants) {
    testWidgets('golden generate $variant', (tester) async {
      await tester.runAsync(() => _generate(variant));
    }, timeout: const Timeout(Duration(minutes: 10)));
  }
}

Future<void> _generate(String variant) async {
  refuseUnsafeDesktop();
  final hs = E2eConfig.homeserver;
  if (!AppConfig.isLocalHost(hs.host)) {
    throw StateError('golden: генератор только против liza.local, а не $hs');
  }
  await goldenInitOnce();
  final store = AppSettings.store;

  final schema = goldenSchemaOfThisBuild();
  final platform = goldenPlatform();
  final short = platform.split('-').first;
  final num = schema.substring(1);
  final goldenName = 'g${num}_${short}_${variant == 'backup' ? 'bk' : 'nb'}';
  final peerName = 'g${num}_${short}_peer';
  final rel = '$schema/$platform/$variant';
  final rnd = Random.secure().nextInt(1 << 32).toRadixString(16);

  final admin = await _AdminApi.login(hs);
  await admin.ensureUser(goldenName, _userPass);
  await admin.ensureUser(peerName, _userPass);

  final clientName = 'liza_golden_$variant';
  final dbPath = await goldenDatabasePath(clientName);
  await deleteDatabaseFiles(dbPath);

  final golden = await ClientManager.createClient(clientName, store);
  _autoPasswordUia(golden, _userPass);
  await golden.checkHomeserver(hs);
  await golden.login(
    LoginType.mLoginPassword,
    identifier: AuthenticationUserIdentifier(user: goldenName),
    password: _userPass,
    initialDeviceDisplayName: 'Liza golden $schema $platform $variant',
  );
  await waitFor(() async => golden.prevBatch != null, 'первый sync golden');

  String? recoveryKey;
  if (variant == 'backup') {
    recoveryKey = await _bootstrapKeyBackup(golden);
  }

  final peer = await _PeerClient.login(hs, peerName);
  try {
    final goldenId = golden.userID!;
    final peerId = peer.client.userID!;

    // --- E2EE-комната с историей ---
    final e2eeId = await golden.createGroupChat(
      groupName: 'golden-e2ee-$rnd',
      invite: [peerId],
      enableEncryption: true,
    );
    await peer.acceptInvite(e2eeId);
    final room = golden.getRoomById(e2eeId)!;
    await waitFor(
      () async => room.summary.mJoinedMemberCount == 2,
      'peer вступил в E2EE-комнату',
    );
    await golden.updateUserDeviceKeys(additionalUsers: {peerId});
    await peer.client.updateUserDeviceKeys(additionalUsers: {goldenId});

    final control = <String, String>{};
    const controlIdx = {3, 6, 11, 17};
    for (var i = 0; i < 24; i++) {
      final fromPeer = i.isOdd;
      final text = controlIdx.contains(i)
          ? 'GOLDEN-CTRL-$i-$rnd'
          : 'golden history $i';
      final sender = fromPeer ? peer.client.getRoomById(e2eeId)! : room;
      final eventId = await sender.sendTextEvent(text);
      if (eventId == null || !eventId.startsWith(r'$')) {
        throw StateError('golden: сообщение $i не отправилось');
      }
      if (controlIdx.contains(i)) control[eventId] = text;
    }
    // Контрольные события должны лечь в БД golden расшифрованными — иначе
    // снимок ничего не доказывает.
    for (final entry in control.entries) {
      await waitFor(() async {
        final ev = await golden.database.getEventById(entry.key, room);
        return ev != null &&
            ev.type == EventTypes.Message &&
            ev.body == entry.value;
      }, 'контрольное ${entry.value} расшифровано в БД golden');
    }

    // --- DM с черновиком ---
    final dmId = await golden.startDirectChat(peerId, enableEncryption: true);
    final draftKey = 'draft_$dmId';
    final draftText = 'GOLDEN-DRAFT-$rnd';
    await store.setString(draftKey, draftText);

    // --- комната-призрак ---
    final ghostId = await peer.client.createGroupChat(
      groupName: 'golden-ghost-$rnd',
      invite: [goldenId],
      enableEncryption: false,
    );
    await waitFor(
      () async => golden.getRoomById(ghostId)?.membership == Membership.invite,
      'приглашение в комнату-призрак',
    );
    await golden.getRoomById(ghostId)!.join();
    final ghostText = 'golden ghost $rnd';
    await waitFor(
      () async => golden.getRoomById(ghostId)?.membership == Membership.join,
      'golden вступил в призрак',
    );
    await peer.client.getRoomById(ghostId)!.sendTextEvent(ghostText);
    await waitFor(
      () async => golden.getRoomById(ghostId)?.lastEvent?.body == ghostText,
      'сообщение в призраке дошло до golden',
    );

    // Дальше golden не синкается: сервер «забывает» комнату, а БД — нет.
    golden.backgroundSync = false;
    await golden.abortSync();
    await admin.deleteRoom(ghostId);

    // --- неотправленное (сеть выключена) ---
    final realHttp = golden.httpClient;
    golden.httpClient = _OfflineHttpClient();
    final unsentTxid = 'golden-unsent-$rnd';
    final unsentText = 'GOLDEN-UNSENT-$rnd';
    final sent = await room.sendTextEvent(unsentText, txid: unsentTxid);
    if (sent != null) throw StateError('golden: офлайн-отправка «прошла»');
    final unsent = await golden.database.getEventById(unsentTxid, room);
    if (unsent == null || unsent.status != EventStatus.error) {
      throw StateError(
        'golden: неотправленное не в БД со статусом error (${unsent?.status})',
      );
    }

    // --- снимок при живом коннекте ---
    await Future.delayed(const Duration(seconds: 2));
    final password = await flutterSecureStorage.read(key: 'database_password');
    if (password == null) throw StateError('golden: нет пароля БД');
    final facts = await readRawDbFacts(dbPath: dbPath, password: password);
    if (facts.schema != schema.substring(1)) {
      throw StateError('golden: схема в БД ${facts.schema} ≠ $schema');
    }
    await putGoldenFile('$rel/$goldenDbFile', await File(dbPath).readAsBytes());
    final wal = File('$dbPath-wal');
    final hasWal = await wal.exists();
    if (hasWal) {
      await putGoldenFile('$rel/$goldenWalFile', await wal.readAsBytes());
    }
    await putGoldenFile('$rel/$goldenPasswordFile', utf8.encode(password));

    final meta = <String, Object?>{
      'schema': schema,
      'platform': platform,
      'variant': variant,
      'generated_at': DateTime.now().toUtc().toIso8601String(),
      'client_name': clientName,
      'homeserver': hs.toString(),
      'user_id': goldenId,
      'user_password': _userPass,
      'device_id': golden.deviceID,
      'peer_user_id': peerId,
      'has_wal': hasWal,
      'recovery_key': recoveryKey,
      'e2ee_room_id': e2eeId,
      'control_events': control,
      'unsent': {'txid': unsentTxid, 'text': unsentText},
      'ghost_room_id': ghostId,
      'dm_room_id': dmId,
      'prefs': {draftKey: draftText},
      'raw_facts': facts.toJson(),
    };
    await putGoldenFile(
      '$rel/$goldenMetaFile',
      utf8.encode(const JsonEncoder.withIndent('  ').convert(meta)),
    );

    golden.httpClient = realHttp;
    await golden.dispose(closeDatabase: true);
    await deleteDatabaseFiles(dbPath);
    await store.remove(draftKey);
  } finally {
    await peer.dispose();
  }
}

void _autoPasswordUia(Client client, String password) {
  client.onUiaRequest.stream.listen((uia) {
    if (uia.state != UiaRequestState.waitForUser) return;
    if (!uia.nextStages.contains(AuthenticationTypes.password)) {
      uia.cancel();
      return;
    }
    uia.completeStage(
      AuthenticationPassword(
        session: uia.session,
        password: password,
        identifier: AuthenticationUserIdentifier(user: client.userID!),
      ),
    );
  });
}

/// SSSS + cross-signing + онлайн-бэкап ключей, как диалог бэкапа приложения
/// (`bootstrap_dialog.dart`), но без UI. Возвращает ключ восстановления.
Future<String?> _bootstrapKeyBackup(Client client) async {
  final done = Completer<String?>();
  String? recoveryKey;
  void step(Future<void> Function() f) => Future(() async {
    try {
      await f();
    } catch (e, s) {
      if (!done.isCompleted) done.completeError(e, s);
    }
  });
  client.encryption!.bootstrap(
    onUpdate: (b) {
      switch (b.state) {
        case BootstrapState.loading:
          break;
        case BootstrapState.askWipeSsss:
          step(() async => b.wipeSsss(true));
        case BootstrapState.askUseExistingSsss:
          step(() async => b.useExistingSsss(false));
        case BootstrapState.askBadSsss:
          step(() async => b.ignoreBadSecrets(true));
        case BootstrapState.askUnlockSsss:
          step(() async => b.unlockedSsss());
        case BootstrapState.askNewSsss:
          step(() async {
            await b.newSsss();
            recoveryKey = b.newSsssKey?.recoveryKey;
          });
        case BootstrapState.openExistingSsss:
          step(() async => b.openExistingSsss());
        case BootstrapState.askWipeCrossSigning:
          step(() => b.wipeCrossSigning(true));
        case BootstrapState.askSetupCrossSigning:
          step(
            () => b.askSetupCrossSigning(
              setupMasterKey: true,
              setupSelfSigningKey: true,
              setupUserSigningKey: true,
            ),
          );
        case BootstrapState.askWipeOnlineKeyBackup:
          step(() async => b.wipeOnlineKeyBackup(true));
        case BootstrapState.askSetupOnlineKeyBackup:
          step(() => b.askSetupOnlineKeyBackup(true));
        case BootstrapState.error:
          if (!done.isCompleted) {
            done.completeError(StateError('golden: bootstrap error'));
          }
        case BootstrapState.done:
          if (!done.isCompleted) done.complete(recoveryKey);
      }
    },
  );
  final key = await done.future.timeout(const Duration(minutes: 3));
  if (key == null) {
    throw StateError('golden: bootstrap без ключа восстановления');
  }
  await waitFor(
    () async => (await client.encryption!.keyManager.isCached()),
    'ключ онлайн-бэкапа закэширован',
  );
  return key;
}

/// Второй участник с настоящим E2EE (временная БД в tmp): без него в снимке
/// не было бы ВХОДЯЩИХ megolm-сессий, а именно их теряет кривой откат.
class _PeerClient {
  final Client client;
  final String dbPath;

  _PeerClient(this.client, this.dbPath);

  static Future<_PeerClient> login(Uri hs, String user) async {
    final name = 'golden_peer_${DateTime.now().microsecondsSinceEpoch}';
    final dbPath = p.join((await getTemporaryDirectory()).path, '$name.sqlite');
    final db = await databaseFactory.openDatabase(
      dbPath,
      options: OpenDatabaseOptions(singleInstance: false),
    );
    final client = Client(
      name,
      database: await MatrixSdkDatabase.init(name, database: db),
      httpClient: CustomHttpClient.createHTTPClient(),
      supportedLoginTypes: {AuthenticationTypes.password},
    );
    await client.checkHomeserver(hs);
    await client.login(
      LoginType.mLoginPassword,
      identifier: AuthenticationUserIdentifier(user: user),
      password: _userPass,
      initialDeviceDisplayName: 'Liza golden peer',
    );
    await waitFor(() async => client.prevBatch != null, 'первый sync peer');
    return _PeerClient(client, dbPath);
  }

  Future<void> acceptInvite(String roomId) async {
    await waitFor(
      () async => client.getRoomById(roomId)?.membership == Membership.invite,
      'приглашение peer в $roomId',
    );
    await client.getRoomById(roomId)!.join();
    await waitFor(
      () async => client.getRoomById(roomId)?.membership == Membership.join,
      'peer вступил в $roomId',
    );
  }

  Future<void> dispose() async {
    try {
      await client.dispose(closeDatabase: true);
    } catch (_) {}
    await deleteDatabaseFiles(dbPath);
  }
}

/// Admin API локального Synapse: синтетические аккаунты и удаление комнаты.
class _AdminApi {
  final Uri hs;
  final String token;
  final String serverName;
  final http.Client _http = CustomHttpClient.createHTTPClient();

  _AdminApi(this.hs, this.token, this.serverName);

  static Future<_AdminApi> login(Uri hs) async {
    final c = CustomHttpClient.createHTTPClient();
    final r = await c.post(
      hs.resolve('/_matrix/client/v3/login'),
      headers: {'Content-Type': 'application/json'},
      body: jsonEncode({
        'type': 'm.login.password',
        'identifier': {'type': 'm.id.user', 'user': _adminUser},
        'password': _adminPass,
        'initial_device_display_name': 'Liza golden admin',
      }),
    );
    if (r.statusCode != 200) {
      throw StateError('golden: admin-логин ${r.statusCode} ${r.body}');
    }
    final j = jsonDecode(r.body) as Map<String, dynamic>;
    final userId = j['user_id'] as String;
    return _AdminApi(
      hs,
      j['access_token'] as String,
      userId.substring(userId.indexOf(':') + 1),
    );
  }

  Map<String, String> get _h => {
    'Authorization': 'Bearer $token',
    'Content-Type': 'application/json',
  };

  /// Заводит аккаунт, если его нет. Существующий не трогаем: смена пароля
  /// через admin API разлогинила бы устройства уже снятых снимков.
  Future<void> ensureUser(String localpart, String password) async {
    final uri = hs.resolve('/_synapse/admin/v2/users/@$localpart:$serverName');
    final get = await _http.get(uri, headers: _h);
    if (get.statusCode == 200) return;
    final put = await _http.put(
      uri,
      headers: _h,
      body: jsonEncode({'password': password, 'admin': false}),
    );
    if (put.statusCode != 200 && put.statusCode != 201) {
      throw StateError('golden: не завёл $localpart: ${put.statusCode}');
    }
  }

  Future<void> deleteRoom(String roomId) async {
    final r = await _http.delete(
      hs.resolve('/_synapse/admin/v2/rooms/${Uri.encodeComponent(roomId)}'),
      headers: _h,
      body: jsonEncode({'purge': true}),
    );
    if (r.statusCode != 200) {
      throw StateError('golden: удаление призрака ${r.statusCode} ${r.body}');
    }
    final deleteId = (jsonDecode(r.body) as Map)['delete_id'] as String;
    await waitFor(() async {
      final s = await _http.get(
        hs.resolve('/_synapse/admin/v2/rooms/delete_status/$deleteId'),
        headers: _h,
      );
      return s.statusCode == 200 &&
          (jsonDecode(s.body) as Map)['status'] == 'complete';
    }, 'удаление комнаты-призрака на сервере');
  }
}

class _OfflineHttpClient extends http.BaseClient {
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) =>
      Future.error(const SocketException('golden: сеть выключена'));
}

// Харнесс «открыть golden-БД текущей сборкой» (задача 20 доски updateMatrix,
// гейты 1–3 ступеней обновления matrix SDK, AC-1…AC-5 `RL-matrix-sdk-upgrade`).
//
// Гонять через `scripts/sdk-upgrade/golden-run.sh open <ios|android> <схема>`
// (откат — `golden-rollback.sh`). Кладёт снимок, снятый `golden_generate_test`,
// в контейнер приложения, пароль БД — в secure storage, и открывает его
// ОБЫЧНЫМ путём `ClientManager.getClients` (билдер БД, SafeDatabaseApi,
// initWithRestore). Резервная копия сессии из secure storage перед открытием
// стирается: иначе initWithRestore «спас» бы сессию при убитой БД и AC-1
// зеленел бы на поломке.
//
// Режим ожиданий выбирается сам по схеме снимка и схеме SDK этой сборки:
//   same     (снимок == SDK) — ноль миграций, события читаются из БД, неотправленное цело;
//   rollback (снимок >  SDK) — ровно один clearCache, без удаления файла и релогина,
//            входящие megolm-сессии целы, контрольные расшифровываются (с сервера);
//   upgrade  (снимок <  SDK) — не более одной миграции, всё остальное как same.
// Общие для всех: AC-1 тот же user+device без релогина, AC-3 отправка текста и
// файла в E2EE-комнату, AC-4 нет `.bak`/карантина, файл БД на месте.
// Отчёт: test-results/golden-open-<платформа>.json (собирает golden-run.sh).
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:matrix/matrix.dart';
import 'package:path/path.dart' as p;

import 'package:liza/config/setting_keys.dart';
import 'package:liza/utils/client_manager.dart';
import 'package:liza/utils/secure_storage.dart';

import 'golden_common.dart';

const _schemaDefine = String.fromEnvironment('GOLDEN_SCHEMA');
const _variantsDefine = String.fromEnvironment('GOLDEN_VARIANTS');
const _treeLabel = String.fromEnvironment(
  'GOLDEN_TREE_LABEL',
  defaultValue: 'head',
);

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  final schema = _schemaDefine.isEmpty
      ? goldenSchemaOfThisBuild()
      : _schemaDefine;
  final variants = _variantsDefine.isEmpty
      ? goldenVariants
      : _variantsDefine.split(',');

  for (final variant in variants) {
    testWidgets(
      'golden open $schema/$variant by ${goldenSchemaOfThisBuild()}',
      (tester) async {
        final failures = await tester.runAsync(() => _open(schema, variant));
        expect(failures, isEmpty, reason: failures?.join('\n'));
      },
      timeout: const Timeout(Duration(minutes: 8)),
    );
  }
}

Future<List<String>> _open(String schema, String variant) async {
  refuseUnsafeDesktop();
  await goldenInitOnce();
  final store = AppSettings.store;
  final platform = goldenPlatform();
  final rel = '$schema/$platform/$variant';

  final metaBytes = await getGoldenFile('$rel/$goldenMetaFile');
  if (metaBytes == null) {
    throw StateError('golden: нет снимка $rel на golden-server');
  }
  final meta = jsonDecode(utf8.decode(metaBytes)) as Map<String, dynamic>;
  final db = (await getGoldenFile('$rel/$goldenDbFile'))!;
  final wal = await getGoldenFile('$rel/$goldenWalFile');
  final password = utf8.decode(
    (await getGoldenFile('$rel/$goldenPasswordFile'))!,
  );
  final clientName = meta['client_name'] as String;
  final userId = meta['user_id'] as String;
  final deviceId = meta['device_id'] as String;
  final e2eeId = meta['e2ee_room_id'] as String;
  final control = (meta['control_events'] as Map).cast<String, String>();
  final unsent = (meta['unsent'] as Map).cast<String, String>();

  final failures = <String>[];
  void check(bool ok, String what) {
    if (!ok) failures.add(what);
  }

  // --- разложить снимок ---
  final dbPath = await goldenDatabasePath(clientName);
  await deleteDatabaseFiles(dbPath);
  for (final a in await quarantineArtifacts(dbPath)) {
    await File(p.join(p.dirname(dbPath), a)).delete(recursive: true);
  }
  await Directory(p.dirname(dbPath)).create(recursive: true);
  await File(dbPath).writeAsBytes(db, flush: true);
  if (wal != null) await File('$dbPath-wal').writeAsBytes(wal, flush: true);
  final stage = await Directory.systemTemp.createTemp('golden_stage');
  final stagedDb = p.join(stage.path, 'staged.sqlite');
  await File(stagedDb).writeAsBytes(db, flush: true);
  if (wal != null) await File('$stagedDb-wal').writeAsBytes(wal, flush: true);

  // Пароль БД один на все клиенты приложения: чужой (e2e-сессия testuser на
  // этом же симе) сохраняем и возвращаем в finally.
  final savedPassword = await flutterSecureStorage.read(
    key: 'database_password',
  );
  await flutterSecureStorage.write(key: 'database_password', value: password);
  final appName = AppSettings.applicationName.value;
  await flutterSecureStorage.delete(
    key: '${appName}_session_backup_$clientName',
  );
  final savedNamespace = store.getStringList(ClientManager.clientNamespace);
  await store.remove('keychain_locked_boot_count');
  await store.setStringList(ClientManager.clientNamespace, [clientName]);
  final prefs = (meta['prefs'] as Map? ?? {}).cast<String, String>();
  for (final e in prefs.entries) {
    await store.setString(e.key, e.value);
  }

  final report = <String, Object?>{
    'schema': schema,
    'variant': variant,
    'platform': platform,
    'tree': _treeLabel,
    'sdk_schema': goldenSchemaOfThisBuild(),
    'started_at': DateTime.now().toUtc().toIso8601String(),
  };
  Client? client;
  try {
    // --- обычный путь открытия ---
    final logFrom = Logs().outputEvents.length;
    final clients = await ClientManager.getClients(store: store);
    report['init_error'] = ClientManager.initializationError?.toString();
    final migrations = countSchemaMigrationLogs(logFrom);
    report['schema_migrations'] = migrations;
    final cleared = countCacheClearLogs(logFrom);
    report['cache_cleared'] = cleared;

    final before = await readRawDbFacts(dbPath: stagedDb, password: password);
    report['before'] = before.toJson();
    final snap = int.parse(before.schema ?? '0');
    final sdk = MatrixSdkDatabase.version;
    final mode = snap == sdk ? 'same' : (snap > sdk ? 'rollback' : 'upgrade');
    report['mode'] = mode;

    // AC-1: тот же пользователь и ТО ЖЕ устройство — без релогина.
    check(clients.length == 1, 'AC-1: клиентов ${clients.length}, ждали 1');
    client = clients.isEmpty ? null : clients.first;
    check(client?.isLogged() == true, 'AC-1: клиент не залогинен');
    check(client?.userID == userId, 'AC-1: user ${client?.userID} ≠ $userId');
    check(
      client?.deviceID == deviceId,
      'AC-1: device ${client?.deviceID} ≠ $deviceId (релогин)',
    );
    check(await File(dbPath).exists(), 'AC-4: файл БД удалён при открытии');
    check(
      before.cipherVersion?.isNotEmpty == true,
      'AC-6: cipher_version пуст — БД открыта не SQLCipher',
    );
    if (mode == 'same') {
      check(migrations == 0, 'same: миграций $migrations, ждали 0');
    } else if (mode == 'rollback') {
      check(migrations == 1, 'AC-5: clearCache $migrations раз, ждали ровно 1');
    } else {
      check(migrations <= 1, 'upgrade: миграций $migrations, ждали ≤1');
      if (snap == 11 && sdk == 12) {
        check(
          cleared == 0,
          'С3: 11→12 очистил кэш ($cleared) — ждали без ресинка',
        );
      }
    }
    if (client == null || !client.isLogged()) {
      return failures;
    }
    final c = client;

    // Сессия жива на сервере — sync проходит со старым токеном.
    await waitFor(
      () async => c.prevBatch != null,
      'sync после открытия',
      timeout: const Duration(seconds: 90),
    );
    await waitFor(
      () async => c.getRoomById(e2eeId) != null,
      'E2EE-комната после открытия',
    );
    final room = c.getRoomById(e2eeId)!;

    // AC-2: контрольные события расшифровываются.
    final controlReport = <String, Object?>{};
    for (final entry in control.entries) {
      final fromDb = await c.database.getEventById(entry.key, room);
      Event? ev;
      try {
        ev = await room.getEventById(entry.key);
      } catch (e) {
        controlReport[entry.key] = 'error: $e';
      }
      final ok =
          ev != null && ev.type == EventTypes.Message && ev.body == entry.value;
      controlReport[entry.key] = {
        'ok': ok,
        'in_db': fromDb != null,
        'type': ev?.type,
      };
      check(ok, 'AC-2: ${entry.value} не расшифровано (${ev?.type})');
      // После очистки кэша (откат, апгрейд с ≤10) база заполняется заново
      // окном синка (timeline.limit 30), а прогоны копят в серверной комнате
      // по 2 события AC-3: старые контрольные из окна выпадают. Здесь важна
      // расшифровка выше, «в БД» — только когда кэш не чистили.
      if (mode != 'rollback' && cleared == 0) {
        check(
          fromDb != null && fromDb.body == entry.value,
          'AC-2: ${entry.value} нет в локальной БД расшифрованным',
        );
      }
    }
    report['control'] = controlReport;

    final unsentEv = await c.database.getEventById(unsent['txid']!, room);
    report['unsent_status'] = unsentEv?.status.name;
    if (mode != 'rollback') {
      check(
        unsentEv != null && unsentEv.status == EventStatus.error,
        'неотправленное потеряно (${unsentEv?.status})',
      );
    }

    // AC-3: отправка текста и файла в E2EE-комнату.
    final stamp = DateTime.now().millisecondsSinceEpoch;
    final textId = await room.sendTextEvent('GOLDEN-OPEN-$schema-$stamp');
    check(textId?.startsWith(r'$') == true, 'AC-3: текст не отправлен');
    final fileId = await room.sendFileEvent(
      MatrixFile(
        bytes: Uint8List.fromList(utf8.encode('golden $schema $stamp')),
        name: 'golden-open-$stamp.txt',
      ),
    );
    check(fileId?.startsWith(r'$') == true, 'AC-3: файл не отправлен');
    report['sent'] = {'text': textId, 'file': fileId};

    await c.dispose(closeDatabase: true);
    client = null;

    // AC-4 и сохранность ключей — по сырому файлу после закрытия.
    final after = await readRawDbFacts(dbPath: dbPath, password: password);
    report['after'] = after.toJson();
    check(
      after.schema == '$sdk',
      'схема после открытия ${after.schema}, ждали $sdk',
    );
    check(
      after.inboundGroupSessions >= before.inboundGroupSessions,
      'AC-5: входящих megolm-сессий ${after.inboundGroupSessions} < '
      '${before.inboundGroupSessions}',
    );
    final artifacts = await quarantineArtifacts(dbPath);
    report['quarantine_artifacts'] = artifacts;
    check(artifacts.isEmpty, 'AC-4: появились $artifacts');
    return failures;
  } catch (e, s) {
    failures.add('исключение: $e\n$s');
    return failures;
  } finally {
    report['failures'] = failures;
    report['ok'] = failures.isEmpty;
    report['finished_at'] = DateTime.now().toUtc().toIso8601String();
    try {
      await putReport(
        'golden-open-$platform-$schema-$variant-$_treeLabel.json',
        report,
      );
    } catch (e) {
      failures.add('отчёт не записан: $e');
    }
    // Чистим за собой: иначе следующий e2e-прогон на этом симе открыл бы
    // golden-аккаунт вместо testuser. Сервер НЕ трогаем (без logout) — токен
    // снимка должен жить.
    try {
      await client?.dispose(closeDatabase: true);
    } catch (_) {}
    await deleteDatabaseFiles(dbPath);
    for (final a in await quarantineArtifacts(dbPath)) {
      await File(p.join(p.dirname(dbPath), a)).delete(recursive: true);
    }
    await flutterSecureStorage.delete(
      key: '${appName}_session_backup_$clientName',
    );
    if (savedPassword == null) {
      await flutterSecureStorage.delete(key: 'database_password');
    } else {
      await flutterSecureStorage.write(
        key: 'database_password',
        value: savedPassword,
      );
    }
    if (savedNamespace == null) {
      await store.remove(ClientManager.clientNamespace);
    } else {
      await store.setStringList(ClientManager.clientNamespace, savedNamespace);
    }
    for (final k in prefs.keys) {
      await store.remove(k);
    }
    await stage.delete(recursive: true);
  }
}

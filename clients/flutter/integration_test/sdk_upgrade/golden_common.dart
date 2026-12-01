// Общая часть golden-БД обновления matrix SDK (задача 20 доски updateMatrix,
// AC-1…AC-5 `RL-matrix-sdk-upgrade`). Генератор и харнесс гоняются на
// устройстве (iOS-сим, Android-эмулятор, Windows-VM), а снимки живут на хосте
// в `~/.liza-golden-db/` — обмен идёт по HTTP через
// `scripts/sdk-upgrade/golden-server.py` (Android — через `adb reverse`).
// В git попадают только манифест sha256 и скрипты: БД, пароль БД и ключ
// восстановления — синтетического аккаунта локального стека, но всё равно
// вне репозитория.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_vodozemac/flutter_vodozemac.dart' as vod;
import 'package:http/http.dart' as http;
import 'package:matrix/matrix.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:liza/config/setting_keys.dart';
import 'package:liza/utils/platform_infos.dart';

/// Хост-сервер снимков (`golden-server.py`).
final Uri goldenServer = Uri.parse(
  const String.fromEnvironment(
    'GOLDEN_SERVER',
    defaultValue: 'http://localhost:8765',
  ),
);

/// Код платформы в пути снимка. iOS — только симулятор: физический iPhone
/// для golden не используется (его Keychain и данные — владельца).
String goldenPlatform() {
  const forced = String.fromEnvironment('GOLDEN_PLATFORM');
  if (forced.isNotEmpty) return forced;
  if (Platform.isIOS) return 'ios-sim';
  if (Platform.isAndroid) return 'android-emu';
  if (Platform.isWindows) return 'windows';
  if (Platform.isMacOS) return 'macos';
  return Platform.operatingSystem;
}

/// Схема БД, которую пишет SDK этого дерева (`v10` для 4.1).
String goldenSchemaOfThisBuild() => 'v${MatrixSdkDatabase.version}';

const goldenVariants = ['backup', 'nobackup'];

/// Файлы снимка внутри `<схема>/<платформа>/<вариант>/`.
const goldenDbFile = 'db.sqlite';
const goldenWalFile = 'db.sqlite-wal';
const goldenPasswordFile = 'db_password';
const goldenMetaFile = 'meta.json';

/// debug-сборка на macOS делит Keychain и SharedPreferences с ручными
/// запусками владельца, где живёт его ПРОД-сессия (память
/// feedback_e2e_session_may_be_prod). Генератор и харнесс пишут пароль БД в
/// общий ключ `database_password` и список клиентов — на маке это сломало бы
/// прод-базу владельца. Без доказанной изоляции — не запускать.
void refuseUnsafeDesktop() {
  if (Platform.isMacOS &&
      !const bool.fromEnvironment('GOLDEN_MACOS_ISOLATED')) {
    throw StateError(
      'golden: macOS debug-сборка делит Keychain с прод-сессией владельца — '
      'запуск запрещён (GOLDEN_MACOS_ISOLATED=true только при доказанной '
      'изоляции контейнера).',
    );
  }
}

Future<void>? _initOnce;

/// AppSettings + vodozemac — один раз на процесс: вариантов несколько, а
/// повторный `vod.init` падает («flutter_rust_bridge twice»).
Future<void> goldenInitOnce() => _initOnce ??= () async {
  await AppSettings.init();
  await vod.init(wasmPath: './assets/assets/vodozemac/');
}();

/// Путь БД клиента — тот же, что строит `builder_native.dart`.
Future<String> goldenDatabasePath(String clientName) async {
  final dir = PlatformInfos.isIOS || PlatformInfos.isMacOS
      ? await getLibraryDirectory()
      : await getApplicationSupportDirectory();
  return p.join(dir.path, '$clientName.sqlite');
}

Future<void> deleteDatabaseFiles(String dbPath) async {
  for (final suffix in ['', '-wal', '-shm', '-journal']) {
    final f = File('$dbPath$suffix');
    if (await f.exists()) await f.delete();
  }
}

Uri _golden(String rel) => goldenServer.resolve('golden/$rel');

Future<void> putGoldenFile(String rel, List<int> bytes) async {
  final r = await http.put(_golden(rel), body: bytes);
  if (r.statusCode != 200) {
    throw StateError('golden-server PUT $rel → ${r.statusCode} ${r.body}');
  }
}

Future<Uint8List?> getGoldenFile(String rel) async {
  final r = await http.get(_golden(rel));
  if (r.statusCode == 404) return null;
  if (r.statusCode != 200) {
    throw StateError('golden-server GET $rel → ${r.statusCode}');
  }
  return r.bodyBytes;
}

Future<void> putReport(String name, Map<String, Object?> report) async {
  final r = await http.put(
    goldenServer.resolve('report/$name'),
    body: const JsonEncoder.withIndent('  ').convert(report),
  );
  if (r.statusCode != 200) {
    throw StateError('golden-server PUT report $name → ${r.statusCode}');
  }
}

/// Сырые величины БД в обход SDK: версия схемы, prev_batch, число входящих
/// megolm-сессий. Читаем КОПИЮ файла — открытие SDK не должно видеть наш
/// коннект. Требует, чтобы `databaseFactory` уже был выставлен билдером БД
/// (то есть после первого `createClient` в процессе).
class RawDbFacts {
  final String? schema;
  final bool hasPrevBatch;
  final int inboundGroupSessions;
  final String? userId;
  final String? deviceId;

  /// `PRAGMA cipher_version` после ключа: пусто — загружен обычный sqlite
  /// (AC-6 `RL-matrix-sdk-upgrade`).
  final String? cipherVersion;

  const RawDbFacts({
    required this.schema,
    required this.hasPrevBatch,
    required this.inboundGroupSessions,
    required this.userId,
    required this.deviceId,
    required this.cipherVersion,
  });

  Map<String, Object?> toJson() => {
    'schema': schema,
    'has_prev_batch': hasPrevBatch,
    'inbound_group_sessions': inboundGroupSessions,
    'user_id': userId,
    'device_id': deviceId,
    'cipher_version': cipherVersion,
  };
}

String? _unquote(Object? v) {
  if (v == null) return null;
  final s = v.toString();
  try {
    final d = jsonDecode(s);
    if (d is String || d is num) return d.toString();
  } catch (_) {}
  return s;
}

Future<RawDbFacts> readRawDbFacts({
  required String dbPath,
  required String password,
}) async {
  final tmp = await Directory.systemTemp.createTemp('golden_raw');
  try {
    final copy = p.join(tmp.path, 'raw.sqlite');
    await File(dbPath).copy(copy);
    final wal = File('$dbPath-wal');
    if (await wal.exists()) await wal.copy('$copy-wal');
    final db = await databaseFactory.openDatabase(
      copy,
      options: OpenDatabaseOptions(
        singleInstance: false,
        onConfigure: (db) async {
          await SQfLiteEncryptionHelper(
            factory: databaseFactory,
            path: copy,
            cipher: password,
          ).applyPragmaKey(db);
        },
      ),
    );
    try {
      Future<String?> clientValue(String key) async {
        final rows = await db.rawQuery('SELECT v FROM box_client WHERE k = ?', [
          key,
        ]);
        return rows.isEmpty ? null : _unquote(rows.first['v']);
      }

      final sessions = await db.rawQuery(
        'SELECT count(*) AS c FROM box_inbound_group_session',
      );
      final prevBatch = await clientValue('prev_batch');
      final cipher = await db.rawQuery('PRAGMA cipher_version');
      return RawDbFacts(
        cipherVersion: cipher.isEmpty
            ? null
            : cipher.first.values.first?.toString(),
        schema: await clientValue('version'),
        hasPrevBatch: prevBatch != null && prevBatch.isNotEmpty,
        inboundGroupSessions: (sessions.first['c'] as int?) ?? 0,
        userId: await clientValue('user_id'),
        deviceId: await clientValue('device_id'),
      );
    } finally {
      await db.close();
    }
  } finally {
    await tmp.delete(recursive: true);
  }
}

/// Файлы-следы карантина/резервной копии рядом с БД (AC-4: их быть не должно).
Future<List<String>> quarantineArtifacts(String dbPath) async {
  final dir = Directory(p.dirname(dbPath));
  final base = p.basename(dbPath);
  final stem = p.basenameWithoutExtension(dbPath);
  if (!await dir.exists()) return const [];
  return [
    await for (final e in dir.list())
      if (p.basename(e.path).startsWith(stem) &&
          p.basename(e.path) != base &&
          (e.path.contains('.bak') || e.path.contains('quarantine')))
        p.basename(e.path),
  ];
}

/// Число записей лога SDK о миграции схемы (= `clearCache` в 4.1, см.
/// `MatrixSdkDatabase._migrateFromVersion`) начиная с индекса [from].
int countSchemaMigrationLogs(int from) => Logs().outputEvents
    .skip(from)
    .where((e) => e.title.startsWith('Migrate store database from version'))
    .length;

/// Сколько раз миграция внутри `open()` чистила кэш событий. Признак —
/// лог [LizaSdkDatabase.clearCache] о перенесённых неотправленных: в каждом
/// снимке есть неотправленное, так что без строки очистки не было.
/// matrix 16.0.4 чистит на шаге с ≤10, а 11→12 проходит без очистки.
int countCacheClearLogs(int from) => Logs().outputEvents
    .skip(from)
    .where((e) => e.title.startsWith('Schema migration kept '))
    .length;

/// Ждёт [condition] с опросом; на таймауте — исключение с [what].
Future<void> waitFor(
  Future<bool> Function() condition,
  String what, {
  Duration timeout = const Duration(seconds: 60),
}) async {
  final end = DateTime.now().add(timeout);
  while (!await condition()) {
    if (DateTime.now().isAfter(end)) {
      throw StateError('golden: не дождались — $what');
    }
    await Future.delayed(const Duration(milliseconds: 300));
  }
}

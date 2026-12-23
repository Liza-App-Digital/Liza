// ledger:RL-db-quarantine-not-delete — пересоздание пароля помечает базы.
// Подмена путей — через транзитивные platform_interface-пакеты.
// ignore_for_file: depend_on_referenced_packages
library;

import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/utils/matrix_sdk_extensions/flutter_matrix_dart_sdk_database/cipher.dart';
import 'package:liza/utils/matrix_sdk_extensions/flutter_matrix_dart_sdk_database/db_file_guard.dart';

class _Paths extends PathProviderPlatform with MockPlatformInterfaceMixin {
  _Paths(this.dir);
  final String dir;
  @override
  Future<String?> getLibraryPath() async => dir;
  @override
  Future<String?> getApplicationSupportPath() async => dir;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('AC:RL-db-quarantine-not-delete/15 регенерация пароля → база уходит в '
      'карантин при первом же открытии', () async {
    final dir = await Directory.systemTemp.createTemp('db_rekey_');
    addTearDown(() => dir.delete(recursive: true));
    PathProviderPlatform.instance = _Paths(dir.path);
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues({
      'keychain_locked_boot_count': 2,
      'keychain_locked_last_boot_ms': 0,
    });
    resetLockedBootCountedForTest();
    final path = '${dir.path}/Liza-1797610290131.sqlite';
    await File(path).writeAsString('encrypted-with-lost-password');

    expect(await getDatabaseCipher(), isNotNull);
    final events = <DbStorageEvent>[];
    await quarantineOrphanedDatabase(path, onEvent: events.add);

    expect(events, [DbStorageEvent.quarantineRekeyed]);
    expect(File(path).existsSync(), isFalse);
  });
}

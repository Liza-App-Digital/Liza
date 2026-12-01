// Страж реестра регрессии: ledger:RL-matrix-sdk-upgrade (см. tests/registry/).
//
// С2: SQLCipher приносит build hook sqlite3 как native asset. На Windows и
// Linux его кладёт рядом с бинарём только CMake-установка
// `build/native_assets/<платформа>/` — шаблон Flutter её содержит, а
// `windows/CMakeLists.txt` форка (FluffyChat, до native assets) — нет: golden С2
// в Windows-VM 26.11 упал на «Failed to load dynamic library 'sqlcipher.dll'
// (126)», база не открывалась ни в одном варианте.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  for (final platform in ['windows', 'linux']) {
    test('$platform/CMakeLists.txt ставит native assets рядом с бинарём '
        '[AC:RL-matrix-sdk-upgrade/19]', () {
      final cmake = File('$platform/CMakeLists.txt').readAsStringSync();
      final dir = RegExp(
        r'set\(NATIVE_ASSETS_DIR\s+"\$\{PROJECT_BUILD_DIR\}native_assets/'
        '$platform/"\\)',
      );
      expect(cmake, matches(dir));
      expect(
        cmake,
        matches(
          RegExp(
            r'install\(DIRECTORY\s+"\$\{NATIVE_ASSETS_DIR\}"\s+'
            r'DESTINATION\s+"\$\{INSTALL_BUNDLE_LIB_DIR\}"',
          ),
        ),
      );
    });
  }
}

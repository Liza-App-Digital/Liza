// Страж реестра регрессии: ledger:RL-matrix-sdk-upgrade (см. tests/registry/).
//
// AC-18: сборка не виснет на скачивании SQLCipher build hook'ом. Сам страж —
// герметичный шелл-скрипт (временное дерево, источник file://, без сети);
// здесь он гоняется в составе `flutter test`, чтобы не жить отдельно от набора.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'seed-sqlcipher-cache.sh: кэш хука, sha256, быстрый отказ без '
    'источника, вызов из сторовых скриптов [AC:RL-matrix-sdk-upgrade/18]',
    () {
      final result = Process.runSync('bash', [
        'scripts/sdk-upgrade/test-seed-sqlcipher-cache.sh',
      ]);
      expect(result.exitCode, 0, reason: '${result.stdout}\n${result.stderr}');
      expect('${result.stdout}', isNot(contains('FAIL')));
    },
    testOn: 'mac-os || linux',
  );
}

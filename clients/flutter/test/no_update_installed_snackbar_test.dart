// ledger:RL-no-update-installed-snackbar
//
// Плашка «🎉 Обновление X успешно установлено!» (наследие FluffyChat,
// `UpdateNotifier.showUpdateSnackBar`) не должна появляться никогда. Удалена
// после того, как смена версии 2.4.0 → 2.4.1 (сборка 3822) впервые за 7 месяцев
// её разбудила. Страж ловит возврат кода, например при подтягивании upstream.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('в lib/ нет кода плашки «Обновление установлено» '
      '(AC:RL-no-update-installed-snackbar/1)', () {
    final forbidden = <RegExp>[
      RegExp(r'\.updateInstalled\('),
      RegExp(r'showUpdateSnackBar'),
      RegExp(r'last_known_version'),
      RegExp(r'show_update_snackbar\.dart'),
    ];
    final hits = <String>[];
    final dartFiles = Directory('lib')
        .listSync(recursive: true)
        .whereType<File>()
        .where((f) => f.path.endsWith('.dart'));
    for (final file in dartFiles) {
      final lines = file.readAsLinesSync();
      for (var i = 0; i < lines.length; i++) {
        if (forbidden.any((re) => re.hasMatch(lines[i]))) {
          hits.add('${file.path}:${i + 1}: ${lines[i].trim()}');
        }
      }
    }
    expect(hits, isEmpty, reason: hits.join('\n'));
  });
}

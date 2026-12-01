// С matrix 17 `Room.states` — read-only вид (UnmodifiableMapView): запись в
// него из теста падает только в рантайме, и не у того, кто писал. Состояние
// комнаты в тестах меняется через `room.setState(...)`.
//
// ledger:RL-matrix-sdk-upgrade

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('тесты не пишут в room.states напрямую '
      '[AC:RL-matrix-sdk-upgrade/23]', () {
    final write = RegExp(
      r'\.states(\[[^\]]*\])*\s*(\?\?)?=[^=]'
      r'|\.states(\[[^\]]*\])*\s*\?\?='
      r'|\.states(\[[^\]]*\])*\.(remove|clear|addAll|putIfAbsent|update)\(',
    );
    final offenders = <String>[];
    for (final dir in ['test', 'integration_test']) {
      for (final file in Directory(dir).listSync(recursive: true)) {
        if (file is! File || !file.path.endsWith('.dart')) continue;
        if (file.path.endsWith('room_states_readonly_test.dart')) continue;
        final lines = file.readAsLinesSync();
        for (var i = 0; i < lines.length; i++) {
          if (write.hasMatch(lines[i])) {
            offenders.add('${file.path}:${i + 1}: ${lines[i].trim()}');
          }
        }
      }
    }
    expect(offenders, isEmpty, reason: offenders.join('\n'));
  });
}

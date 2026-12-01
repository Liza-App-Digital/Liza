// Точка входа golden-БД для Windows-VM (задача 20 доски updateMatrix):
// `flutter test` в госте нет интерактивного сеанса, поэтому
// `scripts/sdk-upgrade/golden-run-windows.sh` собирает ОДИН exe и запускает его
// дважды через schtasks /it — с GOLDEN_MODE=generate, затем GOLDEN_MODE=open.
// Два процесса, а не один: открытие обязано идти «холодной» сборкой, без
// статики, оставшейся от генерации. Метка завершения — отчёт
// `golden-windows-<mode>-done.json` на golden-server (сам exe после тестов не
// выходит, драйвер гасит его).
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'golden_common.dart';
import 'golden_generate_test.dart' as generate;
import 'golden_open_test.dart' as open;

void main() {
  final mode = Platform.environment['GOLDEN_MODE'] ?? 'open';
  if (mode == 'generate') {
    generate.main();
  } else {
    open.main();
  }
  tearDownAll(
    () => putReport('golden-windows-$mode-done.json', {
      'mode': mode,
      'finished_at': DateTime.now().toUtc().toIso8601String(),
    }),
  );
}

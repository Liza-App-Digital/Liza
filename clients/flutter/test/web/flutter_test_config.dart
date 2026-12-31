import 'dart:async';

/// Минимальный конфиг для браузерных тестов в `test/web/` (без `alchemist`,
/// который использует `LocalFileComparator` из `dart:io` и не компилируется под Web).
Future<void> testExecutable(FutureOr<void> Function() testMain) async {
  await testMain();
}

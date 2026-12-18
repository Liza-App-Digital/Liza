/// Что делать с ошибкой на старте (LABA-3005).
///
/// Экран «не запустилась» и отметка `startup_failure` — только когда упал сам
/// старт. Посторонняя async-ошибка (предпросмотр ссылки, уборка временных
/// файлов) раньше поднимала тот же экран поверх живого запуска и навсегда
/// записывала запуск в сбойные.
class StartupGate {
  StartupGate({
    required this.markFailed,
    required this.markRunning,
    required this.showFailure,
    required this.showSlow,
    required this.report,
  });

  final void Function() markFailed;
  final Future<void> Function() markRunning;
  final void Function() showFailure;
  final void Function() showSlow;
  final void Function(Object error, StackTrace? stack, {required bool fatal})
  report;

  bool guiStarted = false;
  bool failed = false;

  /// Повторить то, что упало: весь старт или только открытие интерфейса.
  Future<void> Function()? retry;

  Future<void> guiShown() async {
    guiStarted = true;
    failed = false;
    await markRunning();
  }

  void bootFailure(Object error, StackTrace? stack) {
    report(error, stack, fatal: !guiStarted);
    if (guiStarted) return;
    failed = true;
    markFailed();
    showFailure();
  }

  void strayError(Object error, StackTrace? stack) =>
      report(error, stack, fatal: false);

  /// Сторож долгого старта. [waitingForActivity] — Android в фоне: интерфейс
  /// там и не должен появляться.
  void slowBoot({required bool waitingForActivity}) {
    if (guiStarted || failed || waitingForActivity) return;
    showSlow();
  }
}

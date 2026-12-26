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
    this.markRecovered,
    this.markInitError,
    required this.showFailure,
    required this.showSlow,
    required this.report,
  });

  final void Function() markFailed;
  final Future<void> Function() markRunning;
  final void Function()? markRecovered;
  final Future<void> Function()? markInitError;
  final void Function() showFailure;
  final void Function() showSlow;
  final void Function(Object error, StackTrace? stack, {required bool fatal})
  report;

  bool guiStarted = false;
  bool failed = false;

  /// Повторить то, что упало: весь старт или только открытие интерфейса.
  Future<void> Function()? retry;

  /// Интерфейс показан. При [hasInitError] показана страница `InitErrorPage`:
  /// клиенты ещё не готовы, отметку `failed` снимать рано — её снимет
  /// успешное восстановление, а не сам факт показа экрана ошибки (P-14).
  Future<void> guiShown({bool hasInitError = false}) async {
    guiStarted = true;
    if (hasInitError) {
      failed = true;
      markFailed();
      if (markInitError != null) {
        await markInitError!();
      } else {
        await markRunning();
      }
      return;
    }
    final wasFailed = failed;
    failed = false;
    await markRunning();
    if (wasFailed) markRecovered?.call();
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

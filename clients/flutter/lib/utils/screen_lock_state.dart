import 'package:flutter/foundation.dart';

/// Зеркало «экран заблокирован» с нативного слоя (macOS: `com.apple.screenIsLocked`
/// / `…Unlocked` через `MacApnsPushPlugin`, канал `onScreenLock`).
///
/// Зачем: на десктопе квитанция «прочитано» уходит и при
/// `AppLifecycleState.inactive` — окно видимо, но не в фокусе (человек реально
/// читает). Заблокированный экран даёт тот же `inactive`, а читать там некому.
/// Пока квитанция была безвредна — телефон получал пуш всё равно. С серверной
/// read-grace (`push.read_grace_ms`, 2026-09-17) квитанция с залоченного Мака
/// глушила бы пуш на iPhone — сообщение осталось бы без единого сигнала.
/// Поэтому `inactive` считается «читаемым» только при разблокированном экране.
///
/// Платформы без нативного зеркала (Windows/Linux/Web) остаются `false` —
/// прежнее поведение.
abstract final class ScreenLockState {
  static final ValueNotifier<bool> locked = ValueNotifier<bool>(false);

  /// Признак сна ОС/экрана (macOS `willSleepNotification` /
  /// `screensDidSleepNotification`): даёт достоверную границу начала сна
  /// для `UiResponsivenessMonitor` (LABA-3370 AC #3).
  static final ValueNotifier<bool> sleeping = ValueNotifier<bool>(false);

  /// Счётчик событий пробуждения системы/экрана (macOS `didWakeNotification` /
  /// `screensDidWakeNotification`): позволяет экрану повтора старта мгновенно
  /// перепроверить Keychain сразу после пробуждения Мака, даже если окно Лизы
  /// оставалось видимым и Flutter не получил `AppLifecycleState.resumed`.
  static final ValueNotifier<int> wakeCounter = ValueNotifier<int>(0);

  static bool get isLocked => locked.value;
  static bool get isSleeping => sleeping.value;

  static void update(bool value) {
    if (locked.value != value) locked.value = value;
  }

  static void notifySleep() {
    if (!sleeping.value) sleeping.value = true;
  }

  static void notifyWake() {
    if (sleeping.value) sleeping.value = false;
    wakeCounter.value++;
  }

  @visibleForTesting
  static void reset() {
    locked.value = false;
    sleeping.value = false;
    wakeCounter.value = 0;
  }
}

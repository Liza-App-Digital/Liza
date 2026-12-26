import 'package:flutter/foundation.dart';

import 'package:matrix/matrix.dart';
import 'package:universal_html/html.dart' as html;

/// Низкоуровневый драйвер Web Notification API (подменяется в host-тестах).
class WebNotificationDriver {
  const WebNotificationDriver({
    required this.isSupported,
    required this.permission,
    required this.requestPermission,
    required this.create,
  });

  final bool Function() isSupported;
  final String? Function() permission;
  final Future<String> Function() requestPermission;
  final void Function(String title, {String? body, String? icon, String? tag})
  create;

  static final WebNotificationDriver browser = WebNotificationDriver(
    isSupported: () => html.Notification.supported,
    permission: () => html.Notification.permission,
    requestPermission: () => html.Notification.requestPermission(),
    create: (title, {body, icon, tag}) {
      html.Notification(title, body: body, icon: icon, tag: tag);
    },
  );
}

/// Безопасный адаптер браузерного `Notification` API (P-01, GlitchTip #2475/#2476).
///
/// В Mobile Safari (обычная вкладка iOS) глобальный объект `Notification`
/// отсутствует вовсе — прямое обращение бросает `ReferenceError`. Кроме того,
/// `requestPermission()` и конструктор могут бросить синхронно или вернуть
/// отклонённый Promise. Ни одна ошибка браузерного API не должна доходить до
/// зоны и ломать чат или звук.
abstract final class WebNotificationAdapter {
  @visibleForTesting
  static WebNotificationDriver driver = WebNotificationDriver.browser;

  @visibleForTesting
  static void resetForTest() => driver = WebNotificationDriver.browser;

  static bool get isSupported {
    try {
      return driver.isSupported();
    } catch (e) {
      Logs().d('[WebNotification] supported check failed: $e');
      return false;
    }
  }

  static String? get permission {
    if (!isSupported) return null;
    try {
      return driver.permission();
    } catch (e) {
      Logs().d('[WebNotification] permission read failed: $e');
      return null;
    }
  }

  /// Запрашивает разрешение, только если API поддерживается и статус `default`.
  /// Ошибки и отклонённые Promise глотает безопасно.
  static Future<String?> requestPermissionIfNeeded() async {
    if (!isSupported) return null;
    final current = permission;
    if (current != null && current != 'default') return current;
    try {
      return await driver.requestPermission();
    } catch (e) {
      Logs().d('[WebNotification] requestPermission failed: $e');
      return null;
    }
  }

  /// Показывает Web-уведомление, только если API поддерживается и разрешение
  /// `granted`. Возвращает `true` при успешном создании.
  static bool show(String title, {String? body, String? icon, String? tag}) {
    if (!isSupported) return false;
    if (permission != 'granted') return false;
    try {
      driver.create(title, body: body, icon: icon, tag: tag);
      return true;
    } catch (e) {
      Logs().d('[WebNotification] show failed: $e');
      return false;
    }
  }
}

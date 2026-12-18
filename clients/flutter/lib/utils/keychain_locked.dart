import 'package:flutter/services.dart';

/// Keychain заблокирован: macOS/iOS отдают `errSecInteractionNotAllowed`
/// (-25308), пока экран заблокирован или Мак только проснулся. Это не поломка
/// хранилища: после разблокировки то же чтение проходит само.
bool isKeychainLockedError(Object? error) {
  if (error is! PlatformException) return false;
  return error.code == 'KeychainLocked' ||
      '${error.code} ${error.message}'.contains('-25308');
}

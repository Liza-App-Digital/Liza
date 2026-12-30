import 'package:flutter/services.dart';

/// Типизированная классификация ошибки доступа к Keychain/secure storage
/// (LABA-3371): отличает временную блокировку ОС (`-25308`), отсутствие ключа
/// (`null` / `errSecItemNotFound`), сбой проверки каталога БД и прочую ошибку
/// хранилища.
enum KeychainErrorKind {
  /// Не является ошибкой Keychain.
  none,

  /// Временная блокировка связки ключей ОС (`errSecInteractionNotAllowed`,
  /// `-25308`) — экран заблокирован или Мак только проснулся.
  locked,

  /// Ключ не найден (`null` при существующей БД) в пределах транзиентного
  /// бюджета повторов.
  missingKey,

  /// Не удалось проверить наличие файлов БД на диске — генерация пароля
  /// запрещена (fail-closed ради сохранности БД).
  storageCheckFailed,

  /// Прочая ошибка `PlatformException` хранилища ключей (например `-34018`).
  storageError,
}

/// Извлекает числовой OSStatus (например `-25308`, `-34018`) из `code`,
/// `message` и `details` без утечки текста или ключей.
String? extractKeychainOsStatus(Object? error) {
  if (error is! PlatformException) return null;
  final source = '${error.code} ${error.message ?? ''} ${error.details ?? ''}';
  return RegExp(r'-\d{4,6}').firstMatch(source)?.group(0);
}

/// Причина `PlatformException`, означающая временную блокировку связки ключей
/// ОС (`-25308` в `code`, `message` или `details`).
bool isExplicitKeychainLockedOsError(Object? error) {
  if (error is! PlatformException) return false;
  final source = '${error.code} ${error.message ?? ''} ${error.details ?? ''}';
  return source.contains('-25308');
}

/// Классифицирует ошибку доступа к связке ключей без утечки секретов.
KeychainErrorKind classifyKeychainError(Object? error) {
  if (error is! PlatformException) return KeychainErrorKind.none;
  if (isExplicitKeychainLockedOsError(error)) {
    return KeychainErrorKind.locked;
  }
  if (error.code == 'KeychainStorageCheckFailed') {
    return KeychainErrorKind.storageCheckFailed;
  }
  if (error.code == 'KeychainLocked') {
    if (error.details == 'key_missing_null') {
      return KeychainErrorKind.missingKey;
    }
    return KeychainErrorKind.locked;
  }
  return KeychainErrorKind.storageError;
}

/// Keychain заблокирован или ожидает повтора чтения ключа: macOS/iOS отдают
/// `errSecInteractionNotAllowed` (-25308), пока экран заблокирован или Мак
/// только проснулся, либо `KeychainLocked` при транзиентном `null`. Это не
/// поломка хранилища: после разблокировки то же чтение проходит само.
bool isKeychainLockedError(Object? error) {
  final kind = classifyKeychainError(error);
  return kind == KeychainErrorKind.locked ||
      kind == KeychainErrorKind.missingKey;
}

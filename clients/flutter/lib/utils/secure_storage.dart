import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// Единственный экземпляр хранилища ключей: опции Android плагин запоминает
/// один раз на движок при первом обращении, поэтому второй экземпляр с
/// другими опциями, обратившийся первым, переопределил бы их для всего процесса.
///
/// Опции закреплены явно — умолчания 10.x у Liza опасны:
/// - `resetOnError`: в 10.x умолчание `true` (в 9.x было `false`) — любая ошибка
///   расшифровки стирает хранилище вместе с паролем БД, а это потеря локальных
///   E2EE-ключей;
/// - шифры Android закреплены на формате 9.x (RSA PKCS1 + AES-CBC): так
///   перешифровки при апгрейде плагина нет, пометка нового шифра не пишется раньше
///   данных, а откат на сборку с 9.2.4 остаётся рабочим. Переход на OAEP/GCM —
///   отдельный выпуск после того, как сборка с 10.x станет минимальной
///   (`RL-secure-storage-migration`);
/// - accessibility входит в поисковый запрос Keychain: смена значения = «не найдено».
/// Опции macOS Data Protection Keychain с доступом `afterFirstUnlock`:
/// читается после первой разблокировки Мака даже при заблокированном экране и
/// сразу после пробуждения — не даёт `-25308` (`errSecInteractionNotAllowed`).
/// Используется для мигрированного ключа БД (`database_password_after_first_unlock`)
/// в `cipher.dart`; старый `database_password` (`unlocked`) остаётся для
/// бесшовного чтения и отката.
const macOsFirstUnlockOptions = MacOsOptions(
  accessibility: KeychainAccessibility.first_unlock,
  usesDataProtectionKeychain: true,
);

const flutterSecureStorage = FlutterSecureStorage(
  iOptions: IOSOptions(accessibility: KeychainAccessibility.first_unlock),
  mOptions: MacOsOptions(
    accessibility: KeychainAccessibility.unlocked,
    usesDataProtectionKeychain: true,
  ),
  // ignore: deprecated_member_use
  aOptions: AndroidOptions(
    resetOnError: false,
    migrateOnAlgorithmChange: true,
    // ignore: deprecated_member_use
    keyCipherAlgorithm: KeyCipherAlgorithm.RSA_ECB_PKCS1Padding,
    // ignore: deprecated_member_use
    storageCipherAlgorithm: StorageCipherAlgorithm.AES_CBC_PKCS7Padding,
  ),
);

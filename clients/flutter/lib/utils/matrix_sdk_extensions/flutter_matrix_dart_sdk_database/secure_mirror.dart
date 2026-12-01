import 'dart:async';
import 'dart:convert';

import 'package:matrix/encryption.dart' show cacheTypes;
import 'package:matrix/matrix.dart';

import 'package:liza/utils/secure_storage.dart';

/// Хранилище ключей в форме, которую принимает `MatrixSdkDatabase.secureStorage`.
typedef SecureStorageRecord = ({
  Future<String?> Function(String key) read,
  Future<void> Function(String key, String value) write,
  Future<void> Function(String key) delete,
});

/// Зеркало сессии в хранилище ключей ОС (FluffyChat PR #3819, matrix ≥14).
///
/// SDK пишет туда токен, olm-аккаунт и кэш SSSS и умеет поднять сессию из
/// зеркала, когда база пуста. Нам это нужно ровно в одном случае: база ушла в
/// карантин, и без зеркала пользователь получил бы экран входа, новое
/// устройство и просьбу ключа восстановления.
///
/// Две поправки к поведению SDK:
/// * SDK не ловит ошибки хранилища: `read` вызывается внутри `Client.init`, и
///   исключение там уходит в `clear(initFailed)` — стирание всей базы. Поэтому
///   ни один метод зеркала не бросает: чтение при сбое — `null`, запись и
///   удаление — лог и дальше.
/// * SDK кладёт зеркало ПОВЕРХ живой базы. Отставшее зеркало (запись не
///   удалась, откат на сборку без зеркала и обратно) подсунуло бы старый
///   olm pickle — повтор одноразовых ключей и «не удалось расшифровать».
///   Поэтому чтение выключено, пока его не включит `LizaSdkDatabase.getClient`
///   для пустой базы.
class SecureSessionMirror {
  SecureSessionMirror(
    this._backend, {
    this.timeout = const Duration(seconds: 5),
  });

  /// Хранилище приложения (`first_unlock`, как у пароля базы).
  factory SecureSessionMirror.platform() => SecureSessionMirror((
    read: (key) => flutterSecureStorage.read(key: key),
    write: (key, value) => flutterSecureStorage.write(key: key, value: value),
    delete: (key) => flutterSecureStorage.delete(key: key),
  ));

  final SecureStorageRecord _backend;
  final Duration timeout;

  /// Читать ли зеркало. Включает только `LizaSdkDatabase.getClient`.
  bool readsEnabled = false;

  SecureStorageRecord get forSdk => (read: read, write: write, delete: delete);

  Future<String?> read(String key) async {
    if (!readsEnabled) return null;
    try {
      final value = await _backend.read(key).timeout(timeout);
      if (value == null || _isValid(key, value)) return value;
      Logs().w('[secure-mirror] read_invalid key=${_kind(key)}');
      return null;
    } catch (e) {
      Logs().w('[secure-mirror] read_failed key=${_kind(key)}', e);
      return null;
    }
  }

  Future<void> write(String key, String value) async {
    try {
      await _backend.write(key, value).timeout(timeout);
    } catch (e) {
      Logs().w('[secure-mirror] write_failed key=${_kind(key)}', e);
    }
  }

  /// Один повтор: несработавшее удаление при выходе оставило бы токен в
  /// хранилище ключей.
  Future<void> delete(String key) async {
    for (var attempt = 1; attempt <= 2; attempt++) {
      try {
        await _backend.delete(key).timeout(timeout);
        return;
      } catch (e) {
        if (attempt == 2) {
          Logs().w('[secure-mirror] delete_failed key=${_kind(key)}', e);
        }
      }
    }
  }

  /// Все ключи зеркала клиента [name] — для чистки при явном выходе.
  static List<String> keysFor(String name) => [
    'client_data_$name',
    'olm_account_$name',
    for (final type in cacheTypes) 'ssss_cache_${name}_$type',
  ];

  /// SDK декодирует эти значения без проверки: битый JSON бросил бы внутри
  /// `Client.init` и через `clear(initFailed)` стёр базу.
  static bool _isValid(String key, String value) {
    if (key.startsWith('olm_account_')) return value.isNotEmpty;
    final Object? decoded;
    try {
      decoded = jsonDecode(value);
    } catch (_) {
      return false;
    }
    if (decoded is! Map) return false;
    if (key.startsWith('client_data_')) {
      return decoded.values.every((v) => v is String);
    }
    return true;
  }

  /// В лог — только вид ключа: имя клиента и тип секрета не нужны.
  static String _kind(String key) {
    for (final kind in const ['client_data', 'olm_account', 'ssss_cache']) {
      if (key.startsWith(kind)) return kind;
    }
    return 'other';
  }
}

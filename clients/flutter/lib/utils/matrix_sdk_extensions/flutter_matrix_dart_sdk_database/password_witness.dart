import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:matrix/matrix.dart';

/// Свидетель пароля БД: файл рядом с БД, который переживает недоступность
/// Keychain/Keystore. Хранит соль и хэш пароля (не сам пароль), поэтому читается
/// без секретного хранилища и ничего не раскрывает.
///
/// Только диагностика: на его основании поведение не меняется. Он отличает
/// «пароль БЫЛ, а чтение вернуло null» (сбой хранилища, например после апгрейда
/// плагина) от «первый запуск» — для телеметрии перед регенерацией пароля.
/// Файл лежит в каталоге данных приложения (не в iCloud/Android-бэкапе), поэтому
/// умирает вместе с данными, а не переносится на другое устройство.
const String passwordWitnessFileName = 'liza_dbpw.witness';

/// Хэш пароля с солью (sha256, hex).
String passwordWitnessHash(String password, String salt) =>
    sha256.convert(utf8.encode('$salt:$password')).toString();

File _witnessFile(String dir) => File('$dir/$passwordWitnessFileName');

/// Записать свидетеля, если его нет или он не совпадает с паролем. Запись
/// атомарна (tmp + rename): им пользуются основной и фоновые изоляты.
/// Никогда не бросает.
Future<void> recordPasswordWitness(String dir, String password) async {
  try {
    final f = _witnessFile(dir);
    if (await f.exists()) {
      final parts = (await f.readAsString()).trim().split(':');
      if (parts.length == 2 &&
          parts[1] == passwordWitnessHash(password, parts[0])) {
        return;
      }
    }
    final rng = Random.secure();
    final salt = base64UrlEncode(
      List<int>.generate(12, (_) => rng.nextInt(256)),
    );
    final tmp = File('${f.path}.tmp');
    await tmp.writeAsString(
      '$salt:${passwordWitnessHash(password, salt)}',
      flush: true,
    );
    await tmp.rename(f.path);
  } catch (e) {
    Logs().w('DB password witness: write failed', e);
  }
}

/// Есть ли свидетель (пароль БД когда-то успешно читался на этом устройстве).
/// Никогда не бросает.
Future<bool> passwordWitnessExists(String dir) async {
  try {
    return await _witnessFile(dir).exists();
  } catch (_) {
    return false;
  }
}

/// Минимальный разнос между запусками, которые засчитываются в счётчики
/// «подряд»: крэш-луп из нескольких быстрых перезапусков — один сбой, а не три.
const Duration launchCountMinGap = Duration(minutes: 10);

/// Новое значение счётчика запусков подряд. [lastMs] — время прошлого учтённого
/// запуска; внутри [minGap] счёт не растёт.
int nextLaunchCount({
  required int current,
  required int? lastMs,
  required int nowMs,
  Duration minGap = launchCountMinGap,
}) {
  if (current <= 0 || lastMs == null) return current + 1;
  return nowMs - lastMs >= minGap.inMilliseconds ? current + 1 : current;
}

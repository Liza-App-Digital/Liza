/// Вычистка журнала перед удалённой выгрузкой (спека
/// 2026-11-26-remote-device-logs-design). Чистая функция: гоняется в
/// `Isolate.run`.
///
/// Matrix ID и room ID остаются — без них журнал бесполезен для разбора, а
/// сервер и так знает пользователя. Уходят значения по чувствительным именам
/// полей (и в JSON `"k": "v"`, и в `toString()` словаря Dart `k: v` — так SDK
/// печатает расшифрованный `m.room_key` с `session_key`), токены, значения
/// query-параметров, телефоны, email, ключ восстановления, JWT, названия чатов.
library;

const redacted = '<…>';

const _sensitiveKeys = <String>[
  'session_key',
  'access_token',
  'refresh_token',
  'login_token',
  'id_token',
  'token',
  'password',
  'new_password',
  'passphrase',
  'recovery_key',
  'private_key',
  'secret',
  'pickle',
  'ciphertext',
  'key',
  'k',
  'iv',
  'mac',
  'hashes',
  'body',
  'formatted_body',
  'name',
  'displayname',
  'topic',
  'phone',
  'msisdn',
  'email',
  'address',
  'code',
  'otp',
  'sms_code',
  'invoice_ref',
];

/// Значение без кавычек — до следующего поля словаря (`, имя:`), скобки,
/// `&` или конца строки: в `toString()` словаря Dart текст сообщения с
/// пробелами и запятыми не взят в кавычки.
const _unquoted =
    '(?:(?!,\\s?["\']?[A-Za-z_][\\w.\\-]*["\']?\\s?[:=])[^}\\]\\n&]){1,4096}';

final _keyValue = RegExp(
  '(["\']?)\\b(${_sensitiveKeys.join('|')})\\1(\\s*[:=]\\s*)'
  '("(?:[^"\\\\\\n]|\\\\.){0,4096}"|\'[^\'\\n]{0,4096}\'|$_unquoted)',
  caseSensitive: false,
);
final _bearer = RegExp(
  r'\b(Bearer|Basic)\s+[\x21-\x7e]+',
  caseSensitive: false,
);
final _matrixToken = RegExp(r'\b(syt|syr|mct)_[A-Za-z0-9_\-]{4,}');
final _jwt = RegExp(
  r'\beyJ[A-Za-z0-9_\-]{5,}\.[A-Za-z0-9_\-]{5,}\.[A-Za-z0-9_\-]*',
);
final _query = RegExp(r'([?&][A-Za-z0-9_.\-]{1,64}=)[^&\s)"\x27#]+');
final _email = RegExp(
  r'[A-Za-z0-9._%+\-]{1,64}@[A-Za-z0-9\-]{1,63}(\.[A-Za-z0-9\-]{1,63})*\.[A-Za-z]{2,24}\b',
);

/// Российский номер (+7/7/8 и 10 цифр) и любой с «+». Метки времени в
/// миллисекундах (13 цифр, начинаются с 1) не задеваем.
final _phone = RegExp(
  r'(?<![\w:./\-])(?:\+7|7|8)[\s(\-]{0,2}\d{3}[\s)\-]{0,2}\d{3}[\s\-]?\d{2}[\s\-]?\d{2}(?![\w:])'
  r'|(?<![\w:./\-])\+\d(?:[\s()\-]{0,2}\d){9,14}(?![\w:])',
);
final _recoveryKey = RegExp(
  r'\bE[sS][1-9A-HJ-NP-Za-km-z]{2}(\s?[1-9A-HJ-NP-Za-km-z]{4}){11}\b',
);
final _forgetRoom = RegExp(r'(Forget room )[^\n]*');

/// Строка журнала без секретов и персональных данных (кроме Matrix ID).
String redactLog(String text) {
  var out = text.replaceAllMapped(_bearer, (m) => '${m[1]} $redacted');
  out = out.replaceAll(_matrixToken, redacted);
  out = out.replaceAll(_jwt, redacted);
  out = out.replaceAll(_recoveryKey, redacted);
  out = out.replaceAllMapped(
    _keyValue,
    (m) => '${m[1]}${m[2]}${m[1]}${m[3]}$redacted',
  );
  out = out.replaceAllMapped(_query, (m) => '${m[1]}$redacted');
  out = out.replaceAll(_email, redacted);
  out = out.replaceAll(_phone, redacted);
  out = out.replaceAllMapped(_forgetRoom, (m) => '${m[1]}$redacted');
  return out;
}

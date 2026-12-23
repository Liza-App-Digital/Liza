import 'dart:ui';

import 'package:liza/utils/phone_country_patterns.dart';

/// Телефонный код страны и разумная длина национального номера.
///
/// Список нужен, чтобы подставить префикс и выбрать страну для маски ввода —
/// человек всегда может стереть подставленный код и вписать свой.
///
/// Раскладку национальной части (какими группами идут цифры) считает не этот
/// список, а `phone_numbers_parser` в [PhoneInputFormatter]: он чистый Dart и
/// потому работает в том числе на web, в отличие от libphonenumber с его
/// нативными биндингами на шесть платформ.
class PhoneCountry {
  const PhoneCountry({
    required this.isoCode,
    required this.dialCode,
    required this.example,
  });

  /// ISO 3166-1 alpha-2, как в `Locale.countryCode`.
  final String isoCode;

  /// Телефонный код без `+` (`7`, `1`, `380`).
  final String dialCode;

  /// Образец национальной части — идёт в плейсхолдер поля.
  final String example;

  String get prefix => '+$dialCode';
}

/// Страна по умолчанию, когда регион устройства неизвестен или не в списке.
const kDefaultPhoneCountry = PhoneCountry(
  isoCode: 'RU',
  dialCode: '7',
  example: '999 123-45-67',
);

/// Страны, откуда реально приходят пользователи Liza, плюс крупные соседи.
/// Список намеренно короткий: он влияет только на автоподстановку префикса.
const kPhoneCountries = <PhoneCountry>[
  kDefaultPhoneCountry,
  PhoneCountry(isoCode: 'KZ', dialCode: '7', example: '701 123-45-67'),
  PhoneCountry(isoCode: 'BY', dialCode: '375', example: '29 123-45-67'),
  PhoneCountry(isoCode: 'UA', dialCode: '380', example: '50 123-45-67'),
  PhoneCountry(isoCode: 'UZ', dialCode: '998', example: '90 123-45-67'),
  PhoneCountry(isoCode: 'KG', dialCode: '996', example: '700 123-456'),
  PhoneCountry(isoCode: 'AM', dialCode: '374', example: '77 123-456'),
  PhoneCountry(isoCode: 'GE', dialCode: '995', example: '555 12-34-56'),
  PhoneCountry(isoCode: 'AZ', dialCode: '994', example: '40 123-45-67'),
  PhoneCountry(isoCode: 'MD', dialCode: '373', example: '60 123-456'),
  PhoneCountry(isoCode: 'TJ', dialCode: '992', example: '90 123-4567'),
  PhoneCountry(isoCode: 'TM', dialCode: '993', example: '65 12-34-56'),
  PhoneCountry(isoCode: 'TR', dialCode: '90', example: '532 123 45 67'),
  PhoneCountry(isoCode: 'AE', dialCode: '971', example: '50 123 4567'),
  PhoneCountry(isoCode: 'IL', dialCode: '972', example: '50 123 4567'),
  PhoneCountry(isoCode: 'RS', dialCode: '381', example: '60 123 4567'),
  PhoneCountry(isoCode: 'ME', dialCode: '382', example: '67 123 456'),
  PhoneCountry(isoCode: 'CY', dialCode: '357', example: '96 123456'),
  PhoneCountry(isoCode: 'DE', dialCode: '49', example: '151 12345678'),
  PhoneCountry(isoCode: 'FR', dialCode: '33', example: '6 12 34 56 78'),
  PhoneCountry(isoCode: 'ES', dialCode: '34', example: '612 34 56 78'),
  PhoneCountry(isoCode: 'IT', dialCode: '39', example: '312 345 6789'),
  PhoneCountry(isoCode: 'PL', dialCode: '48', example: '512 345 678'),
  PhoneCountry(isoCode: 'CZ', dialCode: '420', example: '601 123 456'),
  PhoneCountry(isoCode: 'NL', dialCode: '31', example: '6 12345678'),
  PhoneCountry(isoCode: 'PT', dialCode: '351', example: '912 345 678'),
  PhoneCountry(isoCode: 'GB', dialCode: '44', example: '7400 123456'),
  PhoneCountry(isoCode: 'US', dialCode: '1', example: '201 555-0123'),
  PhoneCountry(isoCode: 'CA', dialCode: '1', example: '204 555-0123'),
  PhoneCountry(isoCode: 'TH', dialCode: '66', example: '81 234 5678'),
  PhoneCountry(isoCode: 'VN', dialCode: '84', example: '91 234 56 78'),
  PhoneCountry(isoCode: 'IN', dialCode: '91', example: '81234 56789'),
  PhoneCountry(isoCode: 'CN', dialCode: '86', example: '131 2345 6789'),
];

/// Страна по НАБРАННОМУ человеком номеру: самый длинный подошедший код.
///
/// Длинные коды проверяются раньше коротких — иначе `+375` (Беларусь)
/// определялся бы по первой цифре как `+3`, которого в справочнике нет, а
/// `+1` перебивал бы всё, что с него начинается. Коды-двойники (`+7` у России
/// и Казахстана, `+1` у США и Канады) разрешаются первым в списке: маска у них
/// всё равно одна.
PhoneCountry? phoneCountryByDialPrefix(String raw) {
  final digits = raw.replaceAll(RegExp(r'\D'), '');
  if (digits.isEmpty) return null;
  PhoneCountry? best;
  for (final country in kPhoneCountries) {
    if (!digits.startsWith(country.dialCode)) continue;
    if (best == null || country.dialCode.length > best.dialCode.length) {
      best = country;
    }
  }
  return best;
}

/// Поиск по ISO-коду региона (регистр не важен).
PhoneCountry? phoneCountryByIso(String? isoCode) {
  if (isoCode == null || isoCode.isEmpty) return null;
  final upper = isoCode.toUpperCase();
  for (final country in kPhoneCountries) {
    if (country.isoCode == upper) return country;
  }
  return null;
}

/// Страна из системной локали устройства — мгновенно и без сети.
///
/// `PlatformDispatcher.locale` даёт регион, выбранный в системе
/// (`ru_RU`, `en_US`); на вебе он приходит из `navigator.language`.
PhoneCountry phoneCountryFromLocale([Locale? locale]) {
  final resolved = locale ?? PlatformDispatcher.instance.locale;
  return phoneCountryByIso(resolved.countryCode) ?? kDefaultPhoneCountry;
}

/// Код страны в начале номера, либо `null` — зеркало серверного
/// `country_code()` (`servers/auth-proxy/app/phone_e164.py`).
///
/// Жадно: сначала трёхзначный код, потом двузначный, потом однозначный —
/// иначе `380` (Украина) распался бы на `3`, которого не существует.
///
/// Источник данных — зеркальная таблица [kPhoneCountryDigitBounds], которую
/// автотест сверяет напрямую с `servers/auth-proxy/app/phone_e164.py`.
String? phoneDialCodeOf(String digits) {
  for (final length in const [3, 2, 1]) {
    if (digits.length < length) continue;
    final candidate = digits.substring(0, length);
    if (kPhoneCountryDigitBounds.containsKey(candidate)) return candidate;
  }
  return null;
}

String? _dialCodeOf(String digits) {
  for (final length in const [3, 2, 1]) {
    if (digits.length <= length) continue;
    final candidate = digits.substring(0, length);
    if (kPhoneCountryDigitBounds.containsKey(candidate)) return candidate;
  }
  return null;
}

final _invisibleMarksRe = RegExp(
  r'[\u200B-\u200F\u202A-\u202E\u2066-\u2069\uFEFF]',
);
final _telUriRe = RegExp(r'^tel:\s*', caseSensitive: false);
final _extensionRe = RegExp(
  r'(?:(?:\s*(?:доб\.?|вн\.?|ext\.?|extension)\s*|\s+[xх]\s*|\s*[;,#]\s*)\d.*)$',
  caseSensitive: false,
);

/// Убирает невидимые BiDi-метки, префикс `tel:` и явный хвост добавочного
/// (`доб. 123`, `ext. 42`, `;123`). Сырые цифры без маркера не трогает.
String stripPhoneNoiseAndExtension(String raw) {
  var text = raw.replaceAll(_invisibleMarksRe, '').trim();
  text = text.replaceFirst(_telUriRe, '').trim();
  return text.replaceFirst(_extensionRe, '').trim();
}

bool _matchesCountryPlan(String code, String digits) {
  if (digits.length < kPhoneMinDigits || digits.length > kPhoneMaxDigits) {
    return false;
  }
  final bounds = kPhoneCountryDigitBounds[code];
  if (bounds == null) return false;
  final (minDigits, maxDigits) = bounds;
  if (digits.length < minDigits || digits.length > maxDigits) {
    return false;
  }
  final nsn = digits.substring(code.length);
  return matchesPhoneCountryPattern(code, nsn);
}

/// Приведение введённого номера к E.164 (`+` и только цифры).
///
/// Зеркало серверного `normalize_phone_e164` (`servers/auth-proxy/app/phone_e164.py`):
/// [kPhoneMinDigits]–[kPhoneMaxDigits] цифр, существующий код страны,
/// допустимая длина для страны, совпадение с планом нумерации ITU-T /
/// libphonenumber и исключение служебных номеров без SMS (8-800/1-800 и т.п.).
/// Нижняя граница 10 — валидатор Keycloak `payform2` (LABA-2527).
String? normalizeToE164(String raw) {
  final text = stripPhoneNoiseAndExtension(raw);
  if (text.isEmpty) return null;

  var hasPlus = text.startsWith('+');
  var digits = text.replaceAll(RegExp(r'\D'), '');
  if (digits.isEmpty) return null;

  // `00` — международный префикс набора (европейский аналог `+`). Снимаем
  // только при ЯВНОМ признаке международного набора, иначе съели бы ведущие
  // нули национального номера.
  if (!hasPlus && digits.startsWith('00')) {
    digits = digits.substring(2);
    hasPlus = true;
  }
  if (!hasPlus) {
    if (digits.length == 11 && digits[0] == '8') {
      digits = '7${digits.substring(1)}';
    } else if (digits.length == 10 && digits[0] == '9') {
      digits = '7$digits';
    }
  }

  final code = _dialCodeOf(digits);
  if (code == null) return null;

  if (_matchesCountryPlan(code, digits)) {
    return '+$digits';
  }

  // Международный транковый префикс после кода страны (`+49 0151…`,
  // `+44 07400…`, `+380 050…`, `+7 8915…`). Для стран без транкового
  // префикса (например, Италия `+39 02…`) не применяется.
  final trunk = kPhoneCountryTrunkPrefixes[code];
  if (trunk != null) {
    final nsn = digits.substring(code.length);
    if (nsn.startsWith(trunk)) {
      final candidate = '$code${nsn.substring(trunk.length)}';
      if (_matchesCountryPlan(code, candidate)) {
        return '+$candidate';
      }
    }
  }

  return null;
}

/// Нижняя граница длины номера (цифры вместе с кодом страны).
///
/// Зеркало серверного `_MIN_DIGITS` (`servers/auth-proxy/app/phone_e164.py`)
/// и, через него, валидатора атрибута `phone` realm'а Keycloak `payform2`
/// (`length min 10 / max 16`, одинаково на dev и prod). Номер короче
/// аккаунтом не станет: при прежней границе 8 он доходил до `/complete`,
/// оставлял сироту в Synapse и получал «Сервис авторизации недоступен»
/// (LABA-2527). Граница ЧУЖАЯ — при смене валидатора realm'а двигать
/// синхронно с сервером; страж `RL-auth-phone-min-length-keycloak` читает
/// обе константы и краснеет при расхождении.
const kPhoneMinDigits = 10;

/// Верхняя граница — сама E.164.
const kPhoneMaxDigits = 15;

/// Допустимая общая длина номера (код страны + абонентская часть) по
/// метаданным ITU-T / libphonenumber, зеркало серверного
/// `_COUNTRY_DIGIT_BOUNDS` (`servers/auth-proxy/app/phone_e164.py`).
/// Синхронность обеих таблиц проверяет `login_entry_phone_min_length_test`.
const kPhoneCountryDigitBounds = <String, (int, int)>{
  // Однозначные
  '1': (11, 11), '7': (11, 11),
  // Двузначные
  '20': (10, 12), '27': (7, 11), '30': (12, 12), '31': (11, 13),
  '32': (10, 11), '33': (11, 11), '34': (11, 11), '36': (10, 11),
  '39': (8, 14), '40': (8, 11), '41': (11, 11), '43': (6, 15),
  '44': (11, 12), '45': (10, 10), '46': (9, 11), '47': (10, 10),
  '48': (9, 11), '49': (7, 15), '51': (10, 11), '52': (12, 12),
  '53': (8, 12), '54': (12, 13), '55': (12, 13), '56': (11, 11),
  '57': (10, 12), '58': (12, 12), '60': (10, 12), '61': (11, 11),
  '62': (9, 14), '63': (8, 12), '64': (10, 12), '65': (10, 10),
  '66': (10, 11), '81': (11, 12), '82': (7, 13), '84': (11, 12),
  '86': (9, 13), '90': (12, 12), '91': (12, 12), '92': (11, 12),
  '93': (11, 11), '94': (11, 11), '95': (8, 12), '98': (8, 12),
  // Трёхзначные
  '211': (12, 12), '212': (12, 12), '213': (11, 12), '216': (11, 11),
  '218': (12, 12), '220': (10, 12), '221': (12, 12), '222': (11, 11),
  '223': (11, 11), '224': (11, 12), '225': (13, 13), '226': (11, 11),
  '227': (11, 11), '228': (11, 11), '229': (13, 13), '230': (10, 11),
  '231': (10, 12), '232': (11, 11), '233': (12, 12), '234': (13, 13),
  '235': (11, 11), '236': (11, 11), '237': (12, 12), '238': (10, 10),
  '239': (10, 10), '240': (12, 12), '241': (10, 11), '242': (12, 12),
  '243': (10, 13), '244': (12, 12), '245': (10, 12), '246': (10, 10),
  '248': (10, 10), '249': (12, 12), '250': (11, 12), '251': (12, 12),
  '252': (9, 12), '253': (11, 11), '254': (10, 12), '255': (12, 12),
  '256': (12, 12), '257': (11, 11), '258': (11, 12), '260': (12, 12),
  '261': (12, 12), '262': (12, 12), '263': (12, 13), '264': (11, 12),
  '265': (10, 12), '266': (11, 11), '267': (10, 11), '268': (11, 11),
  '269': (10, 10), '290': (7, 8), '291': (10, 10), '297': (10, 10),
  '298': (9, 9), '299': (9, 9), '350': (11, 11), '351': (12, 12),
  '352': (7, 14), '353': (10, 13), '354': (10, 12), '355': (11, 12),
  '356': (11, 11), '357': (11, 11), '358': (8, 13), '359': (9, 12),
  '370': (11, 11), '371': (11, 11), '372': (10, 11), '373': (11, 11),
  '374': (11, 11), '375': (12, 12), '376': (9, 12), '377': (11, 12),
  '378': (11, 13), '380': (12, 12), '381': (10, 15), '382': (11, 11),
  '383': (11, 15), '385': (11, 12), '386': (11, 11), '387': (11, 12),
  '389': (11, 11), '420': (12, 12), '421': (9, 12), '423': (10, 12),
  '500': (8, 8), '501': (10, 10), '502': (11, 11), '503': (11, 11),
  '504': (11, 11), '505': (11, 11), '506': (11, 11), '507': (10, 11),
  '508': (9, 12), '509': (11, 11), '590': (12, 12), '591': (11, 11),
  '592': (10, 10), '593': (11, 12), '594': (12, 12), '595': (10, 12),
  '596': (12, 12), '597': (9, 10), '598': (11, 11), '599': (10, 11),
  '670': (10, 11), '672': (9, 9), '673': (10, 10), '674': (10, 10),
  '675': (10, 11), '676': (8, 10), '677': (8, 10), '678': (8, 10),
  '679': (10, 10), '680': (10, 10), '681': (9, 9), '682': (8, 8),
  '683': (7, 10), '685': (8, 13), '686': (8, 11), '687': (9, 9),
  '688': (8, 10), '689': (11, 11), '690': (7, 10), '691': (10, 10),
  '692': (10, 10), '850': (11, 13), '852': (11, 11), '853': (11, 11),
  '855': (11, 12), '856': (11, 13), '880': (9, 13), '886': (11, 14),
  '960': (10, 10), '961': (10, 11), '962': (11, 12), '963': (11, 12),
  '964': (11, 13), '965': (11, 11), '966': (12, 12), '967': (10, 12),
  '968': (11, 11), '970': (11, 12), '971': (11, 12), '972': (11, 15),
  '973': (11, 11), '974': (11, 11), '975': (10, 11), '976': (11, 13),
  '977': (11, 13), '992': (12, 12), '993': (11, 11), '994': (12, 12),
  '995': (12, 12), '996': (12, 12), '998': (12, 12),
};

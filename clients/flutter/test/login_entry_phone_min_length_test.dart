// ledger:RL-auth-phone-min-length-keycloak
// AC:RL-auth-phone-min-length-keycloak/2 AC:RL-auth-phone-min-length-keycloak/3
// AC:RL-auth-phone-min-length-keycloak/4
//
// LABA-2527: нижняя граница длины номера у клиента, auth-proxy и Keycloak
// realm `payform2` (User Profile `phone`: min 10) — одна и та же. Номер,
// который аккаунтом не станет, отсекается на первом экране: без SMS, без
// сироты в Synapse, без ложного «Сервис авторизации недоступен» на шаге кода.
//
// Ассерты идут по РЕАЛЬНОМУ `normalizeToE164` и РЕАЛЬНОМУ виджету
// `LoginEntryActions`; литералы длин те же, что в серверном
// `tests/test_phone_e164.py::test_min_length_is_keycloak_boundary`.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/homeserver_picker/login_entry_actions.dart';
import 'package:liza/utils/phone_country.dart';
import 'package:liza/utils/phone_country_patterns.dart';

void main() {
  Widget wrap(Widget child) => MaterialApp(
    localizationsDelegates: L10n.localizationsDelegates,
    supportedLocales: L10n.supportedLocales,
    locale: const Locale('ru'),
    home: Scaffold(body: child),
  );

  group('AC-2 — граница длины: те же литералы, что на сервере', () {
    test('8 и 9 цифр — отказ, 10 и 15 — принимаются, 16 — отказ', () {
      // Код страны существует, отказ на 8/9/16 — по глобальной границе,
      // а для 15 цифр берём +49 (Германия реально допускает 15 цифр).
      expect(normalizeToE164('+63118833'), isNull); // 8 — номер из тикета
      expect(normalizeToE164('+631188331'), isNull); // 9
      expect(normalizeToE164('+6382123456'), '+6382123456'); // 10 (PH 10-digit)
      expect(normalizeToE164('+491511234567890'), '+491511234567890'); // 15
      expect(normalizeToE164('+4915112345678901'), isNull); // 16
    });

    test('невозможная длина для конкретной страны отсекается как на сервере', () {
      expect(normalizeToE164('+232342342323423'), isNull); // SL (+232): 11
      expect(normalizeToE164('+621234567892738'), isNull); // ID (+62): max 14
      expect(normalizeToE164('+631188331234567'), isNull); // PH (+63): max 12
      expect(normalizeToE164('+79991234567890'), isNull); // RU/KZ (+7): 11
      expect(normalizeToE164('+7999123456'), isNull); // RU/KZ (+7): 11
      expect(normalizeToE164('+120155501234'), isNull); // US/CA (+1): 11
      expect(normalizeToE164('+232 76 123456'), '+23276123456');
      expect(normalizeToE164('+62 812 3456 2738'), '+6281234562738');
    });

    test('реальные короткие страны отсекаются осознанно, Дания — нет', () {
      // Фареры (+298) и о. Вознесения (+247) — живые 9-значные E.164, но
      // realm Keycloak такой `phone` не примет: отказ на входе честнее
      // отказа после SMS. Дания (+45, 10 цифр) — контроль границы.
      expect(normalizeToE164('+298 123456'), isNull);
      expect(normalizeToE164('+247 123456'), isNull);
      expect(normalizeToE164('+45 20123456'), '+4520123456');
    });
  });

  test('AC-3 — kPhoneMinDigits равен серверному _MIN_DIGITS', () {
    // Единственный страж рассинхрона зеркала: константы живут в двух
    // кодовых базах без общего источника, и до LABA-2527 сдвиг одной из
    // них не краснел нигде. Тест читает серверный модуль с диска — тот же
    // приём, что чтение intl_ru.arb в соседних тестах.
    final server = File('../../servers/auth-proxy/app/phone_e164.py');
    expect(server.existsSync(), isTrue, reason: 'нет ${server.path}');
    final source = server.readAsStringSync();
    final min = RegExp(
      r'^_MIN_DIGITS = (\d+)$',
      multiLine: true,
    ).firstMatch(source);
    final max = RegExp(
      r'^_MAX_DIGITS = (\d+)$',
      multiLine: true,
    ).firstMatch(source);
    expect(min, isNotNull, reason: '_MIN_DIGITS не найден в phone_e164.py');
    expect(max, isNotNull, reason: '_MAX_DIGITS не найден в phone_e164.py');
    expect(kPhoneMinDigits, int.parse(min!.group(1)!));
    expect(kPhoneMaxDigits, int.parse(max!.group(1)!));
    // Сама граница: 10 — валидатор `phone` realm'а payform2.
    expect(kPhoneMinDigits, 10);

    // Таблица допустимой длины по странам обязана совпадать с серверной
    // `_COUNTRY_DIGIT_BOUNDS` построчно и без расхождений.
    final boundsBlock = RegExp(
      r'_COUNTRY_DIGIT_BOUNDS\b[^{]*\{([\s\S]*?)\n\}',
    ).firstMatch(source);
    expect(boundsBlock, isNotNull, reason: '_COUNTRY_DIGIT_BOUNDS не найден');
    final serverBounds = <String, (int, int)>{};
    for (final m in RegExp(
      r'"(\d+)":\s*\((\d+),\s*(\d+)\)',
    ).allMatches(boundsBlock!.group(1)!)) {
      serverBounds[m.group(1)!] = (
        int.parse(m.group(2)!),
        int.parse(m.group(3)!),
      );
    }
    expect(serverBounds.length, greaterThanOrEqualTo(200));
    expect(kPhoneCountryDigitBounds, equals(serverBounds));

    // Зеркало планов нумерации, служебных исключений и транковых префиксов
    // также обязано построчно совпадать с `phone_e164_patterns.py`.
    final patternsFile = File(
      '../../servers/auth-proxy/app/phone_e164_patterns.py',
    );
    expect(patternsFile.existsSync(), isTrue, reason: 'нет ${patternsFile.path}');
    final patternsSource = patternsFile.readAsStringSync();

    Map<String, String> parsePyDict(String name) {
      final block = RegExp(
        '^$name:\\s*Dict[^=]+=\\s*\\{([\\s\\S]*?)\\r?\\n\\}',
        multiLine: true,
      ).firstMatch(patternsSource);
      expect(block, isNotNull, reason: '$name не найден');
      final out = <String, String>{};
      for (final m in RegExp(
        r'"(\d+)":\s*r?"([^"]*)"',
      ).allMatches(block!.group(1)!)) {
        out[m.group(1)!] = m.group(2)!;
      }
      return out;
    }

    expect(
      kPhoneCountryGeneralPatterns,
      equals(parsePyDict('COUNTRY_GENERAL_PATTERNS')),
    );
    expect(
      kPhoneCountryNonSubscriberPatterns,
      equals(parsePyDict('COUNTRY_NON_SUBSCRIBER_PATTERNS')),
    );
    expect(
      kPhoneCountryTrunkPrefixes,
      equals(parsePyDict('COUNTRY_TRUNK_PREFIXES')),
    );
  });

  testWidgets('AC-4 — 8-значный номер из тикета не уходит с первого экрана', (
    tester,
  ) async {
    var submitted = 0;
    await tester.pumpWidget(
      wrap(
        LoginEntryActions(
          isLoading: false,
          onRegister: () {},
          onSignIn: () {},
          onSubmitPhone: (_) => submitted++,
          initialCountry: kDefaultPhoneCountry,
        ),
      ),
    );
    await tester.pumpAndSettle();

    for (final short in const ['+63 11 8833', '+298 123456']) {
      await tester.enterText(find.byType(TextField), short);
      await tester.pumpAndSettle();

      // Кнопка активна (порог `_isComplete` остаётся 8 — дизайн
      // LABA-2531: отказ текстом по нажатию, а не серой кнопкой).
      final button = tester.widget<ElevatedButton>(find.byType(ElevatedButton));
      expect(button.onPressed, isNotNull, reason: short);

      await tester.tap(find.byType(ElevatedButton));
      await tester.pumpAndSettle();

      expect(submitted, 0, reason: '$short ушёл на шаг кода');
      expect(
        find.text('Введите корректный номер телефона'),
        findsOneWidget,
        reason: short,
      );
    }

    // Контроль: 10-значный номер проходит ровно один раз.
    await tester.enterText(find.byType(TextField), '+45 20123456');
    await tester.pumpAndSettle();
    expect(find.text('Введите корректный номер телефона'), findsNothing);
    await tester.tap(find.byType(ElevatedButton));
    await tester.pumpAndSettle();
    expect(submitted, 1);
    expect(tester.takeException(), isNull);
  });
}

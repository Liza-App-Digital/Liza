// ledger:RL-web-ios-auth-keyboard — ввод телефона и кода на iOS Safari Web не
// требует 3–4 тапов для открытия клавиатуры и не падает на Notification.
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/homeserver_picker/login_entry_actions.dart';
import 'package:liza/utils/phone_country.dart';
import 'package:liza/utils/phone_country_resolver.dart';
import 'package:liza/utils/web_ios_keyboard_fix.dart';

class _DelayedCountryResolver implements PhoneCountryResolver {
  _DelayedCountryResolver(this.completer);
  final Completer<PhoneCountry?> completer;

  @override
  Future<PhoneCountry?> resolveByIp() => completer.future;
}

void main() {
  test(
    'AC:RL-web-ios-auth-keyboard/1 — программный автофокус отключён только на iOS Web',
    () {
      expect(
        shouldAutofocusAuthInput(isWeb: true, platform: TargetPlatform.iOS),
        isFalse,
      );
      expect(
        shouldAutofocusAuthInput(isWeb: false, platform: TargetPlatform.iOS),
        isTrue,
      );
      expect(
        shouldAutofocusAuthInput(isWeb: true, platform: TargetPlatform.macOS),
        isTrue,
      );
      expect(
        shouldAutofocusAuthInput(isWeb: true, platform: TargetPlatform.android),
        isTrue,
      );
    },
  );

  testWidgets(
    'AC:RL-web-ios-auth-keyboard/2 — запоздавший GeoIP не перетирает поле '
    'телефона, пока оно в фокусе',
    (tester) async {
      final completer = Completer<PhoneCountry?>();
      final kz = phoneCountryByDialPrefix('+7701') ?? kDefaultPhoneCountry;
      final de = phoneCountryByDialPrefix('+4915')!;

      await tester.pumpWidget(
        MaterialApp(
          locale: const Locale('ru'),
          localizationsDelegates: L10n.localizationsDelegates,
          supportedLocales: L10n.supportedLocales,
          home: Scaffold(
            body: LoginEntryActions(
              isLoading: false,
              onRegister: () {},
              onSignIn: () {},
              onSubmitPhone: (_) {},
              initialCountry: kz,
              countryResolver: _DelayedCountryResolver(completer),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Пользователь тапает по полю до прихода GeoIP.
      await tester.tap(find.byType(TextField));
      await tester.pump();
      final before = tester.widget<TextField>(find.byType(TextField)).controller!.text;

      // Прилетает ответ GeoIP с другой страной — фокус и текст не сбиваются.
      completer.complete(de);
      await tester.pumpAndSettle();

      final after = tester.widget<TextField>(find.byType(TextField)).controller!.text;
      expect(after, before);
      expect(after, isNot(startsWith('+49')));
    },
  );

  test(
    'AC:RL-web-ios-auth-keyboard/3 — поля телефона, кода и пароля используют '
    'iOS Safari Web keyboard helper',
    () {
      final login = File(
        'lib/pages/homeserver_picker/login_entry_actions.dart',
      ).readAsStringSync();
      final code = File(
        'lib/pages/demo_auth/widgets/code_input.dart',
      ).readAsStringSync();
      final sms = File(
        'lib/pages/demo_auth/steps/demo_sms_step.dart',
      ).readAsStringSync();
      expect(login, contains('reopenWebIosKeyboardIfClosed(_phoneFocus)'));
      expect(code, contains('shouldAutofocusAuthInput'));
      expect(code, contains('reopenWebIosKeyboardIfClosed(_nodes[index])'));
      expect(sms, contains('shouldAutofocusAuthInput'));
      expect(sms, contains('reopenWebIosKeyboardIfClosed(_focusNode)'));
    },
  );

  test(
    'AC:RL-web-ios-auth-keyboard/4 — html.Notification защищён проверкой '
    'Notification.supported (iOS Safari non-PWA)',
    () {
      final cm = File('lib/utils/client_manager.dart').readAsStringSync();
      final ln = File(
        'lib/widgets/local_notifications_extension.dart',
      ).readAsStringSync();
      final mx = File('lib/widgets/matrix.dart').readAsStringSync();
      final adapter = File(
        'lib/utils/web_notification_adapter.dart',
      ).readAsStringSync();
      expect(cm, contains('WebNotificationAdapter.show'));
      expect(ln, contains('WebNotificationAdapter.show'));
      expect(mx, contains('WebNotificationAdapter.requestPermissionIfNeeded'));
      expect(cm, isNot(contains('html.Notification')));
      expect(ln, isNot(contains('html.Notification')));
      expect(mx, isNot(contains('html.Notification')));
      expect(adapter, contains('html.Notification.supported'));
    },
  );
}

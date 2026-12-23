// ledger:RL-onboarding-simplification
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/demo_auth/demo_auth_service.dart';
import 'package:liza/pages/demo_auth/widgets/demo_auth_scaffold.dart';
import 'package:liza/pages/demo_auth/widgets/support_dialog.dart';

void main() {
  testWidgets('форма требует валидный email и локализует ошибки сервера', (
    tester,
  ) async {
    final service = DemoAuthService(
      client: MockClient(
        (_) async => http.Response(jsonEncode({'error': 'invalid_email'}), 400),
      ),
    );
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        locale: const Locale('ru'),
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => showSupportDialog(context, service: service),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    expect(find.byType(TextField), findsNWidgets(2));

    // Одиночная «@» или неполный домен не активируют «Отправить».
    await tester.enterText(find.byType(TextField).first, '@');
    await tester.enterText(find.byType(TextField).last, 'Нужна помощь');
    await tester.pumpAndSettle();
    expect(
      tester.widget<ElevatedButton>(find.byType(ElevatedButton)).onPressed,
      isNull,
    );

    await tester.enterText(find.byType(TextField).first, 'user@example.com');
    await tester.pumpAndSettle();
    expect(
      tester.widget<ElevatedButton>(find.byType(ElevatedButton)).onPressed,
      isNotNull,
    );

    // Ошибка сервера выводится по-русски, а не сырым snake_case-кодом.
    await tester.tap(find.byType(ElevatedButton));
    await tester.pumpAndSettle();
    expect(find.text('invalid_email'), findsNothing);
    expect(find.text('Введите корректный адрес почты'), findsOneWidget);
  });

  _deadEndCodesGroup();
}

void _deadEndCodesGroup() {
  // Вынесено отдельной функцией, чтобы не смешивать с виджет-тестами выше.
  group('тупиковые коды ошибок', () {
    test('сбой SMS-провайдера ведёт в поддержку', () {
      // otp_send_failed приходит из /phone/start при выключенном bypass —
      // это основной сценарий «код не дошёл не по вине человека».
      // Без него человек упирался в общую ошибку без выхода в поддержку.
      expect(deadEndErrorCodes, contains('otp_send_failed'));
    });

    test('все четыре точки входа покрыты', () {
      expect(
        deadEndErrorCodes,
        containsAll(<String>[
          'otp_attempts_exhausted',
          'otp_send_failed',
          'email_send_failed',
          'network_error',
          'internal_error',
        ]),
      );
    });

    test('resend_limit_reached не дублируется в общем списке', () {
      // На шагах sms/email под него уже есть своя кнопка вместо таймера.
      expect(deadEndErrorCodes, isNot(contains('resend_limit_reached')));
    });
  });
}

// ВРЕМЕННЫЙ (не коммитить): кадры 01–02 гайда для Apple — рендер НАСТОЯЩИХ
// виджетов входа (LoginEntryDescription/LoginEntryActions и DemoAuthFlow с
// каналом password) на macOS с реальными шрифтами. Это рендер виджета, а не
// прод-экран: сеть замокана MockClient'ом, номер/пароль не вводятся.
//
// Запуск: flutter test integration_test/liza/apple_demo_auth_frames_test.dart -d macos

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:liza/widgets/matrix.dart';
import 'package:integration_test/integration_test.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/login/login.dart';
import '../../test/utils/test_client.dart';
import 'package:liza/pages/homeserver_picker/login_entry_actions.dart';
import 'package:liza/pages/homeserver_picker/login_entry_description.dart';
import 'package:liza/pages/homeserver_picker/reviewer_login_link.dart';
import 'package:liza/utils/phone_country_resolver.dart';

import 'e2e_shots.dart';

class _FakeMatrixState extends Fake implements MatrixState {
  _FakeMatrixState(this.widget);
  @override
  final Matrix widget;

  @override
  String toString({DiagnosticLevel minLevel = DiagnosticLevel.info}) =>
      'FakeMatrixState';
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('кадр 01: первый экран с вводом телефона', (tester) async {
    await tester.runAsync(() => L10n.delegate.load(const Locale('ru')));
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(
          colorSchemeSeed: const Color(0xFF5625BA),
          useMaterial3: true,
        ),
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        locale: const Locale('ru'),
        home: Scaffold(
          body: RepaintBoundary(
            child: Builder(
              builder: (context) => Container(
                color: Theme.of(context).colorScheme.surface,
                child: Column(
                  children: [
                    const SizedBox(height: 48),
                    SizedBox(
                      height: 120,
                      child: Image.asset(
                        'assets/banner_transparent.png',
                        fit: BoxFit.contain,
                      ),
                    ),
                    const SizedBox(height: 16),
                    Text(
                      'Liza',
                      style: Theme.of(context).textTheme.displaySmall?.copyWith(
                        fontWeight: FontWeight.bold,
                        color: Theme.of(context).colorScheme.primary,
                      ),
                    ),
                    const SizedBox(height: 12),
                    const Padding(
                      padding: EdgeInsets.symmetric(horizontal: 16),
                      child: LoginEntryDescription(compact: true),
                    ),
                    const Spacer(),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(32, 8, 32, 24),
                      child: LoginEntryActions(
                        isLoading: false,
                        onRegister: () {},
                        onSignIn: () {},
                        onSubmitPhone: (_) {},
                        countryResolver: const NoopPhoneCountryResolver(),
                      ),
                    ),
                    ReviewerLoginLink(onPressed: () {}),
                    const SizedBox(height: 16),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    await snapCandidate(tester, 'apple__01-phone-entry');
  });

  testWidgets('кадр 02: реальный экран Login (логин и пароль)', (tester) async {
    await tester.runAsync(() => L10n.delegate.load(const Locale('ru')));
    final client = await tester.runAsync(prepareTestClient);
    SharedPreferences.setMockInitialValues({});
    final store = await tester.runAsync(SharedPreferences.getInstance);
    final matrix = _FakeMatrixState(Matrix(clients: const [], store: store!));
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(
          colorSchemeSeed: const Color(0xFF5625BA),
          useMaterial3: true,
        ),
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        locale: const Locale('ru'),
        home: Provider<MatrixState>.value(
          value: matrix,
          child: RepaintBoundary(child: Login(client: client!)),
        ),
      ),
    );
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    await snapCandidate(tester, 'apple__02-login-screen');
  });
}

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/homeserver_picker/homeserver_picker.dart';
import 'package:liza/pages/homeserver_picker/login_entry_actions.dart';
import 'package:liza/widgets/matrix.dart';

class _FakeMatrixState extends Fake implements MatrixState {
  _FakeMatrixState(this.widget);

  @override
  final Matrix widget;

  @override
  String toString({DiagnosticLevel minLevel = DiagnosticLevel.info}) =>
      'FakeMatrixState';
}

/// Публичной ссылки «Вход для проверяющих» на экране входа по телефону нет:
/// для App Review используется скрытый вход по зарезервированному номеру
/// (`review_accounts` → `channel: "password"`, см. RL-auth-review-login).
void main() {
  Widget wrap(Widget child, {Locale locale = const Locale('ru')}) =>
      MaterialApp(
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        locale: locale,
        home: child,
      );

  testWidgets(
    'экран входа по телефону не показывает «Вход для проверяющих» (ru/en)',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      final store = await SharedPreferences.getInstance();
      final matrix = _FakeMatrixState(Matrix(clients: const [], store: store));

      for (final locale in const [Locale('ru'), Locale('en')]) {
        await tester.runAsync(() => L10n.delegate.load(locale));
        await tester.pumpWidget(
          Provider<MatrixState>.value(
            value: matrix,
            child: wrap(
              const HomeserverPicker(addMultiAccount: false),
              locale: locale,
            ),
          ),
        );
        for (var i = 0; i < 6; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }

        expect(find.text('Вход для проверяющих'), findsNothing);
        expect(find.text('Sign in for reviewers'), findsNothing);
        expect(find.byType(LoginEntryActions), findsOneWidget);
        expect(find.byType(TextField), findsOneWidget);
      }
    },
  );
}

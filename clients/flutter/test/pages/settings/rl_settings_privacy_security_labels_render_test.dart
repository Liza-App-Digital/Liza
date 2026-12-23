// ledger:RL-settings-privacy-security-labels
// Настоящие SettingsView и SettingsSecurityView в русской локали.

// ignore_for_file: depend_on_referenced_packages

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:matrix/matrix.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/config/setting_keys.dart';
import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/settings/settings.dart';
import 'package:liza/pages/settings/settings_view.dart';
import 'package:liza/pages/settings_security/settings_security.dart';
import 'package:liza/pages/settings_security/settings_security_view.dart';
import 'package:liza/utils/user_role_service.dart';
import 'package:liza/widgets/matrix.dart';

import '../../utils/test_client.dart';

class _Roles extends UserRoleService {
  _Roles(Client client) : super(() => client);
  @override
  bool isCurrentUserDeveloper = false;
}

class _Matrix extends MatrixState {
  _Matrix(this._client);
  final Client _client;
  @override
  Client get client => _client;
  @override
  late final _Roles userRoleService = _Roles(_client);
  @override
  Matrix get widget => Matrix(clients: [client], store: AppSettings.store);
}

void main() {
  late Client client;
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await AppSettings.init(loadWebConfigFile: false);
    client = await prepareTestClient(loggedIn: true);
    await client.fetchOwnProfile();
  });
  tearDown(() => client.dispose(closeDatabase: true));

  for (final developer in [false, true]) {
    testWidgets(
      'настройки: «Приватность» перед «Сеансами», без политики, ведёт на '
      'экран с тем же заголовком, разработчик $developer '
      'AC:RL-settings-privacy-security-labels/1 '
      'AC:RL-settings-privacy-security-labels/3 '
      'AC:RL-settings-privacy-security-labels/4 '
      'AC:RL-settings-privacy-security-labels/5',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(400, 1600));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        final matrix = _Matrix(client);
        matrix.userRoleService.isCurrentUserDeveloper = developer;
        final settings = SettingsController()..showChatBackupBanner = false;
        final security = SettingsSecurityController();
        final router = GoRouter(
          routes: [
            GoRoute(path: '/', builder: (_, _) => SettingsView(settings)),
            GoRoute(
              path: '/rooms/settings/security',
              builder: (_, _) => SettingsSecurityView(security),
            ),
          ],
        );
        addTearDown(router.dispose);
        await tester.pumpWidget(
          Provider<MatrixState>.value(
            value: matrix,
            child: MaterialApp.router(
              routerConfig: router,
              locale: const Locale('ru'),
              localizationsDelegates: L10n.localizationsDelegates,
              supportedLocales: L10n.supportedLocales,
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('Политика конфиденциальности'), findsNothing);
        expect(find.text('Приватность и безопасность'), findsNothing);
        final privacy = find.widgetWithText(ListTile, 'Приватность');
        final devices = find.widgetWithText(ListTile, 'Сеансы');
        expect(privacy, findsOneWidget);
        expect(devices, findsOneWidget);
        expect(
          tester.getTopLeft(privacy).dy,
          lessThan(tester.getTopLeft(devices).dy),
        );

        await tester.tap(privacy);
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));
        expect(
          find.descendant(
            of: find.byType(SettingsSecurityView),
            matching: find.widgetWithText(AppBar, 'Приватность'),
          ),
          findsOneWidget,
        );
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 11));
      },
    );
  }
}

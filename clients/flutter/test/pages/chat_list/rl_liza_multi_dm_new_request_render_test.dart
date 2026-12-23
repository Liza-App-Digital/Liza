// ledger:RL-liza-multi-dm-new-request
// Настоящая шапка списка чатов: «Новый запрос» — первый пункт меню «+».

// ignore_for_file: depend_on_referenced_packages

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:matrix/matrix.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/config/setting_keys.dart';
import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat_list/chat_list.dart';
import 'package:liza/pages/chat_list/chat_list_header.dart';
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
    for (final width in [390.0, 1280.0]) {
      testWidgets('«Новый запрос» первым в меню «+»: разработчик $developer, '
          'ширина $width AC:RL-liza-multi-dm-new-request/4', (tester) async {
        tester.view.physicalSize = Size(width, 900);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        final matrix = _Matrix(client);
        matrix.userRoleService.isCurrentUserDeveloper = developer;
        final controller = ChatListController();
        addTearDown(controller.searchController.dispose);
        addTearDown(controller.searchFocusNode.dispose);
        final router = GoRouter(
          routes: [
            GoRoute(
              path: '/',
              builder: (_, _) => Scaffold(
                body: CustomScrollView(
                  slivers: [ChatListHeader(controller: controller)],
                ),
              ),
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
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));
        await tester.tap(find.byTooltip('Создать'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));

        final request = find.text('Новый запрос');
        expect(request, findsOneWidget);
        final y = tester.getTopLeft(request).dy;
        for (final other in [
          'Создать группу',
          'Пригласить контакт',
          if (developer) 'Создать канал',
        ]) {
          expect(find.text(other), findsOneWidget, reason: other);
          expect(y, lessThan(tester.getTopLeft(find.text(other)).dy));
        }
        // Первый раздел заканчивается первым разделителем.
        expect(
          y,
          lessThan(tester.getTopLeft(find.byType(PopupMenuDivider).first).dy),
        );
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 100));
      }, variant: TargetPlatformVariant.all());
    }
  }
}

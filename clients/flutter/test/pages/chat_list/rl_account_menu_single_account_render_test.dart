// ledger:RL-account-menu-single-account
// Настоящее меню аватара в шапке списка чатов при одном и двух аккаунтах.

// ignore_for_file: depend_on_referenced_packages

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/config/setting_keys.dart';
import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat_list/chat_list.dart';
import 'package:liza/pages/chat_list/chat_list_header.dart';
import 'package:liza/pages/chat_list/client_chooser_button.dart';
import 'package:liza/utils/user_role_service.dart';
import 'package:liza/widgets/developer_mark.dart';
import 'package:liza/widgets/matrix.dart';

import '../../utils/test_client.dart';

class _Roles extends UserRoleService {
  _Roles(Client client) : super(() => client);
  @override
  bool isCurrentUserDeveloper = false;
}

class _Matrix extends MatrixState {
  _Matrix(this.accounts);
  final List<Client> accounts;
  @override
  Client get client => accounts.first;
  @override
  late final _Roles userRoleService = _Roles(client);
  @override
  Matrix get widget => Matrix(clients: accounts, store: AppSettings.store);
}

class _Controller extends ChatListController {
  Client? switchedTo;
  @override
  void setActiveClient(Client? client) => switchedTo = client;
}

void main() {
  late List<Client> clients;
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await AppSettings.init(loadWebConfigFile: false);
    clients = [];
  });
  tearDown(() async {
    for (final c in clients) {
      await c.dispose(closeDatabase: true);
    }
  });

  Future<void> login(WidgetTester tester, int count) async {
    await tester.runAsync(() async {
      for (var i = 0; i < count; i++) {
        final c = await prepareTestClient(
          loggedIn: true,
          clientName: 'acc$i',
          userId: ['@alice:example.invalid', '@boris:example.invalid'][i],
        );
        await c.fetchOwnProfile();
        clients.add(c);
      }
    });
  }

  Future<_Controller> openMenu(
    WidgetTester tester, {
    required bool developer,
  }) async {
    await tester.binding.setSurfaceSize(const Size(400, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final matrix = _Matrix(clients);
    matrix.userRoleService.isCurrentUserDeveloper = developer;
    final controller = _Controller();
    addTearDown(controller.searchController.dispose);
    addTearDown(controller.searchFocusNode.dispose);
    await tester.pumpWidget(
      Provider<MatrixState>.value(
        value: matrix,
        child: MaterialApp(
          locale: const Locale('ru'),
          localizationsDelegates: L10n.localizationsDelegates,
          supportedLocales: L10n.supportedLocales,
          home: Scaffold(
            body: CustomScrollView(
              slivers: [ChatListHeader(controller: controller)],
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    await tester.tap(find.byType(ClientChooserButton));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text('Настройки'), findsOneWidget, reason: 'меню открыто');
    return controller;
  }

  Future<void> close(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 1));
  }

  // Строки аккаунтов — пункты меню, значением которых служит Client.
  Finder accountRows() =>
      find.byWidgetPredicate((w) => w is PopupMenuItem && w.value is Client);

  for (final developer in [false, true]) {
    testWidgets(
      'один аккаунт: нет строки со своим именем и карандаша, разработчик '
      '$developer AC:RL-account-menu-single-account/2 '
      'AC:RL-account-menu-single-account/3',
      (tester) async {
        await login(tester, 1);
        await openMenu(tester, developer: developer);
        expect(accountRows(), findsNothing);
        expect(find.byIcon(Icons.check_rounded), findsNothing);
        expect(find.byIcon(Icons.edit_outlined), findsNothing);
        for (final item in [
          'Пригласить контакт',
          'Контакты',
          'Архив',
          'Поддержка',
        ]) {
          expect(find.text(item), findsOneWidget, reason: item);
        }
        expect(
          find.text('Добавить аккаунт'),
          developer ? findsOneWidget : findsNothing,
        );
        await close(tester);
      },
    );
  }

  testWidgets('два аккаунта: обе строки, тап по второй переключает '
      'AC:RL-account-menu-single-account/4 '
      'AC:RL-account-menu-single-account/2', (tester) async {
    await login(tester, 2);
    final controller = await openMenu(tester, developer: false);
    expect(accountRows(), findsNWidgets(2));
    expect(find.byIcon(Icons.check_rounded), findsOneWidget);
    expect(find.byIcon(Icons.edit_outlined), findsNothing);
    await tester.tap(accountRows().last);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(controller.switchedTo, same(clients[1]));
    await close(tester);
  });

  testWidgets('«Приложения» и «Добавить аккаунт» с меткой разработчика '
      'AC:RL-account-menu-single-account/5', (tester) async {
    await login(tester, 1);
    await openMenu(tester, developer: true);
    for (final label in ['Добавить аккаунт', 'Приложения']) {
      final row = find.ancestor(
        of: find.textContaining(label),
        matching: find.byType(Row),
      );
      expect(
        find.descendant(of: row.first, matching: find.byType(DeveloperMark)),
        findsOneWidget,
        reason: label,
      );
    }
    await close(tester);
  });
}

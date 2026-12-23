// ledger:RL-chat-audit-december
// ignore_for_file: depend_on_referenced_packages

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';
import 'package:provider/provider.dart';

import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/config/setting_keys.dart';
import 'package:liza/l10n/l10n.dart';
import 'package:flutter/services.dart';
import 'package:go_router/go_router.dart';

import 'package:liza/pages/chat_list/chat_list.dart';
import 'package:liza/pages/chat_list/chat_list_header.dart';
import 'package:liza/pages/chat_list/client_chooser_button.dart';
import 'package:liza/pages/chat_list/create_menu_sections.dart';
import 'package:liza/pages/settings/settings.dart';
import 'package:liza/utils/user_role_service.dart';
import 'package:liza/pages/settings/settings_view.dart';
import 'package:liza/widgets/avatar.dart';
import 'package:liza/widgets/matrix.dart' as liza_matrix;
import 'package:liza/widgets/mxc_image_viewer.dart';

import '../../utils/test_client.dart';

class _Roles extends UserRoleService {
  _Roles(Client client) : super(() => client);
  @override
  bool isCurrentUserDeveloper = false;
}

class _ProfileSettings extends SettingsController {
  int edits = 0;
  int photos = 0;

  @override
  void setDisplaynameAction() => edits++;

  @override
  void setAvatarAction() => photos++;
}

class _TestMatrixState extends liza_matrix.MatrixState {
  _TestMatrixState(this._client);
  final Client _client;
  @override
  Client get client => _client;
  @override
  late final _Roles userRoleService = _Roles(_client);
  @override
  liza_matrix.Matrix get widget =>
      liza_matrix.Matrix(clients: [client], store: AppSettings.store);
}

void main() {
  // AC:RL-chat-audit-december/3
  late Client client;
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await AppSettings.init(loadWebConfigFile: false);
    client = await prepareTestClient(loggedIn: true);
    await client.fetchOwnProfile();
  });
  tearDown(() => client.dispose(closeDatabase: true));

  // AC:RL-chat-audit-december/1 AC:RL-chat-audit-december/2 AC:RL-chat-audit-december/4
  for (final developer in [false, true]) {
    testWidgets('Меню шапки без пустых групп, разработчик = $developer', (
      tester,
    ) async {
      final matrix = _TestMatrixState(client);
      matrix.userRoleService.isCurrentUserDeveloper = developer;
      final controller = ChatListController();
      addTearDown(controller.searchController.dispose);
      addTearDown(controller.searchFocusNode.dispose);
      await tester.pumpWidget(
        Provider<liza_matrix.MatrixState>.value(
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
      List<Object?> items<T>() {
        final finder = find.byType(PopupMenuButton<T>);
        final button = tester.widget<PopupMenuButton<T>>(finder);
        return button
            .itemBuilder(tester.element(finder))
            .map(
              (item) => item is PopupMenuDivider
                  ? null
                  : (item as PopupMenuItem).value,
            )
            .toList();
      }

      expect(items<CreateMenuAction>(), [
        CreateMenuAction.newRequest,
        CreateMenuAction.group,
        null,
        CreateMenuAction.invite,
        CreateMenuAction.developers,
        if (developer) ...[null, CreateMenuAction.channel],
      ]);
      expect(items<Object>(), [
        SettingsAction.settings,
        null,
        SettingsAction.invite,
        SettingsAction.contacts,
        SettingsAction.archive,
        SettingsAction.support,
        if (developer) ...[
          null,
          SettingsAction.apps,
          null,
          SettingsAction.addAccount,
        ],
      ]);
      await tester.pumpWidget(const SizedBox.shrink());
      // Завершаем запрос тестового профиля, начатый ClientChooserButton.
      await tester.pump(const Duration(milliseconds: 100));
    });
  }

  // AC:RL-chat-audit-december/3a
  testWidgets('Длинные имя и ID занимают по строке, копируется весь ID', (
    tester,
  ) async {
    const name = 'Алексей Константинович Воронцов-Серебряков';
    const handle = 'alexey_vorontsov_serebryakov';
    final settings = _ProfileSettings()
      ..showChatBackupBanner = false
      ..ownHandle = handle
      ..profileFuture = Future.value(
        Profile(
          userId: client.userID!,
          displayName: name,
          // Проверяем открытие просмотрщика без сетевой загрузки фото.
          avatarUrl: Uri.parse('memory:profile'),
        ),
      );
    final router = GoRouter(
      routes: [GoRoute(path: '/', builder: (_, _) => SettingsView(settings))],
    );
    addTearDown(router.dispose);
    addTearDown(() => tester.binding.setSurfaceSize(null));
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    String? copied;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          copied = (call.arguments as Map)['text'] as String?;
        }
        return null;
      },
    );
    await tester.binding.setSurfaceSize(const Size(380, 880));
    await tester.pumpWidget(
      Provider<liza_matrix.MatrixState>.value(
        value: _TestMatrixState(client),
        child: MaterialApp.router(
          routerConfig: router,
          locale: const Locale('ru'),
          localizationsDelegates: L10n.localizationsDelegates,
          supportedLocales: L10n.supportedLocales,
        ),
      ),
    );
    for (final (width, scale) in [
      (380, 1.0),
      (320, 1.0),
      (430, 1.0),
      (320, 1.6),
    ]) {
      await tester.binding.setSurfaceSize(Size(width.toDouble(), 880));
      tester.platformDispatcher.textScaleFactorTestValue = scale;
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      for (final value in [name, '@$handle']) {
        final label = tester.widget<Text>(find.text(value));
        expect(label.maxLines, 1);
        expect(label.overflow, TextOverflow.ellipsis);
        expect(find.byTooltip(value), findsOneWidget);
      }
      final avatar = tester.widget<Avatar>(find.byType(Avatar));
      expect(avatar.size, lessThanOrEqualTo(76));
      final edit = tester.getCenter(find.byIcon(Icons.edit_outlined));
      final copy = tester.getCenter(find.byIcon(Icons.copy_outlined));
      expect(edit.dx, copy.dx);
      expect(edit.dx, greaterThan(tester.getRect(find.text(name)).right));
      expect(
        tester.getRect(find.text(name)).left,
        tester.getRect(find.text('@$handle')).left,
      );
    }
    await tester.tapAt(tester.getCenter(find.byType(Avatar)));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    expect(find.byType(MxcImageViewer), findsOneWidget);
    await tester.tap(find.byIcon(Icons.close));
    await tester.pumpAndSettle();
    await tester.tap(find.text(name));
    await tester.tap(find.byIcon(Icons.camera_alt_outlined));
    await tester.tap(find.text('@$handle'));
    await tester.pumpAndSettle();
    expect(settings.edits, 1);
    expect(settings.photos, 1);
    expect(copied, '@$handle');
  });

  testWidgets('Копирование ID, три раздела, служебные действия и выход', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(400, 1400));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    String? copied;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          copied = (call.arguments as Map)['text'] as String?;
        }
        return null;
      },
    );
    final matrix = _TestMatrixState(client);
    final settings = SettingsController()..showChatBackupBanner = false;
    final router = GoRouter(
      routes: [GoRoute(path: '/', builder: (_, _) => SettingsView(settings))],
    );
    addTearDown(router.dispose);
    await tester.pumpWidget(
      Provider<liza_matrix.MatrixState>.value(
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
    expect(find.text('Ваш ID'), findsOneWidget);
    expect(find.byIcon(Icons.dns_outlined), findsNothing);
    expect(find.text('Пригласить людей'), findsNothing);
    await tester.tap(find.byIcon(Icons.copy_outlined));
    await tester.pumpAndSettle();
    expect(copied, client.userID);
    matrix.userRoleService.isCurrentUserDeveloper = true;
    matrix.userRoleService.rolesVersion.value++;
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.dns_outlined), findsOneWidget);

    expect(find.text('Профиль'), findsOneWidget);
    expect(find.text('Информация'), findsOneWidget);
    expect(find.text('Резервная копия чата'), findsOneWidget);
    expect(find.byIcon(Icons.logout_outlined), findsOneWidget);
  });
}

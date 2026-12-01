// ledger:RL-mcp-showcase-entry-points
// AC:RL-mcp-showcase-entry-points/1 AC:RL-mcp-showcase-entry-points/13
//
// Пункта «MCP-подключения» в настройках нет: витрина MCP убрана из клиента
// 26.11 (600e740e, liza-skills-registry). Экран витрины в колоночном режиме
// без кнопки «назад» (Надежда, В5 18.10) — код экрана остался, страж AC-13
// держит его поведение, если витрину вернут.
// guard.render: source-ассерт — полный рендер SettingsView требует
// SettingsController + Matrix + GoRouter (тот же компромисс, что в
// settings_invite_friends_test.dart); видимость на устройстве — manual в RL.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  late String settingsSrc;
  late String showcaseSrc;

  setUpAll(() {
    settingsSrc = File(
      'lib/pages/settings/settings_view.dart',
    ).readAsStringSync();
    showcaseSrc = File(
      'lib/pages/settings_integrations/settings_integrations_view.dart',
    ).readAsStringSync();
  });

  // AC:RL-mcp-showcase-entry-points/1
  // С 26.11 (600e740e, liza-skills-registry) витрины MCP в клиенте нет — тайл
  // из настроек убран у всех ролей, включая developer.
  test('AC-1: тайла MCP в настройках нет ни у одной роли', () {
    expect(
      settingsSrc.contains('settingsMcpTitle'),
      isFalse,
      reason: 'тайл ведёт в убранную витрину MCP',
    );
    expect(
      settingsSrc.contains('AppRoutes.mcp'),
      isFalse,
      reason: 'переход в убранную витрину MCP',
    );
  });

  // AC:RL-mcp-showcase-entry-points/13
  test('AC-13: витрина в колоночном режиме без кнопки «назад»', () {
    expect(
      showcaseSrc.contains('leading: isColumnMode ? null : const BackButton()'),
      isTrue,
    );
    expect(
      showcaseSrc.contains('automaticallyImplyLeading: !isColumnMode'),
      isTrue,
    );
  });
}

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'Профиль, настройки, информация, выход разделены только на границах',
    () {
      final src = File(
        'lib/pages/settings/settings_view.dart',
      ).readAsStringSync();
      final blocks = src.split('Divider(color: theme.dividerColor)');
      expect(blocks, hasLength(4));
      expect(blocks[0], contains('.settingsYourId'));
      expect(blocks[0], contains('copyOnly: true'));
      for (final key in [
        'chatBackup',
        'changeTheme',
        'notifications',
        'privacy',
        'devices',
      ]) {
        expect(blocks[1], contains('.$key'));
      }
      for (final key in [
        '.about)',
        'matrix.isCurrentUserDeveloper',
        '.appLogs',
      ]) {
        expect(blocks[2], contains(key));
      }
      expect(blocks[3], contains('.logout'));
    },
  );

  test(
    'Настройки первыми, приложения и добавление аккаунта ниже разделителя',
    () {
      final src = File(
        'lib/pages/chat_list/client_chooser_button.dart',
      ).readAsStringSync();
      final parts = src.split('PopupMenuDivider()');
      expect(parts, hasLength(3));
      expect(parts.first, contains('value: SettingsAction.settings'));
      for (final key in ['invite', 'contacts', 'archive', 'support']) {
        expect(parts[1], contains('value: SettingsAction.$key'));
      }
      expect(parts.last, contains('value: SettingsAction.apps'));
      expect(parts.last, contains('value: SettingsAction.addAccount'));
    },
  );
}

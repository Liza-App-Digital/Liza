// ledger:RL-settings-invite-friends-action
// AC:RL-settings-invite-friends-action/1 AC:RL-settings-invite-friends-action/2
// AC:RL-settings-invite-friends-action/4
//
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  late String src;

  setUpAll(() {
    src = File('lib/pages/settings/settings_view.dart').readAsStringSync();
  });

  test('AC-1: приглашение доступно из меню, в настройках его нет', () {
    expect(src, isNot(contains('.invitePeople')));
    expect(src, isNot(contains('shareInvitePeople')));
    final leftovers = <String>[
      for (final f in Directory('lib').listSync(recursive: true))
        if (f is File &&
            (f.path.endsWith('.arb') ||
                (f.path.endsWith('.dart') && !f.path.contains('/l10n/'))) &&
            f.readAsStringSync().contains('inviteFriends'))
          f.path,
    ];
    expect(leftovers, isEmpty, reason: 'inviteFriends остался: $leftovers');
  });

  test('AC-2: оба меню используют штатное приглашение', () {
    for (final file in ['chat_list_header', 'client_chooser_button']) {
      final code = File('lib/pages/chat_list/$file.dart').readAsStringSync();
      expect(code, contains('.inviteContact'));
      expect(
        code,
        contains(
          file == 'chat_list_header'
              ? 'LizaShare.shareInvitePeople(context)'
              : 'LizaShare.shareInviteLink(context)',
        ),
      );
    }
  });

  // AC-4 (Надежда, В5 18.10): «не почта, а ваш ID … здесь не собачку, а может
  // быть какой-то человечка». Подпись — settingsYourId, иконка — человечек;
  // пункт по-прежнему ведёт на экран почты (ProdamusID заморожен 14.10).
  // AC:RL-settings-invite-friends-action/4
  test('AC-4: пункт «Ваш ID» — settingsYourId, иконка не «@»', () {
    final idIdx = src.indexOf('L10n.of(context).settingsYourId');
    expect(idIdx, isNot(-1), reason: 'пункта «Ваш ID» нет');
    expect(src.contains('L10n.of(context).settingsEmailTitle'), isFalse);
    expect(src.contains('Icons.alternate_email'), isFalse);
    final tileStart = src.lastIndexOf('ListTile(', idIdx);
    final tile = src.substring(tileStart, src.indexOf('),', idIdx) + 200);
    expect(tile, contains('Icons.person_outline'));
    expect(tile, contains("context.go('/rooms/settings/email')"));

    final ru = File('lib/l10n/intl_ru.arb').readAsStringSync();
    final en = File('lib/l10n/intl_en.arb').readAsStringSync();
    expect(ru, contains('"settingsYourId": "Ваш ID"'));
    expect(en, contains('"settingsYourId": "Your ID"'));
  });
}

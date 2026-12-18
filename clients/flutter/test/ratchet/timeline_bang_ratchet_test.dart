// ledger:RL-ui-crash-roots — ratchet: новые `timeline!` не добавляются.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// Сколько `timeline!` уже есть. Таймлайн сбрасывается при смене чата и dispose,
/// каждое такое место — возможное «Null check operator used on a null value»
/// (шесть волн починок). Число можно только уменьшать.
const _baseline = {
  'lib/pages/chat/chat.dart': 18,
  'lib/pages/chat/chat_input_row.dart': 1,
  'lib/pages/chat/tg_widget/tg_widget_bubble.dart': 1,
  'lib/pages/chat/typing_indicators.dart': 2,
};

void main() {
  // AC:RL-ui-crash-roots/6
  test('число `timeline!` не растёт', () {
    final bang = RegExp(r'\btimeline!(?!=)');
    final found = <String, int>{};
    for (final file in Directory('lib').listSync(recursive: true)) {
      if (file is! File || !file.path.endsWith('.dart')) continue;
      final count = file
          .readAsLinesSync()
          .where((line) => !line.trimLeft().startsWith('//'))
          .fold(0, (sum, line) => sum + bang.allMatches(line).length);
      if (count > 0) found[file.path.replaceAll(r'\', '/')] = count;
    }
    // Пустой результат означает, что сам поиск сломан.
    expect(found, isNotEmpty);
    expect(
      found,
      _baseline,
      reason:
          'Вместо `timeline!` — локальная переменная и проверка на null. '
          'Убрал место — уменьши число в базе.',
    );
  });
}

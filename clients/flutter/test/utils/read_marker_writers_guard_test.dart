// ledger:RL-read-receipt-outbox
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// Квитанцию прочтения пишут только известные пути. Новый прямой
/// `setReadMarker` в обход ReadReceiptOutbox — ровно то, что давало «точка
/// висит» каждый раз новым путём (кластер LABA-2632…3224). Новому писателю —
/// `sendReadMarkerViaOutbox` или осознанная правка этого списка.
const _allowed = {
  // Экран чата: гейты «видел новейшее» + координатор + intend/acked в outbox.
  'lib/pages/chat/chat.dart',
  // Кнопка «к последнему прочитанному» зовёт метод контроллера, не SDK.
  'lib/pages/chat/chat_view.dart',
  // Сторис: отдельная поверхность, счётчик точки списка чатов не ведёт.
  // sendStoryReceipt — свой повтор квитанции «👁» (LABA-3003).
  'lib/utils/stories/stories_extension.dart',
  'lib/utils/read_receipt_outbox.dart',
};

void main() {
  test('AC-11: новый файл с .setReadMarker( вне allowlist — красный', () {
    final found = <String>{};
    final pattern = RegExp(r'\.(setReadMarker|postReceipt)\(');
    for (final f in Directory('lib').listSync(recursive: true)) {
      if (f is! File || !f.path.endsWith('.dart')) continue;
      if (pattern.hasMatch(f.readAsStringSync())) {
        found.add(f.path.replaceAll(r'\', '/'));
      }
    }
    // AC:RL-read-receipt-outbox/11
    expect(found.difference(_allowed), isEmpty);
  });
}

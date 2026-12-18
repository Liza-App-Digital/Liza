// ledger:RL-bootstrap-after-first-sync
// AC:RL-bootstrap-after-first-sync/1 AC:RL-bootstrap-after-first-sync/2
import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:liza/pages/bootstrap/await_first_sync.dart';

void main() {
  test('до первой синхронизации ждёт, после неё — нет', () async {
    final sync = StreamController<Object?>.broadcast();
    var done = false;
    unawaited(
      awaitFirstSync(prevBatch: null, onSync: sync.stream)
          .then((_) => done = true),
    );
    await Future<void>.delayed(Duration.zero);
    expect(done, isFalse);
    sync.add(null);
    await Future<void>.delayed(Duration.zero);
    expect(done, isTrue);

    // Уже синхронизированный клиент не ждёт следующего long-poll.
    await awaitFirstSync(prevBatch: 's1', onSync: sync.stream)
        .timeout(const Duration(seconds: 1));
    await sync.close();
  });

  test('диалог ключей ждёт синхронизацию ДО создания Bootstrap', () {
    final source = File('lib/pages/bootstrap/bootstrap_dialog.dart')
        .readAsStringSync();
    final wait = source.indexOf('await awaitFirstSync(');
    final create = source.indexOf('client.encryption!.bootstrap(');
    expect(wait, isNonNegative);
    expect(create, greaterThan(wait));
  });
}

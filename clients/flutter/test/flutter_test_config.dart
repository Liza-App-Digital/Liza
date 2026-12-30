import 'dart:async';

import 'package:alchemist/alchemist.dart';
import 'package:liza/pages/chat/events/audio_prefetch.dart';
import 'package:liza/utils/http_stack.dart';
import 'package:liza/utils/network_recovery_trigger.dart';
import 'package:liza/utils/pending_outbox_store.dart';
import 'package:liza/utils/read_receipt_outbox.dart';
import 'package:liza/utils/unseen_messages.dart';
import 'package:liza/widgets/user_avatar.dart';

// Конфиг Alchemist для golden-тестов (Ярус 0, см. tests/e2e.md §4а).
// Применяется ко всем тестам в test/ автоматически (flutter_test_config.dart).
//
// Берём только CI-goldens: они рендерятся тест-шрифтом Ahem (каждый глиф —
// чёрный прямоугольник) и потому кроссплатформенно стабильны — эталон,
// снятый на macOS, совпадает с Linux-CI. platform-goldens (реальные шрифты
// по ОС) отключены: они хрупки к версии ОС/рендера и дают ложные падения.
Future<void> testExecutable(FutureOr<void> Function() testMain) {
  UnseenProjectionSubscription.initialHydration = false;
  ReadReceiptOutbox.enableDueTimer = false;
  NetworkRecoveryTrigger.desktopEnabledOverride = false;
  PendingOutboxStore.enabledInTests = false;
  AudioPrefetch.enabled = false;
  UserAvatar.autoResolveProfiles = false;
  // Хост-тесты — на Dart-стеке: его сеть TestWidgetsFlutterBinding глушит,
  // а NSURLSession ушёл бы в настоящий DNS. Нативный — явным выбором теста.
  HttpStackState.testDefaultOverride = false;
  HttpStackState.resetForTest();
  return AlchemistConfig.runWithConfig(
    config: const AlchemistConfig(
      platformGoldensConfig: PlatformGoldensConfig(enabled: false),
    ),
    run: () async => testMain(),
  );
}

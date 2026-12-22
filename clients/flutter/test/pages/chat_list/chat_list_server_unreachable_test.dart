// ledger:RL-sync-stall-native-stack
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';
import 'package:matrix/src/utils/cached_stream_controller.dart';
import 'package:provider/provider.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat_list/chat_list.dart';
import 'package:liza/pages/chat_list/chat_list_header.dart';
import 'package:liza/pages/chat_list/client_chooser_button.dart';
import 'package:liza/utils/sync_stall_watch.dart';
import 'package:liza/widgets/matrix.dart';

class _Client extends Fake implements Client {
  @override
  final onSyncStatus = CachedStreamController<SyncStatusUpdate>();
  @override
  final onSync = CachedStreamController<SyncUpdate>();
  @override
  String? get prevBatch => onSync.value?.nextBatch;
  @override
  bool isLogged() => false;
  @override
  String? get userID => null;
}

class _Matrix extends MatrixState {
  _Matrix(this.client);
  @override
  final Client client;
}

void main() {
  setUpAll(() async {
    for (final locale in [const Locale('ru'), const Locale('en')]) {
      await L10n.delegate.load(locale);
    }
    await (FontLoader('HeaderRoboto')..addFont(
          rootBundle.load(
            'packages/alchemist/assets/fonts/Roboto/Roboto-Regular.ttf',
          ),
        ))
        .load();
  });

  tearDown(() => SyncStallWatch.stalled.value = false);

  for (final (language, unreachable, search, waiting) in [
    (
      'ru',
      'Нет связи с сервером · попробуйте Wi‑Fi',
      'Поиск',
      'Ожидание сервера...',
    ),
    (
      'en',
      "Can't reach the server · try Wi‑Fi",
      'Search',
      'Waiting for server...',
    ),
  ]) {
    testWidgets('Нет связи с сервером в шапке ($language)', (tester) async {
      final client = _Client();
      final controller = ChatListController();
      addTearDown(tester.view.reset);
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(320, 667);
      await tester.pumpWidget(
        MaterialApp(
          locale: Locale(language),
          localizationsDelegates: L10n.localizationsDelegates,
          supportedLocales: L10n.supportedLocales,
          theme: ThemeData(
            platform: TargetPlatform.iOS,
            fontFamily: 'HeaderRoboto',
          ),
          home: Provider<MatrixState>.value(
            value: _Matrix(client),
            child: Scaffold(
              body: CustomScrollView(
                slivers: [ChatListHeader(controller: controller)],
              ),
            ),
          ),
        ),
      );
      Future<void> settle() async {
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));
      }

      // Спиннер без sync крутится вечно — pumpAndSettle не дождётся.
      await settle();

      void expectFits(Finder label) {
        expect(label, findsOneWidget);
        final paragraph = tester.renderObject<RenderParagraph>(label);
        expect(paragraph.didExceedMaxLines, isFalse);
        expect(
          paragraph.getMaxIntrinsicWidth(double.infinity),
          lessThanOrEqualTo(paragraph.size.width + 0.01),
        );
        expect(
          tester.getRect(label).right,
          lessThanOrEqualTo(
            tester.getRect(find.byType(ClientChooserButton)).left + 0.01,
          ),
        );
      }

      // Первый sync процесса не прошёл (кадр Новокшонова 18.12, 19:25).
      expect(find.text(waiting), findsOneWidget);
      // AC:RL-sync-stall-native-stack/8 — через минуту простоя вместо
      // «Ожидание сервера» прямое объяснение, влезает в 320 px.
      SyncStallWatch.stalled.value = true;
      await settle();
      expect(find.text(waiting), findsNothing);
      expectFits(find.text(unreachable));

      // AC:RL-sync-stall-native-stack/8 — и после прошлых удачных sync
      // (раньше там молча стояло «Поиск»).
      client.onSync.add(SyncUpdate(nextBatch: 'next'));
      client.onSyncStatus.add(
        const SyncStatusUpdate(SyncStatus.waitingForResponse),
      );
      await settle();
      expectFits(find.text(unreachable));
      expect(find.text(search), findsNothing);

      SyncStallWatch.stalled.value = false;
      await settle();
      expect(find.text(unreachable), findsNothing);
      expect(find.text(search), findsOneWidget);

      await tester.pumpWidget(const SizedBox());
      controller.searchController.dispose();
      controller.searchFocusNode.dispose();
      await client.onSyncStatus.close();
      await client.onSync.close();
    });
  }
}

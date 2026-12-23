// ledger:RL-chat-list-connecting
// ledger:RL-sync-stall-native-stack
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';
import 'package:matrix/src/utils/cached_stream_controller.dart';
import 'package:provider/provider.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat_list/chat_list.dart';
import 'package:liza/pages/chat_list/client_chooser_button.dart';
import 'package:liza/pages/chat_list/chat_list_header.dart';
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

  for (final (language, connecting, search) in [
    ('ru', 'Идёт соединение', 'Поиск'),
    ('en', 'Connecting', 'Search'),
  ]) {
    testWidgets('Статус и восстановление поиска ($language)', (tester) async {
      final client = _Client();
      client.onSync.add(SyncUpdate(nextBatch: 'initial'));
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
      await tester.pumpAndSettle();
      Future<void> update(SyncStatusUpdate status) async {
        client.onSyncStatus.add(status);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));
      }

      for (final (width, error) in [
        (320.0, SyncConnectionException('offline')),
        (375.0, TimeoutException('sync')),
      ]) {
        tester.view.physicalSize = Size(width, 667);
        await update(
          SyncStatusUpdate(SyncStatus.error, error: SdkError(exception: error)),
        );
        // AC:RL-chat-list-connecting/1
        final label = find.text(connecting);
        expect(label, findsOneWidget);
        final paragraph = tester.renderObject<RenderParagraph>(label);
        expect(paragraph.didExceedMaxLines, isFalse);
        expect(
          paragraph.getMaxIntrinsicWidth(double.infinity),
          lessThanOrEqualTo(paragraph.size.width + 0.01),
        );
        expect(find.byType(CircularProgressIndicator), findsOneWidget);
        expect(find.byIcon(Icons.add_outlined), findsOneWidget);
        // AC:RL-sync-stall-native-stack/8 — сколько бы связь ни стояла,
        // советов вроде «попробуйте Wi‑Fi» в шапке нет.
        await tester.pump(const Duration(minutes: 3));
        expect(label, findsOneWidget);
        expect(find.textContaining('Wi'), findsNothing);
        final bounds = tester.getRect(label);
        expect(
          bounds.left,
          greaterThanOrEqualTo(
            tester.getRect(find.byType(CircularProgressIndicator)).right,
          ),
        );
        expect(
          bounds.right,
          lessThanOrEqualTo(
            tester.getRect(find.byType(ClientChooserButton)).left + 0.01,
          ),
        );
      }
      await update(
        SyncStatusUpdate(
          SyncStatus.error,
          error: SdkError(exception: Exception('diagnostic')),
        ),
      );
      expect(
        find.text(
          L10n.of(
            tester.element(find.byType(TextField)),
          ).oopsSomethingWentWrong,
        ),
        findsOneWidget,
      );
      // AC:RL-chat-list-connecting/2
      client.onSync.add(SyncUpdate(nextBatch: 'next'));
      await update(const SyncStatusUpdate(SyncStatus.finished));
      expect(find.text(search), findsOneWidget);
      expect(find.byType(CircularProgressIndicator), findsNothing);
      await update(const SyncStatusUpdate(SyncStatus.waitingForResponse));
      expect(find.byIcon(Icons.search_outlined), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      controller.searchController.dispose();
      controller.searchFocusNode.dispose();
      await client.onSyncStatus.close();
      await client.onSync.close();
    });
  }
}

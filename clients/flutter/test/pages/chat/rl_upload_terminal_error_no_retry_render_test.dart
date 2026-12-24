// ledger:RL-upload-terminal-error-no-retry
//
// Настоящий SendFileDialog, настоящий цикл заливки SDK и настоящий
// UploadProgressHttpClient: сервер отвечает отказом — человек видит причину.

// ignore_for_file: depend_on_referenced_packages

import 'dart:convert';
import 'dart:io';

import 'package:cross_file/cross_file.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:matrix/matrix.dart';
import 'package:matrix/src/models/timeline_chunk.dart';
import 'package:provider/provider.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat/events/message.dart';
import 'package:liza/pages/chat/send_file_dialog.dart';
import 'package:liza/utils/upload_progress_http_client.dart';
import 'package:liza/utils/upload_progress_tracker.dart';
import 'package:liza/widgets/app_toast.dart';
import 'package:liza/widgets/matrix.dart' as liza_matrix;

import '../../sdk_upgrade/sdk_adapter.dart';
import '../../utils/test_client.dart';

const _roomId = '!upload-error:example.invalid';

/// Сервер, отклоняющий любую медиа-заливку.
class _RejectingApi extends FakeMatrixApi {
  int status = 403;
  String body = '';
  int uploads = 0;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    if (request.method == 'POST' && request.url.path.endsWith('/upload')) {
      uploads++;
      final bytes = utf8.encode(body);
      return request.finalize().drain<void>().then(
        (_) => http.StreamedResponse(Stream.value(bytes), status),
      );
    }
    return super.send(request);
  }
}

XFile _doc() => XFile.fromData(
  Uint8List.fromList(List<int>.filled(64, 7)),
  mimeType: 'application/pdf',
  path: 'contract.pdf',
  name: 'contract.pdf',
);

class _State extends liza_matrix.MatrixState {
  _State(this._client);
  final Client _client;
  @override
  Client get client => _client;
}

void main() {
  late _RejectingApi api;
  late Client client;
  late Room room;
  late L10n ru;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger
        .setMockMethodCallHandler(
          // Кеш постеров видео спрашивает временный каталог.
          const MethodChannel('plugins.flutter.io/path_provider'),
          (_) async => Directory.systemTemp.path,
        );
    ru = await L10n.delegate.load(const Locale('ru'));
  });

  setUp(() async {
    api = _RejectingApi();
    client = await prepareTestClient(loggedIn: true, httpClient: api);
    client.backgroundSync = false;
    client.httpClient = UploadProgressHttpClient(api);
    room = await seedRoom(client, _roomId);
  });

  tearDown(() async {
    await Future<void>.delayed(const Duration(milliseconds: 100));
    await client.dispose(closeDatabase: true);
  });

  /// Отправляет документ и возвращает текст показанной плашки об ошибке.
  Future<String> sendAndReadSnackBar(WidgetTester tester) async {
    BuildContext? outer;
    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('ru'),
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        home: Scaffold(
          body: Builder(
            builder: (context) {
              outer = context;
              return const SizedBox.shrink();
            },
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump(const Duration(milliseconds: 500));
    showDialog<void>(
      context: outer!,
      builder: (_) => SendFileDialog(
        room: room,
        files: [_doc()],
        outerContext: outer!,
        threadLastEventId: null,
        threadRootEventId: null,
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    await tester.tap(find.text(ru.send));

    // Плашка подготовки сменяется плашкой ошибки.
    String? text;
    for (var i = 0; i < 60 && text == null; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pump(const Duration(milliseconds: 500));
      for (final pill in tester.widgetList<AppToastPill>(
        find.byType(AppToastPill),
      )) {
        if (pill.tone == AppToastTone.error) {
          text = pill.message;
        }
      }
    }
    return text ?? 'плашки об ошибке нет';
  }

  testWidgets(
    'AC:RL-upload-terminal-error-no-retry/8 — 403 без тела (отказ в доступе): '
    'плашка называет причину, заливка одна',
    (tester) async {
      final text = await sendAndReadSnackBar(tester);
      expect(text, ru.noPermission);
      expect(find.text(ru.noPermission), findsOneWidget);
      expect(api.uploads, 1);
    },
  );

  testWidgets(
    'AC:RL-upload-terminal-error-no-retry/8 — квота: плашка показывает причину '
    'сервера, а не «нажмите повтор»',
    (tester) async {
      api.body = jsonEncode({
        'errcode': 'M_QUOTA_EXCEEDED',
        'error': 'Превышена квота хранилища',
      });
      final text = await sendAndReadSnackBar(tester);
      expect(text, 'Превышена квота хранилища');
      expect(text, isNot(ru.uploadFailedTryFromMessage));
      expect(api.uploads, 1);
    },
  );

  /// Свой неотправленный бабл с причиной, которую сохранил диалог отправки.
  Future<void> pumpFailedBubble(
    WidgetTester tester, {
    required String msgtype,
    required String mime,
    required String body,
    required String reason,
  }) async {
    const txid = 'txn-rejected';
    UploadProgressTracker.instance.reportError(txid, reason);
    final event = Event(
      type: EventTypes.Message,
      eventId: txid,
      senderId: client.userID!,
      originServerTs: DateTime(2026, 8, 20, 15, 10),
      room: room,
      status: EventStatus.error,
      content: {
        'msgtype': msgtype,
        'body': body,
        'filename': 'file.bin',
        'info': {'mimetype': mime, 'w': 320, 'h': 240},
      },
      unsigned: {'transaction_id': txid},
    );
    final scrollController = ScrollController();
    addTearDown(scrollController.dispose);
    await tester.runAsync(() async {
      await tester.pumpWidget(
        MaterialApp(
          locale: const Locale('ru'),
          localizationsDelegates: L10n.localizationsDelegates,
          supportedLocales: L10n.supportedLocales,
          home: Provider<liza_matrix.MatrixState>.value(
            value: _State(client),
            child: Scaffold(
              body: ListView(
                controller: scrollController,
                children: [
                  Message(
                    event,
                    timeline: Timeline(
                      room: room,
                      chunk: TimelineChunk(events: [event]),
                    ),
                    scrollController: scrollController,
                    colors: const [Colors.grey, Colors.blue],
                    onSelect: (_) {},
                    onInfoTab: (_) {},
                    scrollToEventId: (_) {},
                    onSwipe: () {},
                    onMention: () {},
                    onEdit: () {},
                    enterThread: null,
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 600));
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump(const Duration(milliseconds: 500));
    });
  }

  testWidgets(
    'AC:RL-upload-terminal-error-no-retry/9 — значок ошибки у картинки с '
    'подписью несёт причину тултипом и Semantics',
    (tester) async {
      final semantics = tester.ensureSemantics();
      final reason = ru.uploadFileTooLargeForServer;
      await pumpFailedBubble(
        tester,
        msgtype: MessageTypes.Image,
        mime: 'image/png',
        body: 'Подпись к фото',
        reason: reason,
      );
      expect(find.byTooltip(reason), findsOneWidget);
      expect(find.bySemanticsLabel(RegExp(reason)), findsWidgets);
      semantics.dispose();
    },
  );

  testWidgets(
    'AC:RL-upload-terminal-error-no-retry/9 — overlay видео пишет причину '
    'текстом под «повторить»',
    (tester) async {
      final reason = ru.uploadFileTooLargeForServer;
      await pumpFailedBubble(
        tester,
        msgtype: MessageTypes.Video,
        mime: 'video/mp4',
        body: 'file.bin',
        reason: reason,
      );
      expect(find.text(reason), findsOneWidget);
      expect(find.byTooltip(reason), findsOneWidget);
      expect(find.text(ru.tryToSendAgain), findsOneWidget);
    },
  );
}

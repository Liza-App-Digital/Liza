// ignore_for_file: depend_on_referenced_packages
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:cross_file/cross_file.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:matrix/matrix.dart';
import 'package:vodozemac/vodozemac.dart' as vod;

import 'package:liza/utils/scheduled_media.dart';
import 'package:liza/utils/pending_send_echo.dart';
import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat/send_file_dialog.dart';
import 'package:liza/pages/chat/scheduled_messages.dart';
import 'package:liza/pages/chat/scheduled_messages_page.dart';
import 'package:liza/pages/chat/recording_input_row.dart';
import 'package:liza/pages/chat/recording_view_model.dart';

import 'test_client.dart';

const _cryptoLibrary = String.fromEnvironment('LIZA_VODOZEMAC_TEST_LIBRARY');

/// ledger:RL-scheduled-messages
void main() {
  late Client client;
  late Room room;
  late _UploadApi api;

  setUpAll(() async {
    if (_cryptoLibrary.isNotEmpty && !vod.isInitialized()) {
      await vod.init(libraryPath: _cryptoLibrary, wasmPath: _cryptoLibrary);
    }
  });

  setUp(() async {
    api = _UploadApi();
    client = await prepareTestClient(loggedIn: true, httpClient: api);
    room = Room(id: '!scheduled:example.invalid', client: client);
  });
  tearDown(() => client.dispose(closeDatabase: true));

  testWidgets('удержание send файла открывает picker без немедленной отправки', (
    tester,
  ) async {
    late BuildContext outer;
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
    unawaited(
      showDialog<void>(
        context: outer,
        builder: (_) => SendFileDialog(
          room: room,
          outerContext: outer,
          files: [
            XFile.fromData(
              Uint8List.fromList([1, 2]),
              name: 'report.pdf',
              path: 'report.pdf',
              mimeType: 'application/pdf',
            ),
          ],
          threadLastEventId: null,
          threadRootEventId: null,
          compress: false,
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    await tester.longPress(find.text(L10n.of(outer).send));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.byType(ScheduleMessageDialog), findsOneWidget);
    expect(api.uploads, isEmpty);
    expect(api.sentEvents, 0);
    await tester.tap(find.byKey(const ValueKey('confirm-schedule')));
    await tester.pump();
    for (var i = 0; i < 30 && api.scheduled.isEmpty; i++) {
      await tester.pump(const Duration(milliseconds: 100));
      await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      });
    }
    await tester.pump(const Duration(milliseconds: 500));
    expect(
      api.scheduled,
      hasLength(1),
      reason:
          'uploads=${api.uploads.length}; requests=${api.paths}; errors=${find.text(L10n.of(outer).scheduledMessageError).evaluate().length}',
    );
    expect(api.scheduled.single['content']['msgtype'], MessageTypes.File);
    expect(api.scheduled.single['content']['url'], 'mxc://example.invalid/1');
    expect(api.sentEvents, 0);
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.byType(SendFileDialog), findsNothing);
    expect(find.byType(ScheduledMessagesPage), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 4));
  });

  testWidgets('удержание voice send использует scheduled callback', (
    tester,
  ) async {
    var scheduled = 0;
    var sent = 0;
    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('ru'),
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        home: Scaffold(
          body: RecordingViewModel(
            builder: (_, state) => RecordingInputRow(
              state: state,
              onSend: (_, _, _, _) async {
                sent++;
              },
              onSchedule: (_) async {
                scheduled++;
              },
            ),
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump(const Duration(milliseconds: 500));
    await tester.longPress(find.byIcon(Icons.send_outlined));
    await tester.pump();
    expect(scheduled, 1);
    expect(sent, 0);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  test(
    'upload не публикует событие, retry сохраняет MXC и voice metadata',
    () async {
      final upload = ScheduledMediaUpload(
        room,
        MatrixAudioFile(
          bytes: Uint8List.fromList([1, 2, 3]),
          name: 'voice.ogg',
          mimeType: 'audio/ogg',
        ),
      );
      final extra = <String, dynamic>{
        'info': {'duration': 1234},
        'org.matrix.msc3245.voice': <String, dynamic>{},
        'org.matrix.msc1767.audio': {
          'duration': 1234,
          'waveform': [0, 512, 1024],
        },
      };
      final first = await upload.prepare(extraContent: extra);
      final retry = await upload.prepare(extraContent: extra);
      // AC:RL-scheduled-messages/9 — upload не вызывает timeline send.
      expect(api.sentEvents, 0);
      expect(room.pendingSendFiles, isEmpty);
      expect(api.uploads, hasLength(1));
      expect(retry, first);
      expect(first['msgtype'], MessageTypes.Audio);
      expect(first['info']['duration'], 1234);
      expect(first['org.matrix.msc1767.audio']['waveform'], [0, 512, 1024]);
    },
  );

  test(
    'сбой thumbnail не повторяет upload основного файла; reply/thread сохранены',
    () async {
      api.failSecondUpload = true;
      final upload = ScheduledMediaUpload(
        room,
        MatrixVideoFile(bytes: Uint8List.fromList([1, 2]), name: 'clip.mp4'),
        thumbnail: MatrixImageFile(
          bytes: Uint8List.fromList([3, 4]),
          name: 'poster.jpg',
        ),
      );
      await expectLater(upload.prepare(), throwsA(isA<MatrixException>()));
      final reply = Event.fromJson({
        'event_id': r'$reply',
        'type': EventTypes.Message,
        'sender': '@bob:example.invalid',
        'origin_server_ts': 1,
        'content': {'msgtype': MessageTypes.Text, 'body': 'hello'},
      }, room);
      final content = await upload.prepare(
        inReplyTo: reply,
        threadRootEventId: r'$root',
      );
      expect(api.uploads, hasLength(3));
      expect(content['url'], 'mxc://example.invalid/1');
      expect(content['info']['thumbnail_url'], 'mxc://example.invalid/3');
      expect(content['m.relates_to']['m.in_reply_to']['event_id'], r'$reply');
      expect(content['m.relates_to']['event_id'], r'$root');
      expect(content['m.mentions']['user_ids'], ['@bob:example.invalid']);
      expect(api.sentEvents, 0);
    },
  );

  test(
    'E2EE main + thumbnail загружены шифротекстом и расшифровываются',
    () async {
      room.setState(
        StrippedStateEvent(
          senderId: client.userID!,
          type: EventTypes.Encryption,
          stateKey: '',
          content: {'algorithm': 'm.megolm.v1.aes-sha2'},
        ),
      );
      final original = Uint8List.fromList([10, 20, 30, 40]);
      final preview = Uint8List.fromList([50, 60, 70]);
      final upload = ScheduledMediaUpload(
        room,
        MatrixFile(bytes: original, name: 'secret.pdf'),
        thumbnail: MatrixImageFile(bytes: preview, name: 'preview.png'),
      );
      final content = await upload.prepare();
      expect(content.containsKey('url'), isFalse);
      expect(content['info'].containsKey('thumbnail_url'), isFalse);
      expect(api.uploads[0], isNot(original));
      expect(api.uploads[1], isNot(preview));
      FutureOr<Uint8List?> decrypt(Map descriptor, Uint8List bytes) =>
          client.nativeImplementations.decryptFile(
            EncryptedFile(
              data: bytes,
              k: descriptor['key']['k'],
              iv: descriptor['iv'],
              sha256: descriptor['hashes']['sha256'],
            ),
          );
      expect(await decrypt(content['file'], api.uploads[0]), original);
      expect(
        await decrypt(content['info']['thumbnail_file'], api.uploads[1]),
        preview,
      );
      expect(await upload.prepare(), content);
      expect(api.uploads, hasLength(2));
      expect(api.sentEvents, 0);
    },
    skip: _cryptoLibrary.isEmpty ? 'Нужна LIZA_VODOZEMAC_TEST_LIBRARY' : false,
  );
}

class _UploadApi extends FakeMatrixApi {
  final uploads = <Uint8List>[];
  final scheduled = <Map<String, dynamic>>[];
  final paths = <String>[];
  var sentEvents = 0;
  var failSecondUpload = false;

  @override
  Future<http.Response> mockIntercept(http.Request request) async {
    paths.add(request.url.path);
    if (request.method == 'GET' &&
        request.url.path.contains('/ru.liza.scheduled/')) {
      return http.Response(jsonEncode({'messages': []}), 200);
    }
    if (request.method == 'PUT' &&
        request.url.path.contains('/ru.liza.scheduled/')) {
      scheduled.add(jsonDecode(request.body) as Map<String, dynamic>);
      return http.Response('{}', 200);
    }
    if (request.url.path.contains('/send/')) sentEvents++;
    if (request.url.path.endsWith('/upload') &&
        request.url.path.contains('/media/')) {
      uploads.add(Uint8List.fromList(request.bodyBytes));
      if (failSecondUpload && uploads.length == 2) {
        return http.Response(
          jsonEncode({'errcode': 'M_TOO_LARGE', 'error': 'test'}),
          413,
        );
      }
      return http.Response(
        jsonEncode({'content_uri': 'mxc://example.invalid/${uploads.length}'}),
        200,
      );
    }
    return super.mockIntercept(request);
  }
}

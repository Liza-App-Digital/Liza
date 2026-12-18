// ignore_for_file: depend_on_referenced_packages

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';

import 'package:liza/pages/chat/events/audio_autoplay_service.dart';
import 'package:liza/pages/chat/events/audio_play_journey.dart';
import 'package:liza/utils/pending_send_echo.dart';

import 'test_client.dart';

class _FakePathProvider extends PathProviderPlatform
    with MockPlatformInterfaceMixin {
  _FakePathProvider(this.tempPath);
  final String tempPath;

  @override
  Future<String?> getTemporaryPath() async => tempPath;
}

/// ledger:RL-laba3012-voice-send
///
/// GlitchTip #2371 (Станислав, Android 3828, 10.12): play голосового до его
/// отправки падал `_TypeError` за 2–15 мс — байты уже были, но имя временного
/// файла бралось из `attachmentOrThumbnailMxcUrl()!`, а `url` у неотправленного
/// ещё нет. Пузырь показывал «!» и слал алёрт `download-fail`.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Client client;
  late Room room;
  late Directory sandbox;

  const roomId = '!voice:example.invalid';
  const txid = 'txn-voice-unsent-1';

  setUp(() async {
    sandbox = Directory.systemTemp.createTempSync('audio_unsent');
    PathProviderPlatform.instance = _FakePathProvider(sandbox.path);
    client = await prepareTestClient(loggedIn: true);
    await client.database.transaction(
      () => client.handleSync(
        buildPendingAttachmentSync(
          roomId: roomId,
          senderId: client.userID!,
          txid: txid,
          msgtype: MessageTypes.Audio,
          name: 'voice.m4a',
          info: {'mimetype': 'audio/mp4', 'size': 3},
        ),
      ),
    );
    room = client.getRoomById(roomId)!;
  });

  tearDown(() async {
    await client.dispose(closeDatabase: true);
    sandbox.deleteSync(recursive: true);
  });

  Future<Event> unsent() async => (await room.getEventById(txid))!;

  test('AC-7: байты есть, url нет → файл готов без _TypeError', () async {
    // AC:RL-laba3012-voice-send/7
    room.pendingSendFiles[txid] = MatrixFile(
      bytes: Uint8List.fromList([1, 2, 3]),
      name: 'voice.m4a',
      mimeType: 'audio/mp4',
    );
    final event = await unsent();
    expect(event.status.isSent, isFalse);
    expect(event.attachmentOrThumbnailMxcUrl(), isNull);
    expect(audioTempFileKey(event), txid);

    final prepared = await prepareAudioPlaybackFile(event);
    expect(prepared.file, isNotNull);
    expect(prepared.file!.readAsBytesSync(), [1, 2, 3]);
  });

  test('AC-7: байтов нет → pending_media, не сбой и не алёрт', () async {
    // AC:RL-laba3012-voice-send/7
    final event = await unsent();
    Object? error;
    try {
      await prepareAudioPlaybackFile(event);
    } catch (e) {
      error = e;
    }
    expect(error, isA<PendingMediaBytesMissingException>());
    expect(isPendingMediaFailure(event, error!), isTrue);
    expect(audioFailKind(event, error), 'pending_media');
  });

  test('AC-8: неотправленное голосовое не попадает в автоцепочку', () async {
    // AC:RL-laba3012-voice-send/8
    room.pendingSendFiles[txid] = MatrixFile(
      bytes: Uint8List.fromList([1, 2, 3]),
      name: 'voice.m4a',
      mimeType: 'audio/mp4',
    );
    final event = await unsent();
    expect(event.messageType, MessageTypes.Audio);
    expect(isAudioEvent(event), isFalse);
  });

  test('отправленное без байтов-исключения классифицируется как раньше', () {
    final event = Event(
      content: {'msgtype': MessageTypes.Audio, 'url': 'mxc://x/abc'},
      type: EventTypes.Message,
      eventId: r'$sent',
      senderId: '@a:x',
      originServerTs: DateTime(2026),
      room: room,
    );
    expect(audioTempFileKey(event), 'abc');
    expect(audioFailKind(event, const SocketException('x')), 'network');
  });
}

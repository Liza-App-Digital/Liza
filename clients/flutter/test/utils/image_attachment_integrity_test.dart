// ledger:RL-image-attachment-integrity
// LABA-3443. Реальные Room.sendFileEvent и Event.downloadAndDecryptAttachment
// с локальной заменой HTTP. Проверяем именно переданные байты и JSON сообщения.
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:cross_file/cross_file.dart';
import 'package:http/http.dart' as http;
import 'package:image/image.dart' as img;
import 'package:matrix/matrix.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/l10n/l10n_ru.dart';
import 'package:liza/pages/chat/send_file_dialog.dart';
import 'package:liza/utils/compress_image.dart';
import 'package:liza/utils/matrix_sdk_extensions/event_extension.dart';
import 'package:liza/utils/matrix_sdk_extensions/matrix_file_extension.dart';
import 'package:liza/utils/pending_send_echo.dart';
import 'package:liza/utils/safe_image_resizer.dart';

import '../sdk_upgrade/sdk_adapter.dart';
import 'test_client.dart';

class _MediaApi extends FakeMatrixApi {
  final uploads = <Uint8List>[];
  final messages = <Map<String, dynamic>>[];
  late Uint8List payload;
  String contentType = 'image/png';
  int status = 200;
  bool chunked = false;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (request.url.path.contains('/download/')) {
      return http.StreamedResponse(
        Stream.value(payload),
        status,
        headers: {
          'content-type': contentType,
          if (status == 206)
            'content-range': 'bytes 0-${payload.length - 1}/${payload.length}',
        },
        contentLength: chunked ? null : payload.length,
      );
    }
    return super.send(request);
  }

  @override
  Future<http.Response> mockIntercept(http.Request request) async {
    if (request.url.path.endsWith('/upload')) {
      uploads.add(request.bodyBytes);
      return http.Response(
        jsonEncode({'content_uri': 'mxc://example.com/image${uploads.length}'}),
        200,
      );
    }
    if (request.url.path.contains('/send/m.room.message/')) {
      messages.add(jsonDecode(request.body) as Map<String, dynamic>);
    }
    return super.mockIntercept(request);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Client client;
  late Room room;
  late _MediaApi api;
  late Directory cache;
  final png = img.encodePng(img.Image(width: 1920, height: 108), level: 0);

  setUp(() async {
    api = _MediaApi()..payload = png;
    cache = await Directory.systemTemp.createTemp('liza-image-');
    addTearDown(() => cache.delete(recursive: true));
    client = await prepareTestClient(
      loggedIn: true,
      httpClient: api,
      fileStorageLocation: cache.uri,
      maxFileSize: 10 * 1000 * 1000,
    );
    addTearDown(() => client.dispose(closeDatabase: true));
    client.backgroundSync = false;
    client.customImageResizer = (args) async => safeResizeImageSync(args);
    room = await seedRoom(
      client,
      '!1234:fakeServer.notExisting',
      timeline: [
        rawEvent(
          type: EventTypes.Message,
          sender: '@bob:example.invalid',
          content: {'msgtype': 'm.text', 'body': 'привет'},
        ),
      ],
    );
  });

  Event attachment(int size, {String type = 'm.image'}) => buildEvent(
    room,
    rawEvent(
      type: EventTypes.Message,
      sender: '@bob:example.invalid',
      content: {
        'msgtype': type,
        'body': 'screen.png',
        'url': 'mxc://example.com/original',
        'info': {
          'size': size,
          'mimetype': 'image/png',
          'thumbnail_url': 'mxc://example.com/preview',
          'thumbnail_info': {'size': 27, 'mimetype': 'image/png'},
        },
      },
    ),
  );

  testWidgets(
    'отправка в чат — размер в сообщении совпадает с POST /upload '
    'AC:RL-image-attachment-integrity/1',
    (tester) async {
      await tester.pumpWidget(
        const MaterialApp(
          localizationsDelegates: L10n.localizationsDelegates,
          supportedLocales: L10n.supportedLocales,
          home: Scaffold(body: SizedBox.shrink()),
        ),
      );
      await tester.pumpAndSettle();
      final context = tester.element(find.byType(Scaffold));
      await tester.runAsync(
        () => executeAttachmentSend(
          room: room,
          files: [
            XFile.fromData(
              png,
              name: 'screen.png',
              path: 'screen.png',
              mimeType: 'image/png',
            ),
          ],
          compress: true,
          captionText: '',
          scaffoldMessenger: ScaffoldMessenger.of(context),
          l10n: L10n.of(context),
          theme: Theme.of(context),
        ),
      );
      await tester.pumpAndSettle();
      final message = api.messages.single;
      expect(message['url'], 'mxc://example.com/image1');
      final info = message['info'] as Map<String, dynamic>;
      expect(info['size'], api.uploads.first.length);
      if (info.containsKey('thumbnail_info')) {
        expect(info['thumbnail_info']['size'], api.uploads.last.length);
      }
      if (defaultTargetPlatform == TargetPlatform.windows ||
          defaultTargetPlatform == TargetPlatform.linux) {
        expect(api.uploads.first.length, lessThan(png.length));
        expect(img.decodePng(api.uploads.first)!.width, 1600);
        expect(info['w'], 1600);
      }
      api.payload = api.uploads.first;
      final received = buildEvent(
        room,
        rawEvent(
          type: EventTypes.Message,
          sender: '@bob:example.invalid',
          content: message,
        ),
      );
      final file = await tester.runAsync(
        () => received.downloadAndDecryptAttachmentHealed(),
      );
      expect(listEquals(file?.bytes, api.uploads.first), isTrue);
    },
    variant: const TargetPlatformVariant({
      TargetPlatform.windows,
      TargetPlatform.linux,
      TargetPlatform.macOS,
      TargetPlatform.android,
      TargetPlatform.iOS,
    }),
  );

  test('повтор из старой очереди готовит одну версию до отправки', () async {
    const txid = 'tx-image-retry';
    final file = MatrixImageFile(bytes: png, name: 'screen.png');
    room.pendingSendFiles[txid] = file;
    final event = buildEvent(
      room,
      rawEvent(
        type: EventTypes.Message,
        sender: client.userID!,
        eventId: txid,
        unsigned: {'transaction_id': txid, 'shrink_image_max_dimension': 1600},
        content: {'msgtype': 'm.image', 'body': file.name, 'info': file.info},
      ),
      status: EventStatus.error,
    );
    expect(await resendPendingFile(event), isNotNull);
    expect(api.uploads.first.length, lessThan(png.length));
    expect(api.messages.single['info']['size'], api.uploads.first.length);
  });

  test('GIF и ошибка уменьшения сохраняют оригинал', () async {
    final gif = MatrixImageFile(
      bytes: img.encodeGif(img.Image(width: 4, height: 4)),
      name: 'animation.gif',
    );
    var resizes = 0;
    client.customImageResizer = (_) async {
      resizes++;
      throw const FormatException();
    };
    expect(await prepareImageForUpload(client, gif, 1600), same(gif));
    expect(resizes, 0);
    final image = MatrixImageFile(bytes: png, name: 'screen.png');
    expect(await prepareImageForUpload(client, image, 1600), same(image));
    expect(resizes, 1);
  });

  test(
    'размеры из LABA-3443 — скачивание и запись полного файла на диск',
    () async {
      // Синтетическая картинка, её размер в точности совпадает с обращением.
      final bmp = img.encodeBmp(img.Image(width: 924, height: 1033));
      expect(bmp.length, 2863614);
      api.payload = bmp;
      api.contentType = 'application/octet-stream';
      final event = attachment(142158);
      final file = await event.downloadAndDecryptAttachmentHealed();
      final saved = await file.saveToDisk(L10nRu(), directory: cache);
      expect(listEquals(await File(saved!).readAsBytes(), bmp), isTrue);
      expect(
        listEquals(await client.database.getFile(event.attachmentMxcUrl!), bmp),
        isTrue,
      );
    },
  );

  for (final size in [142158, png.length + 100]) {
    test('старая картинка с размером $size сохраняется без изменений '
        'AC:RL-image-attachment-integrity/2', () async {
      final file = await attachment(size).downloadAndDecryptAttachmentHealed();
      expect(listEquals(file.bytes, png), isTrue);
    });
  }

  test('JPEG без Content-Length и полный ответ 206', () async {
    final jpeg = img.encodeJpg(img.Image(width: 32, height: 16));
    api.chunked = true;
    api.payload = Uint8List.sublistView(jpeg, 0, jpeg.length - 2);
    final event = attachment(100);
    await expectLater(
      event.downloadAndDecryptAttachmentHealed(),
      throwsA(isA<MediaDownloadException>()),
    );
    api.payload = jpeg;
    expect((await event.downloadAndDecryptAttachmentHealed()).bytes, jpeg);
    await client.database.deleteFile(event.attachmentMxcUrl!);
    api.status = 206;
    api.chunked = false;
    api.payload = png;
    expect(
      listEquals((await event.downloadAndDecryptAttachmentHealed()).bytes, png),
      isTrue,
    );
  });

  test('обрыв, ошибка и данные другого типа не попадают в кэш '
      'AC:RL-image-attachment-integrity/3', () async {
    final event = attachment(20);
    for (final data in [
      Uint8List(0),
      Uint8List.sublistView(png, 0, png.length - 12),
      Uint8List.fromList(utf8.encode('<html>gateway error</html>')),
      Uint8List.fromList(utf8.encode('{"errcode":"M_NOT_FOUND"}')),
      Uint8List(200),
    ]) {
      api.payload = data;
      await expectLater(
        event.downloadAndDecryptAttachmentHealed(),
        throwsA(isA<MediaDownloadException>()),
      );
      expect(await client.database.getFile(event.attachmentMxcUrl!), isNull);
    }
    api.payload = png;
    api.status = 404;
    await expectLater(
      event.downloadAndDecryptAttachmentHealed(),
      throwsA(isA<MediaDownloadException>()),
    );
    api.status = 200;
    api.contentType = 'text/html';
    await expectLater(
      event.downloadAndDecryptAttachmentHealed(),
      throwsA(isA<MediaDownloadException>()),
    );
    api.contentType = 'image/png';
    expect(await client.database.getFile(event.attachmentMxcUrl!), isNull);
    await expectLater(
      attachment(2000).downloadAndDecryptAttachmentHealed(getThumbnail: true),
      throwsA(isA<http.ClientException>()),
    );
    for (final type in ['m.file', 'm.audio', 'm.video']) {
      await expectLater(
        attachment(20, type: type).downloadAndDecryptAttachmentHealed(),
        throwsA(isA<http.ClientException>()),
      );
    }
  });
}

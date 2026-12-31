import 'dart:io';
import 'dart:ui' show AppLifecycleState;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:matrix/matrix.dart';
import 'package:path/path.dart' as p;

import 'package:liza/utils/atomic_write.dart';
import 'package:liza/utils/clipboard_safe.dart';
import 'package:liza/utils/foreground_witness.dart';
import 'package:liza/utils/matrix_sdk_extensions/event_extension.dart';
import 'package:liza/utils/push_helper.dart';
import 'test_client.dart';

class _MissingEventClient extends Fake implements Client {
  _MissingEventClient({required this.clientName});

  @override
  final String clientName;

  @override
  bool isLogged() => true;

  @override
  Future<Event?> getEventByPushNotification(
    PushNotification notification, {
    bool storeInDatabase = true,
    Duration timeoutForServerRequests = const Duration(seconds: 8),
    bool returnNullIfSeen = true,
  }) async {
    throw Exception('Unable to find event for this push notification!');
  }
}

class _FakeNotificationsPlugin extends Fake
    implements FlutterLocalNotificationsPlugin {
  int showCalls = 0;

  @override
  Future<void> show(
    int id,
    String? title,
    String? body,
    NotificationDetails? notificationDetails, {
    String? payload,
  }) async {
    showCalls++;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() {
    ForegroundWitness.webDocumentHiddenOverride = null;
    ForegroundWitness.webVisibilityListenerOverride = null;
    clipboardSetDataOverride = null;
    debugDefaultTargetPlatformOverride = null;
  });

  group('Web-aware ForegroundWitness (LABA-3445 MEDIA-DOWNLOAD)', () {
    test('таблица начальных состояний mobile vs Web', () {
      // Mobile: null lifecycle считается заморозкой (старт в фоне от пуша).
      expect(
        ForegroundWitness.resolveInitialSuspended(
          lifecycle: null,
          isWeb: false,
          documentHidden: null,
        ),
        isTrue,
      );
      // Web: видимая вкладка с null lifecycle НЕ считается заморозкой.
      expect(
        ForegroundWitness.resolveInitialSuspended(
          lifecycle: null,
          isWeb: true,
          documentHidden: false,
        ),
        isFalse,
      );
      // Web: скрытая вкладка — заморозка, даже если lifecycle == resumed.
      expect(
        ForegroundWitness.resolveInitialSuspended(
          lifecycle: AppLifecycleState.resumed,
          isWeb: true,
          documentHidden: true,
        ),
        isTrue,
      );
      // Web: DOM недоступен + null lifecycle — не зависаем (false).
      expect(
        ForegroundWitness.resolveInitialSuspended(
          lifecycle: null,
          isWeb: true,
          documentHidden: null,
        ),
        isFalse,
      );
      // Web: inactive + visible DOM — не заморожено.
      expect(
        ForegroundWitness.resolveInitialSuspended(
          lifecycle: AppLifecycleState.inactive,
          isWeb: true,
          documentHidden: false,
        ),
        isFalse,
      );
    });

    test(
      'Web скрытие вкладки даёт ровно один повтор после возврата без дубля onResume и снимает listener в dispose',
      () async {
        var hidden = false;
        void Function(bool)? domCallback;
        var detached = false;

        ForegroundWitness.webDocumentHiddenOverride = () => hidden;
        ForegroundWitness.webVisibilityListenerOverride = (cb) {
          domCallback = cb;
          return () => detached = true;
        };

        final witness = ForegroundWitness.attach();
        expect(witness.suspended, isFalse);

        var resumeEvents = 0;
        final sub = witness.onResume.listen((_) => resumeEvents++);

        var attempts = 0;
        final future = retryOnceAfterSuspension<String>(
          () async {
            attempts++;
            if (attempts == 1) {
              hidden = true;
              domCallback!(true);
              throw http.ClientException('Connection closed while receiving data');
            }
            return 'ok';
          },
          witness,
        );

        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(attempts, 1);
        expect(witness.suspended, isTrue);

        // Возврат на вкладку: DOM + Flutter lifecycle не должны давать 2 onResume.
        hidden = false;
        domCallback!(false);
        witness.onStateChange(AppLifecycleState.resumed);

        expect(await future, 'ok');
        expect(attempts, 2);
        await Future<void>.delayed(Duration.zero);
        expect(resumeEvents, 1);

        await sub.cancel();
        witness.dispose();
        // Повторный dispose идемпотентен (P2-2).
        witness.dispose();
        expect(detached, isTrue);
      },
    );

    test('P2-2: dispose() скрытого witness немедленно отпускает untilForeground()', () async {
      final witness = ForegroundWitness.manual(initial: AppLifecycleState.hidden);
      expect(witness.suspended, isTrue);
      final wait = witness.untilForeground();
      witness.dispose();
      witness.dispose();
      await expectLater(wait, completes);
    });
  });

  group('Safe Clipboard helper (GT-2507)', () {
    test('успешное копирование возвращает true', () async {
      String? captured;
      clipboardSetDataOverride = (data) async {
        captured = data.text;
      };
      expect(await copyTextToClipboard('hello'), isTrue);
      expect(captured, 'hello');
    });

    test(
      'PlatformException(copy_fail) возвращает false без проброса и без утечки текста в логи',
      () async {
        Logs().outputEvents.clear();
        clipboardSetDataOverride = (_) async {
          throw PlatformException(
            code: 'copy_fail',
            message: 'Clipboard.setData failed.',
          );
        };
        const secret = 'TOP_SECRET_INVITE_TOKEN_12345';
        expect(await copyTextToClipboard(secret), isFalse);
        final allLogs = Logs().outputEvents.map((e) => e.title).join('\n');
        expect(allLogs, isNot(contains(secret)));
      },
    );
  });

  group('Media attachment unavailable guard (GT-2501/2502)', () {
    test(
      'sent-событие без MXC URL и без локальных байтов бросает MediaAttachmentUnavailableException до SDK',
      () async {
        final client = await prepareTestClient(loggedIn: true);
        final room = Room(id: '!r:example', client: client);
        final event = Event(
          eventId: r'$video_no_url',
          type: EventTypes.Message,
          room: room,
          senderId: '@alice:example',
          originServerTs: DateTime.now(),
          status: EventStatus.synced,
          content: {'msgtype': MessageTypes.Video, 'body': 'clip.mp4'},
        );

        await expectLater(
          event.downloadAndDecryptAttachmentHealed(),
          throwsA(
            isA<MediaAttachmentUnavailableException>().having(
              (e) => e.redacted,
              'redacted',
              isFalse,
            ),
          ),
        );
      },
    );

    test(
      'redacted-событие бросает MediaAttachmentUnavailableException(redacted: true)',
      () async {
        final client = await prepareTestClient(loggedIn: true);
        final room = Room(id: '!r:example', client: client);
        final event = Event(
          eventId: r'$video_redacted',
          type: EventTypes.Message,
          room: room,
          senderId: '@alice:example',
          originServerTs: DateTime.now(),
          status: EventStatus.synced,
          content: {},
          unsigned: {
            'redacted_because': {
              'type': EventTypes.Redaction,
              'event_id': r'$redaction_evt',
              'sender': '@alice:example',
              'origin_server_ts': 1700000000000,
              'content': <String, Object?>{},
            },
          },
        );

        await expectLater(
          event.downloadAndDecryptAttachmentHealed(),
          throwsA(
            isA<MediaAttachmentUnavailableException>().having(
              (e) => e.redacted,
              'redacted',
              isTrue,
            ),
          ),
        );
      },
    );

    test(
      'P1-7: E2EE-событие с file-map без file.url бросает MediaAttachmentUnavailableException',
      () async {
        final client = await prepareTestClient(loggedIn: true);
        final room = Room(id: '!r:example', client: client);
        final event = Event(
          eventId: r'$video_e2ee_broken',
          type: EventTypes.Message,
          room: room,
          senderId: '@alice:example',
          originServerTs: DateTime.now(),
          status: EventStatus.synced,
          content: {
            'msgtype': MessageTypes.Video,
            'body': 'secret.mp4',
            'file': <String, Object?>{'v': 'v2'},
          },
        );

        expect(event.isAttachmentEncrypted, isTrue);
        expect(event.attachmentMxcUrl, isNull);
        await expectLater(
          event.downloadAndDecryptAttachmentHealed(),
          throwsA(
            isA<MediaAttachmentUnavailableException>().having(
              (e) => e.redacted,
              'redacted',
              isFalse,
            ),
          ),
        );
      },
    );
  });

  group('Windows errno=32 openDownloadedFile (GT-2243)', () {
    test('идентичный файл переиспользуется без перезаписи', () async {
      final root = await Directory.systemTemp.createTemp('liza_open_reuse_');
      addTearDown(() => root.delete(recursive: true));
      final bytes = Uint8List.fromList([1, 2, 3, 4, 5, 6]);
      final file = MatrixFile(bytes: bytes, name: 'report.pdf');

      final existingDir = Directory(p.join(root.path, 'attachments', 'k1'));
      await existingDir.create(recursive: true);
      final existing = File(p.join(existingDir.path, 'report.pdf'));
      await existing.writeAsBytes(bytes);

      var writeCalls = 0;
      String? openedPath;
      final res = await openDownloadedFile(
        file,
        'k1',
        tmpRoot: root,
        isWindowsOverride: true,
        writer: (f, b) async {
          writeCalls++;
          await writeFileAtomically(f, b);
        },
        opener: (path) async {
          openedPath = path;
          return null;
        },
        onError: () => fail('unexpected onError'),
      );

      expect(res.outcome, 'ok');
      expect(writeCalls, 0);
      expect(openedPath, existing.path);
    });

    test(
      'при Windows errno=32 и отличающемся содержимом создаётся уникальная копия с сохранением расширения',
      () async {
        final root = await Directory.systemTemp.createTemp('liza_open_lock_');
        addTearDown(() => root.delete(recursive: true));
        final oldBytes = Uint8List.fromList([9, 9, 9]);
        final newBytes = Uint8List.fromList([1, 2, 3, 4]);
        final file = MatrixFile(bytes: newBytes, name: 'sheet.xlsx');

        final existingDir = Directory(p.join(root.path, 'attachments', 'k2'));
        await existingDir.create(recursive: true);
        final existing = File(p.join(existingDir.path, 'sheet.xlsx'));
        await existing.writeAsBytes(oldBytes);

        String? openedPath;
        final res = await openDownloadedFile(
          file,
          'k2',
          tmpRoot: root,
          isWindowsOverride: true,
          writer: (f, b) async {
            if (f.path == existing.path) {
              throw FileSystemException(
                'Cannot rename file',
                f.path,
                const OSError('sharing violation', 32),
              );
            }
            await writeFileAtomically(f, b);
          },
          opener: (path) async {
            openedPath = path;
            return null;
          },
          onError: () => fail('unexpected onError'),
        );

        expect(res.outcome, 'ok');
        expect(openedPath, isNotNull);
        expect(openedPath, isNot(existing.path));
        expect(p.extension(openedPath!), '.xlsx');
        expect(await File(openedPath!).readAsBytes(), newBytes);
        // Исходная копия пользователя не затёрта.
        expect(await existing.readAsBytes(), oldBytes);
      },
    );

    test(
      'P2-1: на Windows существующий изменённый файл не затирается — сразу создаётся отдельная копия',
      () async {
        final root = await Directory.systemTemp.createTemp('liza_open_modified_');
        addTearDown(() => root.delete(recursive: true));
        final userEditedBytes = Uint8List.fromList([7, 7, 7]);
        final newBytes = Uint8List.fromList([1, 2, 3, 4]);
        final file = MatrixFile(bytes: newBytes, name: 'doc.docx');

        final existingDir = Directory(p.join(root.path, 'attachments', 'k4'));
        await existingDir.create(recursive: true);
        final existing = File(p.join(existingDir.path, 'doc.docx'));
        await existing.writeAsBytes(userEditedBytes);

        final writtenPaths = <String>[];
        String? openedPath;
        final res = await openDownloadedFile(
          file,
          'k4',
          tmpRoot: root,
          isWindowsOverride: true,
          writer: (f, b) async {
            writtenPaths.add(f.path);
            await writeFileAtomically(f, b);
          },
          opener: (path) async {
            openedPath = path;
            return null;
          },
          onError: () => fail('unexpected onError'),
        );

        expect(res.outcome, 'ok');
        expect(writtenPaths, hasLength(1));
        expect(writtenPaths.single, isNot(existing.path));
        expect(openedPath, writtenPaths.single);
        expect(p.extension(openedPath!), '.docx');
        expect(await existing.readAsBytes(), userEditedBytes);
      },
    );

    test('ошибка заполненного диска (errno=28) остаётся видимой ошибкой', () async {
      final root = await Directory.systemTemp.createTemp('liza_open_enospc_');
      addTearDown(() => root.delete(recursive: true));
      final file = MatrixFile(bytes: Uint8List.fromList([1, 2]), name: 'a.pdf');

      var onErrorCalled = false;
      final res = await openDownloadedFile(
        file,
        'k3',
        tmpRoot: root,
        isWindowsOverride: true,
        writer: (f, b) async {
          throw FileSystemException(
            'No space left on device',
            f.path,
            const OSError('No space left on device', 28),
          );
        },
        opener: (_) async => null,
        onError: () => onErrorCalled = true,
      );

      expect(res.outcome, 'failed');
      expect(onErrorCalled, isTrue);
    });
  });

  group('Missing push event (GT-2246)', () {
    test(
      'isMissingPushEventError: точное совпадение с SDK, отрицательные кейсы для StateError/FormatException/обёрток (P2-6)',
      () {
        final err = Exception('Unable to find event for this push notification!');
        expect(isMissingPushEventError(err), isTrue);
        expect(isTransientServerOrNetworkError(err), isFalse);

        // Отрицательные кейсы — не проглатываем логические ошибки.
        expect(
          isMissingPushEventError(
            StateError('Unable to find event for this push notification!'),
          ),
          isFalse,
        );
        expect(
          isMissingPushEventError(
            const FormatException(
              'Unable to find event for this push notification!',
            ),
          ),
          isFalse,
        );
        expect(
          isMissingPushEventError(
            Exception(
              'Wrapped: Unable to find event for this push notification!',
            ),
          ),
          isFalse,
        );
      },
    );

    test('pushHelper на macOS при missing event не бросает и не показывает второй баннер', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final plugin = _FakeNotificationsPlugin();
      final client = _MissingEventClient(clientName: 'c1');

      await expectLater(
        pushHelper(
          PushNotification(eventId: r'$gone', roomId: '!r:example'),
          client: client,
          flutterLocalNotificationsPlugin: plugin,
        ),
        completes,
      );
      expect(plugin.showCalls, 0);
    });

    test('pushHelper на Android при missing event сохраняет generic-баннер и не бросает', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      final plugin = _FakeNotificationsPlugin();
      final client = _MissingEventClient(clientName: 'c1');

      await expectLater(
        pushHelper(
          PushNotification(eventId: r'$gone', roomId: '!r:example'),
          client: client,
          flutterLocalNotificationsPlugin: plugin,
        ),
        completes,
      );
      expect(plugin.showCalls, 1);
    });
  });
}

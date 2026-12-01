// Страж реестра регрессии: ledger:RL-matrix-sdk-upgrade (AC-24, С4).
//
// Зашифрованные фото и видео в E2EE-чате на НАСТОЯЩЕМ vodozemac 0.10 (host-
// `flutter test` его не грузит). Два headless-клиента локального стека:
// отправитель шифрует файл (AES-CTR вложения + megolm события), получатель
// расшифровывает событие своим устройством и открывает файл обоими путями
// приложения:
//   - фото — `Event.downloadAndDecryptAttachment` (путь превью и просмотра);
//   - видео — `E2eeMediaProxy` (путь плеера): HTTP-запрос с Range с середины
//     файла, расшифровка `CryptoUtils.aesCtr` со сдвигом счётчика.
//
// Запуск (стек `make local-up` + `make local-seed-e2e`):
//   flutter test integration_test/sdk_upgrade/e2ee_media_runtime_test.dart -d <сим>
//   (Android: --dart-define=E2E_HOMESERVER=http://localhost:8008 + adb reverse)
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_vodozemac/flutter_vodozemac.dart' as vod;
import 'package:integration_test/integration_test.dart';
import 'package:matrix/encryption/utils/base64_unpadded.dart';
import 'package:matrix/matrix.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:liza/utils/custom_http_client.dart';
import 'package:liza/utils/e2ee_media_proxy.dart';
import '../liza/e2e_config.dart';

final _resultPath = Platform.environment['LIZA_PILOT_RESULT'];

void _step(String message) {
  // Файл шагов читает Windows-пилот; песочница macOS в /tmp не пускает.
  try {
    if (_resultPath != null) {
      File(_resultPath!).writeAsStringSync('$message\n', mode: FileMode.append);
    }
  } on FileSystemException catch (_) {}
}

Future<void> _waitFor(
  FutureOr<bool> Function() cond,
  String what, {
  Duration timeout = const Duration(seconds: 60),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!await cond()) {
    if (DateTime.now().isAfter(deadline)) {
      throw TimeoutException('не дождались: $what');
    }
    await Future.delayed(const Duration(milliseconds: 300));
  }
}

Future<Client> _login(E2eUser user, DatabaseFactory factory) async {
  final name =
      'e2ee_media_${user.name}_${DateTime.now().microsecondsSinceEpoch}';
  final dbPath = p.join((await getTemporaryDirectory()).path, '$name.sqlite');
  final db = await factory.openDatabase(
    dbPath,
    options: OpenDatabaseOptions(singleInstance: false),
  );
  final client = Client(
    name,
    database: await MatrixSdkDatabase.init(name, database: db),
    httpClient: CustomHttpClient.createHTTPClient(),
    supportedLoginTypes: {AuthenticationTypes.password},
  );
  await client.checkHomeserver(E2eConfig.homeserver);
  await client.login(
    LoginType.mLoginPassword,
    identifier: AuthenticationUserIdentifier(user: user.name),
    password: user.password,
    initialDeviceDisplayName: 'Liza e2ee media runtime',
  );
  await _waitFor(() => client.prevBatch != null, 'первый sync ${user.name}');
  return client;
}

Uint8List _randomBytes(int n, int seed) {
  final r = Random(seed);
  return Uint8List.fromList(List.generate(n, (_) => r.nextInt(256)));
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  late Client sender;
  late Client receiver;
  late Room senderRoom;

  setUpAll(() async {
    await vod.init(wasmPath: './assets/assets/vodozemac/');
    sqfliteFfiInit();
    final factory = createDatabaseFactoryFfi();
    sender = await _login(E2eConfig.userB, factory);
    receiver = await _login(E2eConfig.userC, factory);
    expect(sender.encryptionEnabled, isTrue, reason: 'vodozemac поднят');

    final roomId = await sender.createRoom(
      invite: [receiver.userID!],
      initialState: [
        StateEvent(
          type: EventTypes.Encryption,
          content: {'algorithm': AlgorithmTypes.megolmV1AesSha2},
        ),
      ],
    );
    await _waitFor(
      () => receiver.getRoomById(roomId)?.membership == Membership.invite,
      'приглашение получателю',
    );
    await receiver.getRoomById(roomId)!.join();
    await _waitFor(() async {
      final room = sender.getRoomById(roomId);
      if (room == null) return false;
      final members = await room.requestParticipants();
      return members.any(
        (u) => u.id == receiver.userID && u.membership == Membership.join,
      );
    }, 'отправитель видит вступление');
    senderRoom = sender.getRoomById(roomId)!;
    expect(senderRoom.encrypted, isTrue);
  });

  tearDownAll(() async {
    for (final c in [sender, receiver]) {
      try {
        await c.logout();
      } catch (_) {}
      await c.dispose(closeDatabase: true);
    }
    _step('done');
  });

  Future<Event> sendAndReceive(MatrixFile file) async {
    final eventId = await senderRoom.sendFileEvent(file);
    expect(eventId, isNotNull);
    final room = receiver.getRoomById(senderRoom.id)!;
    Event? got;
    await _waitFor(() async {
      final e = await room.getEventById(eventId!);
      if (e == null) return false;
      got = e.type == EventTypes.Encrypted
          ? await receiver.encryption!.decryptRoomEvent(e)
          : e;
      return got!.type == EventTypes.Message;
    }, 'получатель расшифровал событие megolm');
    expect(got!.content['file'], isA<Map>(), reason: 'вложение зашифровано');
    expect(got!.content['url'], isNull);
    return got!;
  }

  test('фото: зашифрованное вложение открывается у получателя', () async {
    try {
      final bytes = _randomBytes(256 * 1024 + 7, 1);
      final event = await sendAndReceive(
        MatrixFile(bytes: bytes, name: 'photo.jpg', mimeType: 'image/jpeg'),
      );
      final file = await event.downloadAndDecryptAttachment();
      expect(file.bytes, bytes);
      _step('E2EE-PHOTO OK');
    } catch (e) {
      _step('E2EE-PHOTO FAIL: $e');
      rethrow;
    }
  });

  test('видео: прокси плеера и перемотка расшифровываются', () async {
    try {
      final bytes = _randomBytes(1024 * 1024 + 13, 2);
      final event = await sendAndReceive(
        MatrixVideoFile(bytes: bytes, name: 'video.mp4', mimeType: 'video/mp4'),
      );
      final http = HttpClient();
      try {
        // Весь файл через прокси плеера (путь воспроизведения).
        final url = await E2eeMediaProxy.instance.registerSession(event: event);
        final res = await (await http.getUrl(Uri.parse(url))).close();
        expect(res.statusCode, 200);
        expect((await res.toList()).expand((c) => c).toList(), bytes);

        // Перемотка: локальный Synapse Range не поддерживает (на проде — MMR),
        // поэтому сдвиг счётчика CTR проверяем той же функцией прокси на
        // скачанном шифротексте. Начало не кратно 16 — сдвиг внутри блока.
        final uri = await E2eeMediaProxy.resolveE2eeDownloadUri(event);
        final req = await http.getUrl(uri);
        req.headers.set(
          HttpHeaders.authorizationHeader,
          'Bearer ${receiver.accessToken}',
        );
        final enc = (await (await req.close()).toList())
            .expand((c) => c)
            .toList();
        final file = event.content['file'] as Map;
        const start = 300005;
        final aligned = start - start % 16;
        final seek = await E2eeMediaProxy.decryptCtrStream(
          encryptedBody: Stream.value(enc.sublist(aligned)),
          keyBytes: base64decodeUnpadded(
            base64.normalize((file['key'] as Map)['k'] as String),
          ),
          baseIv: base64decodeUnpadded(base64.normalize(file['iv'] as String)),
          rangeStart: start,
        ).expand((c) => c).toList();
        expect(seek, bytes.sublist(start));
      } finally {
        http.close(force: true);
      }
      _step('E2EE-VIDEO OK');
    } catch (e) {
      _step('E2EE-VIDEO FAIL: $e');
      rethrow;
    }
  });
}

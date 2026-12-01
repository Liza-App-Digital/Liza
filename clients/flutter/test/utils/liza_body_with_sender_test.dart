import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';

import 'package:liza/utils/liza_body_with_sender.dart';
import 'test_client.dart';

// ledger:RL-matrix-sdk-upgrade
//
// `lizaBodyWithSender` возвращает префикс «Имя:», который matrix 15 молча
// убрал из `calcLocalizedBodyFallback(withSenderNamePrefix: true)`. Семантика —
// как у SDK ≤ 14: префикс только у текстовых типов, «Вы» для своих, без
// префикса у удалённого и у медиа (имя уже внутри строки).
// Поверхности на реальных виджетах — test/sdk_upgrade/preview_sender_oracle_test.dart.

const _peer = '@peer:example.invalid';

void main() {
  late Client client;
  late Room room;
  final i18n = MatrixDefaultLocalizations();

  setUpAll(() async {
    client = await prepareTestClient(loggedIn: true);
    room = Room(id: '!r:example.invalid', client: client);
  });

  tearDownAll(() => client.dispose(closeDatabase: true));

  Event msg(
    String msgtype, {
    String sender = _peer,
    String body = 'привет',
    Map<String, Object?>? unsigned,
    String type = EventTypes.Message,
  }) => Event(
    eventId: '\$e-$msgtype-$sender-${unsigned != null}',
    senderId: sender,
    originServerTs: DateTime.fromMillisecondsSinceEpoch(1000),
    type: type,
    content: {'msgtype': msgtype, 'body': body},
    unsigned: unsigned,
    room: room,
  );

  test('без флага — ровно тело SDK', () {
    final e = msg(MessageTypes.Text);
    expect(lizaBodyWithSender(e, i18n), e.calcLocalizedBody(i18n));
    expect(lizaBodyWithSender(e, i18n), 'привет');
  });

  test('текстовые типы — «Имя: тело», имя из памяти/localpart', () {
    for (final t in [
      MessageTypes.Text,
      MessageTypes.Notice,
      MessageTypes.Emote,
      MessageTypes.None,
    ]) {
      final e = msg(t);
      final name = e.senderFromMemoryOrFallback.calcDisplayname(i18n: i18n);
      expect(
        lizaBodyWithSender(e, i18n, withSenderNamePrefix: true),
        '$name: ${e.calcLocalizedBody(i18n)}',
        reason: t,
      );
    }
  });

  test('своё сообщение — «Вы: тело»', () {
    final e = msg(MessageTypes.Text, sender: client.userID!);
    expect(
      lizaBodyWithSender(e, i18n, withSenderNamePrefix: true),
      '${i18n.you}: привет',
    );
  });

  test('медиа — без второго префикса (имя уже в строке SDK)', () {
    for (final t in [
      MessageTypes.Image,
      MessageTypes.File,
      MessageTypes.Audio,
      MessageTypes.Video,
    ]) {
      final e = msg(t);
      expect(
        lizaBodyWithSender(e, i18n, withSenderNamePrefix: true),
        e.calcLocalizedBody(i18n),
        reason: t,
      );
    }
  });

  test('удалённое — «Удалено …» без префикса', () {
    final e = msg(
      MessageTypes.Text,
      unsigned: {
        'redacted_because': {
          'type': EventTypes.Redaction,
          'event_id': '\$redaction',
          'sender': _peer,
          'origin_server_ts': 2000,
          'content': <String, Object?>{},
        },
      },
    );
    final out = lizaBodyWithSender(e, i18n, withSenderNamePrefix: true);
    expect(out, e.calcLocalizedBody(i18n));
    expect(out, isNot(startsWith('peer: ')));
  });

  test('не m.room.message (зашифрованное) — без префикса', () {
    final e = msg(MessageTypes.Text, type: EventTypes.Encrypted);
    expect(
      lizaBodyWithSender(e, i18n, withSenderNamePrefix: true),
      e.calcLocalizedBody(i18n),
    );
  });

  test('Fetched-вариант даёт ту же строку', () async {
    final e = msg(MessageTypes.Text);
    expect(
      await lizaBodyWithSenderFetched(e, i18n, withSenderNamePrefix: true),
      lizaBodyWithSender(e, i18n, withSenderNamePrefix: true),
    );
  });
}

import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';

import 'package:liza/utils/copy_media_eligibility.dart';
import 'package:liza/utils/liza_body_with_sender.dart';
import 'package:liza/utils/matrix_sdk_extensions/history_import_event.dart';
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

  for (final removeMarkdown in [true, false]) {
    test('LABA-3444, превью ссылки при removeMarkdown=$removeMarkdown', () {
      const body =
          r'Вот [пример](https://example.org) и [ссылка]\(https\://example.org/).';
      final e = msg(MessageTypes.Text, body: body);
      expect(
        lizaBodyWithSender(
          e,
          i18n,
          hideReply: true,
          plaintextBody: true,
          removeMarkdown: removeMarkdown,
        ),
        'Вот пример и ссылка.',
      );
      expect(lizaBodyWithSender(e, i18n, hideReply: true), body);
      expect(copyTextForEvent(e, i18n), body);
    });
  }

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

  test(
    'AC:RL-private-history-import/70 импортированное голосовое и медиа показывают реального автора',
    () {
    final legacyRoom = Room(
      id: '!kOtmRlJufxfxAMFvoZ:synapse.liza.laba.prodamus.tech',
      client: client,
      membership: Membership.join,
    );
    legacyRoom.setState(
      User(
        '@daniel:example.invalid',
        room: legacyRoom,
        membership: 'join',
        displayName: 'Даниэль Фурман',
      ),
    );
    final legacyVoice = Event(
      eventId: r'$legacy-voice',
      senderId: '@liza_history_import:example.invalid',
      originServerTs: DateTime.fromMillisecondsSinceEpoch(1000),
      type: EventTypes.Message,
      unsigned: const {
        'ru.liza.history_import.author': {
          'user_id': '@daniel:example.invalid',
          'joined': true,
        },
      },
      content: const {
        'msgtype': MessageTypes.Audio,
        'body': 'voice.ogg',
        'info': {'duration': 28000},
        historyImportEventKey: {
          'operation_id': 'op-1',
          'mode': 'timeline',
          'kind': 'event',
        },
      },
      room: legacyRoom,
    );
    expect(legacyVoice.isVoiceAudioEvent, isTrue);
    expect(
      lizaBodyWithSender(legacyVoice, i18n),
      i18n.voiceMessage('Даниэль Фурман', const Duration(seconds: 28)),
    );

    final importedImage = Event(
      eventId: r'$imported-image',
      senderId: '@liza_history_import:example.invalid',
      originServerTs: DateTime.fromMillisecondsSinceEpoch(2000),
      type: EventTypes.Message,
      content: const {
        'msgtype': MessageTypes.Image,
        'body': 'pic.png',
        historyImportEventKey: {
          'operation_id': 'op-2',
          'mode': 'timeline',
          'kind': 'event',
          'author_name': 'Анна Котова',
        },
      },
      room: room,
    );
    expect(
      lizaBodyWithSender(importedImage, i18n),
      i18n.sentAPicture('Анна Котова'),
    );
  });
}

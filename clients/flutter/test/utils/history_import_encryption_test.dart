import 'package:flutter_test/flutter_test.dart';

import 'package:liza/utils/history_import_encryption.dart';
import 'package:liza/utils/matrix_sdk_extensions/history_import_event.dart';

void main() {
  const source = '!source:example.test';
  const target = '!target:example.test';
  const parent = r'$parent';
  const copied = r'$copied';
  const encryptedFile = {'url': 'mxc://example.test/encrypted'};

  test('переносит связи и ссылки в правке, заменяет файлы и миниатюры', () {
    final clear = buildEncryptedHistoryContent(
      original: {
        'body': '* иллюстрация к ответу',
        'msgtype': 'm.text',
        'm.mentions': {'room': true},
        'm.relates_to': {'rel_type': 'm.replace', 'event_id': parent},
        'm.new_content': {
          'body': 'иллюстрация к ответу',
          'msgtype': 'm.image',
          'url': 'mxc://example.test/old',
          'info': {
            'mimetype': 'image/png',
            'thumbnail_url': 'mxc://example.test/old_thumb',
            'thumbnail_info': {'w': 1},
          },
          'm.relates_to': {
            'm.in_reply_to': {'event_id': parent},
          },
          'format': 'org.matrix.custom.html',
          'formatted_body':
              '<a href="https://matrix.to/#/$source/$parent">ответ</a>',
        },
      },
      sourceRoomId: source,
      targetRoomId: target,
      copies: const {parent: copied},
      references: const {parent},
      files: const {
        'm.new_content.url': encryptedFile,
        'm.new_content.info.thumbnail_url': encryptedFile,
      },
      authorName: 'Анна',
      fallbackReply: false,
    );
    expect(clear['m.relates_to'], {
      'rel_type': 'm.replace',
      'event_id': copied,
    });
    expect(clear.containsKey('m.mentions'), isFalse);
    expect(clear[historyImportEventKey], {'author_name': 'Анна'});
    expect(clear['m.new_content'], {
      'msgtype': 'm.image',
      'body': 'иллюстрация к ответу',
      'file': encryptedFile,
      'info': {
        'mimetype': 'image/png',
        'thumbnail_file': encryptedFile,
        'thumbnail_info': {'w': 1},
      },
      'm.relates_to': {
        'm.in_reply_to': {'event_id': copied},
      },
      'format': 'org.matrix.custom.html',
      'formatted_body':
          '<a href="https://matrix.to/#/!target%3Aexample.test/%24copied">ответ</a>',
    });
  });

  test('ответ без родителя содержит только текст и подпись', () {
    final clear = buildEncryptedHistoryContent(
      original: const {
        'body': '> внешний текст\n\nмой ответ',
        'm.relates_to': {
          'm.in_reply_to': {'event_id': parent},
        },
      },
      sourceRoomId: source,
      targetRoomId: target,
      copies: const {},
      references: const {parent},
      files: const {},
      authorName: 'Анна',
      fallbackReply: true,
    );
    expect(clear, {
      'body': 'мой ответ',
      'msgtype': 'm.text',
      historyImportEventKey: {'author_name': 'Анна'},
    });
  });

  test(
    'AC:RL-private-history-import/69 сохраняет маркер голосового и параметры волны для m.audio',
    () {
    final voice = buildEncryptedHistoryContent(
      original: const {
        'body': 'voice.ogg',
        'msgtype': 'm.audio',
        'org.matrix.msc3245.voice': {'extra': 'ignored'},
        'org.matrix.msc1767.audio': {
          'duration': 28400,
          'waveform': [10, 512, 2048],
        },
        'info': {'mimetype': 'audio/ogg', 'duration': 28400},
      },
      sourceRoomId: source,
      targetRoomId: target,
      copies: const {},
      references: const {},
      files: const {'url': encryptedFile},
      authorName: 'Даниэль',
      fallbackReply: false,
    );
    expect(voice['org.matrix.msc3245.voice'], <String, Object?>{});
    expect(voice['org.matrix.msc1767.audio'], {
      'duration': 28400,
      'waveform': [10, 512, 1024],
    });

    final regularAudio = buildEncryptedHistoryContent(
      original: const {
        'body': 'song.mp3',
        'msgtype': 'm.audio',
        'info': {'mimetype': 'audio/mpeg', 'duration': 90000},
      },
      sourceRoomId: source,
      targetRoomId: target,
      copies: const {},
      references: const {},
      files: const {'url': encryptedFile},
      authorName: 'Даниэль',
      fallbackReply: false,
    );
    expect(regularAudio.containsKey('org.matrix.msc3245.voice'), isFalse);
    expect(regularAudio.containsKey('org.matrix.msc1767.audio'), isFalse);
  });
}

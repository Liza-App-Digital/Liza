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
}

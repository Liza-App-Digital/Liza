import 'package:flutter_test/flutter_test.dart';

import 'package:liza/utils/markdown_links.dart';

void main() {
  test('Несколько ссылок, переносы, экранирование и обычный текст', () {
    const source =
        'До [раз](http://example.org/a_(b)),\n'
        r'[два]\(https\://example.org/?q=a%20b&n=2#link\)! **после**';
    expect(splitMarkdownLinks(source), [
      (text: 'До ', url: null),
      (text: 'раз', url: 'http://example.org/a_(b)'),
      (text: ',\n', url: null),
      (text: 'два', url: 'https://example.org/?q=a%20b&n=2#link'),
      (text: '! **после**', url: null),
    ]);
  });

  test('Неполная разметка, код и неподходящие адреса остаются текстом', () {
    for (final text in [
      'https://example.org/',
      '[подпись](https://example.org',
      '[подпись](https://example.org/путь с пробелами)',
      '[](https://example.org)',
      '[ ](https://example.org)',
      '[подпись](https:///path)',
      '[подпись](https://name@example.org)',
      '[подпись](javascript:alert(1))',
      '[подпись](data:text/html,test)',
      '[подпись](file:///a)',
      '![рисунок](https://example.org)',
      '@[имя](https://example.org)',
      r'\[скобки](https://example.org)',
      '`[код](https://example.org)`',
      '```\n[код](https://example.org)\n```',
    ]) {
      expect(splitMarkdownLinks(text), [(text: text, url: null)], reason: text);
    }
  });
}

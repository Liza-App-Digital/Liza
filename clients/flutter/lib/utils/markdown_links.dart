// Сначала пропускаем примеры в обратных кавычках. При вставке редактор
// может экранировать «(», «:» и «)». Скобки внутри пути (например, в Wiki)
// должны остаться в адресе, а пунктуация после ссылки — в тексте.
final _inlineLink = RegExp(
  r'`[^`]*`|'
  r'\[([^\[\]\r\n]+)\]\\?\((https?)\\?://'
  r'((?:[^\s()\\<>"`]|\([^\s()\\<>"`]*\))+)\\?\)',
  caseSensitive: false,
);

/// Разбираем только подписанные веб-ссылки. Остальное обрабатывается
/// как обычный текст, без включения Markdown для всего сообщения.
Iterable<({String text, String? url})> splitMarkdownLinks(String text) sync* {
  var start = 0;
  for (final match in _inlineLink.allMatches(text)) {
    final label = match[1];
    if (label == null || label.trim().isEmpty) continue;
    // Изображение, упоминание или экранированная «[».
    if (match.start > 0 && '!@\\'.contains(text[match.start - 1])) continue;

    final url = '${match[2]}://${match[3]}';
    final uri = Uri.tryParse(url);
    if (uri == null || uri.host.isEmpty || uri.userInfo.isNotEmpty) continue;

    if (start < match.start) {
      yield (text: text.substring(start, match.start), url: null);
    }
    yield (text: label, url: url);
    start = match.end;
  }
  if (start < text.length) yield (text: text.substring(start), url: null);
}

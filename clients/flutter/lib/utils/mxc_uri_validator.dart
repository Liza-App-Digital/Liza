import 'dart:convert';

/// Строгая валидация Matrix Media URI (`mxc://<server_name>/<media_id>`).
///
/// Проверяет сырую строку ДО нормализации `Uri.tryParse`: исключает пустой
/// `server_name`, `userinfo` (`@`), query (`?`), fragment (`#`), пробелы и
/// управляющие символы, закодированные разделители (`%2f`/`%5c`), dot-сегменты
/// (`.`/`..`), двойные слеши и некорректную структуру authority
/// (LABA-3440 AC-30 / P1).
final RegExp _mediaIdPattern = RegExp(r'^[A-Za-z0-9._=-]+$');
final RegExp _serverNamePattern = RegExp(
  r'^(?:[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?(?:\.[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?)*|\[[0-9A-Fa-f:]+\])(?::[0-9]{1,5})?$',
);
final RegExp _encodedSeparator = RegExp(r'%(?:2[fF]|5[cC])');
final RegExp _whitespaceOrControl = RegExp(r'[\s\x00-\x1F\x7F]');

bool isValidMxcString(String? raw) {
  if (raw == null || raw.isEmpty) return false;
  if (!raw.startsWith('mxc://')) return false;
  if (_whitespaceOrControl.hasMatch(raw)) return false;
  if (_encodedSeparator.hasMatch(raw)) return false;
  if (raw.contains('?') || raw.contains('#') || raw.contains('@')) return false;
  final rest = raw.substring(6); // после 'mxc://'
  final slashIndex = rest.indexOf('/');
  if (slashIndex <= 0) return false;
  final serverName = rest.substring(0, slashIndex);
  final mediaId = rest.substring(slashIndex + 1);
  if (mediaId.isEmpty || mediaId.contains('/') || mediaId.contains('\\')) {
    return false;
  }
  if (mediaId == '.' || mediaId == '..') return false;
  if (!_serverNamePattern.hasMatch(serverName)) return false;
  if (!_mediaIdPattern.hasMatch(mediaId)) return false;
  final uri = Uri.tryParse(raw);
  return isValidMxcUri(uri);
}

bool isValidMxcUri(Uri? uri) {
  if (uri == null) return false;
  if (uri.scheme != 'mxc') return false;
  if (uri.userInfo.isEmpty == false) return false;
  if (uri.hasQuery || uri.hasFragment) return false;
  if (uri.host.isEmpty || _whitespaceOrControl.hasMatch(uri.host)) {
    return false;
  }
  final segments = uri.pathSegments;
  if (segments.length != 1) return false;
  final mediaId = segments.first;
  if (mediaId.isEmpty || mediaId == '.' || mediaId == '..') return false;
  if (!_mediaIdPattern.hasMatch(mediaId)) return false;
  return true;
}

/// Извлекает и строго валидирует `content_uri` из тела HTTP 2xx ответа
/// `POST /_matrix/media/.../upload`. Возвращает `null`, если тело не является
/// валидным JSON-объектом или `content_uri` не проходит [isValidMxcString].
Uri? parseValidatedUploadMxc(List<int> bodyBytes) {
  if (bodyBytes.isEmpty) return null;
  try {
    final decoded = jsonDecode(utf8.decode(bodyBytes));
    if (decoded is! Map<String, dynamic>) return null;
    final raw = decoded['content_uri'];
    if (raw is! String || !isValidMxcString(raw)) return null;
    return Uri.tryParse(raw);
  } catch (_) {
    return null;
  }
}

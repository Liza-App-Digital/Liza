import 'package:matrix/matrix.dart';

import 'package:liza/utils/matrix_sdk_extensions/history_import_event.dart';
import 'package:liza/utils/matrix_sdk_extensions/matrix_locals.dart';

/// Типы сообщений, к которым добавляется префикс «Имя:». У медиа имя уже
/// внутри локализованной строки («Изображение от Борис») — второй префикс
/// дал бы «Борис: Изображение от Борис». Набор — `Event.textOnlyMessageTypes`
/// SDK ≤ 14, удалённый вместе с `withSenderNamePrefix` в matrix 15.
const Set<String> _prefixedMessageTypes = {
  MessageTypes.Text,
  MessageTypes.Notice,
  MessageTypes.Emote,
  MessageTypes.None,
};

/// Текст события для превью (чат-лист, пуш, закрепы, ответы, баннеры) с
/// префиксом «Имя:» / «Вы:».
///
/// Matrix 15 удалил `withSenderNamePrefix`, а `calcLocalizedBodyFallback`
/// оставил deprecated-обёрткой, которая параметр молча игнорирует: превью
/// теряли имя без единой ошибки компиляции. Все поверхности превью ходят
/// сюда, а не в SDK напрямую — поведение одно, и следующий апгрейд SDK
/// правится в одном месте. Имя берётся из памяти (`senderFromMemoryOrFallback`);
/// чтобы показать настоящее имя, а не localpart, используй
/// [lizaBodyWithSenderFetched].
String lizaBodyWithSender(
  Event event,
  MatrixLocalizations i18n, {
  bool withSenderNamePrefix = false,
  bool hideReply = false,
  bool hideEdit = false,
  bool plaintextBody = false,
  bool removeMarkdown = false,
}) {
  final history = event.historyImport;
  final locals = i18n is MatrixLocals ? i18n.l10n : null;
  if (history != null && history.isMarker && locals != null) {
    final source = history.sourceName;
    return source == null || source.isEmpty
        ? locals.historyImportLabel
        : locals.historyImportMarker(source);
  }
  final body = event.calcLocalizedBody(
    i18n,
    hideReply: hideReply,
    hideEdit: hideEdit,
    plaintextBody: plaintextBody,
    removeMarkdown: removeMarkdown,
  );
  if (!withSenderNamePrefix ||
      event.redactedBecause != null ||
      event.type != EventTypes.Message ||
      !_prefixedMessageTypes.contains(event.messageType)) {
    return body;
  }
  final author = event.historyAuthorLabel;
  if (author != null && locals != null) {
    return '${locals.historyImportAuthor(author)}: $body';
  }
  final senderNameOrYou = event.displayAuthorId == event.room.client.userID
      ? i18n.you
      : event.displayAuthorFromMemory.calcDisplayname(i18n: i18n);
  return '$senderNameOrYou: $body';
}

/// [lizaBodyWithSender], но сперва подгружает участников, чьи имена попадут в
/// текст (отправитель, автор удаления) — как асинхронный `calcLocalizedBody`
/// до matrix 15. Для пуша и баннера, где состояние комнаты может быть ещё
/// не загружено.
Future<String> lizaBodyWithSenderFetched(
  Event event,
  MatrixLocalizations i18n, {
  bool withSenderNamePrefix = false,
  bool hideReply = false,
  bool hideEdit = false,
  bool plaintextBody = false,
  bool removeMarkdown = false,
}) async {
  if (event.redacted) {
    await event.redactedBecause?.fetchSenderUser();
  }
  if (withSenderNamePrefix &&
      (event.type == EventTypes.Message ||
          event.type.contains(EventTypes.Encrypted))) {
    await event.fetchDisplayAuthor();
  }
  return lizaBodyWithSender(
    event,
    i18n,
    withSenderNamePrefix: withSenderNamePrefix,
    hideReply: hideReply,
    hideEdit: hideEdit,
    plaintextBody: plaintextBody,
    removeMarkdown: removeMarkdown,
  );
}

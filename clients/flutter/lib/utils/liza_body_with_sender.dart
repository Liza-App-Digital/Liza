import 'package:matrix/matrix.dart';

import 'package:liza/utils/markdown_links.dart';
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

String? _localizedMediaWithAuthor(Event event, MatrixLocalizations i18n) {
  if (event.redactedBecause != null) return null;
  if (event.historyImport == null && !event.isVoiceAudioEvent) return null;
  final authorName =
      event.historyAuthorLabel ??
      event.displayAuthorFromMemory.calcDisplayname(i18n: i18n);
  if (event.type == EventTypes.Sticker) {
    return i18n.sentASticker(authorName);
  }
  if (event.type != EventTypes.Message && event.type != EventTypes.Encrypted) {
    return null;
  }
  switch (event.messageType) {
    case MessageTypes.Audio:
      if (event.isVoiceAudioEvent) {
        final durationInt =
            event.content
                .tryGetMap<String, Object?>('info')
                ?.tryGet<int>('duration') ??
            event.content
                .tryGetMap<String, Object?>('org.matrix.msc1767.audio')
                ?.tryGet<int>('duration');
        return i18n.voiceMessage(
          authorName,
          durationInt == null || durationInt < 0
              ? null
              : Duration(milliseconds: durationInt),
        );
      }
      return i18n.sentAnAudio(authorName);
    case MessageTypes.Image:
      return i18n.sentAPicture(authorName);
    case MessageTypes.Video:
      return i18n.sentAVideo(authorName);
    case MessageTypes.File:
      return i18n.sentAFile(authorName);
    case MessageTypes.Location:
      return i18n.sharedTheLocation(authorName);
    case MessageTypes.Sticker:
      return i18n.sentASticker(authorName);
    default:
      return null;
  }
}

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
  final mediaBody = _localizedMediaWithAuthor(event, i18n);
  if (mediaBody != null) {
    return mediaBody;
  }
  var body = event.calcLocalizedBody(
    i18n,
    hideReply: hideReply,
    hideEdit: hideEdit,
    plaintextBody: plaintextBody,
    removeMarkdown: removeMarkdown,
  );
  if (event.type != EventTypes.Message ||
      event.redactedBecause != null ||
      !_prefixedMessageTypes.contains(event.messageType)) {
    return body;
  }
  // В цитате SDK оставляет разметку, а в списке чатов может снять только
  // экранирование. Для правки и копирования нужна полная исходная строка.
  if (plaintextBody && body.contains(']')) {
    body = splitMarkdownLinks(body).map((part) => part.text).join();
  }
  if (!withSenderNamePrefix) return body;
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
  if ((withSenderNamePrefix || event.historyImport != null) &&
      (event.type == EventTypes.Message ||
          event.type == EventTypes.Sticker ||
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

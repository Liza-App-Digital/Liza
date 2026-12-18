import 'dart:convert';

import 'package:matrix/matrix.dart';

import 'package:liza/utils/edit_prefill.dart';
import 'package:liza/utils/formatting_text_controller.dart';
import 'package:liza/utils/typed_mention_resolver.dart';

/// Эквивалент reply/thread части Room.sendEvent без публикации и локального эха.
Map<String, dynamic> scheduledReplyContent(
  Map<String, dynamic> source, {
  Event? inReplyTo,
  String? threadRootEventId,
}) {
  final content = Map<String, dynamic>.from(source);
  if (inReplyTo != null) {
    final replyBody = scheduledMessageBody(inReplyTo.content);
    final quote = '<${inReplyTo.senderId}> $replyBody'
        .split('\n')
        .map((line) => '> $line')
        .join('\n')
        .replaceAll('@room', '@\u200broom');
    final oldHtml = inReplyTo.content['formatted_body'] as String?;
    final replyHtml = oldHtml == null
        ? htmlEscape.convert(replyBody).replaceAll('\n', '<br>')
        : _withoutReplyHtml(oldHtml);
    final ownHtml =
        content['formatted_body'] as String? ??
        htmlEscape
            .convert(content['body'] as String? ?? '')
            .replaceAll('\n', '<br>');
    content['body'] = '$quote\n\n${content['body'] ?? ''}';
    content['format'] = 'org.matrix.custom.html';
    content['formatted_body'] =
        '<mx-reply><blockquote><a href="https://matrix.to/#/${htmlEscape.convert(inReplyTo.roomId ?? '')}/${htmlEscape.convert(inReplyTo.eventId)}">In reply to</a> '
        '<a href="https://matrix.to/#/${htmlEscape.convert(inReplyTo.senderId)}">${htmlEscape.convert(inReplyTo.senderId)}</a><br>$replyHtml</blockquote></mx-reply>$ownHtml';
    content['m.relates_to'] = <String, dynamic>{
      'm.in_reply_to': {'event_id': inReplyTo.eventId},
    };
  }
  if (threadRootEventId != null) {
    content['m.relates_to'] = <String, dynamic>{
      'event_id': threadRootEventId,
      'rel_type': RelationshipTypes.thread,
      'is_falling_back': inReplyTo == null,
      if (inReplyTo != null) 'm.in_reply_to': {'event_id': inReplyTo.eventId},
    };
  }
  return content;
}

String _withoutReplyHtml(String html) => html.replaceFirst(
  RegExp(r'<mx-reply>.*?</mx-reply>', caseSensitive: false, dotAll: true),
  '',
);

String scheduledMessageBody(Map<String, dynamic> content) {
  final body = content['body'] as String? ?? '';
  final relation = content['m.relates_to'];
  if (relation is! Map ||
      relation['m.in_reply_to'] == null ||
      !body.startsWith('> ')) {
    return body;
  }
  final separator = body.indexOf('\n\n');
  return separator < 0 ? body : body.substring(separator + 2);
}

EditPrefill scheduledMessagePrefill(Map<String, dynamic> content) =>
    resolveEditPrefill(
      plainFallback: scheduledMessageBody(content),
      format: content['format'] as String?,
      formattedBody: content['formatted_body'] as String?,
    );

/// Правка очереди сохраняет метаданные файла и исходную цитату; упоминания
/// пересчитываются, поскольку сообщение ещё не было опубликовано.
Map<String, dynamic> editScheduledMessageContent(
  Map<String, dynamic> original,
  FormattingTextEditingController controller,
  Room room,
) {
  final outgoing = trimOutgoing(controller.text, controller.spans);
  if (outgoing.text == scheduledMessageBody(original)) return original;
  final text = TypedMentionResolver.resolveForRoom(outgoing.text, room);
  final content = Map<String, dynamic>.from(original);
  final body = original['body'] as String? ?? '';
  final ownBody = scheduledMessageBody(original);
  final quote = body.substring(0, body.length - ownBody.length);
  final oldHtml = original['formatted_body'] as String? ?? '';
  final replyHtml =
      RegExp(
        r'<mx-reply>.*?</mx-reply>',
        caseSensitive: false,
        dotAll: true,
      ).firstMatch(oldHtml)?.group(0) ??
      '';
  content['body'] = '$quote$text';
  if (controller.hasFormatting || replyHtml.isNotEmpty) {
    content['format'] = 'org.matrix.custom.html';
    content['formatted_body'] =
        '$replyHtml${spansToFormattedHtml(outgoing.text, outgoing.spans) ?? htmlEscape.convert(text).replaceAll('\n', '<br>')}';
  } else {
    content.remove('format');
    content.remove('formatted_body');
  }
  final mentions =
      TypedMentionResolver.buildMentions(text, room) ?? <String, dynamic>{};
  // Цитата осталась прежней: сохраняем адресата ответа, если он известен.
  final reply = RegExp(r'^> <([^>]+)>').firstMatch(quote)?.group(1);
  if (reply != null && reply != room.client.userID) {
    mentions['user_ids'] = {...?mentions['user_ids'] as List?, reply}.toList();
  }
  content['m.mentions'] = mentions;
  return content;
}

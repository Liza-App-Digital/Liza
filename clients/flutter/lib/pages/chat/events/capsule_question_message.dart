import 'package:flutter/material.dart';
import 'package:matrix/matrix.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat/capsule_question.dart';
import 'package:liza/utils/liza_dm.dart';
import 'package:liza/widgets/matrix.dart';

CapsuleQuestion? capsuleQuestionSource(Event event, Timeline timeline) {
  final room = event.room;
  final client = room.client;
  if (event.senderId == client.userID) {
    if (!event.content.containsKey(CapsuleQuestion.eventKey)) return null;
    return CapsuleQuestion.fromMessage(event.content);
  }
  if (event.senderId != MatrixState.lizaMxid) return null;
  final target = event.inReplyToEventId(includingFallback: false);
  if (target == null ||
      findLizaAssistantDm(client, MatrixState.lizaMxid)?.id != room.id) {
    return null;
  }
  for (final original in timeline.events) {
    if (original.eventId == target &&
        original.senderId == client.userID &&
        original.room.id == room.id) {
      return CapsuleQuestion.fromMessage(original.content);
    }
  }
  return null;
}

class CapsuleQuestionMessage extends StatelessWidget {
  final CapsuleQuestion question;
  final Room room;
  final String? answer;
  final Color color;
  final Color linkColor;
  final Widget child;

  const CapsuleQuestionMessage({
    required this.question,
    required this.room,
    required this.answer,
    required this.color,
    required this.linkColor,
    required this.child,
    super.key,
  });

  @override
  Widget build(BuildContext context) {
    final stamps = answer == null
        ? const <String, int>{}
        : CapsuleQuestion.timecodes(answer!);
    if (answer != null && stamps.isEmpty) return child;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (answer == null)
          Padding(
            padding: const EdgeInsets.only(bottom: 6),
            child: InkWell(
              onTap: () => question.open(context, room),
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
                decoration: BoxDecoration(
                  color: color.withValues(alpha: .09),
                  borderRadius: BorderRadius.circular(7),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.description_outlined, color: color, size: 16),
                    const SizedBox(width: 5),
                    Flexible(
                      child: Text(
                        question.title.isEmpty
                            ? L10n.of(context).capsuleWidgetBadge
                            : question.title,
                        style: Theme.of(
                          context,
                        ).textTheme.labelMedium?.copyWith(color: color),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        child,
        if (stamps.isNotEmpty)
          Wrap(
            spacing: 8,
            children: [
              for (final stamp in stamps.entries)
                TextButton.icon(
                  onPressed: () =>
                      question.open(context, room, seconds: stamp.value),
                  icon: const Icon(Icons.play_circle_outline, size: 17),
                  style: TextButton.styleFrom(foregroundColor: linkColor),
                  label: Text(stamp.key),
                ),
            ],
          ),
      ],
    );
  }
}

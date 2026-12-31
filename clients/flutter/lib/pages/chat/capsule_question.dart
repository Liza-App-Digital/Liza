import 'package:flutter/material.dart';
import 'package:matrix/matrix.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat/mini_app_permissions.dart';
import 'package:liza/pages/chat_details/chat_capsules_section.dart';
import 'package:liza/utils/liza_dm.dart';
import 'package:liza/widgets/matrix.dart';

/// One composer selection per logged-in session. Never write it into room
/// state, drafts or preferences. The assistant checks access on every turn.
@immutable
class CapsuleQuestion {
  static const titleKey = 'com.liza.capsule_question_title';
  static const eventKey = 'com.liza.capsule_question';
  static final _id = RegExp(
    r'^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$',
    caseSensitive: false,
  );
  final String id;
  final String title;

  const CapsuleQuestion._(this.id, this.title);

  static CapsuleQuestion? parse(Map<String, dynamic> data) {
    final id = data['capsule_id'];
    final name = data['title'];
    if (id is! String ||
        !_id.hasMatch(id) ||
        name is! String ||
        name.length > 256) {
      return null;
    }
    final title = name
        .replaceAll(RegExp(r'[\x00-\x1f\x7f\u202a-\u202e\u2066-\u2069]'), ' ')
        .trim();
    return CapsuleQuestion._(id.toLowerCase(), title);
  }

  static CapsuleQuestion? fromMessage(Map<String, dynamic> content) => parse({
    'capsule_id': content[eventKey],
    'title': content[titleKey] ?? '',
  });

  Future<void> open(BuildContext context, Room room, {int? seconds}) =>
      openChatCapsules(
        context,
        room,
        const ChatCapsules(capsulesMiniAppId, []),
        '?capsule=$id${seconds == null ? "" : "&t=$seconds"}',
      );

  /// A time belongs to the exact question, never to the last open meeting.
  static Map<String, int> timecodes(String answer) {
    final result = <String, int>{};
    final pattern = RegExp(
      r'(?<![\d:])(?:(\d{1,2}):)?([0-5]?\d):([0-5]\d)(?![\d:])',
    );
    for (final m in pattern.allMatches(answer)) {
      result[m[0]!] =
          int.parse(m[1] ?? '0') * 3600 +
          int.parse(m[2]!) * 60 +
          int.parse(m[3]!);
      if (result.length == 8) break;
    }
    return result;
  }

  static final _clients = Expando<CapsuleSelection>();
  static CapsuleSelection of(Client client) =>
      _clients[client] ??= CapsuleSelection();

  static CapsuleQuestion? forRoom(Room room) {
    final selection = of(room.client);
    if (!selection.matches(room) ||
        findLizaAssistantDm(room.client, MatrixState.lizaMxid)?.id != room.id) {
      return null;
    }
    return selection.value;
  }
}

class CapsuleSelection extends ValueNotifier<CapsuleQuestion?> {
  CapsuleSelection() : super(null);
  String? _roomId;
  String? _userId;
  String? _deviceId;

  bool matches(Room room) =>
      value != null &&
      _roomId == room.id &&
      _userId == room.client.userID &&
      _deviceId != null &&
      _deviceId == room.client.deviceID;

  void select(Room room, CapsuleQuestion question) {
    _roomId = room.id;
    _userId = room.client.userID;
    _deviceId = room.client.deviceID;
    value = question;
  }

  void clear() {
    _deviceId = _userId = _roomId = null;
    value = null;
  }
}

class CapsuleQuestionBanner extends StatelessWidget {
  final Room room;
  const CapsuleQuestionBanner(this.room, {super.key});

  @override
  Widget build(BuildContext context) {
    final selection = CapsuleQuestion.of(room.client);
    return ValueListenableBuilder<CapsuleQuestion?>(
      valueListenable: selection,
      builder: (context, _, _) {
        final question = CapsuleQuestion.forRoom(room);
        if (question == null) return const SizedBox.shrink();
        return CapsuleQuestionChip(
          question: question,
          onOpen: () => question.open(context, room),
          onRemove: selection.clear,
        );
      },
    );
  }
}

class CapsuleQuestionChip extends StatelessWidget {
  final CapsuleQuestion question;
  final VoidCallback onOpen;
  final VoidCallback onRemove;
  const CapsuleQuestionChip({
    required this.question,
    required this.onOpen,
    required this.onRemove,
    super.key,
  });

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    const radius = BorderRadius.all(Radius.circular(14));
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
      child: Material(
        color: colors.surfaceContainerLow,
        borderRadius: radius,
        child: Row(
          children: [
            Expanded(
              child: Tooltip(
                message: L10n.of(context).capsuleWidgetOpenInCapsules,
                child: InkWell(
                  borderRadius: radius,
                  onTap: onOpen,
                  child: Padding(
                    padding: const EdgeInsetsDirectional.fromSTEB(12, 6, 0, 6),
                    child: Row(
                      children: [
                        Icon(
                          Icons.description_outlined,
                          color: colors.primary,
                          size: 22,
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(
                                L10n.of(context).capsuleQuestionLabel,
                                style: Theme.of(context).textTheme.labelMedium
                                    ?.copyWith(color: colors.primary),
                              ),
                              Text(
                                question.title.isEmpty
                                    ? L10n.of(context).capsuleWidgetBadge
                                    : question.title,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: Theme.of(context).textTheme.titleSmall,
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
            IconButton(
              tooltip: L10n.of(context).removeQuestionCapsule,
              onPressed: onRemove,
              icon: const Icon(Icons.close, size: 20),
            ),
          ],
        ),
      ),
    );
  }
}

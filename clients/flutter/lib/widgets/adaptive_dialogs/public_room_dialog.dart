import 'package:flutter/material.dart';

import 'package:flutter_linkify/flutter_linkify.dart';
import 'package:go_router/go_router.dart';
import 'package:matrix/matrix.dart';

import 'package:liza/pages/opening/invitation_gate.dart';
import 'package:liza/l10n/l10n.dart';
import 'package:liza/utils/clipboard_safe.dart';
import '../../config/themes.dart';
import '../../utils/message_link.dart';
import '../../utils/url_launcher.dart';
import '../avatar.dart';
import '../future_loading_dialog.dart';
import '../hover_builder.dart';
import '../matrix.dart';
import '../mxc_image_viewer.dart';
import 'adaptive_dialog_action.dart';

class PublicRoomDialog extends StatelessWidget {
  final String? roomAlias;
  final PublishedRoomsChunk? chunk;
  final List<String>? via;
  final bool isCompany;

  /// eventId из matrix.to-ссылки на сообщение: после входа в комнату
  /// открываем именно это событие, а не начало чата (LABA-2217).
  final String? navigateEventId;

  const PublicRoomDialog({
    super.key,
    this.roomAlias,
    this.chunk,
    this.via,
    this.isCompany = false,
    this.navigateEventId,
  });

  void _joinRoom(BuildContext context) async {
    final client = Matrix.of(context).client;
    final resolved = await showFutureLoadingDialog<PublishedRoomsChunk>(
      context: context,
      future: () => _search(context),
    );
    final target = resolved.result;
    if (target == null || !context.mounted) return;
    final roomId = target.roomId;
    if (!await confirmRoomInvitation(context, client, roomId, via: via) || !context.mounted) return;
    Navigator.of(context).pop<bool>(true);
    // don't open the room if the joined room is a space
    if (target.roomType != 'm.space' &&
        client.getRoomById(roomId)?.isSpace != true) {
      // Для ссылки на сообщение (navigateEventId задан) — скролл к событию;
      // eventId неприменим к пространству.
      context.go(roomEventPath(roomId, navigateEventId));
    } else {
      context.go('/rooms?spaceId=$roomId');
    }
    return;
  }

  bool _testRoom(PublishedRoomsChunk r) => r.canonicalAlias == roomAlias;

  Future<PublishedRoomsChunk> _search(BuildContext context) async {
    final chunk = this.chunk;
    if (chunk != null) return chunk;
    final query = await Matrix.of(context).client.queryPublicRooms(
      server: roomAlias!.domain,
      filter: PublicRoomQueryFilter(genericSearchTerm: roomAlias),
    );
    if (!query.chunk.any(_testRoom)) {
      throw (L10n.of(context).noRoomsFound);
    }
    return query.chunk.firstWhere(_testRoom);
  }

  @override
  Widget build(BuildContext context) {
    final roomAlias = this.roomAlias ?? chunk?.canonicalAlias;
    final roomLink = roomAlias ?? chunk?.roomId;
    var copied = false;
    return AlertDialog.adaptive(
      title: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 256),
        child: Text(
          chunk?.name ?? roomAlias?.localpart ?? chunk?.roomId ?? 'Unknown',
          textAlign: TextAlign.center,
        ),
      ),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 256, maxHeight: 256),
        child: FutureBuilder<PublishedRoomsChunk>(
          future: _search(context),
          builder: (context, snapshot) {
            final theme = Theme.of(context);

            final profile = snapshot.data;
            final avatar = profile?.avatarUrl;
            final topic = profile?.topic;
            return SingleChildScrollView(
              child: Column(
                spacing: 8,
                mainAxisSize: .min,
                crossAxisAlignment: .stretch,
                children: [
                  if (roomLink != null)
                    HoverBuilder(
                      builder: (context, hovered) => StatefulBuilder(
                        builder: (context, setState) => MouseRegion(
                          cursor: SystemMouseCursors.click,
                          child: GestureDetector(
                            onTap: () async {
                              final ok = await copyTextToClipboard(roomLink);
                              if (!context.mounted || !ok) return;
                              setState(() {
                                copied = true;
                              });
                            },
                            child: RichText(
                              text: TextSpan(
                                children: [
                                  WidgetSpan(
                                    child: Padding(
                                      padding: const EdgeInsets.only(
                                        right: 4.0,
                                      ),
                                      child: AnimatedScale(
                                        duration:
                                            LizaThemes.animationDuration,
                                        curve: LizaThemes.animationCurve,
                                        scale: hovered
                                            ? 1.33
                                            : copied
                                            ? 1.25
                                            : 1.0,
                                        child: Icon(
                                          copied
                                              ? Icons.check_circle
                                              : Icons.copy,
                                          size: 12,
                                          color: copied ? Colors.green : null,
                                        ),
                                      ),
                                    ),
                                  ),
                                  TextSpan(text: roomLink),
                                ],
                                style: theme.textTheme.bodyMedium?.copyWith(
                                  fontSize: 10,
                                ),
                              ),
                              textAlign: TextAlign.center,
                            ),
                          ),
                        ),
                      ),
                    ),
                  Center(
                    child: Avatar(
                      mxContent: avatar,
                      name: profile?.name ?? roomLink,
                      size: Avatar.defaultSize * 2,
                      onTap: avatar != null
                          ? () => showDialog(
                              context: context,
                              builder: (_) => MxcImageViewer(avatar),
                            )
                          : null,
                    ),
                  ),
                  if (profile?.numJoinedMembers != null)
                    Text(
                      L10n.of(
                        context,
                      ).countParticipants(profile?.numJoinedMembers ?? 0),
                      style: const TextStyle(fontSize: 10),
                      textAlign: TextAlign.center,
                    ),
                  if (topic != null && topic.isNotEmpty)
                    SelectableLinkify(
                      text: topic,
                      textScaleFactor: MediaQuery.textScalerOf(
                        context,
                      ).scale(1),
                      textAlign: TextAlign.center,
                      options: const LinkifyOptions(humanize: false),
                      linkStyle: TextStyle(
                        color: theme.colorScheme.primary,
                        decoration: TextDecoration.underline,
                        decorationColor: theme.colorScheme.primary,
                      ),
                      onOpen: (url) =>
                          UrlLauncher(context, url.url).launchUrl(),
                    ),
                ],
              ),
            );
          },
        ),
      ),
      actions: [
        AdaptiveDialogAction(
          bigButtons: true,
          borderRadius: AdaptiveDialogAction.topRadius,
          onPressed: () => _joinRoom(context),
          child: Text(
            isCompany
                ? L10n.of(context).subscribeToCompany
                : chunk?.joinRule == 'knock' &&
                        Matrix.of(context).client.getRoomById(
                              chunk!.roomId,
                            ) ==
                            null
                ? L10n.of(context).knock
                : chunk?.roomType == 'm.space'
                ? L10n.of(context).joinSpace
                : L10n.of(context).joinRoom,
          ),
        ),
        AdaptiveDialogAction(
          bigButtons: true,
          borderRadius: AdaptiveDialogAction.bottomRadius,
          onPressed: Navigator.of(context).pop,
          child: Text(L10n.of(context).close),
        ),
      ],
    );
  }
}

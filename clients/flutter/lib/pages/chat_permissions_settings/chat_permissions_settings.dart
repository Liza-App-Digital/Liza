import 'dart:developer';

import 'package:flutter/material.dart';

import 'package:go_router/go_router.dart';
import 'package:matrix/matrix.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat_permissions_settings/chat_permissions_settings_view.dart';
import 'package:liza/utils/chat_topology.dart';
import 'package:liza/widgets/future_loading_dialog.dart';
import 'package:liza/widgets/matrix.dart';
import 'package:liza/widgets/permission_slider_dialog.dart';
import 'package:liza/widgets/app_toast.dart';

class ChatPermissionsSettings extends StatefulWidget {
  const ChatPermissionsSettings({super.key});

  @override
  ChatPermissionsSettingsController createState() =>
      ChatPermissionsSettingsController();
}

class ChatPermissionsSettingsController extends State<ChatPermissionsSettings> {
  String? get roomId => GoRouterState.of(context).pathParameters['roomid'];
  void editPowerLevel(
    BuildContext context,
    String key,
    int currentLevel, {
    int? newLevel,
    String? category,
  }) async {
    final room = Matrix.of(context).client.getRoomById(roomId!)!;
    if (!room.canSendEvent(EventTypes.RoomPowerLevels)) {
      showAppToast(
        context,
        L10n.of(context).noPermission,
        tone: AppToastTone.error,
      );
      return;
    }
    final maxLevel = permissionThresholdMaxLevel(
      key: key,
      category: category,
      ownPowerLevel: room.ownPowerLevel.level,
    );
    newLevel ??= await showPermissionChooser(
      context,
      forMember: false,
      currentLevel: currentLevel,
      maxLevel: maxLevel,
      isChannel: room.isChannel,
      isSpace: room.isSpace,
    );
    if (newLevel == null) return;
    // Сервер пропустил бы users_default = 99 от админа (99 <= своего PL) —
    // граница роли только здесь, поэтому значение выше потолка не шлём.
    if (newLevel > maxLevel) {
      showAppToast(
        context,
        L10n.of(context).noPermission,
        tone: AppToastTone.error,
      );
      return;
    }
    final content = Map<String, dynamic>.from(
      room.getState(EventTypes.RoomPowerLevels)!.content,
    );
    if (category != null) {
      if (!content.containsKey(category)) {
        content[category] = <String, dynamic>{};
      }
      content[category][key] = newLevel;
    } else {
      content[key] = newLevel;
    }
    inspect(content);
    await showFutureLoadingDialog(
      context: context,
      future: () => room.client.setRoomStateWithKey(
        room.id,
        EventTypes.RoomPowerLevels,
        '',
        content,
      ),
    );
  }

  Stream get onChanged => Matrix.of(context).client.onSync.stream.where(
    (e) =>
        (e.rooms?.join?.containsKey(roomId) ?? false) &&
        (e.rooms!.join![roomId!]?.timeline?.events?.any(
              (s) => s.type == EventTypes.RoomPowerLevels,
            ) ??
            false),
  );

  @override
  Widget build(BuildContext context) => ChatPermissionsSettingsView(this);
}

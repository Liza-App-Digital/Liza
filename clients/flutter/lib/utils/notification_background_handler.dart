import 'dart:async';
import 'dart:convert';
import 'dart:isolate';
import 'dart:ui';

import 'package:collection/collection.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_vodozemac/flutter_vodozemac.dart' as vod;
import 'package:go_router/go_router.dart';
import 'package:matrix/matrix.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/utils/android_room_notification.dart';
import 'package:liza/utils/chat_topology.dart';
import 'package:liza/utils/client_manager.dart';
import 'package:liza/utils/composer_draft.dart';
import 'package:liza/utils/matrix_sdk_extensions/matrix_locals.dart';
import 'package:liza/utils/platform_infos.dart';
import 'package:liza/utils/push_client_resolver.dart';
import 'package:liza/utils/push_helper.dart';
import 'package:liza/utils/push_journal.dart';
import 'package:liza/utils/push_probe_api.dart';
import 'package:liza/utils/push_tap_navigation.dart';
import 'package:liza/utils/read_receipt_outbox.dart';
import 'package:liza/utils/reply_draft_store.dart';
import 'package:liza/utils/update_policy.dart';
import '../config/app_config.dart';
import '../config/setting_keys.dart';

bool _vodInitialized = false;

extension NotificationResponseJson on NotificationResponse {
  String toJsonString() => jsonEncode({
    'type': notificationResponseType.name,
    'id': id,
    'actionId': actionId,
    'input': input,
    'payload': payload,
    'data': data,
  });

  static NotificationResponse fromJsonString(String jsonString) {
    final json = jsonDecode(jsonString) as Map<String, Object?>;
    return NotificationResponse(
      notificationResponseType: NotificationResponseType.values.singleWhere(
        (t) => t.name == json['type'],
      ),
      id: json['id'] as int?,
      actionId: json['actionId'] as String?,
      input: json['input'] as String?,
      payload: json['payload'] as String?,
      data: json['data'] as Map<String, dynamic>,
    );
  }
}

Future<void> waitForPushIsolateDone() async {
  if (IsolateNameServer.lookupPortByName(AppConfig.pushIsolatePortName) !=
      null) {
    Logs().i('Wait for Push Isolate to be done...');
    await Future.delayed(const Duration(milliseconds: 300));
  }
}

@pragma('vm:entry-point')
void notificationTapBackground(
  NotificationResponse notificationResponse,
) async {
  final sendPort = IsolateNameServer.lookupPortByName(
    AppConfig.mainIsolatePortName,
  );
  if (sendPort != null) {
    sendPort.send(notificationResponse.toJsonString());
    Logs().i('Notification tap sent to main isolate!');
    return;
  }
  Logs().i(
    'Main isolate no up - Create temporary client for notification tap intend!',
  );

  final pushIsolateReceivePort = ReceivePort();
  IsolateNameServer.registerPortWithName(
    pushIsolateReceivePort.sendPort,
    AppConfig.pushIsolatePortName,
  );

  if (!_vodInitialized) {
    await vod.init();
    _vodInitialized = true;
  }
  final store = await AppSettings.init();
  final clients = await ClientManager.getClients(
    initialize: false,
    store: store,
  );
  // Адресат — по clientName из payload уведомления (мультиаккаунт), не `.first`.
  final payload = LizaPushPayload.fromString(
    notificationResponse.payload ?? '',
  );
  final client = clientForPush(
    clients: clients,
    clientName: payload.clientName,
    roomId: payload.roomId,
  );
  await client.abortSync();
  await client.init(
    waitForFirstSync: false,
    waitUntilLoadCompletedLoaded: false,
  );

  if (!client.isLogged()) {
    throw Exception('Notification tab in background but not logged in!');
  }
  try {
    await notificationTap(notificationResponse, clients: [client]);
  } finally {
    await client.dispose(closeDatabase: false);
    pushIsolateReceivePort.sendPort.send('DONE');
    IsolateNameServer.removePortNameMapping(AppConfig.pushIsolatePortName);
  }
  return;
}

/// [clients] — залогиненные клиенты устройства; адресат тапа выбирается по
/// `payload.clientName` (`clientForPush`). [onClientResolved] — хук для
/// `MatrixState.setActiveClient`: экраны (чат, StoryViewer) читают
/// `Matrix.of(context).client`, поэтому активный аккаунт переключается ДО навигации.
Future<void> notificationTap(
  NotificationResponse notificationResponse, {
  GoRouter? router,
  required List<Client> clients,
  L10n? l10n,
  void Function(Client client)? onClientResolved,
  @visibleForTesting PushJournal? journal,
  @visibleForTesting bool? isAndroidOverride,
}) async {
  Logs().d(
    'Notification action handler started',
    notificationResponse.notificationResponseType.name,
  );
  final payload = LizaPushPayload.fromString(
    notificationResponse.payload ?? '',
  );
  final isAndroid = isAndroidOverride ?? PlatformInfos.isAndroid;
  final jr = journal ?? PushJournal.instance;
  switch (effectiveNotificationResponseType(notificationResponse)) {
    case NotificationResponseType.selectedNotification:
      final roomId = payload.roomId;
      void noteLocalTap(PushReason reason) {
        if (!isAndroid) return;
        try {
          jr.record(
            PushStage.tap,
            reason: reason,
            eventId: payload.eventId,
            roomId: roomId,
            accountName: payload.clientName,
          );
        } catch (_) {}
      }

      // Считаем нажатие на локальное Android-уведомление ДО выбора аккаунта и
      // комнаты (LABA-3363 AC #5 / P1-7).
      noteLocalTap(PushReason.tapLocal);
      if (roomId == null || roomId.isEmpty) {
        noteLocalTap(PushReason.tapMissingRoom);
        return;
      }
      if (isTestPushEvent(payload.eventId)) {
        noteLocalTap(PushReason.tapTestPush);
        return;
      }
      final logged = clients.where((c) => c.isLogged()).toList();
      Client? resolved;
      if (payload.clientName != null && payload.clientName!.isNotEmpty) {
        resolved = logged.firstWhereOrNull(
          (c) => c.clientName == payload.clientName,
        );
      } else if (logged.length == 1) {
        resolved = logged.single;
      } else {
        final withRoom = logged
            .where((c) => c.getRoomById(roomId) != null)
            .toList();
        if (withRoom.length == 1) resolved = withRoom.single;
      }
      if (resolved == null) {
        noteLocalTap(PushReason.tapNoClient);
        return;
      }
      final client = resolved;
      onClientResolved?.call(client);

      if (router == null) {
        Logs().v('Ignore select notification action in background mode');
        noteLocalTap(PushReason.tapError);
        return;
      }
      Logs().v(
        'Open room from notification tap room#${PushJournal.hash8(roomId)}',
      );
      try {
        await client.roomsLoading;
        await client.accountDataLoading;
        if (client.getRoomById(roomId) == null) {
          await client
              .waitForRoomInSync(roomId)
              .timeout(const Duration(seconds: 30));
        }
        // Сторис-комната → просмотрщик сторис, обычная → чат. Общая навигация с
        // iOS cold-start NSE-тапом (background_push). Итог фиксируется через
        // `onResult` (для сторис — только после фактического `Navigator.push`).
        navigatePushTap(
          client: client,
          router: router,
          roomId: roomId,
          eventId: payload.eventId,
          onResult: (opened) =>
              noteLocalTap(opened ? PushReason.tapOpened : PushReason.tapError),
        );
      } on TimeoutException {
        noteLocalTap(PushReason.tapRoomTimeout);
      } catch (e, s) {
        Logs().w('[Push] Local notification tap open failed', e, s);
        noteLocalTap(PushReason.tapError);
      }
    case NotificationResponseType.selectedNotificationAction:
      final client = clientForPush(
        clients: clients,
        clientName: payload.clientName,
        roomId: payload.roomId,
      );
      onClientResolved?.call(client);
      final actionType = LizaNotificationActions.values.singleWhereOrNull(
        (action) => action.name == notificationResponse.actionId,
      );
      if (actionType == null) {
        throw Exception('Selected notification with action but no action ID');
      }
      final roomId = payload.roomId;
      if (roomId == null) {
        throw Exception('Selected notification with action but no payload');
      }
      await client.roomsLoading;
      await client.accountDataLoading;
      await client.userDeviceKeysLoading;
      final room = client.getRoomById(roomId);
      if (room == null) {
        throw Exception(
          'Selected notification with action but unknown room $roomId',
        );
      }
      switch (actionType) {
        case LizaNotificationActions.markAsRead:
          await sendReadMarkerViaOutbox(
            room,
            payload.eventId ?? room.lastEvent!.eventId,
            writer: ReadReceiptWriter.notifAction,
          );
        case LizaNotificationActions.reply:
          // Пробелы по краям обрезаем, пробельный ответ не шлём (LABA-2623).
          final input = notificationResponse.input?.trim();
          if (input == null || input.isEmpty) {
            throw Exception(
              'Selected notification with reply action but without input',
            );
          }

          // Режим чтения обязательного обновления: не отправляем, а кладём
          // ответ в черновик комнаты — после обновления он в поле ввода.
          // Фоновый изолят не видит состояние UI, поэтому флаг из prefs.
          // Кнопки «Ответить» в режиме чтения не показываем (push_helper);
          // здесь — уведомления, показанные до его наступления.
          if (await UpdatePolicyController.readOnlyAnywhere(
            background: router == null,
          )) {
            final prefs = await SharedPreferences.getInstance();
            await writeComposerDraft(prefs, room.id, input);
            if (payload.eventId != null) {
              await ReplyDraftStore(prefs).save(room.id, payload.eventId);
            }
            return;
          }

          final eventId = await room.sendTextEvent(
            input,
            parseCommands: false,
            displayPendingEvent: false,
          );

          // Не дублируем ответ из защищённой комнаты на экране блокировки.
          if (PlatformInfos.isAndroid && !room.isContentProtected) {
            final ownProfile = await room.client.fetchOwnProfile();
            final avatarFile = await loadNotificationAvatar(
              client,
              ownProfile.avatarUrl,
            );
            await publishAndroidConversation(
              client.clientName,
              room.id,
              () async {
                // Переписка комнаты: id = хэш последнего события, тег = комната
                // (Р5); у сборок до него — id по комнате без тега.
                final conversation = androidRoomConversation(
                  active: await FlutterLocalNotificationsPlugin()
                      .getActiveNotifications(),
                  ownClientName: client.clientName,
                  ownUserId: client.userID,
                  roomId: room.id,
                );
                if (conversation == null) return;
                final notificationId = conversation.id;
                final messagingStyleInformation =
                    await AndroidFlutterLocalNotificationsPlugin()
                        .getActiveNotificationMessagingStyle(
                          notificationId,
                          tag: conversation.tag,
                        );
                if (messagingStyleInformation == null) return;
                final labels =
                    l10n ??
                    await lookupL10n(PlatformDispatcher.instance.locale);
                messagingStyleInformation.messages?.add(
                  Message(
                    input,
                    DateTime.now(),
                    Person(
                      key: room.client.userID,
                      name: labels.you,
                      icon: avatarFile == null
                          ? null
                          : ByteArrayAndroidIcon(avatarFile),
                    ),
                  ),
                );

                await FlutterLocalNotificationsPlugin().show(
                  notificationId,
                  room.getLocalizedDisplayname(MatrixLocals(labels)),
                  input,
                  NotificationDetails(
                    android: AndroidNotificationDetails(
                      AppConfig.pushNotificationsChannelId,
                      labels.incomingMessages,
                      category: AndroidNotificationCategory.message,
                      shortcutId: room.id,
                      styleInformation: messagingStyleInformation,
                      tag: conversation.tag,
                      groupKey: androidPushGroup(
                        client.clientName,
                        client.userID ?? '',
                        room.spaceParents.firstOrNull?.roomId ?? 'rooms',
                      ),
                      playSound: false,
                      enableVibration: false,
                      actions: <AndroidNotificationAction>[
                        AndroidNotificationAction(
                          LizaNotificationActions.reply.name,
                          labels.reply,
                          inputs: [
                            AndroidNotificationActionInput(
                              label: labels.writeAMessage,
                            ),
                          ],
                          cancelNotification: false,
                          allowGeneratedReplies: true,
                          semanticAction: SemanticAction.reply,
                        ),
                        AndroidNotificationAction(
                          LizaNotificationActions.markAsRead.name,
                          labels.markAsRead,
                          semanticAction: SemanticAction.markAsRead,
                        ),
                      ],
                    ),
                  ),
                  payload: LizaPushPayload(
                    client.clientName,
                    room.id,
                    eventId,
                  ).toString(),
                );
              },
            );
          }
      }
  }
}

enum LizaNotificationActions { markAsRead, reply }

/// Тип ответа с поправкой на Windows-плагин.
///
/// `flutter_local_notifications_windows` 1.0.3 (`plugin.cpp` → `Activate`)
/// объявляет «действием» ЛЮБУЮ активацию с непустыми аргументами, а аргументы
/// тоста — это его `launch`, то есть наш payload. Клик по телу уведомления
/// приходил как `selectedNotificationAction` с `actionId = payload`, падал на
/// «action but no action ID» и чат не открывался (GlitchTip #2069, 2026-09-25,
/// сборка 3764). Кнопок действий на Windows мы не показываем вовсе, поэтому
/// «действие», которого нет среди наших, — это тап по уведомлению.
@visibleForTesting
NotificationResponseType effectiveNotificationResponseType(
  NotificationResponse response,
) {
  final type = response.notificationResponseType;
  if (type != NotificationResponseType.selectedNotificationAction) return type;
  final known = LizaNotificationActions.values.any(
    (action) => action.name == response.actionId,
  );
  return known ? type : NotificationResponseType.selectedNotification;
}

import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import 'package:collection/collection.dart';
import 'package:desktop_notifications/desktop_notifications.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:image/image.dart';
import 'package:matrix/matrix.dart';
import 'package:universal_html/html.dart' as html;

import 'package:liza/config/setting_keys.dart';
import 'package:liza/l10n/l10n.dart';
import 'package:liza/utils/chat_topology.dart';
import 'package:liza/utils/client_download_content_extension.dart';
import 'package:liza/utils/forced_list_artifact.dart';
import 'package:liza/utils/matrix_sdk_extensions/history_import_event.dart';
import 'package:liza/utils/matrix_sdk_extensions/matrix_locals.dart';
import 'package:liza/utils/news_audience.dart';
import 'package:liza/utils/push_acks.dart';
import 'package:liza/utils/push_banner_id.dart';
import 'package:liza/utils/push_client_resolver.dart';
import 'package:liza/utils/push_event_metadata.dart';
import 'package:liza/utils/platform_infos.dart';
import 'package:liza/utils/push_helper.dart';
import 'package:liza/utils/push_journal.dart';
import 'package:liza/utils/notification_health.dart';
import 'package:liza/utils/read_marker_logic.dart';
import 'package:liza/utils/read_receipt_outbox.dart';
import 'package:liza/utils/screen_lock_state.dart';
import 'package:liza/utils/strip_matrix_mentions.dart';
import 'package:liza/utils/web_notification_adapter.dart';
import 'package:liza/widgets/liza_app.dart';
import 'package:liza/widgets/matrix.dart';
import 'package:liza/utils/liza_body_with_sender.dart';

/// Возраст события, после которого локальное уведомление уже не показываем:
/// догоняющий /sync приносит пачку пропущенного, и баннер о часовой давности
/// сообщении — шум, а не уведомление.
const _localNotificationMaxAge = Duration(minutes: 5);

extension LocalNotificationsExtension on MatrixState {
  void _journalLocal(
    PushReason reason,
    Event event, {
    required Object? reservation,
  }) {
    final relation = pushLocalRelation(event.content['m.relates_to']);
    // Submission ОС фиксируется независимо от успешности журнала.
    if (reason == PushReason.shown) {
      backgroundPush?.markLocalSubmitted(
        event.eventId,
        reservation: reservation,
      );
    }
    PushJournal.instance.record(
      PushStage.local,
      reason: reason,
      eventId: event.eventId,
      roomId: event.room.id,
      accountName: event.room.client.clientName,
      mediaKind: pushMediaKind(
        event.messageType,
        isVoice: event.isVoiceAudioEvent,
      ),
      relationKind: relation.kind,
      relationTargetId: relation.targetId,
      source: PushObservationSource.localEvent,
      state: WidgetsBinding.instance.lifecycleState,
    );
    final outcome = localAckOutcome(reason);
    if (outcome != null) PushAckLog.instance.record(event.eventId, outcome);
  }

  static final html.AudioElement _audioPlayer = html.AudioElement()
    ..src = 'assets/assets/sounds/notification.ogg'
    ..load();

  void showLocalNotification(Event event) async {
    // Пост Liza News для других платформ: web/Windows/Linux/macOS показывают
    // уведомление из /sync мимо Sygnal, поэтому режем здесь, а не только там.
    final roomId = event.room.id;
    final roomClient = event.room.client;
    final clientName = roomClient.clientName;
    bool canShowMacBanner() =>
        mounted && widget.clients.contains(roomClient) && roomClient.isLogged();
    final relation = pushLocalRelation(event.content['m.relates_to']);
    void skip(PushReason reason) => PushJournal.instance.record(
      PushStage.localSkip,
      reason: reason,
      eventId: event.eventId,
      roomId: roomId,
      accountName: event.room.client.clientName,
      mediaKind: pushMediaKind(
        event.messageType,
        isVoice: event.isVoiceAudioEvent,
      ),
      relationKind: relation.kind,
      relationTargetId: relation.targetId,
      source: PushObservationSource.localEvent,
      state: WidgetsBinding.instance.lifecycleState,
    );
    if (event.isHiddenByNewsAudience) return skip(PushReason.newsAudience);
    if (PlatformInfos.isMacOS && !canShowMacBanner()) {
      return skip(PushReason.failed);
    }
    // «Активная комната» принадлежит активному клиенту: та же комната у ДРУГОГО
    // своего аккаунта уведомление не глушит (общий предикат с нативным путём —
    // RL-push-active-room-native-suppress).
    bool inActiveRoom() => pushInActiveRoomFor(
      roomId: roomId,
      activeRoomId: activeRoomId,
      activeClientName: client.clientName,
      clientName: event.room.client.clientName,
      // Тот же предикат, что у квитанции (readableForeground): в окне без
      // фокуса баннер показываем, и квитанция его больше не снимает.
      resumed:
          readableForeground(
            lifecycle: WidgetsBinding.instance.lifecycleState,
            isDesktop: PlatformInfos.isDesktop,
            screenLocked: ScreenLockState.isLocked,
          ) ==
          ReadableForeground.full,
    );
    if (inActiveRoom()) return skip(PushReason.activeRoom);
    // Скрытую комнату (stories/обсуждение канала) нельзя открыть и «прочитать» —
    // её баннер завис бы неснимаемым, как фантомный бейдж. Тот же инвариант, что
    // у бейджа и у clearing-ветки push_helper.
    // Инвайт в скрытую комнату (сторис зрителю, в том числе федеративный) тоже
    // молчит: клиент примет его сам через `autoJoinStoryInvites`, а сервер пуш
    // по нему не шлёт — баннер из /sync был единственным источником (Саша,
    // 2026-11-02: «пригласили куда-то», в списке пусто).
    if (skipsLocalBannerForHiddenRoom(
      isHiddenChat: event.room.isHiddenChat,
      unreadForBanner: event.room.unreadForBanner,
      isInvite: event.room.membership == Membership.invite,
    )) {
      return skip(PushReason.hiddenRoom);
    }
    // Догоняющий /sync после простоя эмитит onNotification по КАЖДОМУ
    // пропущенному событию — без этого гейта пользователь получил бы шквал
    // баннеров о старых сообщениях вместо одного свежего.
    final age = DateTime.now().difference(event.originServerTs);
    if (age > _localNotificationMaxAge) {
      Logs().v(
        '[Push] Skip local notification: event is ${age.inMinutes} min old',
        event.eventId,
      );
      return skip(PushReason.tooOld);
    }
    // APNs уже обогнал sync: баннер нарисовал натив — система у неактивной
    // Лизы, `willPresent` (`NativeBannerGate.banner`) у активной — либо натив
    // осознанно решил его не показывать. Второй, локальный, не нужен.
    if (backgroundPush?.isNativelyReceived(
          event.eventId,
          clientName: clientName,
        ) ??
        false) {
      Logs().v(
        '[Push] Skip local notification: APNs already handled',
        event.eventId,
      );
      return skip(PushReason.apnsHandled);
    }
    // macOS: у неактивной Лизы APNs-баннер система рисует сама. Ждём его и по
    // найденному в шторке молчим — иначе на одно сообщение два баннера.
    final unreadBefore = event.room.isUnreadOrInvited;
    if (PlatformInfos.isMacOS &&
        (await backgroundPush?.awaitSystemBanner(
              event.eventId,
              clientName: clientName,
              encrypted:
                  event.room.encrypted ||
                  event.originalSource?.type == EventTypes.Encrypted,
            ) ??
            false)) {
      Logs().v(
        '[Push] Skip local notification: macOS already shows APNs banner',
        event.eventId,
      );
      return skip(PushReason.apnsHandled);
    }
    if (!mounted) return skip(PushReason.failed);
    if (PlatformInfos.isMacOS) {
      if (!canShowMacBanner()) return skip(PushReason.failed);
      // Пока ждали: открыли чат, прочитали или в комнате уже показано более
      // новое (локальный id один на комнату — старое затёрло бы его).
      if (inActiveRoom()) return skip(PushReason.activeRoom);
      if (unreadBefore && !event.room.isUnreadOrInvited) {
        return skip(PushReason.suppressRead);
      }
      final latest = event.room.lastEvent?.eventId;
      if (latest != null &&
          latest != event.eventId &&
          ((backgroundPush?.isLocallyShown(latest, clientName: clientName) ??
                  false) ||
              (backgroundPush?.isNativelyReceived(
                    latest,
                    clientName: clientName,
                  ) ??
                  false))) {
        return skip(PushReason.tooOld);
      }
    }
    // Отметку «показано» шлём ДО загрузки аватара (та ждёт сеть до 3 с): иначе
    // опоздавший APNs-пуш успеет проскочить нативный гейт и дать второй баннер.
    final reservation = backgroundPush?.markLocallyShown(
      event.eventId,
      originServerTs: event.originServerTs,
      clientName: clientName,
      msgtype: event.messageType,
      isVoice: event.isVoiceAudioEvent,
      relationKind: relation.kind,
      relationTargetId: relation.targetId,
    );

    final title = event.room.getLocalizedDisplayname(
      MatrixLocals(L10n.of(context)),
    );
    final rawBody = await lizaBodyWithSenderFetched(
      event,
      MatrixLocals(L10n.of(context)),
      withSenderNamePrefix:
          !event.room.isDirectChat ||
          event.room.lastEvent?.senderId == client.userID,
      plaintextBody: !event.isForcedListArtifactBody,
      hideReply: true,
      hideEdit: true,
      removeMarkdown: !event.isForcedListArtifactBody,
    );
    final body = stripMatrixMentions(rawBody, event.room);

    if (kIsWeb) {
      final avatarUrl = event.senderFromMemoryOrFallback.avatarUrl;
      Uri? thumbnailUri;

      if (avatarUrl != null && isValidMxcUri(avatarUrl)) {
        const size = 128;
        const thumbnailMethod = ThumbnailMethod.crop;
        // Pre-cache so that we can later just set the thumbnail uri as icon:
        try {
          await client.downloadMxcCached(
            avatarUrl,
            width: size,
            height: size,
            thumbnailMethod: thumbnailMethod,
            isThumbnail: true,
            rounded: true,
          );
        } catch (e, s) {
          Logs().d('Unable to pre-download avatar for web notification', e, s);
        }

        thumbnailUri = await avatarUrl.getThumbnailUri(
          client,
          width: size,
          height: size,
          method: thumbnailMethod,
        );
      }

      // Браузер отклоняет play() (NotAllowedError), пока на вкладке не было
      // жеста пользователя; звук — необязательная часть уведомления.
      unawaited(_audioPlayer.play().catchError((_) {}));

      WebNotificationAdapter.show(
        title,
        body: body,
        icon: thumbnailUri?.toString(),
        tag: event.room.id,
      );
    } else if (Platform.isLinux) {
      final avatarUrl = event.room.avatar;
      final hints = [NotificationHint.soundName('message-new-instant')];

      if (avatarUrl != null && isValidMxcUri(avatarUrl)) {
        const size = notificationAvatarDimension;
        const thumbnailMethod = ThumbnailMethod.crop;
        try {
          // Pre-cache so that we can later just set the thumbnail uri as icon:
          final data = await client.downloadMxcCached(
            avatarUrl,
            width: size,
            height: size,
            thumbnailMethod: thumbnailMethod,
            isThumbnail: true,
            rounded: true,
          );

          final image = decodeImage(data);
          if (image != null) {
            final realData = image.getBytes(order: ChannelOrder.rgba);
            hints.add(
              NotificationHint.imageData(
                image.width,
                image.height,
                realData,
                hasAlpha: true,
                channels: 4,
              ),
            );
          }
        } catch (e, s) {
          // Отказ загрузки аватара не должен срывать показ самого уведомления.
          Logs().d('Unable to load avatar for Linux notification', e, s);
        }
      }
      final notification = await linuxNotifications!.notify(
        title,
        body: body,
        replacesId: linuxNotificationIds[roomId] ?? 0,
        appName: AppSettings.applicationName.value,
        appIcon: 'liza',
        actions: [
          NotificationAction(
            DesktopNotificationActions.openChat.name,
            L10n.of(context).openChat,
          ),
          NotificationAction(
            DesktopNotificationActions.seen.name,
            L10n.of(context).markAsRead,
          ),
        ],
        hints: hints,
      );
      notification.action.then((actionStr) {
        var action = DesktopNotificationActions.values.singleWhereOrNull(
          (a) => a.name == actionStr,
        );
        if (action == null && actionStr == "default") {
          action = DesktopNotificationActions.openChat;
        }
        switch (action!) {
          case DesktopNotificationActions.seen:
            unawaited(
              sendReadMarkerViaOutbox(
                event.room,
                event.eventId,
                writer: ReadReceiptWriter.desktopSeen,
              ).catchError((_) {}),
            );
            break;
          case DesktopNotificationActions.openChat:
            setActiveClient(event.room.client);

            LizaApp.router.go('/rooms/${event.room.id}');
            break;
        }
      });
      linuxNotificationIds[roomId] = notification.id;
    } else if (Platform.isMacOS) {
      final plugin = backgroundPush?.localNotificationsPlugin;
      if (plugin == null) {
        Logs().w(
          'macOS: BackgroundPush plugin not initialized, skipping notification',
        );
        return;
      }
      // Аватар и payload — от клиента ВЛАДЕЛЬЦА комнаты, а не от активного:
      // при мультиаккаунте активный ходит на чужой хоумсервер с чужим токеном
      // (401), а чужой clientName в payload увёл бы тап не в тот аккаунт.
      final avatarUrl = event.room.isDirectChat
          ? event.senderFromMemoryOrFallback.avatarUrl
          : event.room.avatar;
      String? avatarPath;
      if (avatarUrl != null && isValidMxcUri(avatarUrl)) {
        try {
          final avatarBytes = await roomClient
              .downloadMxcCached(
                avatarUrl,
                width: notificationAvatarDimension,
                height: notificationAvatarDimension,
                thumbnailMethod: ThumbnailMethod.crop,
                isThumbnail: true,
                rounded: true,
              )
              .timeout(const Duration(seconds: 3));
          avatarPath = await saveAvatarToTempFile(
            avatarBytes,
            '$clientName:$roomId',
          );
        } catch (e, s) {
          Logs().d('Unable to download avatar for macOS notification', e, s);
        }
      }
      if (!canShowMacBanner()) return skip(PushReason.failed);
      final attachments = avatarPath != null
          ? [DarwinNotificationAttachment(avatarPath)]
          : <DarwinNotificationAttachment>[];
      // Строка в liza.log — единственный след показа: без неё «баннера не было»
      // у пользователя не отличить от «был, но снят при открытии чата»
      // (разбор 2026-09-28, `pushes.md` §22). Метод async-void: необработанная
      // ошибка plugin.show раньше не попадала в лог вовсе.
      // Р3 за флагом: нативный запрос с ID = apns-collapse-id события —
      // опоздавший APNs заменит этот баннер, а не добавит второй. `null` (канал
      // недоступен) → обычный путь плагина ниже, баннер не теряем.
      final apns = backgroundPush?.apns;
      if (macosUnifiedBannerId && apns != null) {
        final outcome = await apns.showBanner(
          identifier: pushBannerId(roomClient.clientName, event.eventId),
          title: title,
          body: body,
          roomId: roomId,
          eventId: event.eventId,
          clientName: roomClient.clientName,
          attachmentPath: avatarPath,
        );
        if (outcome != null) {
          Logs().v('[Push] Native local banner: $outcome', event.eventId);
          _journalLocal(
            switch (outcome) {
              'shown' => PushReason.shown,
              'skipped' => PushReason.apnsHandled,
              _ => PushReason.failed,
            },
            event,
            reservation: reservation,
          );
          return;
        }
      }
      if (!canShowMacBanner()) return skip(PushReason.failed);
      final localRequestId = pushNotificationId(roomClient.clientName, roomId);
      final voice = event.isVoiceAudioEvent;
      void diagnostic(String stage, [String? outcome]) {
        unawaited(
          NativePushDiagnostics.recordLocal(
            stage: stage,
            eventId: event.eventId,
            clientName: roomClient.clientName,
            // flutter_local_notifications передаёт именно decimal id в UNRequest.
            requestId: localRequestId.toString(),
            media: switch (event.messageType) {
              'm.audio' => voice ? 'voice' : 'audio',
              'm.text' || 'm.notice' || 'm.emote' => 'text',
              'm.image' => 'image',
              'm.video' => 'video',
              'm.file' => 'file',
              _ => 'unknown',
            },
            voice: voice,
            outcome: outcome,
          ),
        );
      }

      diagnostic('localSubmission');
      try {
        await plugin.show(
          // id со скоупом аккаунта: у двух своих аккаунтов в одной комнате
          // `roomId.hashCode` схлопнул бы уведомления в одно
          // (RL-push-multiaccount-routing AC-6), и `cancelNotification` гасил бы
          // не то — он ищет ровно `pushNotificationId`.
          pushNotificationId(roomClient.clientName, roomId),
          title,
          body,
          NotificationDetails(
            macOS: DarwinNotificationDetails(
              sound: 'liza_ding.aiff',
              presentSound: true,
              presentAlert: true,
              // Бейдж на macOS пишет ТОЛЬКО клиент (AppBadge.refreshFrom) по
              // видимым непрочитанным; уведомление его не трогает, иначе вернём
              // расхождение с App Group (RL-app-badge-native-visible-count).
              presentBadge: false,
              presentBanner: true,
              presentList: true,
              attachments: attachments,
              threadIdentifier: roomId,
            ),
          ),
          payload: LizaPushPayload(
            roomClient.clientName,
            event.room.id,
            event.eventId,
          ).toString(),
        );
        diagnostic('localResult', 'accepted');
        Logs().v('[Push] Local notification submitted to OS', event.eventId);
        _journalLocal(PushReason.shown, event, reservation: reservation);
      } catch (e, s) {
        diagnostic('localResult', 'failed');
        Logs().w('[Push] Local notification failed', e, s);
        _journalLocal(PushReason.failed, event, reservation: reservation);
      }
    } else if (Platform.isWindows) {
      final plugin = backgroundPush?.localNotificationsPlugin;
      if (plugin == null) {
        Logs().w(
          'Windows: BackgroundPush plugin not initialized, skipping notification',
        );
        return;
      }
      await plugin.show(
        roomId.hashCode,
        title,
        body,
        const NotificationDetails(windows: WindowsNotificationDetails()),
        payload: LizaPushPayload(
          client.clientName,
          event.room.id,
          event.eventId,
        ).toString(),
      );
    }
  }
}

enum DesktopNotificationActions { seen, openChat }

/// Скрытая комната не даёт локального баннера. Исключение — обычный инвайт:
/// у него `unreadForBanner` может быть ложным до догрузки состояния, но
/// скрытым (`isHiddenChat`) он не является. Скрытый инвайт глушится всегда.
bool skipsLocalBannerForHiddenRoom({
  required bool isHiddenChat,
  required bool unreadForBanner,
  required bool isInvite,
}) {
  if (isHiddenChat) return true;
  return !unreadForBanner && !isInvite;
}

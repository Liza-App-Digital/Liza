import 'package:flutter/material.dart';

import 'package:go_router/go_router.dart';
import 'package:matrix/matrix.dart';

import 'package:liza/config/routes.dart';
import 'package:liza/config/themes.dart';
import 'package:liza/l10n/l10n.dart';
import 'package:liza/utils/composer_draft.dart';
import 'package:liza/utils/journey_bot_wait.dart';
import 'package:liza/utils/liza_dm.dart';
import 'package:liza/utils/new_request_transition.dart';
import 'package:liza/utils/pending_send_echo.dart';
import 'package:liza/utils/upload_error_classifier.dart';
import 'package:liza/utils/upload_progress_tracker.dart';
import 'package:liza/utils/wait_for_room_in_sync.dart';
import 'package:liza/widgets/matrix.dart';
import 'package:liza/widgets/app_toast.dart';

/// Сколько ждём вступления Лизы в созданный чат запроса.
const lizaJoinTimeout = Duration(seconds: 10);

/// «Новый запрос»: открывает окно ввода запроса («Какую задачу решим?»), чат
/// создаётся уже при отправке (`sendNewLizaRequest`). Заявка Надежды 02.11:
/// и «+ Новый запрос» в меню шапки, и строка внизу списка чатов вели сразу в
/// пустой чат. Компьютер — пустая правая панель `/rooms`; узкий экран —
/// отдельный маршрут с кнопкой «назад».
void openNewLizaRequest(BuildContext context) {
  if (LizaThemes.isColumnMode(context)) {
    context.go('/rooms');
  } else {
    context.push(AppRoutes.newRequest);
  }
}

/// Вопрос, набранный в пустой правой панели: чат открывается сразу, вопрос в
/// нём — первым сообщением (видео 22.10: «сразу открывается новый чат… его
/// запрос, как будто бы он отправил сообщение»). Без барьер-диалога и без
/// ожидания Лизы: «…» она покажет сама, когда вступит и начнёт отвечать.
///
/// Router и messenger берутся до await: при переходе окна через порог
/// двух колонок панель пересоздаётся, а начатый запрос должен дойти до чата.
/// `true` — чат открыт; `false` — комната не создана, текст остаётся в поле.
Future<bool> sendNewLizaRequest(BuildContext context, String text) async {
  final matrix = Matrix.of(context);
  final client = matrix.client;
  final store = matrix.store;
  final title = L10n.of(context).newLizaRequest;
  final errorText = L10n.of(context).oopsSomethingWentWrong;
  final router = GoRouter.of(context);
  final messenger = AppToastMessenger.of(context);
  final String roomId;
  try {
    roomId = await createLizaRequestRoom(
      client,
      MatrixState.lizaMxid,
      title: title,
      firstMessage: true,
      question: text,
    );
  } catch (e, s) {
    Logs().w('[LizaRequest] чат-запрос не создан', e, s);
    messenger.show(errorText, tone: AppToastTone.error);
    return false;
  }
  // Вопрос до join Лизы не попадает в её sync и остаётся невидимым в
  // getChatHistory. Если комната уже пришла в sync — ждём вступления (обычно
  // <1 с) и только потом шлём; если ещё нет — вопрос уходит в черновик.
  final room = client.getRoomById(roomId);
  if (room == null) {
    // Комната создана, но ещё не пришла в sync — вопрос ждёт в поле ввода чата.
    try {
      await writeComposerDraft(store, roomId, text);
    } catch (e, s) {
      Logs().w('[LizaRequest] черновик вопроса в $roomId не сохранён', e, s);
    }
  } else if (await waitForMemberJoin(
    client,
    roomId,
    MatrixState.lizaMxid,
    timeout: lizaJoinTimeout,
  )) {
    try {
      await room.sendTextEvent(text);
    } catch (e, s) {
      Logs().w('[LizaRequest] вопрос в $roomId не отправлен', e, s);
      await writeComposerDraft(store, roomId, text);
      messenger.show(errorText, tone: AppToastTone.error);
    }
  } else {
    // Лиза не вступила за таймаут: не теряем вопрос, оставляем в поле ввода.
    JourneyBotWait.requestNoJoin(lizaJoinTimeout);
    try {
      await writeComposerDraft(store, roomId, text);
    } catch (e, s) {
      Logs().w('[LizaRequest] черновик вопроса в $roomId не сохранён', e, s);
    }
    messenger.show(errorText, tone: AppToastTone.error);
  }
  NewRequestTransition.arm(roomId);
  router.go('/rooms/$roomId');
  return true;
}

/// Голос с «Нового запроса» (LABA-3257) — как голосовое в чате: открывается чат
/// запроса, первым сообщением в нём голосовое. Лиза отвечает по его расшифровке:
/// пикап вопроса в liza-memory принимает и голосовое.
///
/// Голосовое в черновик не положить, поэтому комнату ждём в sync. Вступления Лизы
/// ждём, чтобы голосовое пришло ей апдейтом; не вступила — найдёт его в истории.
/// Отправка не ждёт загрузки: сбой оставляет пузырь с повтором, как в чате.
Future<bool> sendNewLizaVoiceRequest(
  BuildContext context,
  MatrixAudioFile file, {
  required int duration,
  required List<int> waveform,
  // Повтор после сбоя идёт в уже созданный чат, а не плодит новый.
  String? roomId,
  ValueChanged<String>? onRoomCreated,
}) async {
  final client = Matrix.of(context).client;
  final title = L10n.of(context).newLizaRequest;
  final errorText = L10n.of(context).oopsSomethingWentWrong;
  final router = GoRouter.of(context);
  final messenger = AppToastMessenger.of(context);
  try {
    // Чат прошлой попытки удалили — повтор идёт в новый, иначе вечный сбой.
    if (roomId != null && !(await client.getJoinedRooms()).contains(roomId)) {
      roomId = null;
    }
    if (roomId == null) {
      roomId = await createLizaRequestRoom(
        client,
        MatrixState.lizaMxid,
        title: title,
        firstMessage: true,
      );
      onRoomCreated?.call(roomId);
    }
  } catch (e, s) {
    Logs().w('[LizaRequest] чат-запрос для голосового не создан', e, s);
    messenger.show(errorText, tone: AppToastTone.error);
    return false;
  }
  final room = await waitForRoomInSync(client, roomId, timeout: lizaJoinTimeout)
      ? client.getRoomById(roomId)
      : null;
  if (room == null) {
    Logs().w('[LizaRequest] чат-запрос $roomId не пришёл в sync');
    messenger.show(errorText, tone: AppToastTone.error);
    return false;
  }
  if (!await waitForMemberJoin(
    client,
    roomId,
    MatrixState.lizaMxid,
    timeout: lizaJoinTimeout,
  )) {
    JourneyBotWait.requestNoJoin(lizaJoinTimeout);
  }
  final txid = client.generateUniqueTransactionId();
  // Как onVoiceMessageSend в чате: при сбое байты возвращаются для повтора (LABA-2239).
  sendFileEventWithPendingBytes(
        room,
        file,
        txid: txid,
        extraContent: {
          'info': {...file.info, 'duration': duration},
          'org.matrix.msc3245.voice': {},
          'org.matrix.msc1767.audio': {
            'duration': duration,
            'waveform': waveform,
          },
        },
      )
      .then((eventId) {
        if (eventId == null) room.pendingSendFiles[txid] = file;
      })
      .catchError((Object e) {
        room.pendingSendFiles[txid] = file;
        UploadProgressTracker.instance.reportErrorKind(
          txid,
          classifyUploadError(e),
        );
        Logs().w('[LizaRequest] голосовое в $roomId не отправлено', e);
      });
  NewRequestTransition.arm(roomId);
  router.go('/rooms/$roomId');
  return true;
}

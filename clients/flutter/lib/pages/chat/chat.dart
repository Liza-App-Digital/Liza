import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';

import 'package:collection/collection.dart';
import 'package:desktop_drop/desktop_drop.dart';
import 'package:pasteboard/pasteboard.dart';
import 'package:device_info_plus/device_info_plus.dart';
import 'package:emoji_picker_flutter/emoji_picker_flutter.dart';
import 'package:file_picker/file_picker.dart';
import 'package:go_router/go_router.dart';
import 'package:image_picker/image_picker.dart';
import 'package:matrix/matrix.dart';
import 'package:liza/utils/media_download_journey.dart';
import 'package:liza/utils/unread_dot.dart';
import 'package:liza/utils/backup_nudge.dart';
import 'package:liza/utils/push_contract_session.dart';
import 'package:liza/utils/confirmed_read_state.dart';
import 'package:liza/utils/app_badge.dart';
import 'package:scroll_to_index/scroll_to_index.dart';

import 'package:liza/utils/call_link.dart';
import 'package:liza/utils/news_poll.dart';
import 'package:liza/config/setting_keys.dart';
import 'package:liza/config/themes.dart';
import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat/channel_subscribe_bar.dart';
import 'package:liza/pages/chat/chat_view.dart';
import 'package:liza/pages/chat/event_info_dialog.dart';
import 'package:liza/pages/chat/events/message.dart';
import 'package:liza/pages/chat/events/message_context_menu.dart';
import 'package:liza/pages/chat/events/message_dissolve.dart';
import 'package:liza/pages/chat_list/chat_list_item.dart' show previewEventFrom;
import 'package:liza/pages/chat/start_poll_bottom_sheet.dart';
import 'package:liza/pages/chat_details/chat_details.dart';
import 'package:liza/utils/adaptive_bottom_sheet.dart';
import 'package:liza/utils/bot_commands_registry.dart';
import 'package:liza/utils/bot_interactive_draft.dart';
import 'package:liza/utils/channel_discussion.dart';
import 'package:liza/utils/clipboard_paste.dart';
import 'package:liza/utils/composer_enter_key.dart';
import 'package:liza/utils/channel_peek.dart';
import 'package:liza/pages/chat/events/gallery.dart';
import 'package:liza/utils/chat_topology.dart';
import 'package:liza/utils/fluid_page.dart';
import 'package:liza/pages/chat/capsule_question.dart';
import 'package:liza/utils/composer_prefill.dart';
import 'package:liza/utils/miniapp_room.dart';
import 'package:liza/utils/copy_media_eligibility.dart';
import 'package:liza/utils/accepted_direct_chat.dart';
import 'package:liza/utils/direct_chat_draft.dart';
import 'package:liza/utils/edit_prefill.dart';
import 'package:liza/utils/formatting_text_controller.dart';
import 'package:liza/utils/error_reporter.dart';
import 'package:liza/utils/file_description.dart';
import 'package:liza/utils/file_selector.dart';
import 'package:liza/utils/upload_error_classifier.dart';
import 'package:liza/utils/resend_failed_media.dart';
import 'package:liza/utils/upload_progress_tracker.dart';
import 'package:liza/utils/unseen_messages.dart';
import 'package:liza/pages/chat/events/audio_autoplay_service.dart';
import 'package:liza/pages/chat/tg_widget/tg_widget_bubble.dart';
import 'package:liza/utils/matrix_sdk_extensions/event_extension.dart';
import 'package:liza/utils/matrix_sdk_extensions/filtered_timeline_extension.dart';
import 'package:liza/utils/matrix_sdk_extensions/history_import_event.dart';
import 'package:liza/utils/matrix_sdk_extensions/late_decryption.dart';
import 'package:liza/utils/matrix_sdk_extensions/matrix_file_extension.dart';
import 'package:liza/utils/matrix_sdk_extensions/matrix_locals.dart';
import 'package:liza/utils/post_join_backfill.dart';
import 'package:liza/utils/message_link.dart';
import 'package:liza/utils/other_party_can_receive.dart';
import 'package:liza/utils/pending_media_ledger.dart';
import 'package:liza/utils/pending_send_echo.dart';
import 'package:liza/utils/platform_infos.dart';
import 'package:liza/utils/chat_scroll_geometry.dart';
import 'package:liza/utils/journey_screens.dart';
import 'package:liza/utils/read_receipt_outbox.dart';
import 'package:liza/utils/read_fragment.dart';
import 'package:liza/utils/read_marker_logic.dart';
import 'package:liza/utils/read_marker_sender.dart';
import 'package:liza/utils/read_marker_target.dart';
import 'package:liza/utils/room_preview_fallback.dart';
import 'package:liza/widgets/app_toast.dart';
import 'package:liza/utils/clipboard_safe.dart';
import 'package:liza/widgets/copy_toast.dart';
import 'package:liza/widgets/read_version_witness.dart';
import 'package:liza/utils/reply_draft_store.dart';
import 'package:liza/utils/composer_draft.dart';
import 'package:liza/utils/emoji_history_store.dart';
import 'package:liza/utils/stories/story_media_picker.dart';
import 'package:liza/utils/typed_mention_resolver.dart';
import 'package:liza/utils/scheduled_message_content.dart';
import 'package:liza/utils/scheduled_messages.dart';
import 'package:liza/pages/chat/scheduled_messages.dart';
import 'package:liza/pages/chat/scheduled_messages_page.dart';
import 'package:liza/utils/video_prefetch_manager.dart';
import 'package:liza/utils/voice_recording_codec.dart';
import 'package:liza/utils/web_file_paste.dart';
import 'package:liza/utils/scheduled_media.dart';
import 'package:liza/pages/chat/recording_view_model.dart';
import 'package:liza/pages/chat/scheduled_media_retry.dart';
import 'package:liza/utils/show_scaffold_dialog.dart';
import 'package:liza/widgets/adaptive_dialogs/show_modal_action_popup.dart';
import 'package:liza/widgets/adaptive_dialogs/show_ok_cancel_alert_dialog.dart';
import 'package:liza/widgets/adaptive_dialogs/show_text_input_dialog.dart';
import 'package:liza/widgets/future_loading_dialog.dart';
import 'package:liza/widgets/matrix.dart';
import 'package:liza/widgets/share_scaffold_dialog.dart';
import '../../utils/account_bundles.dart';
import '../../utils/localized_exception_extension.dart';
import '../../utils/room_status_extension.dart';
import '../../utils/screen_lock_state.dart';
import '../../utils/update_policy.dart';
import '../../widgets/update_read_only_bar.dart';
import 'capsule_upload_widget.dart';
import 'chat_avatar_dialog.dart';
import 'input_bar.dart';
import 'send_file_dialog.dart';
import 'send_location_dialog.dart';
import 'package:liza/utils/liza_body_with_sender.dart';
import 'package:liza/utils/invite_with_timeout.dart';

/// Ищет комнату [roomId] сначала у активного клиента [primary], а если не
/// найдена — среди остальных залогиненных клиентов (мультиаккаунт: прямая
/// ссылка `#/rooms/!id?event=$ev` может вести в комнату второго аккаунта).
Room? findRoomAcrossClients(
  Client primary,
  Iterable<Client> allClients,
  String roomId,
) {
  final direct = primary.getRoomById(roomId);
  if (direct != null) return direct;
  for (final client in allClients) {
    if (identical(client, primary)) continue;
    final room = client.getRoomById(roomId);
    if (room != null) return room;
  }
  return null;
}

class ChatPage extends StatelessWidget {
  final String roomId;
  final List<ShareItem>? shareItems;
  final String? eventId;

  const ChatPage({
    super.key,
    required this.roomId,
    this.eventId,
    this.shareItems,
  });

  @override
  Widget build(BuildContext context) {
    final matrix = Matrix.of(context);
    final room = findRoomAcrossClients(
      matrix.client,
      matrix.widget.clients,
      roomId,
    );
    if (room == null) {
      // Комнаты нет в локальном сторе — это может быть:
      // (1) холодный старт / свежий логин на Web, когда `roomsLoading` или
      //     первый `/sync` ещё не завершились (иначе на приватной комнате
      //     сразу мелькал ложный экран «Вы больше не участвуете в этом чате»);
      // (2) открытый канал, который мы читаем БЕЗ вступления (Liza-модель);
      // (3) закрытая комната, где пользователь реально не участник.
      // ChannelPeekPage дожидается готовности стора/первого sync, слушает
      // onSync и только потом пробует peek или показывает заглушку
      // (youAreNoLongerParticipatingInThisChat).
      return ChannelPeekPage(roomId: roomId, eventId: eventId);
    }

    return ChatPageWithRoom(
      key: Key('chat_page_${roomId}_$eventId'),
      room: room,
      shareItems: shareItems,
      eventId: eventId,
    );
  }
}

class ChatPageWithRoom extends StatefulWidget {
  final Room room;
  final List<ShareItem>? shareItems;
  final String? eventId;

  const ChatPageWithRoom({
    super.key,
    required this.room,
    this.shareItems,
    this.eventId,
  });

  @override
  ChatController createState() => ChatController();
}

/// SDK при `EventTooLarge` уже пометил событие в ленте как неотправленное
/// (красный статус) и пробросил ошибку наружу — без перехвата она улетала в
/// мониторинг как необработанная. Остальные ошибки не глотаем.
Null _ignoreEventTooLarge(Object error, StackTrace stack) {
  if (error is! EventTooLarge) Error.throwWithStackTrace(error, stack);
  return null;
}

typedef _RequestedTimeline = ({
  Timeline timeline,
  Future<void> Function() decryptHistoryCopies,
});

/// Чем кончилась загрузка куска вокруг места чтения при открытии чата.
enum _FragmentOpening { opened, nothingUnread, superseded, failed }

class ChatController extends State<ChatPageWithRoom>
    with WidgetsBindingObserver {
  Room get room => sendingClient.getRoomById(roomId) ?? widget.room;

  late Client sendingClient;

  /// Ссылка на глобальный сервис автозапуска аудио — храним из initState, чтобы
  /// снять резолвер в dispose (там Matrix.of(context) уже небезопасен).
  AudioAutoPlayService? _audioAutoPlayService;

  /// Резолвер «следующего подряд идущего аудио» для сервиса автозапуска. Читает
  /// АКТУАЛЬНЫЕ timeline/activeThreadId лениво. `filterByVisibleInGui` (а не сырой
  /// events) — иначе скрытые/служебные события наврут «подряд». Не резолвим на
  /// исторической позиции (`canRequestFuture`): следующее может быть вне окна.
  Event? _resolveNextAudioEvent(String currentEventId) {
    final timeline = this.timeline;
    if (timeline == null || timeline.canRequestFuture) return null;
    final events = timeline.events.filterByVisibleInGui(
      threadId: activeThreadId,
    );
    return nextAudioEventInChain(events, currentEventId);
  }

  Timeline? timeline;

  /// Живой таймлайн привязанного чата — только когда пользователь уже член
  /// чата. Не-члену комментарии подтягиваются разовым peek'ом
  /// ([_peekedDiscussionEvents]): держать Timeline без `join` Matrix не даёт.
  Timeline? discussionTimeline;

  List<Map<String, dynamic>> _peekedDiscussionEvents = const [];

  /// События привязанного чата в форме, которую понимают findMirrorEventId /
  /// countReplies. Один общий источник на всю ленту, а не N подписок.
  List<Map<String, dynamic>> get discussionEvents =>
      discussionTimeline?.events
          .map((e) => {'event_id': e.eventId, 'content': e.content})
          .toList() ??
      _peekedDiscussionEvents;

  String? activeThreadId;

  String readMarkerEventId = '';

  String get roomId => widget.room.id;

  late final AutoScrollController scrollController =
      _CancellableAutoScrollController(
        shouldCancelAutoScroll: () =>
            _activeOpeningScrollGuard?.call() == false,
      );

  late final FocusNode inputFocus;
  void Function()? _cancelWebFilePaste;

  Timer? typingCoolDown;
  Timer? typingTimeout;
  bool currentlyTyping = false;
  bool dragging = false;
  bool showCapsuleUploadWidget = false;
  final GlobalKey<CapsuleUploadWidgetState> capsuleUploadWidgetKey =
      GlobalKey();

  bool get capsuleUploadAcceptsDrop =>
      showCapsuleUploadWidget &&
      (capsuleUploadWidgetKey.currentState?.acceptingDrop ?? true);

  void openCapsuleUploadWidget() {
    if (!mounted) return;
    inputFocus.unfocus();
    FocusManager.instance.primaryFocus?.unfocus();
    setState(() => showCapsuleUploadWidget = true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !scrollController.hasClients) return;
      if (scrollController.offset > 0) {
        unawaited(
          scrollController.animateTo(
            0,
            duration: LizaThemes.animationDuration,
            curve: LizaThemes.animationCurve,
          ),
        );
      }
    });
  }

  void closeCapsuleUploadWidget() {
    if (!mounted || !showCapsuleUploadWidget) return;
    setState(() => showCapsuleUploadWidget = false);
  }

  void onDragEntered(dynamic _) => setState(() => dragging = true);

  void onDragExited(dynamic _) => setState(() => dragging = false);

  void onDragDone(DropDoneDetails details) async {
    if (_blockedByUpdate()) return;
    setState(() => dragging = false);
    if (details.files.isEmpty) return;

    if (!mounted) return;
    if (capsuleUploadAcceptsDrop) {
      unawaited(
        capsuleUploadWidgetKey.currentState?.handleDroppedFiles(details.files),
      );
      return;
    }
    if (await SendFileDialog.tryAppendToActive(room.id, details.files)) {
      return;
    }
    if (!mounted) return;
    final outerContext = context;
    await showAdaptiveDialog(
      context: context,
      builder: (c) => SendFileDialog(
        files: details.files,
        room: room,
        inReplyTo: replyEvent,
        outerContext: outerContext,
        onUnsentText: restoreUnsentText,
        threadRootEventId: activeThreadId,
        threadLastEventId: threadLastEventId,
      ),
    );
  }

  static const Set<String> _saveableMessageTypes = {
    MessageTypes.Video,
    MessageTypes.Image,
    MessageTypes.Sticker,
    MessageTypes.Audio,
    MessageTypes.File,
  };

  bool get canSaveSelectedEvents =>
      selectedEvents.any((e) => _saveableMessageTypes.contains(e.messageType));

  /// Скачивает все выбранные вложения одним действием (мультивыбор). На desktop
  /// спрашивает папку назначения один раз на всю пачку (диалог выбора каталога),
  /// затем сохраняет туда все файлы; на web — прямой загрузкой браузером; на
  /// mobile — системным диалогом на каждый файл (там нет общего каталога).
  Future<void> saveSelectedFiles(BuildContext context) async {
    // Гейт в самом методе, а не только на кнопке (см. copyEventsAction).
    if (room.isContentProtected) return;
    final l10n = L10n.of(context);
    final toast = AppToastMessenger.of(context);
    final events = selectedEvents
        .where((event) => _saveableMessageTypes.contains(event.messageType))
        .toList();
    clearSelectedEvents();
    if (events.isEmpty) return;

    // Desktop: один диалог выбора папки на всю пачку (вместо тихого сохранения в
    // «Загрузки»). Отмена диалога — отменяет скачивание. На mobile/web directory
    // остаётся null → saveToDisk сам решает (SAF-диалог на файл / браузер).
    Directory? directory;
    if (PlatformInfos.isDesktop) {
      final selectedDir = await FilePicker.platform.getDirectoryPath(
        dialogTitle: l10n.saveFile,
      );
      if (selectedDir == null) return;
      directory = Directory(selectedDir);
    }
    var failed = 0;

    final result = await showFutureLoadingDialog<List<String>>(
      context: context,
      future: () async {
        final paths = <String>[];
        Object? lastError;
        StackTrace? lastStackTrace;
        // Устойчивость к обрыву на одном файле: не роняем всю пачку из-за одного
        // неудачного скачивания (частый кейс — транзиентный TLS/HandshakeException
        // при перезапуске сервера). Сохраняем что удалось; если не удалось НИЧЕГО
        // — пробрасываем последнюю ошибку, чтобы диалог показал её локализованно
        // (а не пустой результат).
        for (final event in events) {
          final attempt = MediaDownloadAttempt(
            action: 'batch',
            msgType: event.messageType,
            e2ee: event.content['file'] != null,
            size: event.infoMap['size'] is int
                ? event.infoMap['size'] as int
                : null,
          );
          var phase = 'download';
          try {
            final file = await event.downloadAndDecryptAttachmentHealed();
            attempt.downloaded();
            phase = 'write';
            final path = await file.saveToDisk(
              l10n,
              directory: directory,
              onStage: attempt.stage,
            );
            if (path != null) paths.add(path);
            attempt.complete(
              path != null || PlatformInfos.isWeb
                  ? const FileActionResult.ok()
                  : const FileActionResult.canceled(),
            );
          } catch (e, s) {
            attempt.failed(phase, e);
            failed++;
            lastError = e;
            lastStackTrace = s;
            Logs().w('Failed to download/save selected attachment', e, s);
          }
        }
        if (paths.isEmpty && lastError != null) {
          Error.throwWithStackTrace(
            lastError,
            lastStackTrace ?? StackTrace.current,
          );
        }
        return paths;
      },
    );

    final paths = result.result;
    if (paths == null) return;
    // Часть пачки не сохранилась — говорим об этом, а не только об удачных.
    if (failed > 0) {
      toast.show(
        l10n.filesNotSaved(failed, events.length),
        tone: AppToastTone.error,
      );
      return;
    }
    if (paths.isEmpty) return;

    toast.show(
      paths.length == 1
          ? savedFileMessage(l10n, paths.single)
          : l10n.filesHaveBeenSaved(paths.length),
      tone: AppToastTone.success,
    );
  }

  List<Event> selectedEvents = [];

  final Set<String> unfolded = {};

  Event? replyEvent;

  Event? editEvent;

  /// Распознанная ссылка-на-сообщение в тексте композера — для превью над
  /// инпутом (аналог Liza). null, пока в тексте нет такой ссылки.
  MessageLink? messageLinkPreview;

  /// Ссылка, превью которой пользователь закрыл крестиком: не показываем
  /// снова, пока ссылка в тексте не сменится на другую.
  MessageLink? _dismissedLinkPreview;

  bool _scrolledUp = false;

  /// Открытие ещё не решило, куда позиционироваться (LABA-2632). Лента уже
  /// смонтирована ВНИЗУ, а `_scrolledUp == false`, поэтому любой реактивный
  /// вызов (`updateView` от `requestHistory` при >30 непрочитанных, sync,
  /// `resumed`, `markAtBottom`) слал бы ПОЛНУЮ квитанцию до прокрутки к
  /// сепаратору. Пока флаг поднят, `_sendReadMarkerNow` молчит на всё — финал
  /// `_tryLoadTimeline` досылает квитанцию сам.
  bool _openPositioningPending = false;

  /// Лента скрыта (`Opacity(0)`) до завершения первичного позиционирования на
  /// последнем прочитанном сообщении (LABA-3364): пользователь сразу видит
  /// целевую позицию без мелькания конца чата и автоскролла. Пока лента скрыта,
  /// любые квитанции заблокированы (P0-2).
  bool _hideListDuringOpenPositioning = false;
  bool get hideListDuringOpenPositioning => _hideListDuringOpenPositioning;

  /// Максимальное время удержания скрытой ленты на спиннере при открытии (B4):
  /// если асинхронная сверка/догрузка зависла, показываем доступную ленту и
  /// оставляем `_openPositioningFailed = true`, сохраняя запрет авто-ACK.
  @visibleForTesting
  static Duration openPositioningDeadline = const Duration(seconds: 35);
  Timer? _openPositioningWatchdog;

  /// Провал выравнивания отсечки (`alignment == null`) при найденном маркере:
  /// блокирует автоматическое продвижение курсора всеми путями до осознанного
  /// действия пользователя (ручной скролл / `scrollDown` / закрытие баннера),
  /// чтобы случайно показанный низ ленты не уничтожил непрочитанные (P0-1).
  bool _openPositioningFailed = false;

  /// Временная блокировка реактивных квитанций на время стабилизации
  /// `scrollDown()` (ожидание layout после `jumpTo(0)`).
  bool _scrollDownPending = false;

  /// Отдельный флаг удержания позиции во время `requestFuture`, чтобы догрузка
  /// будущего не конфликтовала с поколением автопозиционирования открытия.
  bool _futureAnchorPending = false;
  int _futureRequestSeq = 0;
  int? _activeFutureRequestId;
  int? _activeFutureEpoch;

  /// Поколение операции автопозиционирования при открытии. Явное действие
  /// пользователя (`scrollDown`, ручной скролл, отправка) инкрементирует
  /// поколение, отменяя незавершённый авто-скролл и снимая гейт `positioning`.
  int _openingEpoch = 0;

  /// Единое поколение всех конкурирующих операций позиционирования (открытие,
  /// `restoreRowAnchor`, `scrollDown`). Устаревший callback или `finally` не
  /// может ни сдвинуть ленту, ни снять блокировку более новой операции (P0-3).
  int _positioningEpoch = 0;

  bool get _positioningPending =>
      _openPositioningPending ||
      _hideListDuringOpenPositioning ||
      _futureAnchorPending ||
      _scrollDownPending ||
      _openPositioningFailed;

  /// Пользователь сам начал прокручивать ленту — отдаём управление ему и
  /// отменяем незавершённое автопозиционирование открытия, `scrollDown` и
  /// восстановление якоря.
  void onUserScrollStart() {
    _positioningEpoch++;
    _scrollDownPending = false;
    _futureAnchorPending = false;
    _futureInsertAnchor = null;
    if (_openPositioningFailed) {
      _openPositioningFailed = false;
    }
    if (_openPositioningPending || _hideListDuringOpenPositioning) {
      _leaveOpeningToUser();
      return;
    }
    _openingEpoch++;
  }

  bool get showScrollDownButton =>
      _scrolledUp || timeline?.allowNewEvent == false;

  /// Реально ли на экране новейшие сообщения (по живым scroll-метрикам), а не по
  /// возможно залипшему `_scrolledUp`. Нужен, чтобы гейт в `_sendReadMarkerNow`
  /// не глушил квитанцию, когда новейшее сообщение видно, но флаг застрял в true
  /// (mount/клавиатура в маленьком чате). Логика — `newestMessagesVisible`.
  bool get _newestMessagesVisible {
    if (!scrollController.hasClients) return false;
    final position = scrollController.position;
    // Лента под экраном деталей (/rooms/X/details) смонтирована, но ещё не
    // разложена: maxScrollExtent бросил бы null-check из updateView.
    if (!position.hasContentDimensions) return false;
    return newestMessagesVisible(
      maxScrollExtent: position.maxScrollExtent,
      pixels: position.pixels,
      allowNewEvent: timeline?.allowNewEvent ?? true,
    );
  }

  /// Кусок ленты вокруг места чтения: читается по мере прокрутки, как живая.
  /// Сверяем с текущей [timeline] — после перезагрузки признак гаснет сам.
  Timeline? _readFragment;

  /// Кусок, открытый по ссылке или пушу, место чтения не двигает.
  bool _readsByViewport(Timeline timeline) =>
      timeline.allowNewEvent || identical(timeline, _readFragment);

  /// Новейшее событие, реально попавшее на экран, — цель частичной квитанции
  /// (модель популярных мессенджеров «прочитано = увидено»). `null` — считать нельзя или
  /// не нужно: авто-скролл (иначе квитанция на промежуточный viewport и цикл
  /// «тряски» через смену layout), тред, исторический контекст по ссылке
  /// ([_readsByViewport]), лента ещё не смонтирована. eventId берём из `ValueKey`
  /// тега, не из `events[index]`: индексы tagMap сдвигаются между вставкой
  /// события и rebuild'ом. Геометрия — `localToGlobal` относительно viewport'а
  /// (Flutter сам учитывает reverse-направление), решение — чистая
  /// `newestVisibleEventId`.
  String? _newestVisibleEventId() {
    if (activeThreadId != null) return null;
    final timeline = this.timeline;
    if (timeline == null || !_readsByViewport(timeline)) return null;
    if (!scrollController.hasClients || scrollController.isAutoScrolling) {
      return null;
    }
    final geometry = collectTagGeometry(scrollController);
    if (geometry == null) return null;
    // Архивные сообщения видны по своим датам, но записаны позже всей
    // предшествующей ленты. Квитанция на них пропустила бы живые сообщения.
    final visibleIds = timeline.events
        .filterByVisibleInGui(
          threadId: activeThreadId,
          includeImportedMessages: false,
        )
        .map((event) => event.eventId)
        .toSet();
    return newestVisibleEventId(
      geometry.tags.where((tag) => visibleIds.contains(tag.eventId)),
      geometry.viewport,
    );
  }

  /// Актуальный доказанный курсор чтения основной ленты: согласован со
  /// счётчиком непрочитанных (`Room.unreadCountAnchor` / `UnseenOrderCache`) и
  /// учитывает подтверждённый HTTP 200 ACK, собственные квитанции SDK и
  /// `room.fullyRead` (LABA-3364, P0-6).
  String _resolvedMainReadMarkerId([List<Event>? timelineEvents]) {
    final local = ConfirmedReadState.existing(room.client);
    final acked = local?.acknowledgedCursorFor(room);
    final receipts = room.receiptState.global;
    return resolveReadPositionEventId(
      fullyRead: room.fullyRead,
      ownPrivateReceiptId: receipts.ownPrivate?.eventId,
      ownPublicReceiptId: receipts.ownPublic?.eventId,
      latestOwnReceiptId: receipts.latestOwnReceipt?.eventId,
      acknowledgedCursorId: acked,
      acknowledgedIsNewerThanSdk: local?.isAcknowledgedNewerThanSdk(room) ?? false,
      timelineEvents: timelineEvents,
    );
  }

  /// Позиция сепаратора «Непрочитанное» при открытии: самый новый доказанный
  /// курсор чтения (или корень треда, если последнее событие — из треда),
  /// когда есть чужие сообщения новее моей квитанции. Порядковый
  /// `hasUnseenMessages`, а не SDK-`hasNewMessages`: после частичной квитанции
  /// тот врёт «всё прочитано».
  String _initialReadMarkerEventId([List<Event>? timelineEvents]) {
    if (!room.hasUnseenMessages) return '';
    final lastEventThreadId =
        room.lastEvent?.relationshipType == RelationshipTypes.thread
        ? room.lastEvent?.relationshipEventId
        : null;
    return lastEventThreadId ?? _resolvedMainReadMarkerId(timelineEvents);
  }

  bool get selectMode => selectedEvents.isNotEmpty;

  final int _loadHistoryCount = 100;

  String pendingText = '';

  /// Форматирование отложенного черновика — парно к [pendingText]. Без него
  /// спаны черновика оставались бы в контроллере на время правки и уезжали в
  /// чужое сообщение, а свой формат черновик терял (INV-E8 спеки
  /// `2026-09-04-edit-preserves-formatting-design.md`).
  List<FormatSpan> pendingSpans = const [];

  bool showEmojiPicker = false;

  String? get threadLastEventId {
    final threadId = activeThreadId;
    if (threadId == null) return null;
    return timeline?.events
        .filterByVisibleInGui(threadId: threadId)
        .firstOrNull
        ?.eventId;
  }

  void enterThread(String eventId) => setState(() {
    activeThreadId = eventId;
    selectedEvents.clear();
  });

  void closeThread() => setState(() {
    activeThreadId = null;
    selectedEvents.clear();
  });

  void refreshAfterInvite() {
    if (mounted) setState(() {});
  }

  void recreateChat() async {
    final room = this.room;
    final userId = room.directChatMatrixID;
    if (userId == null) {
      throw Exception(
        'Try to recreate a room with is not a DM room. This should not be possible from the UI!',
      );
    }
    // Живой DM с тем же партнёром уже есть — открываем его, а не возвращаем
    // собеседника в брошенную комнату вторым чатом (LABA-2633).
    final live = findLiveDirectChat(room.client, userId, exclude: room);
    if (live != null) {
      context.go('/rooms/${live.id}');
      return;
    }
    await showFutureLoadingDialog(
      context: context,
      future: () => room.inviteWithTimeout(userId),
    );
  }

  void leaveChat() async {
    final success = await showFutureLoadingDialog(
      context: context,
      future: room.leave,
    );
    if (success.error != null) return;
    context.go('/rooms');
  }

  void requestHistory([dynamic _]) async {
    Logs().v('Requesting history...');
    await timeline?.requestHistory(historyCount: _loadHistoryCount);
  }

  /// Строка, за которую держится экран, пока снизу вставляется догрузка.
  RowAnchor? _futureInsertAnchor;

  /// Пауза после неудачной догрузки: без неё футер у края куска повторял бы
  /// запрос на каждый кадр, пока нет сети.
  Timer? _futureRetryPause;

  static const Duration _futureRetryDelay = Duration(seconds: 5);

  /// Кусок вокруг места чтения догружается вниз сам, по ссылке — кнопкой.
  bool get autoLoadsFuture {
    final timeline = this.timeline;
    return timeline != null &&
        identical(timeline, _readFragment) &&
        timeline.canRequestFuture &&
        !timeline.isRequestingFuture &&
        !_positioningPending &&
        _futureRetryPause == null;
  }

  void requestFuture() async {
    final timeline = this.timeline;
    if (timeline == null ||
        !timeline.canRequestFuture ||
        timeline.isRequestingFuture ||
        _positioningPending) {
      return;
    }
    final futureEpoch = _positioningEpoch;
    final reqId = ++_futureRequestSeq;
    _activeFutureRequestId = reqId;
    _activeFutureEpoch = futureEpoch;
    Logs().v('Requesting future...');
    try {
      await timeline.requestFutureUpToLive(historyCount: _loadHistoryCount);
    } catch (e, s) {
      Logs().w('Unable to load newer events', e, s);
      _futureRetryPause?.cancel();
      _futureRetryPause = Timer(_futureRetryDelay, () {
        _futureRetryPause = null;
        if (mounted) setState(() {});
      });
    }
    if (!mounted) {
      if (_activeFutureRequestId == reqId) {
        _activeFutureRequestId = null;
        _activeFutureEpoch = null;
        _futureAnchorPending = false;
        _futureInsertAnchor = null;
      }
      return;
    }
    setState(() {});
    // P1.2: забираем и чистим общий `_futureInsertAnchor` только после
    // подтверждения уникального владения этим запросом (`reqId`).
    if (_activeFutureRequestId != reqId || _positioningEpoch != futureEpoch) {
      if (_activeFutureRequestId == reqId) {
        _activeFutureRequestId = null;
        _activeFutureEpoch = null;
        _futureAnchorPending = false;
        _futureInsertAnchor = null;
      }
      return;
    }
    final anchor = _futureInsertAnchor;
    _futureInsertAnchor = null;
    if (anchor == null) {
      if (_activeFutureRequestId == reqId) {
        _activeFutureRequestId = null;
        _activeFutureEpoch = null;
        _futureAnchorPending = false;
      }
      return;
    }
    try {
      await restoreRowAnchor(
        scrollController,
        anchor,
        indexOf: () => scrollTargetIndex(
          timeline.events,
          anchor.rowId,
          threadId: activeThreadId,
        ),
        isAlive: () =>
            mounted &&
            identical(this.timeline, timeline) &&
            _activeFutureRequestId == reqId &&
            _positioningEpoch == futureEpoch,
      );
    } finally {
      if (_activeFutureRequestId == reqId) {
        _activeFutureRequestId = null;
        _activeFutureEpoch = null;
        _futureAnchorPending = false;
        if (mounted) {
          _updateScrollController();
          setState(() {});
        }
      }
    }
  }

  /// До перестройки ленты: на экране ещё прежний кадр. Пока экран не вернулся
  /// на место, квитанции молчат — под ним промелькнёт непрочитанное.
  void _holdAnchorOnFutureInsert(Timeline observed) {
    if (!observed.isRequestingFuture ||
        _futureInsertAnchor != null ||
        _activeFutureRequestId == null ||
        _activeFutureEpoch == null ||
        _activeFutureEpoch != _positioningEpoch) {
      return;
    }
    _futureInsertAnchor = newestRowAnchor(scrollController);
    if (_futureInsertAnchor != null) _futureAnchorPending = true;
  }

  void _updateScrollController() {
    if (!mounted) {
      return;
    }
    // Прямой вызов из scrollToEventId после await: лента могла быть ещё не
    // разложена (под /rooms/X/details) — maxScrollExtent бросил бы null-check.
    if (!scrollController.hasClients ||
        !scrollController.position.hasContentDimensions) {
      return;
    }
    _latchDotNewest();
    // Решение вынесено в чистую scrollControllerUpdateAction (покрыто тестом).
    // Ключевой инвариант: во время программного авто-скролла (scrollToIndex к
    // сепаратору «Непрочитанное») listener НЕ трогает layout — иначе сброс
    // readMarkerEventId убирал сепаратор (~48px), геометрия менялась, и
    // scrollToIndex прыгал заново → экран «трясётся» в цикле. Пороги 2.0/1.0 —
    // прежний гистерезис против subpixel-осцилляции pixels около 0.
    final action = scrollControllerUpdateAction(
      maxScrollExtent: scrollController.position.maxScrollExtent,
      pixels: scrollController.position.pixels,
      allowNewEvent: timeline?.allowNewEvent ?? true,
      scrolledUp: _scrolledUp,
      isAutoScrolling: scrollController.isAutoScrolling,
    );
    switch (action) {
      case ScrollUpdateAction.none:
        break;
      case ScrollUpdateAction.setScrolledUpTrue:
        setState(() => _scrolledUp = true);
      case ScrollUpdateAction.setScrolledUpFalseAndMark:
        setState(() => _scrolledUp = false);
        setReadMarker();
      case ScrollUpdateAction.markAtBottom:
        // Контент помещается целиком у низа: сбрасываем залипший флаг «вниз»
        // (mount/клавиатура давали maxScrollExtent на миг > 0) и досылаем
        // квитанцию на свежее чужое сообщение.
        if (_scrolledUp) setState(() => _scrolledUp = false);
        setReadMarker();
    }
    // модель популярных мессенджеров «прочитано = увидено»: выше низа квитанция уходит на
    // новейшее видимое событие, когда прокрутка УСТОЯЛАСЬ (дебаунс —
    // геометрия tagMap на каждый пиксель не нужна; во время авто-скролла
    // _newestVisibleEventId молчит сам). Слушатель ничего не рисует.
    if (_scrolledUp && !scrollController.isAutoScrolling) {
      _viewportReadDebounce?.cancel();
      _viewportReadDebounce = Timer(_viewportReadDebounceDuration, () {
        if (!mounted || !_scrolledUp) return;
        setReadMarker();
      });
    }
  }

  static const Duration _viewportReadDebounceDuration = Duration(
    milliseconds: 250,
  );
  Timer? _viewportReadDebounce;

  late final RoomComposerDraft _draft;

  void _loadDraft() {
    _draft = RoomComposerDraft.forRoom(Matrix.of(context).store, widget.room);
    _draft.takeInitialText(widget.room);
    final draft = _draft.text;
    if (draft != null && draft.isNotEmpty) {
      sendController.text = draft;
      // Восстанавливаем и явное форматирование черновика (спаны), иначе при
      // возврате в чат текст есть, а формат пропал.
      sendController.restoreSpans(_draft.formatting, draft.length);
    }
  }

  /// ForceReply использует тот же черновик, что ручной ответ. Уже выбранную
  /// пользователем цитату бот не перезаписывает.
  void applyBotForceReply(Event event) {
    if (!mounted || replyEvent != null || event.room.id != roomId) return;
    setState(() => replyEvent = event);
    _persistReplyDraft();
  }

  ReplyDraftStore get _replyDraftStore =>
      ReplyDraftStore(Matrix.of(context).store);

  /// Сохраняет/снимает связку «отвечаю на событие» рядом с текстовым черновиком.
  /// Без этого при переключении чата (ChatController пересоздаётся) текст ответа
  /// оставался в поле, а сам reply слетал — см. `_restoreReplyDraft`.
  void _persistReplyDraft() =>
      _replyDraftStore.save(roomId, replyEvent?.eventId);

  /// Восстанавливает reply из черновика после загрузки таймлайна. Вызывается
  /// когда timeline уже готов — иначе события ещё нет в памяти.
  Future<void> _restoreReplyDraft() async {
    if (replyEvent != null) return;
    final id = _replyDraftStore.read(roomId);
    if (id == null) return;
    final event = await (timeline?.getEventById(id) ?? room.getEventById(id));
    if (!mounted || event == null) return;
    setState(() => replyEvent = event);
  }

  List<ShareItem>? _lastHandledShareItems;

  @override
  void didUpdateWidget(covariant ChatPageWithRoom oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.shareItems != null &&
        widget.shareItems!.isNotEmpty &&
        !identical(widget.shareItems, _lastHandledShareItems)) {
      WidgetsBinding.instance.addPostFrameCallback(_shareItems);
    }
  }

  void _shareItems([dynamic _]) {
    final shareItems = widget.shareItems;
    if (shareItems == null || shareItems.isEmpty) return;
    // Проверка ПОСЛЕ пустого списка: метод зовётся на каждом входе в чат.
    if (_blockedByUpdate()) return;
    if (identical(shareItems, _lastHandledShareItems)) return;
    _lastHandledShareItems = shareItems;
    // LABA-2242: удалённому боту не шлём и через системный share-sheet (этот путь
    // в обход скрытого композера; otherPartyCanReceiveMessages для бот-DM = true).
    final deletedBot = isDeletedBotDm(room);
    if (deletedBot || !room.otherPartyCanReceiveMessages) {
      showAppToast(
        context,
        deletedBot
            ? L10n.of(context).deletedAccountCannotWrite
            : L10n.of(context).otherPartyNotLoggedIn,
        tone: AppToastTone.error,
      );
      return;
    }

    final confirmed = shareItems.whereType<ConfirmedShareSubmission>().toList();
    if (confirmed.isNotEmpty) {
      for (final submission in confirmed) {
        for (final text in submission.texts) {
          room.sendTextEvent(text);
        }
        for (final content in submission.contents) {
          room.sendEvent(content);
        }
        if (submission.files.isNotEmpty) {
          if (!mounted) return;
          unawaited(
            executeAttachmentSend(
              room: room,
              files: submission.files,
              compress: submission.compress,
              groupMedia: submission.groupMedia,
              captionText: submission.caption,
              scaffoldMessenger: ScaffoldMessenger.of(context),
              overlay: Overlay.maybeOf(context, rootOverlay: true),
              l10n: L10n.of(context),
              theme: Theme.of(context),
              inReplyTo: replyEvent,
              threadRootEventId: activeThreadId,
              threadLastEventId: threadLastEventId,
              onUnsentText: restoreUnsentText,
            ),
          );
        } else if (submission.caption.isNotEmpty) {
          room.sendTextEvent(
            submission.caption,
            parseCommands: false,
            parseMarkdown: false,
            threadRootEventId: activeThreadId,
            threadLastEventId: threadLastEventId,
          );
        }
      }
      return;
    }

    for (final item in shareItems) {
      if (item is FileShareItem || item is CaptionShareItem) continue;
      if (item is TextShareItem) room.sendTextEvent(item.value);
      if (item is ContentShareItem) room.sendEvent(item.value);
    }
    final files = shareItems
        .whereType<FileShareItem>()
        .map((item) => item.value)
        .toList();
    if (files.isEmpty) return;
    final caption = shareItems
        .whereType<CaptionShareItem>()
        .map((item) => item.value.trim())
        .firstWhere((c) => c.isNotEmpty, orElse: () => '');
    if (!mounted) return;
    final outerContext = context;
    showAdaptiveDialog(
      context: context,
      builder: (c) => SendFileDialog(
        files: files,
        room: room,
        inReplyTo: replyEvent,
        initialCaption: caption.isEmpty ? null : caption,
        outerContext: outerContext,
        onUnsentText: restoreUnsentText,
        threadRootEventId: activeThreadId,
        threadLastEventId: threadLastEventId,
      ),
    );
  }

  KeyEventResult _customEnterKeyHandling(FocusNode node, KeyEvent evt) {
    if (evt is KeyDownEvent &&
        evt.logicalKey == LogicalKeyboardKey.keyV &&
        (HardwareKeyboard.instance.isMetaPressed ||
            HardwareKeyboard.instance.isControlPressed)) {
      // На Web вставляет сам браузер, файлы ловит [listenWebFilePaste].
      if (PlatformInfos.isWeb) return KeyEventResult.ignored;
      _handleClipboardPaste();
      return KeyEventResult.handled;
    }

    // Хоткеи форматирования (desktop): Ctrl/Cmd + B/I/U, +Shift для
    // strike/mono/spoiler. Матчим по logicalKey, а не по символу — на русской
    // раскладке символ был бы «Б/И/У», а logicalKey остаётся keyB/keyI/keyU.
    // Формат применяется только к непустому выделению (toggleFormat гарантирует).
    if (evt is KeyDownEvent &&
        (HardwareKeyboard.instance.isMetaPressed ||
            HardwareKeyboard.instance.isControlPressed)) {
      final shift = HardwareKeyboard.instance.isShiftPressed;
      MessageFormat? format;
      if (!shift && evt.logicalKey == LogicalKeyboardKey.keyB) {
        format = MessageFormat.bold;
      } else if (!shift && evt.logicalKey == LogicalKeyboardKey.keyI) {
        format = MessageFormat.italic;
      } else if (!shift && evt.logicalKey == LogicalKeyboardKey.keyU) {
        format = MessageFormat.underline;
      } else if (shift && evt.logicalKey == LogicalKeyboardKey.keyX) {
        format = MessageFormat.strikethrough;
      } else if (shift && evt.logicalKey == LogicalKeyboardKey.keyM) {
        format = MessageFormat.monospace;
      } else if (shift && evt.logicalKey == LogicalKeyboardKey.keyP) {
        format = MessageFormat.spoiler;
      }
      if (format != null) {
        if (!sendController.selection.isCollapsed) {
          sendController.toggleFormat(format);
        }
        return KeyEventResult.handled;
      }
    }

    final isEnter =
        evt.logicalKey == LogicalKeyboardKey.enter ||
        evt.logicalKey == LogicalKeyboardKey.numpadEnter;
    if (!isEnter) return KeyEventResult.ignored;

    final enterResult = composerEnterKey(
      evt,
      sendController.value,
      isMobile: PlatformInfos.isMobile,
      onSend: () {
        if (!InputBar.submitChatAction(node)) send();
      },
    );
    if (enterResult != null) return enterResult;

    if (evt is KeyDownEvent) {
      final currentLineNum =
          sendController.text
              .substring(0, sendController.selection.baseOffset)
              .split('\n')
              .length -
          1;
      final currentLine = sendController.text.split('\n')[currentLineNum];

      for (final pattern in [
        '- [ ] ',
        '- [x] ',
        '* [ ] ',
        '* [x] ',
        '- ',
        '* ',
        '+ ',
      ]) {
        if (currentLine.startsWith(pattern)) {
          if (currentLine == pattern) {
            return KeyEventResult.ignored;
          }
          sendController.text += '\n$pattern';
          return KeyEventResult.handled;
        }
      }
    }
    return KeyEventResult.ignored;
  }

  @override
  void initState() {
    // sendingClient должен быть присвоен до первого использования геттера
    // `room` — иначе LateInitializationError валит initState и чат рендерится
    // как серый экран. Берём `widget.room.client`, чтобы диплинк в комнату
    // второго аккаунта при мультиаккаунте отправлял и читал от правильного
    // клиента, а не активного.
    sendingClient = widget.room.client;
    final openedRoom = room;
    unawaited(
      restoreAcceptedDirectChat(openedRoom).then((restored) {
        if (restored && mounted && identical(room, openedRoom)) setState(() {});
      }),
    );
    _startRoomOpenJourney();
    _dotVisit = JourneyUnreadDot.enter(room);
    initializeReadMarkerTracking();

    inputFocus = FocusNode(onKeyEvent: _customEnterKeyHandling);

    scrollController.addListener(_updateScrollController);
    inputFocus.addListener(_inputFocusListener);
    _cancelWebFilePaste = listenWebFilePaste(
      enabled: () => mounted && inputFocus.hasFocus,
      onFiles: (files) {
        if (!_blockedByUpdate()) unawaited(_openPastedFiles(files));
      },
    );
    composerPrefill.addListener(_applyComposerPrefill);
    UpdatePolicyController.current.addListener(_onUpdatePolicy);
    if (!room.isArchived) {
      NativeImagePasteBridge.register(this, _handleNativePastedImages);
    }

    // Автозапуск цепочки голосовых/аудио: регистрируем резолвер «следующего
    // подряд идущего аудио» — только ChatController знает activeThreadId+timeline,
    // а подписка на завершение живёт в глобальном сервисе (переживает уход из
    // чата). Вне открытого чата резолвера нет → цепочка обрывается (дефолт).
    _audioAutoPlayService = Matrix.of(context).audioAutoPlayService
      ..registerResolver(roomId, _resolveNextAudioEvent);

    _loadDraft();
    WidgetsBinding.instance.addPostFrameCallback(_shareItems);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) BackupNudge.maybeShow(context, room);
    });
    super.initState();
    _displayChatDetailsColumn = ValueNotifier(
      AppSettings.displayChatDetailsColumn.value,
    );

    readMarkerEventId = _initialReadMarkerEventId();
    WidgetsBinding.instance.addObserver(this);
    VideoPrefetchManager.instance.setActiveRoom(room);
    _loadBotCommands();
    // Чужие квитанции приходят ephemeral'ом m.receipt и не триггерят
    // timeline.onUpdate — без подписки галочки done/done_all и аватарки
    // «прочитал до сюда» обновлялись бы только со следующим событием в комнате.
    // Коалесинг через microtask: при открытии/чтении группы сервер шлёт
    // ПАЧКУ m.receipt (по одному на участника, иногда в нескольких батчах) —
    // без схлопывания каждый дёргал бы полный rebuild списка → мерцание и
    // дёрганье прокрутки (баг #3). Один rebuild в конце microtask достаточен.
    _receiptsSubscription = sendingClient.onSync.stream
        .where(
          (syncUpdate) =>
              syncUpdate.rooms?.join?[roomId]?.ephemeral?.any(
                (ephemeral) => ephemeral.type == 'm.receipt',
              ) ??
              false,
        )
        .listen((_) {
          if (!mounted || _receiptUpdateScheduled) return;
          _receiptUpdateScheduled = true;
          Future.microtask(() {
            _receiptUpdateScheduled = false;
            if (mounted) setState(() {});
          });
        });
    // Запрет сохранения контента живёт room state'ом, а `SecureScreenGuard`
    // стоит НАД StreamBuilder'ом на onRoomState и FutureBuilder'ом таймлайна
    // (`chat_view.dart`) — их перестройка `enabled:` не перечитывает. Без этой
    // подписки включение запрета владельцем, пока участник уже сидит в чате, не
    // применялось бы до посторонней перерисовки (LABA-2541). Фильтр узкий:
    // общий rebuild на любое state-событие комнаты дал бы перестроечный шторм.
    _contentProtectionSubscription = Matrix.of(context)
        .client
        .onRoomState
        .stream
        .where(
          (update) =>
              update.roomId == roomId &&
              update.state.type == channelNoForwardsState,
        )
        .listen((_) {
          if (mounted) setState(() {});
        });
    _tryLoadTimeline();
    reloadDiscussionEvents();
    // Своё действие (композер / кнопка карточки бота / XL-кнопка) → прокрутка
    // к низу, чтобы ответ бота был виден. Слушаем local-echo на уровне клиента,
    // а не `Timeline.onInsert`: тот молчит при `allowNewEvent == false`
    // (чат открыт по ссылке на старое событие), а прыжок нужен и там.
    final client = Matrix.of(context).client;
    _ownEchoSubscription = client.onTimelineEvent.stream
        .where(
          (event) => shouldScrollDownOnOwnEcho(
            event,
            myUserId: client.userID,
            roomId: roomId,
            activeThreadId: activeThreadId,
          ),
        )
        .listen(_onOwnEcho);
    _sessionKeyRedraw.listen(room);
    // Действие человека в этом чате (отправка, реакция, кнопка бота) —
    // доказательство внимания: квитанция уходит сразу, и из окна без фокуса
    // (заявка №60). Реакция сама ни прокрутки, ни квитанции не вызывает.
    _humanInputSubscription?.cancel();
    _humanInputSubscription = HumanInputTracker.onInput
        .where((id) => id == roomId)
        .listen((_) {
          if (mounted) setReadMarker();
        });
    // Бот XL держит ключ только в памяти процесса — после его рестарта
    // мерчант увидел бы просьбу подключить интеграцию заново без этого.
  }

  /// Подтягивает ленту привязанного чата ради счётчиков комментариев под
  /// постами. Членство НЕ навязываем: тихий join — только по явному действию
  /// пользователя (тап по плашке), иначе простое открытие канала записывало бы
  /// в чат каждого читателя.
  ///
  /// Перечитывается не только на входе в канал: после тихого join (тап по
  /// плашке) членство уже есть, и снимок peek'а надо заменить живым таймлайном
  /// — иначе оставленный комментарий не долетит до счётчика, и плашка так и
  /// будет показывать «ноль» до пересоздания экрана.
  Future<void> reloadDiscussionEvents() async {
    if (!room.isChannel || !room.hasComments) return;
    final discussion = room.discussionRoom;
    if (discussion != null && discussion.membership == Membership.join) {
      // Уже живём на таймлайне — второй раз поднимать не нужно: он сам
      // реактивен, а лишний getTimeline оставил бы висеть подписку.
      if (discussionTimeline != null) return;
      final timeline = await discussion.getTimeline(onUpdate: updateView);
      if (!mounted) {
        timeline.cancelSubscriptions();
        return;
      }
      _sessionKeyRedraw.listen(discussion);
      setState(() {
        discussionTimeline?.cancelSubscriptions();
        discussionTimeline = timeline;
      });
      return;
    }
    // Не-член читает комментарии через /messages: у открытого канала чат
    // world_readable, так что peek отдаёт и зеркала постов, и ответы на них.
    try {
      final response = await room.client.getRoomEvents(
        room.discussionRoomId!,
        Direction.b,
        limit: 100,
      );
      if (!mounted) return;
      setState(() {
        _peekedDiscussionEvents = response.chunk
            .map((e) => {'event_id': e.eventId, 'content': e.content})
            .toList();
      });
    } catch (e, s) {
      // Закрытый канал без инвайта — peek законно запрещён, плашка просто
      // покажет ноль комментариев.
      Logs().w('Не удалось прочитать чат-обсуждение ${room.id}', e, s);
    }
  }

  StreamSubscription? _receiptsSubscription;
  StreamSubscription? _contentProtectionSubscription;
  bool _receiptUpdateScheduled = false;

  final Set<String> expandedEventIds = {};

  void expandEventsFrom(Event event, bool expand) {
    final events = timeline!.events.filterByVisibleInGui(
      threadId: activeThreadId,
    );
    final start = events.indexOf(event);
    setState(() {
      for (var i = start; i < events.length; i++) {
        final event = events[i];
        if (!event.isCollapsedState) return;
        if (expand) {
          expandedEventIds.add(event.eventId);
        } else {
          expandedEventIds.remove(event.eventId);
        }
      }
    });
  }

  /// Настоящий путь открытия без тяжёлого `initState` — для стражей
  /// квитанции при открытии.
  @visibleForTesting
  void openTimelineForTest() {
    _dotVisit = JourneyUnreadDot.enter(room);
    scrollController.addListener(_updateScrollController);
    _tryLoadTimeline();
  }

  void _tryLoadTimeline() async {
    final initialEventId = widget.eventId;
    final openingEpoch = ++_openingEpoch;
    final posEpoch = ++_positioningEpoch;
    bool openingActive() =>
        mounted &&
        openingEpoch == _openingEpoch &&
        posEpoch == _positioningEpoch;
    // До _getTimeline: onUpdate возможен уже при загрузке ленты.
    _openPositioningPending = true;
    _openPositioningFailed = false;
    // Если уже на входе есть непрочитанные ИЛИ порядок прочтения ещё не
    // пересчитан в UnseenOrderCache (при частичной квитанции SDK может врать
    // hasNewMessages == false по timestamp до reconcileRoom, P0.3), скрываем
    // ленту до определения окончательного плана — конец чата не мелькает.
    final lastRoomEvent = room.lastEvent;
    final unreadOrderUnknown =
        lastRoomEvent != null &&
        lastRoomEvent.senderId != room.client.userID &&
        !_confirmedReads.covers(room) &&
        !_confirmedReads.acknowledgedCoversCurrentTail(room) &&
        UnseenOrderCache.lookup(room) == null;
    void armWatchdog() {
      _openPositioningWatchdog?.cancel();
      _openPositioningWatchdog = Timer(openPositioningDeadline, () {
        if (!mounted ||
            openingEpoch != _openingEpoch ||
            posEpoch != _positioningEpoch ||
            !_hideListDuringOpenPositioning) {
          return;
        }
        _positioningEpoch++;
        _openPositioningFailed = true;
        _hideListDuringOpenPositioning = false;
        _openPositioningPending = false;
        Logs().w(
          '[read-marker] open positioning watchdog timeout — showing timeline '
          'without auto-ACK room=${room.id}',
        );
        setState(() {});
      });
    }

    if (initialEventId == null &&
        (readMarkerEventId.isNotEmpty ||
            room.hasUnseenMessages ||
            unreadOrderUnknown)) {
      _hideListDuringOpenPositioning = true;
      armWatchdog();
    }
    loadTimelineFuture = _getTimeline();
    try {
      await loadTimelineFuture;
      if (!openingActive()) return;
      // После postLoad, до ранних выходов при переходе к событию или непрочитанному.
      if (room.membership == Membership.join) unawaited(_syncCallLink());
      // Восстанавливаем reply-черновик: событие уже в памяти таймлайна.
      await _restoreReplyDraft();
      if (!openingActive()) return;
      // We launched the chat with a given initial event ID:
      if (initialEventId != null) {
        // Открытие по ссылке — прежнее поведение: финального вызова, который
        // дослал бы квитанцию, в этой ветке нет.
        _hideListDuringOpenPositioning = false;
        _openPositioningPending = false;
        _scheduleRoomOpenShown(jumpToUnread: false);
        scrollToEventId(initialEventId);
        return;
      }

      // LABA-1898: свежепринятый инвайт приходит limited-sync'ом → SDK вычищает
      // локальную ленту (deleteTimelineForRoom), а сообщение, отправленное до
      // нашего join, остаётся за prev_batch-гэпом: в списке чатов превью есть
      // (room.lastEvent докачан серверным /messages), а таймлайн пуст. Догружаем
      // историю разово (с малым потолком батчей). Ставим ДО read-marker-логики —
      // иначе openChatReadMarkerPlan посчитается по пустой ленте (регресс
      // LABA-1894). initialEventId==null гарантирован ранним return выше.
      _roomOpenJourney?.stage('backfill');
      await _backfillEmptyTimelineAfterJoin();
      if (!openingActive()) return;
      await _loadLiveMessagesAfterImport();
      if (!openingActive()) return;

      // Порядок «квитанция vs lastEvent» из локальной БД: initState мог решить
      // по ts-фолбэку SDK (частичная квитанция с другого устройства выглядит
      // как «всё прочитано»), теперь досчитываем честно.
      _roomOpenJourney?.stage('reconcile');
      await UnseenOrderCache.reconcileRoom(room);
      if (!openingActive()) return;
      readMarkerEventId = _initialReadMarkerEventId(timeline?.events);
      _preferReadPositionOverThread();

      // Продвигаем сепаратор «Непрочитанное» за свои сообщения: иначе он висит
      // над своим свежим сообщением (п.2.3). hasNewMessages из SDK не различает
      // эту ситуацию для thread'ов и старых receipts, поэтому правим явно.
      _advanceReadMarkerPastMine();

      var readMarkerEventIndex = readMarkerEventId.isEmpty
          ? -1
          : timeline!.events
                .filterByVisibleInGui(
                  exceptionEventId: readMarkerEventId,
                  threadId: activeThreadId,
                )
                .indexWhere((e) => e.eventId == readMarkerEventId);

      // Read marker is existing but not found in first events. Try loading from
      // local DB first (if already cached locally — no network /context needed,
      // R22), otherwise a single requestHistory call before opening fragment.
      // Скрытый маркер (правка/реакция) старше всех загруженных видимых строк
      // тоже требует догрузки: строки под отсечку ещё нет.
      final initialTimeline = timeline;
      final hiddenWithoutRow =
          readMarkerEventId.isNotEmpty &&
          initialTimeline != null &&
          dividerRowId(
                initialTimeline.events,
                initialTimeline.events.filterByVisibleInGui(
                  threadId: activeThreadId,
                ),
                readMarkerEventId,
              ) ==
              null;
      // P1.4 (сохранение AC-27): если текущая лента уже упёрлась в блок импорта
      // истории (граница импорта), не догружаем глубоко за импорт.
      final alreadyAtImportBoundary =
          readMarkerEventId.isNotEmpty &&
          initialTimeline != null &&
          openReadPosition(
                events: initialTimeline.events,
                markerId: readMarkerEventId,
                myUserId: Matrix.of(context).client.userID,
                threadId: activeThreadId,
              )
              is ReadPositionImportBoundary;
      if (readMarkerEventId.isNotEmpty &&
          !alreadyAtImportBoundary &&
          (readMarkerEventIndex == -1 || hiddenWithoutRow)) {
        var localDbIdx = -1;
        var localDbLen = 0;
        try {
          final dbIds = await room.client.database.getEventIdList(room);
          localDbLen = dbIds.length;
          localDbIdx = dbIds.indexOf(readMarkerEventId);
        } catch (_) {}
        if (!openingActive()) return;
        if (localDbIdx >= 0) {
          // Событие уже в локальной БД: догружаем локальное окно без сети,
          // не выходя за пределы сохранённых в БД событий (R22).
          final needed = math.min(localDbLen, localDbIdx + 10);
          var prevLen = -1;
          for (var step = 0; step < 6 && openingActive(); step++) {
            final tl = timeline;
            if (tl == null ||
                tl.events.length >= needed ||
                tl.events.length == prevLen) {
              break;
            }
            prevLen = tl.events.length;
            final batch = (needed - prevLen).clamp(1, 500);
            await tl.requestHistory(historyCount: batch);
            if (!openingActive()) return;
            final updatedTl = timeline;
            if (updatedTl == null) break;
            // P1.4 (AC-27): если после очередного батча лента упёрлась в блок
            // импорта истории, останавливаем локальную догрузку, чтобы не
            // уйти за сотни импортированных сообщений.
            if (openReadPosition(
                  events: updatedTl.events,
                  markerId: readMarkerEventId,
                  myUserId: Matrix.of(context).client.userID,
                  threadId: activeThreadId,
                )
                is ReadPositionImportBoundary) {
              break;
            }
            if (updatedTl.events.any((e) => e.eventId == readMarkerEventId) &&
                dividerRowId(
                      updatedTl.events,
                      updatedTl.events.filterByVisibleInGui(
                        threadId: activeThreadId,
                      ),
                      readMarkerEventId,
                    ) !=
                    null) {
              break;
            }
          }
        } else {
          await timeline?.requestHistory(historyCount: _loadHistoryCount);
          if (!openingActive()) return;
        }
        // После догрузки пересчитываем актуальный курсор (в окне мог появиться
        // более свежий ACK / собственная квитанция).
        final afterLoadMarker = _initialReadMarkerEventId(timeline?.events);
        if (afterLoadMarker.isNotEmpty) readMarkerEventId = afterLoadMarker;
        _preferReadPositionOverThread();
        _advanceReadMarkerPastMine();
        readMarkerEventIndex = readMarkerEventId.isEmpty
            ? -1
            : timeline!.events
                  .filterByVisibleInGui(
                    exceptionEventId: readMarkerEventId,
                    threadId: activeThreadId,
                  )
                  .indexWhere((e) => e.eventId == readMarkerEventId);
      }

      final openedEvents = timeline?.events;
      if (openedEvents == null) return;
      final resolvedMainMarker = _resolvedMainReadMarkerId(openedEvents);
      var jumpMode = UnreadJumpMode.window;
      switch (openReadPosition(
        events: openedEvents,
        markerId: readMarkerEventId,
        myUserId: Matrix.of(context).client.userID,
        threadId: activeThreadId,
      )) {
        case ReadPositionImportBoundary(:final firstUnreadId):
          jumpMode = UnreadJumpMode.import;
          // Отсечка встаёт под строкой, показанной сразу над первым живым.
          final rows = openedEvents.filterByVisibleInGui(
            threadId: activeThreadId,
          );
          final above = rows.indexWhere((e) => e.eventId == firstUnreadId) + 1;
          readMarkerEventId = above > 0 && above < rows.length
              ? rows[above].eventId
              : '';
          readMarkerEventIndex = readMarkerEventId.isEmpty ? -1 : above;
        // Маркер бывает и корнем треда — он не место чтения.
        // P1-3: проверяем совпадение с актуальным курсором чтения (ACK /
        // latestOwnReceipt / fullyRead), а не только с устаревшим fullyRead.
        case ReadPositionFragment()
            when readMarkerEventId == resolvedMainMarker ||
                readMarkerEventId == room.fullyRead:
          switch (await _openReadFragment(readMarkerEventId)) {
            case _FragmentOpening.opened:
              if (!openingActive()) return;
              jumpMode = UnreadJumpMode.fragment;
              _advanceReadMarkerPastMine();
              // Строки живой ленты ещё числятся в контроллере прокрутки.
              await WidgetsBinding.instance.endOfFrame;
              if (!openingActive()) return;
              readMarkerEventIndex =
                  timeline?.events
                      .filterByVisibleInGui(
                        exceptionEventId: readMarkerEventId,
                        threadId: activeThreadId,
                      )
                      .indexWhere((e) => e.eventId == readMarkerEventId) ??
                  -1;
            case _FragmentOpening.nothingUnread:
              readMarkerEventId = '';
            case _FragmentOpening.superseded:
              if (!openingActive()) return;
              _leaveOpeningToUser();
              return;
            case _FragmentOpening.failed:
              jumpMode = UnreadJumpMode.fallback;
          }
          if (!openingActive()) return;
        case ReadPositionFragment():
        case ReadPositionInWindow():
        case ReadPositionNone():
          break;
      }

      final lastEventId = timeline?.room.lastEvent?.eventId;
      final plan = openChatReadMarkerPlan(
        readMarkerEventIndex: readMarkerEventIndex,
        canMarkLastEvent:
            timeline?.allowNewEvent == true && lastEventId != null,
        inReadFragment: timeline != null && identical(timeline, _readFragment),
      );

      if (plan.scrollToDivider) {
        if (!_hideListDuringOpenPositioning) {
          _hideListDuringOpenPositioning = true;
          armWatchdog();
        }
        // Гарантируем, что ChatEventList уже перестроен с актуальными
        // `timeline.events` и `readMarkerEventId` (после локальной догрузки
        // или открытия фрагмента) до безанимационного позиционирования.
        setState(() {});
        await WidgetsBinding.instance.endOfFrame;
        if (!openingActive()) return;
        // Маркер выше низа (вкл. 1 длинное непрочитанное): скрыто и
        // безанимационно позиционируемся на отсечке «Непрочитанное», затем
        // показываем пользователю сразу готовый кадр и только после фактического
        // показа шлём частичную квитанцию на новейшее ВИДИМОЕ событие
        // (LABA-3364, P0-1/P0-2).
        Logs().v('Scroll up to visible event', readMarkerEventId);
        _activeOpeningScrollGuard = openingActive;
        try {
          await scrollToEventId(readMarkerEventId, highlightEvent: false);
        } finally {
          if (identical(_activeOpeningScrollGuard, openingActive)) {
            _activeOpeningScrollGuard = null;
          }
        }
        if (!openingActive()) return;
        final positioned = timeline;
        // Доводка — ДО показа и ДО снятия гейта: пользователь не видит
        // промежуточных прыжков, а квитанция не уходит по скрытой геометрии.
        var alignment = await alignRowBottomToDivider(
          scrollController,
          _rowIdOf(readMarkerEventId),
          isAlive: () => openingActive() && identical(timeline, positioned),
        );
        // P-09 (UNREAD-DIVIDER row_absent): в длинной ленте (Web, тысячи
        // непрочитанных) первый прыжок мог промахнуться до завершения
        // ленивой раскладки. Один ограниченный пересчёт индекса + повторная
        // доводка; прерываем при смене timeline, размонтировании или любом
        // пользовательском скролле.
        if (alignment == null && positioned != null && openingActive()) {
          alignment = await retryAlignRowBottomToDivider(
            scrollController,
            _rowIdOf(readMarkerEventId),
            recomputeIndex: () => scrollTargetIndex(
              positioned.events,
              readMarkerEventId,
              threadId: activeThreadId,
            ),
            isAlive: () => openingActive() && identical(timeline, positioned),
          );
        }
        if (!openingActive()) return;
        if (positioned == null || !identical(timeline, positioned)) {
          _leaveOpeningToUser();
          return;
        }
        final unreadBelow = unreadBelowDivider(
          positioned.events.filterByVisibleInGui(threadId: activeThreadId),
          readMarkerEventId,
          Matrix.of(context).client.userID,
        );
        _recordUnreadCount(positioned.events);
        recordUnreadJump(
          markerFound: alignment != null,
          alignment: alignment,
          unread: unreadBelow < 0 ? _unreadOnOpen : unreadBelow,
          unreadNc: _unreadOnOpen,
          mode: jumpMode,
        );
        // P0-1 (R12): если обе попытки выравнивания провалились (alignment ==
        // null), запрещаем автоматическое продвижение курсора до осознанного
        // действия пользователя — случайно показанный низ ленты не должен
        // уничтожить непрочитанные.
        if (alignment == null) {
          _hideListDuringOpenPositioning = false;
          _openPositioningFailed = true;
          _openPositioningPending = false;
          _scheduleRoomOpenShown(jumpToUnread: false);
          setState(() {});
          return;
        }
        // P0-2 (R20): сначала делаем ленту ВИДИМОЙ, ждём кадр фактического
        // показа пользователю, перепроверяем контекст, и только затем снимаем
        // _openPositioningPending и отправляем частичную квитанцию.
        _hideListDuringOpenPositioning = false;
        _scheduleRoomOpenShown(jumpToUnread: true);
        setState(() {});
        await WidgetsBinding.instance.endOfFrame;
        if (!openingActive() || !identical(timeline, positioned)) return;
        _openPositioningPending = false;
        if (plan.markVisibleAfterPosition) {
          // Только ЯВНАЯ частичная: голый setReadMarker() при неудавшемся
          // позиционировании дал бы полную. Если геометрия не собралась на
          // первом видимом кадре (P1-1, R13) — до 3 bounded post-frame повторов
          // независимо от того, внизу лента или выше.
          final visibleEventId = _newestVisibleEventId();
          if (visibleEventId != null) {
            setReadMarker(eventId: visibleEventId);
          } else {
            _schedulePartialReadRetry(
              openingActive: openingActive,
              expectedTimeline: positioned,
              remainingFrames: 3,
            );
          }
        }
        _updateScrollController();
        // Короткий кусок уже виден до края: футер ждал конца позиционирования.
        setState(() {});
        return;
      }
      if (readMarkerEventId.isNotEmpty && readMarkerEventIndex == -1) {
        _recordUnreadCount(timeline?.events ?? const []);
        recordUnreadJump(
          markerFound: false,
          alignment: null,
          unread: _unreadOnOpen,
          unreadNc: _unreadOnOpen,
          mode: jumpMode,
        );
        // AC-28 сохранён: полоса с `fromLink: false` разрешает чтение у низа,
        // но сама отправка квитанции ниже (P0.2) идёт только ПОСЛЕ снятия
        // `_hideListDuringOpenPositioning` и `await endOfFrame`.
        showScrollUpBanner(readMarkerEventId, fromLink: false);
      }

      // Сбрасываем _scrolledUp: layout-фреймы между mount и загрузкой
      // timeline могли выставить его в true и заблокировать setReadMarker.
      // P0.2: если лента была скрыта (`Opacity(0)`), сначала показываем её и
      // ждём кадр фактического показа пользователю до отправки квитанции.
      _scrolledUp = false;
      if (_hideListDuringOpenPositioning) {
        _hideListDuringOpenPositioning = false;
        _scheduleRoomOpenShown(jumpToUnread: false);
        setState(() {});
        await WidgetsBinding.instance.endOfFrame;
        if (!openingActive()) return;
      } else {
        _scheduleRoomOpenShown(jumpToUnread: false);
      }
      _openPositioningPending = false;

      // Гибрид «по открытию»: если мы внизу таймлайна и есть последнее
      // событие — принудительно отправляем маркер на него, минуя проверку
      // _scrolledUp (но не lifecycle и не scrollUpBanner).
      if (plan.markLastEvent) {
        setReadMarker(force: true);
        // Первый вызов выше идёт до первого layout-кадра: для невидимого
        // хвоста (правка/импорт/реакция поверх последней видимой строки)
        // `_readVersionRowVisible` был ещё false. Один post-frame пересчёт
        // после layout покроет хвост при реальной видимости на экране (U3).
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted || _positioningPending || !_newestMessagesVisible) {
            return;
          }
          final loaded = timeline;
          if (loaded == null || !loaded.allowNewEvent) return;
          final raw = loaded.events.firstWhereOrNull((e) => e.status.isSynced);
          final firstVisible = loaded.events
              .filterByVisibleInGui(
                threadId: activeThreadId,
                includeImportedMessages: false,
              )
              .firstWhereOrNull((e) => e.status.isSynced);
          if (raw != null &&
              firstVisible != null &&
              raw.eventId != firstVisible.eventId) {
            setReadMarker();
          }
        });
      } else {
        setReadMarker();
      }

      if (!mounted) return;
      // Безусловная перерисовка после загрузки таймлайна. `getTimeline()` внутри
      // делает `room.postLoad()` — именно там partial-комната добирает
      // «неважные» room state. До этой строки счастливый путь не делал ни одного
      // setState, и `SecureScreenGuard(enabled: room.isContentProtected)` в
      // `chat_view.dart` мог остаться со значением первого кадра до случайной
      // посторонней перерисовки (LABA-2541). Defense-in-depth к тому, что тип
      // флага теперь в importantStateEvents.
      setState(() {});
    } catch (e, s) {
      // Ошибка после показанной ленты (прокрутка) — не провал открытия.
      if (!_roomOpenScheduled) _roomOpenJourney?.failed();
      // Показать ошибку закрытому чату негде — только пробросить в отчёт.
      if (mounted) {
        ErrorReporter(context, 'Unable to load timeline').onErrorCallback(e, s);
      }
      rethrow;
    } finally {
      // Backstop для исключения и ранних return: залипший флаг глушил бы
      // квитанции навсегда (рецидив LABA-1894 — бейдж не гаснет). Проверяем
      // поколение, чтобы устаревший finally не снял блокировку новой операции
      // (R24).
      if (openingEpoch == _openingEpoch && posEpoch == _positioningEpoch) {
        _openPositioningWatchdog?.cancel();
        _openPositioningWatchdog = null;
        _openPositioningPending = false;
        if (_hideListDuringOpenPositioning) {
          _hideListDuringOpenPositioning = false;
          if (mounted) setState(() {});
        }
        // P-09 (UNREAD-DOT positioning): после снятия гейта позиционирования
        // обновляем защёлку точки, если новейшие сообщения уже на экране.
        if (mounted) _latchDotNewest();
      }
    }
  }

  /// Ограниченный post-frame повтор частичной квитанции после успешного
  /// позиционирования, если теги ещё не успели разложиться в первом кадре
  /// показа (P1-1, R13).
  void _schedulePartialReadRetry({
    required bool Function() openingActive,
    required Timeline expectedTimeline,
    required int remainingFrames,
  }) {
    if (remainingFrames <= 0) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!openingActive() ||
          _positioningPending ||
          !identical(timeline, expectedTimeline)) {
        return;
      }
      final retryVisible = _newestVisibleEventId();
      if (retryVisible != null) {
        setReadMarker(eventId: retryVisible);
        return;
      }
      _schedulePartialReadRetry(
        openingActive: openingActive,
        expectedTimeline: expectedTimeline,
        remainingFrames: remainingFrames - 1,
      );
    });
  }

  /// Пока чат открывался, человек сам ушёл в другое место ленты.
  void _leaveOpeningToUser() {
    if (!mounted) return;
    final wasHidden = _hideListDuringOpenPositioning;
    _openingEpoch++;
    _positioningEpoch++;
    _cancelReadFragmentLoad();
    _hideListDuringOpenPositioning = false;
    _openPositioningPending = false;
    // P0-1/P0-2: не шлём авто-квитанцию, если лента была скрыта или
    // выравнивание не удалось — пользователь ещё не видел содержимое.
    if (!wasHidden && !_openPositioningFailed && _newestMessagesVisible) {
      setReadMarker();
    }
    _latchDotNewest();
    setState(() {});
  }

  Completer<Timeline?>? _readFragmentLoad;

  static const Duration _readFragmentTimeout = Duration(seconds: 8);
  static const int _readFragmentMaxBatches = 3;

  /// Человек выбрал другое место — поздний кусок не должен его оттуда унести.
  void _cancelReadFragmentLoad() {
    final load = _readFragmentLoad;
    _readFragmentLoad = null;
    if (load != null && !load.isCompleted) load.complete(null);
  }

  /// Меняет живую ленту на кусок вокруг [markerId]. До его загрузки на экране
  /// остаётся живая: при сбое открытие продолжается на ней.
  Future<_FragmentOpening> _openReadFragment(String markerId) async {
    final live = timeline;
    final load = _readFragmentLoad = Completer<Timeline?>();
    final timeout = Timer(_readFragmentTimeout, () {
      if (!load.isCompleted) load.completeError(TimeoutException('/context'));
    });
    unawaited(
      _loadReadFragment(markerId).then(
        (loaded) => load.isCompleted
            ? loaded.cancelSubscriptions()
            : load.complete(loaded),
        onError: (Object e, StackTrace s) {
          if (!load.isCompleted) load.completeError(e, s);
        },
      ),
    );
    final Timeline? loaded;
    try {
      loaded = await load.future;
    } catch (e, s) {
      Logs().w('Unable to load timeline at the read position', e, s);
      return _FragmentOpening.failed;
    } finally {
      timeout.cancel();
    }
    if (loaded == null) return _FragmentOpening.superseded;
    if (!mounted || !identical(timeline, live)) {
      loaded.cancelSubscriptions();
      return _FragmentOpening.superseded;
    }
    _readFragmentLoad = null;
    if (loaded.allowNewEvent && !_hasUnreadAfter(loaded, markerId)) {
      loaded.cancelSubscriptions();
      return _FragmentOpening.nothingUnread;
    }
    live?.cancelSubscriptions();
    setState(() {
      timeline = loaded;
      if (!loaded!.allowNewEvent) _readFragment = loaded;
    });
    loaded.requestKeys(onlineKeyBackupOnly: false);
    return _FragmentOpening.opened;
  }

  /// После места чтения могли идти только свои, служебные или импорт — ищем
  /// первое непрочитанное дальше, иначе отсечке не над чем встать.
  Future<Timeline> _loadReadFragment(String markerId) async {
    final request = await _requestTimeline(room, eventContextId: markerId);
    final loaded = request.timeline;
    try {
      await request.decryptHistoryCopies();
      if (!loaded.events.any((e) => e.eventId == markerId)) {
        throw StateError('В ответе /context нет места чтения');
      }
      for (
        var batch = 0;
        batch < _readFragmentMaxBatches &&
            mounted &&
            loaded.canRequestFuture &&
            !_hasUnreadAfter(loaded, markerId);
        batch++
      ) {
        await loaded.requestFutureUpToLive(historyCount: _loadHistoryCount);
      }
      if (dividerRowId(
            loaded.events,
            loaded.events.filterByVisibleInGui(),
            markerId,
          ) ==
          null) {
        await loaded.requestHistory(historyCount: _loadHistoryCount);
      }
      return loaded;
    } catch (_) {
      loaded.cancelSubscriptions();
      rethrow;
    }
  }

  /// Корень треда — место открытия, только когда кроме ответа в треде читать
  /// нечего. Иначе чат открылся бы мимо непрочитанного в самой ленте.
  void _preferReadPositionOverThread() {
    final loaded = timeline;
    final mainCursor = _resolvedMainReadMarkerId(loaded?.events);
    if (loaded == null ||
        mainCursor.isEmpty ||
        readMarkerEventId.isEmpty ||
        readMarkerEventId == mainCursor) {
      return;
    }
    bool has(String id) => loaded.events.any((e) => e.eventId == id);
    if (!has(readMarkerEventId) ||
        !has(mainCursor) ||
        _hasUnreadAfter(loaded, mainCursor)) {
      readMarkerEventId = mainCursor;
    }
  }

  bool _hasUnreadAfter(Timeline loaded, String markerId) {
    final at = loaded.events.indexWhere((e) => e.eventId == markerId);
    final myUserId = loaded.room.client.userID;
    return loaded.events
        .take(at < 0 ? 0 : at)
        .toList()
        .filterByVisibleInGui(includeImportedMessages: false)
        .any((e) => e.senderId != myUserId && !e.isState);
  }

  /// «Эталон» `room_open`: попытка от initState до первого кадра с лентой.
  /// Закрытый до итога чат оставляет запись открытой (abandoned_unknown).
  RoomOpenJourney? _roomOpenJourney;
  UnreadDotVisit? _dotVisit;

  @override
  void deactivate() {
    // В dispose лента уже размонтирована (scrollController без клиентов), а
    // датчику точки нужно знать, видел ли человек новейшие сообщения на выходе.
    var sawNewest = false;
    try {
      if (_newestMessagesVisible) {
        final gate = _dotBlockedGate;
        sawNewest = gate == null;
        if (gate != null) _dotVisit?.sawBottom(gate);
      }
    } catch (_) {}
    _dotVisit?.leave(sawNewest: sawNewest);
    super.deactivate();
  }

  /// Те же условия, что у гейта квитанции в [_sendReadMarkerNow]: иначе датчик
  /// звал бы «залипшей» точку, которую квитанция законно не гасит.
  String? get _dotBlockedGate => JourneyUnreadDot.blockedGate(
    positioning: _positioningPending,
    inThread: activeThreadId != null,
    banner: _bannerBlocksRead,
    readable: readableForeground(
      lifecycle: WidgetsBinding.instance.lifecycleState,
      isDesktop: PlatformInfos.isDesktop,
      screenLocked: ScreenLockState.isLocked,
    ),
  );

  /// Защёлка «видел новейшие» (дёшево: после первой — сразу выход).
  void _latchDotNewest() {
    final visit = _dotVisit;
    if (visit == null || visit.latched) return;
    try {
      if (!_newestMessagesVisible) return;
      final gate = _dotBlockedGate;
      gate == null ? visit.sawNewest() : visit.sawBottom(gate);
    } catch (_) {}
  }

  bool _roomOpenScheduled = false;

  void _recordUnreadCount(List<Event> events) {
    if (activeThreadId != null) return;
    final anchor = _countAnchorOnOpen;
    // Временный снимок (provisional) во время пересчёта не засчитывается как
    // подтверждённый замер; верхняя граница [_countLastEventOnOpen] исключает
    // ложное -1 от сообщений, пришедших ПОСЛЕ нажатия на строку (LABA-3366).
    final actual = (_countProvisionalOnOpen || anchor == null)
        ? -1
        : countUnreadAfter(
            events,
            anchor,
            sendingClient.userID,
            untilEventId: _countLastEventOnOpen,
          );
    recordUnreadCount(
      shown: _countShownOnOpen,
      actual: actual,
      reachesNewest: timeline?.allowNewEvent != false,
    );
  }

  /// Непрочитанное на входе — до того, как открытие отправит квитанцию.
  int _unreadOnOpen = 0;

  /// Что строка списка показывала на входе, от какой квитанции и до какого
  /// верхнего события считать (датчик `unread_count`): после открытия
  /// квитанция уйдёт вперёд, а по sync могут прийти новые сообщения.
  int _countShownOnOpen = 0;
  String? _countAnchorOnOpen;
  String? _countLastEventOnOpen;
  bool _countProvisionalOnOpen = false;

  void _startRoomOpenJourney() {
    try {
      _unreadOnOpen = room.notificationCount;
      final dot = UnreadDotState.of(room);
      _countShownOnOpen = dot.shownForSensor;
      _countProvisionalOnOpen = dot.exactProvisional;
      _countAnchorOnOpen = room.unreadCountAnchor;
      _countLastEventOnOpen = room.lastEvent?.eventId;
      _roomOpenJourney = RoomOpenJourney(
        fromPush: RoomOpenPushMark.take(roomId),
        roomId: roomId,
      );
    } catch (_) {}
  }

  /// Итог — по кадру, а не `await endOfFrame`: при свёрнутом окне кадров нет,
  /// и ожидание держало бы загрузку чата.
  void _scheduleRoomOpenShown({required bool jumpToUnread}) {
    final journey = _roomOpenJourney;
    if (journey == null || _roomOpenScheduled) return;
    _roomOpenScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      try {
        journey.shown(
          eventsShown:
              timeline?.events
                  .filterByVisibleInGui(threadId: activeThreadId)
                  .length ??
              0,
          jumpToUnread: jumpToUnread,
        );
      } catch (_) {}
    });
  }

  /// Трубка «Ссылка на созвон» в шапке читает room state, который локально мог
  /// потеряться (partial-комната, откат сервера) — сверяем с сервером, не чаще
  /// раза в несколько минут на комнату ([CallLink.sync]).
  Future<void> _syncCallLink() async {
    if (await CallLink.sync(room) && mounted) setState(() {});
  }

  /// Потолок батчей догрузки при пустой ленте (LABA-1898): защита от «в первом
  /// батче только state-события» и одновременно жёсткая граница против цикла.
  static const int _postJoinBackfillMaxBatches = 3;

  /// LABA-1898: если после открытия чата видимая лента пуста, но у комнаты есть
  /// реальное последнее событие — разово догружаем историю (см.
  /// [backfillEmptyTimelineAfterJoin]), чтобы приглашённый увидел сообщения,
  /// отправленные ДО его join. Логика и гейты — в тестируемом хелпере.
  Future<void> _backfillEmptyTimelineAfterJoin() async {
    final t = timeline;
    if (t == null) return;
    await backfillEmptyTimelineAfterJoin(
      t,
      threadId: activeThreadId,
      isMounted: () => mounted,
      maxBatches: _postJoinBackfillMaxBatches,
      historyCount: _loadHistoryCount,
    );
  }

  String? scrollUpBannerEventId;

  /// Полоса показана вместо позиции чтения, которую открытие не загрузило:
  /// квитанцию разрешает видимый низ ленты. По умолчанию полоса блокирует.
  bool _bannerAllowsBottomRead = false;

  /// Иначе чат, где место чтения дальше загруженной ленты, не читался никогда:
  /// счётчик только рос, место чтения отставало ещё сильнее (UNREAD-DOT,
  /// «Laba RILA» 17.12).
  bool get _bannerBlocksRead =>
      scrollUpBannerEventId != null &&
      !(_bannerAllowsBottomRead && _newestMessagesVisible);

  void discardScrollUpBannerEventId() => setState(() {
    scrollUpBannerEventId = null;
    _bannerAllowsBottomRead = false;
  });

  /// [fromLink] — цель пришла по ссылке или пушу, это не позиция чтения.
  @visibleForTesting
  void showScrollUpBanner(String eventId, {required bool fromLink}) =>
      setState(() {
        scrollUpBannerEventId = eventId;
        _bannerAllowsBottomRead = !fromLink;
      });

  bool _updateViewScheduled = false;

  void updateView() {
    if (!mounted) return;
    // SDK меняет Event/aggregation до rebuild. Старый кадр уже не разрешает
    // чтение новой редакции, даже если ID или размеры строки ещё прежние.
    _readVersionGeneration++;
    _readVersions.clear();
    // Coalesce: SDK может вызвать onUpdate несколько раз за один sync batch
    // (typing, receipts, events). Одного rebuild в конце microtask достаточно.
    if (_updateViewScheduled) return;
    _updateViewScheduled = true;
    Future.microtask(() {
      if (!mounted) return;
      _updateViewScheduled = false;
      // Реактивно, а не только при открытии: свои новые сообщения после
      // readMarker не должны держать над собой сепаратор «Непрочитанное».
      _advanceReadMarkerPastMine();
      setReadMarker();
      _latchDotNewest();
      setState(() {});
      if (_pendingScrollDownAfterEcho) {
        _pendingScrollDownAfterEcho = false;
        // Прыгать только ПОСЛЕ кадра с новым элементом: синхронный jumpTo(0)
        // в момент echo клэмпится к старому maxScrollExtent и даёт второй
        // прыжок, когда список дорастёт.
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) scrollDown();
        });
      }
    });
  }

  /// Флаг «после ближайшего rebuild прыгнуть к низу» — ставится по своему
  /// local-echo (см. [_onOwnEcho]), исполняется в [updateView].
  bool _pendingScrollDownAfterEcho = false;

  StreamSubscription<Event>? _ownEchoSubscription;

  /// Ключ пришёл позже → перерисовать цитаты ответов и закреп (спека
  /// 2026-11-27-matrix-18-vodozemac-010).
  late final SessionKeyRedraw _sessionKeyRedraw = SessionKeyRedraw(updateView);

  StreamSubscription<String>? _humanInputSubscription;

  final SuppressedReadMarkerLogThrottle _suppressedLogThrottle =
      SuppressedReadMarkerLogThrottle();
  final Map<String, DateTime> _skipLoggedAt = {};

  /// Квитанция не ушла без участия человека. Раньше эти выходы были немыми:
  /// счётчик «1» висел 7 недель, а в liza.log не было ни строки о комнате.
  void _logReadSkip(String reason, {bool? isFull, int? attempt}) {
    // Отдельно по каждой причине: чередование причин не должно обходить
    // подавление, а одна частая — глушить остальные.
    final now = DateTime.now();
    final last = _skipLoggedAt[reason];
    if (last != null && now.difference(last) < const Duration(seconds: 60)) {
      return;
    }
    _skipLoggedAt[reason] = now;
    Logs().i(
      '[read-marker] skip reason=$reason '
      'kind=${isFull == null ? '-' : (isFull ? 'full' : 'partial')} '
      'attempt=${attempt ?? '-'} '
      'lifecycle=${WidgetsBinding.instance.lifecycleState?.name} '
      'room=$roomId',
    );
  }

  /// Контекст устарел за время await (GET-сверка хвоста): повтор по тому же
  /// backoff и бюджету, что у сетевых ошибок. По таймеру — свежий
  /// setReadMarker(): гейты, цель и геометрия переоцениваются заново.
  void _scheduleStaleReadRetry(_ReadMarkerAttempt attempt) {
    if (!mounted ||
        attempt.permanentFailure ||
        attempt.sends >= 4 ||
        attempt.timer != null) {
      return;
    }
    const delays = [1, 3, 10];
    attempt.timer = Timer(Duration(seconds: delays[attempt.sends - 1]), () {
      attempt.timer = null;
      if (mounted) setReadMarker();
    });
  }

  /// Квитанция не ушла сразу после действия человека — пишем причину в
  /// liza.log (заявка №60): так подтверждается или опровергается гипотеза, что
  /// на Windows окно, в котором печатают, остаётся в `inactive`.
  void _logSuppressedAfterInput(String reason) {
    if (!HumanInputTracker.isRecent(
      roomId,
      within: const Duration(seconds: 10),
    )) {
      return;
    }
    if (!_suppressedLogThrottle.shouldLog(reason)) return;
    Logs().i(
      '[read-marker] suppressed after input reason=$reason '
      'lifecycle=${WidgetsBinding.instance.lifecycleState?.name} '
      'locked=${ScreenLockState.isLocked}',
    );
  }

  void _onOwnEcho(Event _) {
    if (!mounted) return;
    switch (ownEchoScrollAction(allowNewEvent: timeline?.allowNewEvent)) {
      case OwnEchoScrollAction.deferJumpToBottom:
        _pendingScrollDownAfterEcho = true;
      case OwnEchoScrollAction.reloadToLiveEnd:
        // Исторический контекст (открыт по ссылке): в такой таймлайн echo не
        // попадает вовсе — единственный способ его увидеть — перезагрузка на
        // живой конец, это и делает scrollDown().
        scrollDown();
      case OwnEchoScrollAction.none:
        break;
    }
  }

  Future<void> _loadLiveMessagesAfterImport() async {
    final loaded = timeline;
    if (!mounted ||
        loaded == null ||
        !loaded.allowNewEvent ||
        !loaded.events.any((event) => event.historyImport != null)) {
      return;
    }

    // Большой импорт может целиком занять последний пакет /sync. Дочитываем
    // живой чат, чтобы хвост ленты не состоял только из старых копий.
    while (mounted &&
        identical(timeline, loaded) &&
        loaded.canRequestHistory &&
        !loaded.isRequestingHistory &&
        loaded.events.lastOrNull?.type != EventTypes.RoomCreate &&
        !loaded.events.any(
          (event) =>
              event.historyImport == null &&
              !event.isState &&
              event.isVisibleInGui,
        )) {
      final oldestId = loaded.events.lastOrNull?.eventId;
      final previousBatch = loaded.room.prev_batch;
      await loaded.requestHistory(historyCount: 1000);
      if (loaded.events.lastOrNull?.eventId == oldestId &&
          loaded.room.prev_batch == previousBatch) {
        return;
      }
    }
  }

  /// Продвигает сепаратор «Непрочитанное» за собственные сообщения. Сервер не
  /// шлёт m.read автору на его же событие, поэтому room.fullyRead отстаёт на
  /// последнее ЧУЖОЕ сообщение, и сепаратор всплывал НАД своим свежим
  /// сообщением (п.2.3, ранее баг #2). Ставим маркер ровно перед первым
  /// непрочитанным ЧУЖИМ сообщением, перешагивая свои; если непрочитанных чужих
  /// нет — снимаем маркер вовсе. timeline.events идут от новых к старым →
  /// «после» маркера = индексы < markerIdx.
  void _advanceReadMarkerPastMine() {
    if (readMarkerEventId.isEmpty || timeline == null) return;
    final myUserId = Matrix.of(context).client.userID;
    if (myUserId == null) return;
    final visibleEvents = timeline!.events.filterByVisibleInGui(
      threadId: activeThreadId,
      includeImportedMessages: false,
    );
    // Маркер на правке/реакции/удалении — строки нет, отсечка не рисовалась.
    // null — старше видимых нет: оставляем как есть, догрузит requestHistory.
    // Видимость — как у ленты (с импортом), иначе отсечка перепрыгнет импорт.
    readMarkerEventId =
        dividerRowId(
          timeline!.events,
          timeline!.events.filterByVisibleInGui(threadId: activeThreadId),
          readMarkerEventId,
        ) ??
        readMarkerEventId;
    final advanced = advanceReadMarkerPastMine(
      visibleEvents,
      readMarkerEventId,
      myUserId,
    );
    // Край куска — не конец чата: непрочитанное лежит дальше.
    if (advanced.isEmpty && !timeline!.allowNewEvent) return;
    readMarkerEventId = advanced;
  }

  Future<void>? loadTimelineFuture;

  int? animateInEventIndex;

  void onInsert(int i) {
    // setState will be called by updateView() anyway
    if (timeline?.allowNewEvent == true) animateInEventIndex = i;
    // Своё новое сообщение не должно держать над собой сепаратор
    // «Непрочитанное» (баг #2: своё сообщение показывалось непрочитанным и
    // подвисало, пока не переключишь чат и не прокрутишь). updateView
    // коалесцируется в microtask и в гонке с sync-batch мог отработать на
    // ещё не вмердженном таймлайне — поэтому гасим маркер синхронно прямо
    // при вставке СВОЕГО события. _advanceReadMarkerPastMine идемпотентен и
    // оставляет маркер над первым непрочитанным ЧУЖИМ событием.
    final events = timeline?.events;
    if (events != null && i >= 0 && i < events.length) {
      if (events[i].senderId == sendingClient.userID) {
        _advanceReadMarkerPastMine();
      }
    }
  }

  /// [contextIsReadPosition] — [eventContextId] это место чтения, а не ссылка.
  Future<void> _getTimeline({
    String? eventContextId,
    bool contextIsReadPosition = false,
    bool Function()? isAlive,
  }) async {
    final loadGen = ++_timelineLoadGeneration;
    bool loadCurrent() =>
        mounted &&
        _timelineLoadGeneration == loadGen &&
        (isAlive == null || isAlive());
    // Клиента берём ДО await: загрузка переживает уход в фон и Low memory, а
    // `context` задиспоженного State бросает null check (GlitchTip #176).
    final client = sendingClient;
    await client.roomsLoading;
    await client.accountDataLoading;
    if (!loadCurrent()) return;
    _roomOpenJourney?.stage('timeline');
    if (eventContextId != null &&
        (!eventContextId.isValidMatrixIdStrict() ||
            eventContextId.sigil != '\$')) {
      eventContextId = null;
    }
    final timelineRoom = room;
    _RequestedTimeline request;
    try {
      timeline?.cancelSubscriptions();
      request = await _requestTimeline(
        timelineRoom,
        eventContextId: eventContextId,
      );
      // dispose, смена epoch или более новая загрузка уже отменили эту:
      // присвоение оставило бы чужие подписки или сбило бы выбор пользователя.
      if (!loadCurrent()) {
        request.timeline.cancelSubscriptions();
        return;
      }
      timeline = request.timeline;
      if (contextIsReadPosition && !request.timeline.allowNewEvent) {
        _readFragment = request.timeline;
      }
    } catch (e, s) {
      Logs().w('Unable to load timeline on event ID $eventContextId', e, s);
      if (!loadCurrent()) return;
      request = await _requestTimeline(timelineRoom);
      if (!loadCurrent()) {
        request.timeline.cancelSubscriptions();
        return;
      }
      timeline = request.timeline;
      if (e is TimeoutException || e is IOException) {
        showScrollUpBanner(eventContextId!, fromLink: !contextIsReadPosition);
      }
    }
    final loaded = request.timeline;
    await request.decryptHistoryCopies();
    if (!loadCurrent() || !identical(timeline, loaded)) return;
    loaded.requestKeys(onlineKeyBackupOnly: false);
    if (room.markedUnread) {
      unawaited(_clearManualMarkedUnread(room));
    }

    return;
  }

  /// Безопасно снять ручную пометку «непрочитанное» при открытии чата:
  /// `room.markUnread(false)` в SDK сначала локально ставит `false`, поэтому
  /// при сетевом сбое повторный вызов `room.markUnread(false)` стал бы no-op;
  /// один повтор делаем напрямую в account data, если пользователь не поставил
  /// новую ручную пометку за это время.
  Future<void> _clearManualMarkedUnread(Room targetRoom) async {
    final uid = targetRoom.client.userID;
    try {
      await targetRoom.markUnread(false).timeout(const Duration(seconds: 10));
    } catch (e) {
      Logs().w(
        '[read-marker] markUnread(false) failed room=${targetRoom.id}',
        e,
      );
      if (!isTransientReadMarkerError(e)) return;
      if (uid == null || targetRoom.membership != Membership.join) return;
      await Future<void>.delayed(const Duration(seconds: 2));
      if (!mounted ||
          !identical(room, targetRoom) ||
          targetRoom.client.userID != uid ||
          targetRoom.membership != Membership.join ||
          targetRoom.markedUnread) {
        return;
      }
      try {
        await targetRoom.client
            .setAccountDataPerRoom(uid, targetRoom.id, 'm.marked_unread', {
              'unread': false,
            })
            .timeout(const Duration(seconds: 10));
      } catch (e2) {
        Logs().w(
          '[read-marker] markUnread(false) retry failed room=${targetRoom.id}',
          e2,
        );
      }
    }
  }

  /// Лента SDK с подписками экрана. Пока она не стала [timeline], её вставки и
  /// обновления экрана не касаются.
  Future<_RequestedTimeline> _requestTimeline(
    Room timelineRoom, {
    String? eventContextId,
  }) async {
    Timeline? observedTimeline;
    final dataVersion = TimelineReadDataVersion();
    Future<void> decryptHistoryCopies(Timeline observed) async {
      if (await observed.decryptHistoryCopies() &&
          mounted &&
          identical(timeline, observed)) {
        dataVersion.update(observed);
        updateView();
      }
    }

    void onTimelineUpdate() {
      // Расшифровка/history SDK могут не выдать onEvent/onSync. Владелец
      // проекции дождётся DB barrier: сам onUpdate не доказывает commit.
      // Обычный rebuild обновлением данных не считается.
      final observed = observedTimeline;
      if (observed != null && dataVersion.update(observed)) {
        UnseenProjectionSubscription.timelineUpdated(timelineRoom);
        if (identical(timelineRoom, room) && observed.allowNewEvent) {
          _syncPreviewFallbackIfNeeded(observed);
        }
        unawaited(decryptHistoryCopies(observed));
      }
      updateView();
    }

    final loaded = await timelineRoom.getTimeline(
      onUpdate: onTimelineUpdate,
      eventContextId: eventContextId,
      onChange: (i) {
        final observed = observedTimeline;
        if (observed == null || !identical(timeline, observed)) return;
        _onTimelineEventChanged(observed, i);
      },
      onInsert: (i) {
        final observed = observedTimeline;
        if (observed == null || !identical(timeline, observed)) return;
        _holdAnchorOnFutureInsert(observed);
        onInsert(i);
      },
    );
    if (!loaded.allowNewEvent) loaded.keepFragmentOnLimitedSync();
    observedTimeline = loaded;
    dataVersion.update(loaded);
    if (identical(timelineRoom, room) && loaded.allowNewEvent) {
      _syncPreviewFallbackIfNeeded(loaded);
    }
    return (
      timeline: loaded,
      decryptHistoryCopies: () => decryptHistoryCopies(loaded),
    );
  }

  String? scrollToEventIdMarker;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) {
      // При уходе в фон iOS замораживает сокеты — HTTP-запросы typing
      // получат ETIMEDOUT (errno 60). Отменяем таймеры, не шлём по сети:
      // сервер сам снимет typing по серверному timeout (30 сек).
      _cancelTyping();
      // Прочитал и свернул (самый частый мобильный путь): deactivate не будет.
      if (state == AppLifecycleState.paused ||
          state == AppLifecycleState.hidden) {
        _dotVisit?.leave(sawNewest: false, phase: 'bg');
      }
      return;
    }
    if (!mounted) return;
    setReadMarker();
    _latchDotNewest();
  }

  final ReadMarkerSendCoordinator _readMarkerSender =
      ReadMarkerSendCoordinator();

  int _readVersionGeneration = 0;
  bool _readVersionWakeScheduled = false;
  final Map<String, ({ReadVersionEvidence evidence, bool Function() isCurrent})>
  _readVersions = {};

  /// Observer создаётся при build ленты, но получает факт только после layout
  /// реального MessageContent. Старые callback не переживают смену контекста.
  ValueChanged<ReadVersionEvidence> readVersionObserver(Timeline timeline) {
    final generation = _readVersionGeneration;
    final capturedRoom = room;
    final userId = capturedRoom.client.userID;
    final viewClient = Matrix.of(context).client;
    final scope = activeThreadId;
    bool contextCurrent() =>
        generation == _readVersionGeneration &&
        _readContextCurrent(capturedRoom, timeline, scope, userId, viewClient);
    return (evidence) {
      if (!contextCurrent() || !evidence.isCurrent()) {
        return;
      }
      _readVersions[evidence.visibleRowId] = (
        evidence: evidence,
        isCurrent: contextCurrent,
      );
      // cacheExtent тоже строит content: сохраняем только факт его версии.
      // Ни wake, ни read plan не получают разрешения без живой геометрии.
      // После ручного скролла build может не повториться — тогда существующий
      // viewport callback проверит этот кадр уже с новым положением строки.
      if (!_readVersionRowVisible(evidence.visibleRowId)) return;
      if (_readVersionWakeScheduled) return;
      _readVersionWakeScheduled = true;
      // Все callbacks одного кадра будят существующий coordinator один раз.
      Future.microtask(() {
        _readVersionWakeScheduled = false;
        if (!contextCurrent()) return;
        // Повторный вход в доказанно прочитанный чат не шлёт receipt. SDK
        // hasNewMessages/UNKNOWN по timestamp не является таким доказательством:
        // actual кадр правки позволяет прочитать её и при неверных часах receipt.
        final previewId = capturedRoom.lastEvent?.eventId;
        final receipts = capturedRoom.receiptState.global;
        final ownReceiptIds = {
          receipts.ownPrivate?.eventId,
          receipts.ownPublic?.eventId,
          receipts.latestOwnReceipt?.eventId,
        }.whereType<String>().where((id) => id.isNotEmpty);
        final previewCovered =
            previewId != null &&
            (_confirmedReads.covers(capturedRoom) ||
                (ownReceiptIds.isNotEmpty &&
                    UnseenOrderCache.lookup(capturedRoom) == false) ||
                ownReceiptIds.contains(previewId));
        if (capturedRoom.notificationCount == 0 &&
            capturedRoom.highlightCount == 0 &&
            previewCovered) {
          return;
        }
        // Кадр старой строки не даёт права прочитать новый невидимый хвост.
        final visibleRowId = _newestVisibleEventId();
        if (visibleRowId != null) setReadMarker(eventId: visibleRowId);
      });
    };
  }

  bool _chatOnstage() {
    if (!mounted || !TickerMode.valuesOf(context).enabled) return false;
    var onstage = true;
    context.visitAncestorElements((element) {
      final widget = element.widget;
      if ((widget is Offstage && widget.offstage) ||
          (widget is SliverOffstage && widget.offstage)) {
        onstage = false;
      }
      return onstage;
    });
    return onstage;
  }

  ReadVersionEvidence? _readVersionFor(String rowId) {
    final record = _readVersions[rowId];
    if (record == null || !record.isCurrent() || !record.evidence.isCurrent()) {
      return null;
    }
    return record.evidence;
  }

  bool _readVersionRowVisible(String rowId) {
    if (!scrollController.hasClients || scrollController.isAutoScrolling) {
      return false;
    }
    final geometry = collectTagGeometry(scrollController);
    final row = geometry?.tags.firstWhereOrNull((tag) => tag.eventId == rowId);
    return geometry != null &&
        row != null &&
        row.rect.height > 0 &&
        row.rect.bottom > 0 &&
        row.rect.bottom <= geometry.viewport.height + 0.5;
  }

  bool _editTargetCurrent(
    ReadMarkerTarget target,
    Timeline timeline,
    bool isFull,
  ) {
    if (target.tail) {
      return activeThreadId == null &&
          invisibleTailClean(
            events: timeline.events,
            target: target,
            visibleIds: {
              for (final e in timeline.events.filterByVisibleInGui(
                includeImportedMessages: false,
              ))
                e.eventId,
            },
          );
    }
    if (!target.isEdit) return true;
    if (_positioningPending ||
        _bannerBlocksRead ||
        activeThreadId != null ||
        ScreenLockState.isLocked ||
        readMarkerGate(
              readable: readableForeground(
                lifecycle: WidgetsBinding.instance.lifecycleState,
                isDesktop: PlatformInfos.isDesktop,
                screenLocked: ScreenLockState.isLocked,
              ),
              isFull: isFull,
              humanInput: HumanInputTracker.isRecent(roomId),
            ) !=
            ReadMarkerGate.send) {
      return false;
    }
    final evidence = _readVersionFor(target.visibleRowId);
    final original = timeline.events.firstWhereOrNull(
      (event) => event.eventId == target.visibleRowId,
    );
    if (evidence == null ||
        original == null ||
        evidence.displayedVersionId != target.displayedVersionId ||
        evidence.displayedFingerprint != target.displayedFingerprint ||
        !_readVersionRowVisible(target.visibleRowId) ||
        (isFull &&
            (!_newestMessagesVisible ||
                _newestVisibleEventId() != target.visibleRowId ||
                room.lastEvent?.eventId != target.cursorId ||
                timeline.events
                        .firstWhereOrNull((event) => event.status.isSynced)
                        ?.eventId !=
                    target.cursorId))) {
      return false;
    }
    return editedReadMarkerTarget(
          original: original,
          timeline: timeline,
          displayedVersionId: evidence.displayedVersionId,
          displayedFingerprint: evidence.displayedFingerprint,
          retryCursorId: target.cursorId,
        ) !=
        null;
  }

  void setReadMarker({String? eventId, bool force = false}) {
    if (eventId?.isValidMatrixIdStrict() == false) return;
    // Читатель без подписки квитанции слать не может: сервер ответит
    // M_FORBIDDEN на каждый скролл ленты. Гейт стоит здесь, а не в
    // _sendReadMarkerNow, чтобы координатор не копил заведомо мёртвые
    // намерения.
    if (room.membership != Membership.join) return;
    // Через координатор: если предыдущий запрос ещё в полёте, намерение НЕ
    // теряется — координатор запоминает самое свежее обращение и повторяет его
    // сразу по завершении текущего. Иначе квитанция на только что прочитанное
    // чужое сообщение молча отбрасывалась guard'ом, и аватарка «прочитал» у
    // собеседника появлялась лишь после нашего ответа (см.
    // ReadMarkerSendCoordinator).
    _readMarkerSender.request(
      () => _sendReadMarkerNow(eventId: eventId, force: force),
    );
  }

  ConfirmedReadState get _confirmedReads =>
      ConfirmedReadState.forClient(sendingClient);
  ConfirmedReadState? _readRevisionSource;

  /// Подписка на локальное подтверждение и sync-сверку активной комнаты.
  void initializeReadMarkerTracking() {
    _readRevisionSource?.revision.removeListener(_onReadRevision);
    _readRevisionSource = _confirmedReads;
    _lastHandledSyncRevision = _confirmedReads.syncRevision;
    _readRevisionSource!.revision.addListener(_onReadRevision);
  }

  final Map<String, _ReadMarkerAttempt> _readMarkerAttempts = {};
  String? _lastAcknowledgedReadId;
  String? _ownedOutboxEventId;
  int? _ownedOutboxGeneration;
  int _lastHandledSyncRevision = -1;
  int _timelineLoadGeneration = 0;
  bool Function()? _activeOpeningScrollGuard;

  bool _readAccountRoomCurrent(
    Room capturedRoom,
    Client capturedClient,
    String? userId,
  ) =>
      capturedClient.userID == userId &&
      identical(capturedClient.getRoomById(capturedRoom.id), capturedRoom) &&
      capturedRoom.membership == Membership.join;

  void _onReadRevision() {
    final rev = _confirmedReads.syncRevision;
    if (rev == _lastHandledSyncRevision) return;
    _lastHandledSyncRevision = rev;
    if (!mounted || !_confirmedReads.hasUnknownCoverage(room)) return;
    // Sync только со счётчиком не вызывает Timeline.onUpdate.
    Future.microtask(() {
      if (mounted) setReadMarker();
    });
  }

  bool _readContextCurrent(
    Room capturedRoom,
    Timeline capturedTimeline,
    String? scope,
    String? userId,
    Client viewClient,
  ) =>
      mounted &&
      identical(sendingClient, capturedRoom.client) &&
      identical(Matrix.of(context).client, viewClient) &&
      capturedRoom.client.userID == userId &&
      identical(room, capturedRoom) &&
      identical(timeline, capturedTimeline) &&
      activeThreadId == scope &&
      capturedRoom.membership == Membership.join;

  bool _retryTargetVisible(
    Timeline timeline,
    ReadMarkerTarget target,
    bool isFull,
  ) {
    if (!_readsByViewport(timeline) || scrollController.isAutoScrolling) {
      return false;
    }
    if (isFull) {
      return _newestMessagesVisible &&
          timeline.events.firstWhereOrNull((e) => e.status.isSynced)?.eventId ==
              target.cursorId &&
          _editTargetCurrent(target, timeline, isFull);
    }
    final visibleId = _newestVisibleEventId();
    if (visibleId == null) return false;
    final visible = timeline.events.indexWhere((e) => e.eventId == visibleId);
    final targetIndex = timeline.events.indexWhere(
      (e) => e.eventId == target.visibleRowId,
    );
    return visible >= 0 &&
        targetIndex >= visible &&
        _editTargetCurrent(target, timeline, isFull);
  }

  Future<void>? _sendReadMarkerNow({
    String? eventId,
    bool force = false,
    _ReadMarkerAttempt? retry,
  }) {
    if (!mounted ||
        room.membership != Membership.join ||
        ScreenLockState.isLocked) {
      return null;
    }
    if (_openPositioningPending) {
      _logSuppressedAfterInput('positioning');
      return null;
    }
    if (_hideListDuringOpenPositioning ||
        _futureAnchorPending ||
        _scrollDownPending ||
        _openPositioningFailed) {
      _logSuppressedAfterInput('positioning');
      return null;
    }
    if (activeThreadId != null) {
      _logSuppressedAfterInput('thread');
      return null;
    }
    // Низ куска — не низ чата: читаем только увиденное.
    if (this.timeline?.allowNewEvent == false ||
        (!force && _scrolledUp && !_newestMessagesVisible)) {
      eventId ??= _newestVisibleEventId();
      if (eventId == null) {
        _logSuppressedAfterInput('geometry-null');
        return null;
      }
    }
    if (_bannerBlocksRead) {
      _logSuppressedAfterInput('banner');
      return null;
    }
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    final readable = readableForeground(
      lifecycle: lifecycle,
      isDesktop: PlatformInfos.isDesktop,
      screenLocked: ScreenLockState.isLocked,
    );
    if (readable == ReadableForeground.none) {
      _logSuppressedAfterInput('lifecycle-none');
      return null;
    }
    final timeline = this.timeline;
    if (timeline == null || timeline.events.isEmpty) {
      _logReadSkip('timeline-empty');
      return null;
    }
    final capturedRoom = room;
    final capturedClient = capturedRoom.client;
    final userId = capturedClient.userID;
    final viewClient = Matrix.of(context).client;
    final scope = activeThreadId;
    // Импорт входит в raw, как и в проверке после ACK: иначе хвост-импорт
    // никогда не подтверждается и точка не гаснет.
    final raw = timeline.events.firstWhereOrNull(
      (event) => event.status.isSynced,
    );
    final visible = timeline.events.filterByVisibleInGui(
      threadId: scope,
      includeImportedMessages: false,
    );
    final visibleRowId = retry?.target.visibleRowId ?? eventId;
    final target = visibleRowId == null
        ? visible.firstWhereOrNull((e) => e.status.isSynced)
        : visible.firstWhereOrNull(
            (e) => e.eventId == visibleRowId && e.status.isSynced,
          );
    if (target == null) {
      _logReadSkip('target-null');
      return null;
    }
    var readTarget =
        retry?.target ??
        ReadMarkerTarget(
          visibleRowId: target.eventId,
          displayedVersionId: target.eventId,
          cursorId: target.eventId,
        );
    if (retry == null) {
      final evidence = _readVersionFor(target.eventId);
      final pendingEdit = _readMarkerAttempts.values.firstWhereOrNull(
        (attempt) =>
            !attempt.acknowledged &&
            attempt.target.isEdit &&
            attempt.target.visibleRowId == target.eventId &&
            attempt.target.displayedVersionId == evidence?.displayedVersionId &&
            attempt.target.displayedFingerprint ==
                evidence?.displayedFingerprint,
      );
      // Timer мог истечь, когда строка ещё была вне viewport. Новое допустимое
      // viewport-намерение возобновляет прежний exact cursor и его бюджет.
      // Новая показанная редакция не подменяет цель старой попытки.
      if (pendingEdit != null) readTarget = pendingEdit.target;
    }
    // Импорт уведомлений не создаёт: строка цели под ним у низа ленты может и
    // не попадать на экран — непрочитанного ниже неё всё равно нет. Проверяем
    // и для явного eventId на самой новой видимой строке (readVersionObserver /
    // markVisibleAfterPosition), когда лента на живом конце (U3).
    final newestVisibleSyncedId = visible
        .firstWhereOrNull((e) => e.status.isSynced)
        ?.eventId;
    final importTail =
        timeline.allowNewEvent &&
        !scrollController.isAutoScrolling &&
        (eventId == null ||
            (_newestMessagesVisible && eventId == newestVisibleSyncedId)) &&
        timeline.events
            .takeWhile((e) => e.eventId != target.eventId)
            .any((e) => e.historyImport != null);
    if (retry == null &&
        !readTarget.isEdit &&
        _newestMessagesVisible &&
        (importTail || _newestVisibleEventId() == target.eventId) &&
        visible.firstWhereOrNull((e) => e.status.isSynced)?.eventId ==
            target.eventId) {
      final evidence = _readVersionFor(target.eventId);
      if (evidence != null) {
        readTarget =
            editedReadMarkerTarget(
              original: target,
              timeline: timeline,
              displayedVersionId: evidence.displayedVersionId,
              displayedFingerprint: evidence.displayedFingerprint,
            ) ??
            readTarget;
      }
      // Строка дочитана у низа, а новее неё только невидимое — квитанция
      // покрывает хвост. Уже покрытый lastEvent новых квитанций не порождает.
      // Хвост — только со строки на видимом экране: лента под экраном
      // деталей раскладывается, но скрыта Offstage/TickerMode.
      if (!readTarget.isEdit &&
          _chatOnstage() &&
          (importTail || _readVersionRowVisible(target.eventId)) &&
          (capturedRoom.hasUnseenMessages ||
              capturedRoom.notificationCount > 0 ||
              capturedRoom.highlightCount > 0)) {
        final tail = invisibleTailCursor(
          events: timeline.events,
          rowId: target.eventId,
          visibleIds: {for (final e in visible) e.eventId},
        );
        if (tail != null &&
            _readMarkerAttempts[tail]?.permanentFailure != true) {
          readTarget = ReadMarkerTarget(
            visibleRowId: target.eventId,
            displayedVersionId: target.eventId,
            cursorId: tail,
            tail: true,
          );
        }
      }
    }
    final targetId = readTarget.cursorId;
    var previous = _readMarkerAttempts[targetId];
    if (previous != null &&
        (!identical(previous.room, capturedRoom) ||
            previous.userId != userId ||
            previous.scope != scope ||
            !identical(previous.viewClient, viewClient))) {
      previous.timer?.cancel();
      _readMarkerAttempts.remove(targetId);
      previous = null;
      _lastAcknowledgedReadId = null;
    }
    // Новый допустимый вызов после перезагрузки timeline сохраняет бюджет,
    // но использует актуальную геометрию. Старый callback сам контекст не меняет.
    if (retry == null && previous != null) previous.timeline = timeline;
    retry ??= previous?.acknowledged == false ? previous : null;
    // Найденная по cursor попытка сохраняет также версию и её fingerprint.
    readTarget = retry?.target ?? readTarget;
    // Цель и бюджет повтора неизменны, но её положение в комнате меняется:
    // после нового B прежняя полная A становится частичной. Проверяем текущую
    // геометрию A, не требуем снова дочитать до нового хвоста B.
    final isFull = timeline.allowNewEvent && targetId == raw?.eventId;
    if (readMarkerGate(
          readable: readable,
          isFull: isFull,
          humanInput: HumanInputTracker.isRecent(roomId),
        ) !=
        ReadMarkerGate.send) {
      _logSuppressedAfterInput('lifecycle-defer');
      return null;
    }
    if (!_editTargetCurrent(readTarget, timeline, isFull)) {
      _logReadSkip('edit-target', isFull: isFull);
      return null;
    }
    if (retry != null &&
        (!_readContextCurrent(
              retry.room,
              retry.timeline,
              retry.scope,
              retry.userId,
              retry.viewClient,
            ) ||
            !_retryTargetVisible(timeline, readTarget, isFull))) {
      _logReadSkip('retry-stale', isFull: isFull, attempt: retry.sends);
      return null;
    }

    // Аватарка оптимистична; сетевое подтверждение НЕ зависит от её timestamp.
    final visibleTarget = eventId == null
        ? timeline.events
              .filterByVisibleInGui(includeImportedMessages: false)
              .firstOrNull
        : target;
    final optimisticBefore = capturedRoom.optimisticOwnReadTs;
    final optimisticTs = visibleTarget?.originServerTs.millisecondsSinceEpoch;
    if (optimisticTs != null) capturedRoom.recordOwnReadMarkerTs(optimisticTs);
    // Квитанция не ушла — аватарка не должна утверждать прочтение, которого
    // сервер не получил (иначе «1» в списке при своей аватарке под хвостом).
    void rollbackOptimistic() {
      if (optimisticTs != null) {
        capturedRoom.rollbackOwnReadMarkerTs(
          raisedTo: optimisticTs,
          previous: optimisticBefore,
        );
      }
    }

    if (eventId == null &&
        !capturedRoom.hasUnseenMessages &&
        capturedRoom.notificationCount == 0 &&
        capturedRoom.highlightCount == 0) {
      return null;
    }
    if (!isFull && _lastAcknowledgedReadId != null) {
      final ackIndex = timeline.events.indexWhere(
        (e) => e.eventId == _lastAcknowledgedReadId,
      );
      final targetIndex = timeline.events.indexWhere(
        (e) => e.eventId == targetId,
      );
      if (ackIndex >= 0 && ackIndex <= targetIndex) {
        _logReadSkip('partial-acked', isFull: isFull);
        return null;
      }
    }
    final attempt = _readMarkerAttempts.putIfAbsent(
      targetId,
      () => _ReadMarkerAttempt(
        room: capturedRoom,
        timeline: timeline,
        scope: scope,
        userId: userId,
        viewClient: viewClient,
        target: readTarget,
      ),
    );
    if (attempt.permanentFailure ||
        attempt.sends >= 4 ||
        attempt.timer != null) {
      rollbackOptimistic();
      _logReadSkip(
        attempt.timer != null
            ? 'retry-pending'
            : (attempt.permanentFailure ? 'permanent-failure' : 'budget'),
        isFull: isFull,
        attempt: attempt.sends,
      );
      return null;
    }
    if (attempt.acknowledged) {
      if (!isFull ||
          !_confirmedReads.hasUnknownCoverage(capturedRoom) ||
          attempt.reconciled) {
        return null;
      }
      attempt.reconciled = true;
      attempt.acknowledged = false;
    }
    attempt.sends++;
    final ackSequence = _confirmedReads.nextAckSequence(capturedRoom);
    var snapshot = _confirmedReads.capture(
      capturedRoom,
      targetEventId: targetId,
      rawTailEventId: raw?.eventId,
      scope: scope,
      hasGap: !timeline.allowNewEvent,
    );
    return () async {
      try {
        if (isFull &&
            !snapshot.known &&
            !attempt.checkedServerTail &&
            timeline.allowNewEvent &&
            _confirmedReads.hasUnknownCoverage(capturedRoom)) {
          attempt.checkedServerTail = true;
          try {
            if (await _confirmedReads.reconcile(capturedRoom, snapshot)) {
              snapshot = _confirmedReads.capture(
                capturedRoom,
                targetEventId: targetId,
                rawTailEventId: raw?.eventId,
                scope: scope,
                hasGap: !timeline.allowNewEvent,
              );
            }
          } catch (e) {
            Logs().w('Read marker tail reconciliation failed', e);
          }
          // GET мог пережить уход со страницы/скролл/блокировку экрана.
          // Блокировка и потеря фокуса — без повтора: их закрывает resumed
          // (didChangeAppLifecycleState). Устаревший контекст/видимость
          // раньше давали немой return без повтора — квитанция терялась.
          if (ScreenLockState.isLocked ||
              readableForeground(
                    lifecycle: WidgetsBinding.instance.lifecycleState,
                    isDesktop: PlatformInfos.isDesktop,
                    screenLocked: ScreenLockState.isLocked,
                  ) !=
                  ReadableForeground.full) {
            rollbackOptimistic();
            // Ничего не отправлено: lock/фокус не должны выжигать бюджет,
            // иначе после нескольких блокировок resumed молча упрётся в budget.
            attempt.sends--;
            _logReadSkip(
              'after-tail-check-foreground',
              isFull: isFull,
              attempt: attempt.sends,
            );
            return;
          }
          if (!_readContextCurrent(
                capturedRoom,
                timeline,
                scope,
                userId,
                viewClient,
              ) ||
              !_retryTargetVisible(timeline, readTarget, isFull)) {
            rollbackOptimistic();
            _logReadSkip(
              'after-tail-check-stale',
              isFull: isFull,
              attempt: attempt.sends,
            );
            _scheduleStaleReadRetry(attempt);
            return;
          }
        }
        if (!_readContextCurrent(
              capturedRoom,
              timeline,
              scope,
              userId,
              viewClient,
            ) ||
            !_editTargetCurrent(readTarget, timeline, isFull)) {
          rollbackOptimistic();
          _logReadSkip(
            'before-send-stale',
            isFull: isFull,
            attempt: attempt.sends,
          );
          _scheduleStaleReadRetry(attempt);
          return;
        }
        Logs().d(
          'Set read marker... kind=${isFull ? 'full' : 'partial'} '
          'lifecycle=${WidgetsBinding.instance.lifecycleState?.name} '
          'locked=${ScreenLockState.isLocked} attempt=${attempt.sends}',
          targetId,
        );
        final contract = PushContractSession.observing(capturedClient);
        final beforeRead = snapshot.rawTailEventId == null
            ? null
            : contract?.readProof(
                capturedRoom,
                rawTail: snapshot.rawTailEventId,
                scope: scope,
                hasGap: !timeline.allowNewEvent,
              );
        // Намерение на диск ДО запроса: смерть процесса или HTTP 200 без
        // квитанции в sync больше не теряют прочтение (ReadReceiptOutbox).
        int? outboxGen;
        if (isFull) {
          outboxGen = ReadReceiptOutbox.instance.intend(
            capturedRoom,
            targetId,
            public: AppSettings.sendPublicReadReceipts.value,
            owned: true,
          );
          attempt.outboxGeneration = outboxGen;
          _ownedOutboxEventId = targetId;
          _ownedOutboxGeneration = outboxGen;
        }
        await capturedRoom
            .setReadMarker(
              targetId,
              mRead: targetId,
              public: AppSettings.sendPublicReadReceipts.value,
            )
            // timeout прекращает ожидание, НЕ отменяет HTTP. Поздний ACK не
            // попадает сюда; новый запрос обслуживается координатором.
            .timeout(const Duration(seconds: 30));
        ReadReceiptOutbox.instance.acked(
          capturedRoom,
          targetId,
          generation: outboxGen,
        );
        // Сервер подтвердил HTTP 200: фиксируем ACK-якорь для текущего
        // аккаунта и комнаты независимо от того, успел ли пользователь
        // закрыть экран чата во время полёта запроса (U4). Полное обнуление
        // счётчика остаётся строго под `ConfirmedReadState.confirm`.
        final accountRoomValid =
            scope == null &&
            _readAccountRoomCurrent(capturedRoom, capturedClient, userId);
        if (accountRoomValid) {
          ConfirmedReadState.forClient(capturedClient).recordAcknowledgedCursor(
            capturedRoom,
            targetId,
            notify: true,
            ackSequence: ackSequence,
            provenSnapshot:
                !mounted && isFull && !readTarget.isEdit && !readTarget.tail
                ? snapshot
                : null,
          );
        }
        if (!_readContextCurrent(
              capturedRoom,
              timeline,
              scope,
              userId,
              viewClient,
            ) ||
            !_editTargetCurrent(readTarget, timeline, isFull)) {
          if (accountRoomValid) {
            UnseenProjectionSubscription.timelineUpdated(capturedRoom);
          }
          return;
        }
        attempt.acknowledged = true;
        _lastAcknowledgedReadId = targetId;
        final currentRaw = timeline.events
            .firstWhereOrNull((e) => e.status.isSynced)
            ?.eventId;
        if (currentRaw != null) {
          contract?.afterReadAck(
            capturedRoom,
            targetId,
            scope,
            isFull,
            beforeRead,
            rawTail: currentRaw,
            hasGap: !timeline.allowNewEvent,
          );
        }
        if (!isFull || currentRaw != snapshot.rawTailEventId) {
          if (accountRoomValid) {
            UnseenProjectionSubscription.timelineUpdated(capturedRoom);
          }
          return;
        }
        if (!_confirmedReads.confirm(capturedRoom, snapshot)) {
          if (accountRoomValid) {
            UnseenProjectionSubscription.timelineUpdated(capturedRoom);
          }
          return;
        }
        if (readMarkerEventId.isNotEmpty) {
          setState(() => readMarkerEventId = '');
        }
        // HTTP уже подтверждён. Медленный native badge не должен занять
        // координатор следующей квитанции или вызвать повторную отправку marker.
        unawaited(
          AppBadge.refreshFrom(capturedClient).catchError((Object e) {
            Logs().w(
              'Не удалось обновить бейдж после подтверждения прочтения',
              e,
            );
          }),
        );
      } catch (e) {
        Logs().w('Failed to set read marker', e);
        ReadReceiptOutbox.instance.failed(
          capturedRoom,
          targetId,
          e,
          generation: attempt.outboxGeneration,
        );
        final transient = isTransientReadMarkerError(e);
        attempt.networkFailed = transient;
        if (!transient) attempt.permanentFailure = true;
        // Повторов больше не будет — аватарка не должна утверждать прочтение.
        // Поздний успешный ACK вернёт её через серверную квитанцию в sync.
        if (!transient || attempt.sends >= 4) rollbackOptimistic();
        if (transient && (attempt.sends >= 4 || !mounted)) {
          _adoptOrphanReadReceipt(attempt);
        }
        if (!transient || attempt.sends >= 4 || !mounted) return;
        const delays = [1, 3, 10];
        final backoffMs = delays[attempt.sends - 1] * 1000;
        final retryAfterMs = e is MatrixException ? e.retryAfterMs ?? 0 : 0;
        final delayMs = retryAfterMs > backoffMs ? retryAfterMs : backoffMs;
        attempt.timer = Timer(Duration(milliseconds: delayMs), () {
          attempt.timer = null;
          if (!mounted) return;
          _readMarkerSender.request(
            () => _sendReadMarkerNow(
              eventId: attempt.target.visibleRowId,
              retry: attempt,
            ),
            // Старый retry не вытесняет более новое пользовательское намерение.
            replacePending: false,
          );
        });
      }
    }();
  }

  void _adoptOrphanReadReceipt(_ReadMarkerAttempt attempt) {
    if (attempt.acknowledged || attempt.permanentFailure) return;
    ReadReceiptOutbox.instance.adopt(
      attempt.room,
      attempt.target.cursorId,
      public: AppSettings.sendPublicReadReceipts.value,
      generation: attempt.outboxGeneration,
    );
  }

  /// Сбросить typing-состояние локально, без сетевого запроса.
  void _cancelTyping() {
    typingCoolDown?.cancel();
    typingCoolDown = null;
    typingTimeout?.cancel();
    typingTimeout = null;
    currentlyTyping = false;
  }

  @override
  void dispose() {
    _cancelWebFilePaste?.call();
    try {
      _roomOpenJourney?.left();
    } catch (_) {}
    _readVersionGeneration++;
    _readVersions.clear();
    // Сохраняем даже при выходе до истечения задержки, без доступа к context.
    if (_storeInputTimeoutTimer?.isActive == true) {
      _storeInputTimeoutTimer!.cancel();
      _saveInputDraft();
    }
    _openPositioningWatchdog?.cancel();
    _openPositioningWatchdog = null;
    _viewportReadDebounce?.cancel();
    _futureRetryPause?.cancel();
    _cancelReadFragmentLoad();
    _readRevisionSource?.revision.removeListener(_onReadRevision);
    for (final attempt in _readMarkerAttempts.values) {
      // Повтор после сетевого сбоя ещё ждал своего таймера — экран уходит,
      // квитанцию досылает ReadReceiptOutbox при следующем удачном sync.
      if (attempt.networkFailed) _adoptOrphanReadReceipt(attempt);
      attempt.timer?.cancel();
    }
    // Запрос мог остаться в полёте: освобождаем только собственное намерение
    // этого экрана (eventId + generation), чтобы не задеть свежее намерение
    // повторно открытого чата.
    if (_ownedOutboxEventId != null) {
      ReadReceiptOutbox.instance.release(
        room,
        eventId: _ownedOutboxEventId,
        generation: _ownedOutboxGeneration,
      );
      _ownedOutboxEventId = null;
      _ownedOutboxGeneration = null;
    }
    _cancelTyping();
    _audioAutoPlayService?.unregisterResolver(roomId);
    _receiptsSubscription?.cancel();
    _ownEchoSubscription?.cancel();
    _sessionKeyRedraw.cancel();
    _contentProtectionSubscription?.cancel();
    VideoPrefetchManager.instance.clearActiveRoom();
    timeline?.cancelSubscriptions();
    timeline = null;
    discussionTimeline?.cancelSubscriptions();
    discussionTimeline = null;
    _humanInputSubscription?.cancel();
    // Парно к addObserver в initState: без этого каждый закрытый чат оставался
    // lifecycle-слушателем и на каждом `resumed` звал setReadMarker (спасал
    // только mounted-гард).
    WidgetsBinding.instance.removeObserver(this);
    MessageDissolveCoordinator.disposeFor(this);
    _bubbleKeys.clear();
    _closeMessageContextMenu();
    inputFocus.removeListener(_inputFocusListener);
    composerPrefill.removeListener(_applyComposerPrefill);
    UpdatePolicyController.current.removeListener(_onUpdatePolicy);
    NativeImagePasteBridge.unregister(this);
    // Раньше sendController и inputFocus не диспоузились — утечка усиливается с
    // FormattingTextEditingController (слушатели/спаны). INV-7 спеки формата.
    sendController.dispose();
    inputFocus.dispose();
    super.dispose();
  }

  /// Предзаполнить композер по запросу карточки (кнопка «Изменить» поддержки),
  /// если запрос адресован ТЕКУЩЕЙ комнате. Ставит текст, курсор в конец, фокус.
  void _applyComposerPrefill() {
    final req = composerPrefill.value;
    if (req == null || req.roomId != roomId) return;
    sendController.text = req.text;
    sendController.selection = TextSelection.collapsed(offset: req.text.length);
    inputFocus.requestFocus();
    composerPrefill.value = null;
  }

  FormattingTextEditingController sendController =
      FormattingTextEditingController();

  /// Длинная подпись, не ушедшая из `SendFileDialog` (не ушёл ни один файл), —
  /// обратно в композер, к уже набранному, а не молча в никуда.
  void restoreUnsentText(String text) {
    if (!mounted) return;
    final current = sendController.text;
    final restored = current.trim().isEmpty ? text : '$current\n$text';
    sendController.text = restored;
    sendController.selection = TextSelection.collapsed(offset: restored.length);
    onInputBarChanged(restored);
  }

  void setSendingClient(Client c) {
    // first cancel typing with the old sending client
    if (currentlyTyping) {
      // no need to have the setting typing to false be blocking
      typingCoolDown?.cancel();
      typingCoolDown = null;
      // Typing — fire-and-forget; сетевые ошибки (errno 9/60 после
      // фона) не должны всплывать как unhandled.
      room.setTyping(false).catchError((_) {});
      currentlyTyping = false;
    }
    for (final attempt in _readMarkerAttempts.values) {
      attempt.timer?.cancel();
    }
    _readMarkerAttempts.clear();
    _lastAcknowledgedReadId = null;
    setState(() => sendingClient = c);
    initializeReadMarkerTracking();
    // Загружаем timeline уже нового клиента.
    _cancelReadFragmentLoad();
    loadTimelineFuture =
        _getTimeline(
          eventContextId: room.fullyRead,
          contextIsReadPosition: true,
        ).onError(
          ErrorReporter(
            context,
            'Unable to load timeline after changing sending Client',
          ).onErrorCallback,
        );
  }

  void setActiveClient(Client c) => setState(() {
    Matrix.of(context).setActiveClient(c);
  });

  /// Команды ботов-ассистентов (Лиза «мои приложения» и BotFather: боты, mini
  /// App, конструктор). Не Matrix-команды SDK — их надо слать боту как ТЕКСТ
  /// (`parseCommands:false`), а не резать диалогом «Недопустимая команда».
  /// Имена в нижнем регистре; дефис допустим (`miniapp-constraction`).
  @visibleForTesting
  static const botComposerCommands = {
    'myapps',
    'newapp',
    'createminiapp',
    'miniapp-constraction',
    'miniapp-construction',
    'newbot',
    'mybots',
    'deletebot',
    'cancel',
    'start',
    'menu',
  };

  /// True, если `name` (без ведущего `/`) — команда бота-ассистента из
  /// [botComposerCommands]. Регистронезависимо.
  @visibleForTesting
  static bool isBotComposerCommand(String name) =>
      botComposerCommands.contains(name.toLowerCase());

  /// Паттерн извлечения имени `/`-команды из ввода. `[\w-]+` (НЕ `\w+`), чтобы
  /// захватить дефис (`/miniapp-constraction`) — иначе имя обрезалось до
  /// `miniapp` и команда не находилась в [botComposerCommands].
  @visibleForTesting
  static final composerCommandPattern = RegExp(r'^\/([\w-]+)');

  /// Куда идёт набранная `/`-команда [name] (без `/`). Меню бота-собеседника
  /// ([botHasCommand]) проверяется ПЕРВЫМ: бот вправе назвать команду `leave`,
  /// `logout`, `ban`… — выбранная из его меню, она обязана уйти ему текстом, а
  /// не выйти из чата / разлогинить. Встроенные команды, которых у бота нет,
  /// работают как раньше; затем — статический набор BotFather/Лизы.
  @visibleForTesting
  static ComposerCommandRoute routeComposerCommand(
    String name, {
    required Iterable<String> matrixCommands,
    required bool botHasCommand,
  }) {
    if (botHasCommand) return ComposerCommandRoute.bot;
    if (matrixCommands.contains(name.toLowerCase())) {
      return ComposerCommandRoute.matrix;
    }
    if (isBotComposerCommand(name)) return ComposerCommandRoute.bot;
    return ComposerCommandRoute.unknown;
  }

  /// Меню «/» собеседника личного чата (setMyCommands): грузим при открытии,
  /// чтобы подсказки были уже на первом «/» (результат, пришедший после ввода,
  /// Autocomplete показывает лишь со следующего символа). Без проверки «это
  /// бот»: роль `ai` может ещё не подтянуться, а бот — жить не на bots.liza.ru;
  /// для человека ответ — пустой список, кэш 5 минут.
  void _loadBotCommands() {
    final dmPartner = room.directChatMatrixID;
    if (dmPartner != null) {
      BotCommandsRegistry.instance.ensureLoaded(
        room.client,
        dmPartner,
        scope: 'private',
        roomId: room.id,
      );
      return;
    }
    for (final botMxid in roomBotParticipants(room)) {
      BotCommandsRegistry.instance.ensureLoaded(
        room.client,
        botMxid,
        scope: 'group',
        roomId: room.id,
      );
    }
  }

  /// Режим чтения обязательного обновления (howItWoks/lizaUpdates.md): всё,
  /// что пользователь пишет в комнату, отбивается здесь одной проверкой.
  /// Квитанции, typing и обмен ключами E2EE не трогаем — это не отправка.
  bool _blockedByUpdate() => blockedByUpdateReadOnly(context);

  bool _updateReadOnly = UpdatePolicyController.readOnly;

  /// Ответ сервера приходит на каждый resume — перестраиваем чат только когда
  /// режим чтения реально включился или снялся.
  void _onUpdatePolicy() {
    final readOnly = UpdatePolicyController.readOnly;
    if (!mounted || readOnly == _updateReadOnly) return;
    setState(() => _updateReadOnly = readOnly);
  }

  bool schedulingText = false;
  ({
    String fingerprint,
    String id,
    ScheduleTrigger trigger,
    Map<String, dynamic> content,
  })?
  _scheduledTextAttempt;

  String _scheduleDraftFingerprint() => jsonEncode({
    'room': room.id,
    'text': sendController.text,
    'spans': sendController.spans.map((span) => span.toJson()).toList(),
    'reply': replyEvent?.eventId,
    'thread': activeThreadId,
  });

  Future<void> scheduleText() async {
    if (_blockedByUpdate() ||
        schedulingText ||
        editEvent != null ||
        sendController.text.trim().isEmpty ||
        BotInteractiveDraft.queryActive(room.client, room.id)) {
      return;
    }
    final fingerprint = _scheduleDraftFingerprint();
    final scheduledRoom = room;
    final scheduledRoomId = room.id;
    final outgoing = trimOutgoing(sendController.text, sendController.spans);
    final resolved = TypedMentionResolver.resolveForRoom(outgoing.text, room);
    final mentions = TypedMentionResolver.buildMentions(
      resolved,
      room,
      inReplyTo: replyEvent,
    );
    final content = scheduledReplyContent(
      {
        'msgtype': MessageTypes.Text,
        'body': resolved,
        if (outgoing.spans.isNotEmpty) ...{
          'format': 'org.matrix.custom.html',
          'formatted_body': spansToFormattedHtml(outgoing.text, outgoing.spans),
        },
        if (mentions != null) 'm.mentions': mentions,
      },
      inReplyTo: replyEvent,
      threadRootEventId: activeThreadId,
    );
    setState(() => schedulingText = true);
    try {
      var attempt = _scheduledTextAttempt;
      if (attempt == null || attempt.fingerprint != fingerprint) {
        final trigger = await showScheduleMessagePicker(context, scheduledRoom);
        if (trigger == null || !mounted) return;
        attempt = (
          fingerprint: fingerprint,
          id: ScheduledMessages.newId(),
          trigger: trigger,
          content: content,
        );
        _scheduledTextAttempt = attempt;
      }
      await ScheduledMessages(scheduledRoom).create(
        attempt.id,
        attempt.content,
        sendAt: attempt.trigger.sendAt,
        onlineUserId: attempt.trigger.onlineUserId,
      );
      _scheduledTextAttempt = null;
      if (!mounted) return;
      var clearedScheduledDraft = false;
      // Не стираем новый ввод, появившийся за время сетевого запроса.
      if (_scheduleDraftFingerprint() == fingerprint) {
        _storeInputTimeoutTimer?.cancel();
        await _draft.save(widget.room, '');
        _replyDraftStore.clear(scheduledRoomId);
        if (!mounted) return;
        if (_scheduleDraftFingerprint() == fingerprint) {
          setState(() {
            sendController.clear();
            _inputTextIsEmpty = true;
            replyEvent = null;
            messageLinkPreview = null;
            _dismissedLinkPreview = null;
            clearedScheduledDraft = true;
          });
        }
      }
      if (clearedScheduledDraft && room.id == scheduledRoomId) {
        unawaited(openScheduledMessagesForRoom(context, scheduledRoom));
      }
    } catch (error) {
      if (error is MatrixException) {
        final status = error.response?.statusCode;
        if (status != null && status >= 400 && status < 500 && status != 429) {
          _scheduledTextAttempt = null;
        }
      }
      if (mounted) {
        final unsupported =
            error is MatrixException && error.errcode == 'M_UNRECOGNIZED';
        showAppToast(
          context,
          unsupported
              ? L10n.of(context).scheduledMessageUnsupported
              : L10n.of(context).scheduledMessageError,
          tone: AppToastTone.error,
        );
      }
    } finally {
      if (mounted) setState(() => schedulingText = false);
    }
  }

  Future<void> send() async {
    if (schedulingText) return;
    if (_blockedByUpdate()) return;
    if (sendController.text.trim().isEmpty) return;
    if (BotInteractiveDraft.queryActive(room.client, room.id)) {
      showAppToast(
        context,
        L10n.of(context).botInlineResults,
        tone: AppToastTone.info,
      );
      return;
    }
    if (_openPositioningPending) {
      _leaveOpeningToUser();
    }
    HumanInputTracker.mark(roomId);
    // Ведущий пробел — способ отправить «/слово» текстом: команду SDK распознаёт
    // по `startsWith('/')`, и без этого обрезка ниже превратила бы «  /leave» в
    // исполняемую команду (LABA-2623).
    final rawText = sendController.text;
    final startsWithWhitespace = rawText.trimLeft().length != rawText.length;
    var parseCommands = !startsWithWhitespace;

    final commandMatch = composerCommandPattern.firstMatch(rawText);
    // Адресованная групповому боту команда никогда не исполняет одноимённую
    // Matrix-команду (например /leave@shop).
    final addressedBotCommand = RegExp(
      r'^/[a-zA-Z0-9_]+@[a-zA-Z0-9_.=-]+(?:\s|$)',
    ).hasMatch(rawText);
    if (addressedBotCommand) parseCommands = false;
    if (commandMatch != null &&
        !addressedBotCommand &&
        !startsWithWhitespace &&
        !isBotDmRoom(context, room)) {
      final trimmed = rawText.trim().toLowerCase();
      if (trimmed == '/avatar' || trimmed == '/capsule') {
        sendController.clear();
        onInputBarChanged('');
        inputFocus.unfocus();
        FocusManager.instance.primaryFocus?.unfocus();
        if (trimmed == '/avatar') {
          unawaited(showChatAvatarDialog(context, room));
        } else {
          openCapsuleUploadWidget();
        }
        return;
      }
    }
    if (commandMatch != null && !addressedBotCommand) {
      final dmPartner = room.directChatMatrixID;
      if (dmPartner != null &&
          !BotCommandsRegistry.instance.hasCommand(
            room.client,
            dmPartner,
            commandMatch[1]!,
            scope: 'private',
            roomId: room.id,
          )) {
        try {
          await BotCommandsRegistry.instance
              .ensureLoaded(
                room.client,
                dmPartner,
                scope: 'private',
                roomId: room.id,
              )
              .timeout(const Duration(seconds: 2));
        } catch (_) {}
      }
      final route = routeComposerCommand(
        commandMatch[1]!,
        matrixCommands: sendingClient.commands.keys,
        botHasCommand:
            BotInteractiveDraft.selectedCommand(
              room.client,
              room.id,
              rawText,
            ) ||
            (dmPartner != null
                ? BotCommandsRegistry.instance.hasCommand(
                    room.client,
                    dmPartner,
                    commandMatch[1]!,
                    scope: 'private',
                    roomId: room.id,
                  )
                : roomHasBotCommand(context, room, commandMatch[1]!)),
      );
      switch (route) {
        case ComposerCommandRoute.bot:
          parseCommands = false;
        case ComposerCommandRoute.matrix:
          break;
        case ComposerCommandRoute.unknown:
          final l10n = L10n.of(context);
          final dialogResult = await showOkCancelAlertDialog(
            context: context,
            title: l10n.commandInvalid,
            message: l10n.commandMissing(commandMatch[0]!),
            okLabel: l10n.sendAsText,
            cancelLabel: l10n.cancel,
          );
          if (dialogResult == OkCancelResult.cancel) return;
          parseCommands = false;
      }
    }

    final outgoing = trimOutgoing(rawText, sendController.spans);

    // ignore: unawaited_futures
    if (editEvent != null &&
        editEvent!.getDisplayEvent(timeline!).isMediaEvent) {
      final displayEvent = editEvent!.getDisplayEvent(timeline!);
      final newBody = outgoing.text;
      final content = <String, dynamic>{
        ...displayEvent.content,
        'body': newBody,
      };
      // Remove old formatted_body if present, let the plain text be the body
      content.remove('formatted_body');
      content.remove('format');
      // Remove any previous m.relates_to as sendEvent will add the edit relation
      content.remove('m.relates_to');
      // Правка никого не пингует (как в Telegram): SDK кладёт content и наверх, и в
      // m.new_content, а .m.rule.is_user_mention в Synapse стоит раньше
      // .m.rule.suppress_edits — старый набор упоминаний подсветил бы адресатов снова.
      content['m.mentions'] = <String, Object?>{};
      room.sendEvent(
        content,
        editEventId: editEvent?.eventId,
        threadRootEventId: activeThreadId,
      );
    } else {
      // Дорезолвим набранные руками `@Имя` в пилюли `@[Полное имя]`, чтобы SDK
      // положил адресата в m.mentions и у него подсветился чат красным (тег), а
      // не синим. Команды (`/...`) не трогаем — там @токен обрабатывает хэндлер.
      final controller = sendController;
      final text = outgoing.text;
      final isCommand = !startsWithWhitespace && text.startsWith('/');
      final resolvedText = isCommand
          ? text
          : TypedMentionResolver.resolveForRoom(text, room);

      // Явное форматирование (кандидат A брейншторма 2026-08-28): пользователь
      // применил формат к выделению → шлём formatted_body (HTML из спанов)
      // напрямую через sendEvent, сохраняя m.mentions вручную (INV-2).
      // parseMarkdown НЕ трогаем — набранные вручную `* _ ~` остаются буквальными.
      // formatted_body строим из обрезанного text (спаны пересчитаны под него
      // в trimOutgoing), а body — из resolvedText (пилюли упоминаний + текст).
      final formattedHtml = (!isCommand && controller.hasFormatting)
          ? spansToFormattedHtml(text, outgoing.spans)
          : null;

      final question = activeThreadId == null && !isCommand && editEvent == null
          ? CapsuleQuestion.forRoom(room)
          : null;
      if (formattedHtml != null || question != null) {
        final content = <String, dynamic>{
          'msgtype': MessageTypes.Text,
          'body': resolvedText,
          if (question != null) ...{
            CapsuleQuestion.eventKey: question.id,
            CapsuleQuestion.titleKey: question.title,
          },
          if (formattedHtml != null) ...{
            'format': 'org.matrix.custom.html',
            'formatted_body': formattedHtml,
          },
        };
        final mentions = editEvent != null
            // Правка не пингует (см. ветку правки подписи выше).
            ? <String, Object?>{}
            : TypedMentionResolver.buildMentions(
                resolvedText,
                room,
                inReplyTo: replyEvent,
              );
        if (mentions != null) content['m.mentions'] = mentions;
        // ignore: unawaited_futures
        room
            .sendEvent(
              content,
              inReplyTo: replyEvent,
              editEventId: editEvent?.eventId,
              threadRootEventId: activeThreadId,
            )
            .catchError(_ignoreEventTooLarge);
      } else if (editEvent != null && !isCommand) {
        // Правка текста — без повторного пинга (см. editTextContent); SDK сам
        // добавит m.new_content и «* »-фолбэк.
        // ignore: unawaited_futures
        room
            .sendEvent(
              TypedMentionResolver.editTextContent(resolvedText),
              editEventId: editEvent?.eventId,
              threadRootEventId: activeThreadId,
            )
            .catchError(_ignoreEventTooLarge);
      } else {
        room
            .sendTextEvent(
              resolvedText,
              inReplyTo: replyEvent,
              editEventId: editEvent?.eventId,
              parseCommands: parseCommands,
              parseMarkdown: false,
              threadRootEventId: activeThreadId,
            )
            .catchError(_ignoreEventTooLarge);
      }
    }
    _storeInputTimeoutTimer?.cancel();
    _replyDraftStore.clear(roomId);
    sendController.value = TextEditingValue(
      text: pendingText,
      selection: const TextSelection.collapsed(offset: 0),
    );
    // Явное форматирование — одноразовое: после отправки сбрасываем спаны, чтобы
    // следующее сообщение начиналось без форматирования.
    sendController.clearFormatting();

    // Отправил сообщение → продвигаем сепаратор «Непрочитанное» за своё
    // сообщение (п.2.3). Если выше остались реально непрочитанные ЧУЖИЕ,
    // сепаратор встаёт над первым из них; иначе снимается.
    _advanceReadMarkerPastMine();

    setState(() {
      sendController.text = pendingText;
      // Отложенный на время правки черновик возвращается СО СВОИМ форматом
      // (после обычной отправки список пуст — это и есть сброс). Порядок
      // «текст → спаны» обязателен, см. `setSpans`.
      sendController.setSpans(pendingSpans, pendingText.length);
      _inputTextIsEmpty = pendingText.isEmpty;
      replyEvent = null;
      editEvent = null;
      messageLinkPreview = null;
      _dismissedLinkPreview = null;
      pendingText = '';
      pendingSpans = const [];
    });
    _saveInputDraft();
  }

  /// Публикация истории от имени канала — только админ (PL>=99).
  Future<void> addChannelStory() async {
    if (_blockedByUpdate()) return;
    final composer = await pickStoryMediaComposer(context, channelId: room.id);
    if (composer == null || !mounted) return;
    await Navigator.of(
      context,
    ).push(MaterialPageRoute(builder: (_) => composer));
  }

  void sendFileAction({FileType type = FileType.any}) async {
    if (_blockedByUpdate()) return;
    final files = await selectFiles(context, allowMultiple: true, type: type);
    if (files.isEmpty) return;
    if (_openPositioningPending) {
      _leaveOpeningToUser();
    }
    HumanInputTracker.mark(roomId);
    if (!mounted) return;
    if (await SendFileDialog.tryAppendToActive(room.id, files)) return;
    if (!mounted) return;
    final outerContext = context;
    await showAdaptiveDialog(
      context: context,
      builder: (c) => SendFileDialog(
        files: files,
        room: room,
        inReplyTo: replyEvent,
        // Пункты «Фото»/«Видео» — сжатие по умолчанию (Liza/WhatsApp).
        // Пункт «Файл» (FileType.any) — без сжатия, документом-карточкой.
        compress: type != FileType.any,
        outerContext: outerContext,
        onUnsentText: restoreUnsentText,
        threadRootEventId: activeThreadId,
        threadLastEventId: threadLastEventId,
      ),
    );
  }

  /// «Отправить файл»: на мобильных предлагает выбор источника — файловый
  /// менеджер устройства или системная галерея (как вложение в
  /// Liza/WhatsApp). На desktop/Web галереи нет — сразу открывается
  /// выбор файла.
  void sendFileSourceAction() async {
    if (_blockedByUpdate()) return;
    if (!PlatformInfos.isMobile) {
      sendFileAction();
      return;
    }
    final source = await showModalActionPopup<_FileSource>(
      context: context,
      title: L10n.of(context).sendFile,
      cancelLabel: L10n.of(context).cancel,
      actions: [
        AdaptiveModalAction(
          value: _FileSource.files,
          label: L10n.of(context).chooseFromFiles,
          isDefaultAction: true,
          icon: const Icon(Icons.attachment_outlined),
        ),
        AdaptiveModalAction(
          value: _FileSource.gallery,
          label: L10n.of(context).choosePhotoOrVideo,
          icon: const Icon(Icons.photo_library_outlined),
        ),
      ],
    );
    switch (source) {
      case null:
        return;
      case _FileSource.files:
        sendFileAction();
        return;
      case _FileSource.gallery:
        final files = await selectGalleryMedia(context);
        if (files.isEmpty) return;
        if (!mounted) return;
        if (await SendFileDialog.tryAppendToActive(room.id, files)) return;
        final outerContext = context;
        await showAdaptiveDialog(
          context: context,
          builder: (c) => SendFileDialog(
            files: files,
            room: room,
            inReplyTo: replyEvent,
            // Этот выбор — внутри «Отправить файл», поэтому фото/видео из
            // галереи уходят оригиналом (m.file) без сжатия. Сжатые фото —
            // отдельный пункт меню вложений «Изображение» (sendFileAction).
            compress: false,
            outerContext: outerContext,
            onUnsentText: restoreUnsentText,
            threadRootEventId: activeThreadId,
            threadLastEventId: threadLastEventId,
          ),
        );
        return;
    }
  }

  /// Handles Cmd+V / Ctrl+V: tries to paste files or images from clipboard,
  /// falls back to standard text paste if nothing found.
  Future<void> _handleClipboardPaste() async {
    final handled = await handleImagePaste();
    if (!handled) {
      // No file or image in clipboard — perform standard text paste
      ClipboardData? data;
      try {
        data = await Clipboard.getData(Clipboard.kTextPlain);
      } on PlatformException catch (e) {
        Logs().d('[Clipboard] text paste failed: ${e.code}');
        return;
      } on MissingPluginException {
        return;
      }
      if (!mounted) return;
      if (data?.text != null) {
        final text = data!.text!;
        final selection = sendController.selection;
        final newText = sendController.text.replaceRange(
          selection.start.clamp(0, sendController.text.length),
          selection.end.clamp(0, sendController.text.length),
          text,
        );
        final newOffset =
            selection.start.clamp(0, sendController.text.length) + text.length;
        sendController.value = TextEditingValue(
          text: newText,
          selection: TextSelection.collapsed(offset: newOffset),
        );
        onInputBarChanged(sendController.text);
      }
    }
  }

  Future<void> _handleNativePastedImages(List<XFile> files) async {
    if (!mounted ||
        files.isEmpty ||
        _blockedByUpdate() ||
        room.isArchived ||
        !room.canSendDefaultMessages) {
      return;
    }
    await _openPastedFiles(files);
  }

  Future<void> _openPastedFiles(List<XFile> files) async {
    if (!mounted || files.isEmpty) return;
    if (await SendFileDialog.tryAppendToActive(room.id, files)) {
      return;
    }
    if (!mounted) return;
    final outerContext = context;
    await showAdaptiveDialog(
      context: context,
      builder: (c) => SendFileDialog(
        files: files,
        room: room,
        inReplyTo: replyEvent,
        outerContext: outerContext,
        onUnsentText: restoreUnsentText,
        threadRootEventId: activeThreadId,
        threadLastEventId: threadLastEventId,
      ),
    );
  }

  /// Returns true if clipboard contained files or images and was handled.
  ///
  /// Логика отбора вынесена в чистую [collectPasteXFiles] (тестируется без
  /// нативного буфера). Контракт «первый непустой источник побеждает»: URL-текст
  /// → файлы → несколько растров → одиночный растр. Несколько файлов И несколько
  /// растров из одного буфера уходят одним альбомом через `SendFileDialog`.
  Future<bool> handleImagePaste() async {
    if (_blockedByUpdate()) return true;
    try {
      final result = await collectPasteXFiles(const SystemPasteboardReader());
      if (!result.handledAsMedia || result.files.isEmpty) return false;
      // Буфер прочитан после await — виджет мог быть размонтирован. Медиа мы
      // распознали, поэтому возвращаем true (текстовую вставку НЕ делаем), но
      // диалог на мёртвом контексте не открываем.
      if (!mounted) return true;
      await _openPastedFiles(result.files);
      return true;
    } catch (e, s) {
      Logs().w('Failed to read clipboard', e, s);
    }
    return false;
  }

  void openGalleryAction() async {
    if (_blockedByUpdate()) return;
    // «Выбрать фото или видео» — и на mobile, и на desktop. Раньше desktop
    // уходил в `sendFileAction(type: FileType.image)` → выбор ТОЛЬКО фото,
    // видео в пикере было серым. Теперь оба через selectGalleryMedia
    // (mobile — системный медиа-пикер; desktop — FilePicker без фильтра, см.
    // file_selector.dart). compress:true — фото жмутся как в Liza; видео
    // на desktop не перекодируется, но при отправке получает faststart.
    final files = await selectGalleryMedia(context);
    if (files.isEmpty) return;
    if (!mounted) return;
    if (await SendFileDialog.tryAppendToActive(room.id, files)) return;
    if (!mounted) return;
    final outerContext = context;
    await showAdaptiveDialog(
      context: context,
      builder: (c) => SendFileDialog(
        files: files,
        room: room,
        inReplyTo: replyEvent,
        compress: true,
        outerContext: outerContext,
        onUnsentText: restoreUnsentText,
        threadRootEventId: activeThreadId,
        threadLastEventId: threadLastEventId,
      ),
    );
  }

  void openCameraAction() async {
    if (_blockedByUpdate()) return;
    // Make sure the textfield is unfocused before opening the camera
    FocusScope.of(context).requestFocus(FocusNode());
    final mode = await showModalActionPopup<_CameraMode>(
      context: context,
      title: L10n.of(context).camera,
      cancelLabel: L10n.of(context).cancel,
      actions: [
        AdaptiveModalAction(
          value: _CameraMode.photo,
          label: L10n.of(context).takeAPhoto,
          isDefaultAction: true,
          icon: const Icon(Icons.camera_alt_outlined),
        ),
        AdaptiveModalAction(
          value: _CameraMode.video,
          label: L10n.of(context).recordAVideo,
          icon: const Icon(Icons.videocam_outlined),
        ),
      ],
    );
    if (mode == null) return;

    final XFile? file;
    switch (mode) {
      case _CameraMode.photo:
        file = await ImagePicker().pickImage(source: ImageSource.camera);
      case _CameraMode.video:
        file = await ImagePicker().pickVideo(
          source: ImageSource.camera,
          maxDuration: const Duration(minutes: 1),
        );
    }
    if (file == null) return;

    if (!mounted) return;
    final outerContext = context;
    await showAdaptiveDialog(
      context: context,
      builder: (c) => SendFileDialog(
        files: [file!],
        room: room,
        inReplyTo: replyEvent,
        compress: true,
        outerContext: outerContext,
        onUnsentText: restoreUnsentText,
        threadRootEventId: activeThreadId,
        threadLastEventId: threadLastEventId,
      ),
    );
  }

  bool _schedulingVoice = false;

  Future<void> scheduleRecordedFile(RecordingViewModelState recording) async {
    if (_blockedByUpdate() || _schedulingVoice) return;
    _schedulingVoice = true;
    try {
      if (recording.hasPendingSend) {
        await recording.stopAndSend(onVoiceMessageSend);
        return;
      }
      // Пауза сохраняет запись при отмене выбора даты и останавливает auto-send.
      if (!recording.isPaused) recording.pause();
      if (!mounted || !recording.mounted) return;
      final trigger = await showScheduleMessagePicker(context, room);
      if (trigger == null || !mounted || !recording.mounted) return;
      final reply = replyEvent;
      final thread = activeThreadId;
      final txid = ScheduledMessages.newId();
      ScheduledMediaUpload? upload;
      final queue = ScheduledMessages(room);
      Map<String, dynamic>? content;
      await recording.stopAndSend((path, duration, waveform, fileName) async {
        final source = XFile(path);
        final name = fileName ?? source.name;
        final file = MatrixAudioFile(
          bytes: await source.readAsBytes(),
          name: name,
          mimeType: voiceMimeForFileName(
            name,
            isWeb: PlatformInfos.isWeb,
            isWindows: PlatformInfos.isWindows,
          ),
        );
        upload ??= ScheduledMediaUpload(room, file);
        final saved = await retryScheduledMedia(context, () async {
          content ??= await upload!.prepare(
            inReplyTo: reply,
            threadRootEventId: thread,
            extraContent: {
              'info': {'duration': duration},
              'org.matrix.msc3245.voice': <String, dynamic>{},
              'org.matrix.msc1767.audio': {
                'duration': duration,
                'waveform': waveform,
              },
            },
          );
          await queue.create(
            txid,
            content!,
            sendAt: trigger.sendAt,
            onlineUserId: trigger.onlineUserId,
          );
        });
        if (!saved) throw StateError('scheduled_voice_not_confirmed');
        if (saved && mounted) {
          if (replyEvent == reply) {
            setState(() => replyEvent = null);
            _persistReplyDraft();
          }
          unawaited(openScheduledMessagesForRoom(context, queue.room));
        }
      });
    } finally {
      _schedulingVoice = false;
    }
  }

  Future<void> onVoiceMessageSend(
    String path,
    int duration,
    List<int> waveform,
    String? fileName,
  ) async {
    if (_blockedByUpdate()) return;
    if (_openPositioningPending) {
      _leaveOpeningToUser();
    }
    HumanInputTracker.mark(roomId);
    final toast = AppToastMessenger.of(context);
    final audioFile = XFile(path);

    final bytesResult = await showFutureLoadingDialog(
      context: context,
      future: audioFile.readAsBytes,
    );
    final bytes = bytesResult.result;
    if (bytes == null) return;

    final name = fileName ?? audioFile.path;
    final file = MatrixAudioFile(
      bytes: bytes,
      name: name,
      mimeType: voiceMimeForFileName(
        name,
        isWeb: PlatformInfos.isWeb,
        isWindows: PlatformInfos.isWindows,
      ),
    );

    // Захватываем reply ДО обнуления — иначе inReplyTo уходил null и голосовое
    // сообщение отправлялось без цитаты.
    final voiceReplyEvent = replyEvent;
    setState(() {
      replyEvent = null;
    });
    _persistReplyDraft();
    // Генерируем txid сами, чтобы при сетевом сбое вернуть плейсхолдер файла
    // в реестр. sendFileEventWithPendingBytes снимает pendingSendFiles[txid]
    // ДАЖЕ когда отправка провалилась (sendEvent вернул null по таймауту), после
    // чего «отправить повторно» не находит файл, вызывает cancelSend и сообщение
    // ПРОПАДАЕТ вместо повторной отправки (LABA-2239). Возвращаем плейсхолдер —
    // и повторная отправка в той же сессии снова находит байты голосового.
    final txid = room.client.generateUniqueTransactionId();
    sendFileEventWithPendingBytes(
          room,
          file,
          txid: txid,
          inReplyTo: voiceReplyEvent,
          threadRootEventId: activeThreadId,
          extraContent: {
            ...TypedMentionResolver.replyMentionsExtra(
              voiceReplyEvent,
              room.client.userID,
            ),
            'info': {...file.info, 'duration': duration},
            'org.matrix.msc3245.voice': {},
            'org.matrix.msc1767.audio': {
              'duration': duration,
              'waveform': waveform,
            },
          },
        )
        .then((eventId) {
          if (eventId == null &&
              !PendingMediaLedger.instance.isCanceled(txid)) {
            room.pendingSendFiles[txid] = file;
          }
        })
        .catchError((e) {
          if (PendingMediaLedger.instance.isCanceled(txid)) return;
          // Всегда возвращаем плейсхолдер (для повтора), даже если чат уже закрыт.
          room.pendingSendFiles[txid] = file;
          final err = e as Object;
          // Класс ошибки нужен авто-ретраю (FailedSendRetryService) — пишем
          // ВСЕГДА, даже если чат закрыт: classifyUploadError чист, context не
          // нужен. Без этой записи голосовое Алексея (сетевой сбой) не
          // классифицировалось бы, а терминальное (413/диск) переретраилось бы.
          UploadProgressTracker.instance.reportErrorKind(
            txid,
            classifyUploadError(err),
          );
          // Коллбэк асинхронный — к этому моменту пользователь мог уйти из чата;
          // toLocalizedString берёт живой context (L10n.of), поэтому под mounted.
          if (!mounted) return;
          // Причина для тултипа пузыря + снекбар — под mounted (нужен context).
          final reason = err.toLocalizedString(context);
          UploadProgressTracker.instance.reportError(txid, reason);
          toast.show(reason, tone: AppToastTone.error);
        });
    return;
  }

  void hideEmojiPicker() {
    setState(() => showEmojiPicker = false);
  }

  void emojiPickerAction() {
    if (showEmojiPicker) {
      inputFocus.requestFocus();
    } else {
      inputFocus.unfocus();
    }
    setState(() => showEmojiPicker = !showEmojiPicker);
  }

  void _inputFocusListener() {
    if (inputFocus.hasFocus) {
      ContextMenuController.removeAny();
      if (showEmojiPicker) {
        setState(() => showEmojiPicker = false);
      }
    }
  }

  void sendLocationAction() async {
    if (_blockedByUpdate()) return;
    await showAdaptiveDialog(
      context: context,
      builder: (c) => SendLocationDialog(room: room),
    );
  }

  String _getSelectedEventString() {
    final matrixLocals = MatrixLocals(L10n.of(context));
    var copyString = '';
    if (selectedEvents.length == 1) {
      return copyTextForEvent(
        selectedEvents.first.getDisplayEvent(timeline!),
        matrixLocals,
      );
    }
    for (final event in selectedEvents) {
      if (copyString.isNotEmpty) copyString += '\n\n';
      copyString += copyTextForEvent(
        event.getDisplayEvent(timeline!),
        matrixLocals,
        withSenderNamePrefix: true,
      );
    }
    return copyString;
  }

  /// Есть ли среди выбранных хоть одно событие с осмысленным текстом.
  ///
  /// Тот же критерий, что и у одиночного пункта «Копировать текст» в
  /// `message_context_menu.dart`: на медиа без подписи копировалась бы
  /// generic-заглушка («Отправил картинку»), а не содержимое.
  bool get canCopySelectedEvents => selectedEvents.any((event) {
    // Защищённый виджет Telegram копировать нельзя (D7); смешанное выделение
    // дополнительно отсекает сам copyEventsAction.
    if (isProtectedTgWidget(event)) return false;
    // Гейт считаем на DISPLAY-событии — как и само копирование
    // (`_getSelectedEventString`/`copyEvent`), иначе у отредактированной подписи
    // гейт и действие смотрели бы на разные версии `body`.
    final display = event.getDisplayEvent(timeline!);
    return shouldOfferCopyText(
      isMedia: display.isMediaEvent,
      hasCaption: display.fileDescription != null,
    );
  });

  /// Есть ли среди выделенных виджет, который сейчас нельзя выносить (D7).
  bool get selectionHasProtectedWidget =>
      selectedEvents.any(isProtectedTgWidget);

  Future<void> copyEventsAction() async {
    // Гейт в самом методе, а не только на кнопке: новая точка вызова
    // (горячая клавиша, меню, другой экран) иначе снова обошла бы запрет.
    if (selectionHasProtectedWidget) return;
    if (room.isContentProtected) return;
    final ok = await copyTextToClipboard(_getSelectedEventString());
    if (!mounted) return;
    if (!ok) {
      AppToastMessenger.of(context).show(
        L10n.of(context).oopsSomethingWentWrong,
        tone: AppToastTone.error,
      );
      return;
    }
    setState(() {
      showEmojiPicker = false;
      selectedEvents.clear();
    });
  }

  // Пункт «Скопировать ссылку на сообщение» ВРЕМЕННО СКРЫТ (2026-07-21, по
  // просьбе): пока обсуждается UX ссылок на сообщение (LABA-2217). Гейт для
  // обоих меню (контекстное + режим выделения). Вернуть — восстановить условие
  // `!room.isDirectChat && event.status.isSent`.
  bool canCopyMessageLink(Event event) => false;

  void copyMessageLink(Event event) {
    final link = MessageLink(roomId: room.id, eventId: event.eventId);
    final url = link.url(via: room.client.userID?.domain);
    final toastText = L10n.of(context).messageLinkCopied;
    unawaited(
      copyTextToClipboard(url).then((copied) {
        if (!mounted || !copied) return;
        showCopyToast(context, toastText);
      }),
    );
  }

  void copyMessageLinkAction() {
    copyMessageLink(selectedEvents.single);
    setState(() {
      showEmojiPicker = false;
      selectedEvents.clear();
    });
  }

  void reportEventAction() async {
    if (!await reportEvent(selectedEvents.single)) return;
    if (!mounted) return;
    setState(() {
      showEmojiPicker = false;
      selectedEvents.clear();
    });
  }

  void deleteErrorEventsAction() async {
    try {
      if (selectedEvents.any((event) => event.status != EventStatus.error)) {
        throw Exception(
          'Tried to delete failed to send events but one event is not failed to sent',
        );
      }
      for (final event in selectedEvents) {
        await cancelPendingSend(event);
      }
      setState(selectedEvents.clear);
    } catch (e, s) {
      ErrorReporter(
        context,
        'Error while delete error events action',
      ).onErrorCallback(e, s);
    }
  }

  void redactEventsAction() async {
    if (_blockedByUpdate()) return;
    // Сбрасываем выделение только если удаление реально прошло — отмена диалога
    // причины должна СОХРАНИТЬ мультивыбор (как было до рефактора).
    if (!await _redactEvents(selectedEvents)) return;
    if (!mounted) return;
    setState(() {
      showEmojiPicker = false;
      selectedEvents.clear();
    });
  }

  /// Возвращает `true`, если удаление запущено; `false` — если отменено (или
  /// контроллер размонтирован).
  Future<bool> _redactEvents(List<Event> events) async {
    if (!mounted) return false;
    // Все удаляемые события — медиа (видео/аудио/изображение/файл/стикер)?
    // Тогда заголовок/описание про «контент», а не про «сообщение» (см. l10n).
    final allMedia =
        events.isNotEmpty && events.every((event) => event.isMediaEvent);
    if (events.any((event) => event.status.isSent)) {
      final confirmed = await showOkCancelAlertDialog(
        context: context,
        title: allMedia
            ? L10n.of(context).redactContent
            : L10n.of(context).redactMessage,
        message: allMedia
            ? L10n.of(context).redactContentDescription
            : L10n.of(context).redactMessageDescription,
        isDestructive: true,
        okLabel: L10n.of(context).remove,
        cancelLabel: L10n.of(context).cancel,
      );
      if (confirmed != OkCancelResult.ok || !mounted) return false;
    }

    // Рубеж на самом действии (кнопка уже скрыта canRedactEvent): в канале
    // НЕ применяем bundle-fallback ниже (удаление чужого поста от имени
    // аккаунта-автора из бандла) — удалять посты канала может только
    // реальное redact-право. [[RL-channel-no-delete-others-post-nonmod]]
    final targets = events
        .where((event) => !(room.isChannel && !event.canRedact))
        .toList();
    if (targets.isEmpty) return true;

    final animationsDisabled = MediaQuery.disableAnimationsOf(context);
    final dpr = MediaQuery.devicePixelRatioOf(context);
    final theme = Theme.of(context);
    final currentTimeline = timeline;
    final rawEvents = currentTimeline?.events ?? const <Event>[];
    final coordinator = MessageDissolveCoordinator.forController(this);
    final targetIds = {for (final event in targets) event.eventId};

    for (final event in targets) {
      DissolvingMessageData? data;
      if (!animationsDisabled) {
        final ownMessage =
            event.displayAuthorId == room.client.userID &&
            !isChannelPost(event);
        final nextOlderId = _findNextOlderVisibleId(
          rawEvents,
          event.eventId,
          excludedIds: targetIds,
        );
        data = DissolvingMessageData.captureFromBubbleKey(
          event: event,
          bubbleKey: bubbleKeyOf(event.eventId),
          ownMessage: ownMessage,
          devicePixelRatio: dpr,
          fallbackColor: ownMessage
              ? theme.bubbleColor
              : theme.colorScheme.surfaceContainerHigh,
          nextOlderEventId: nextOlderId,
        );
      }
      coordinator.startLocalDelete(event.eventId, data: data);
    }

    final rawLast = room.lastEvent;
    final lastId = rawLast?.eventId;
    final lastTargetId = rawLast?.relationshipType == RelationshipTypes.edit
        ? rawLast?.relationshipEventId
        : null;
    final affectsPreview =
        lastId != null &&
        currentTimeline != null &&
        (targetIds.contains(lastId) ||
            (lastTargetId != null && targetIds.contains(lastTargetId)));
    if (affectsPreview) {
      final remaining = currentTimeline.events
          .where((e) => !targetIds.contains(e.eventId))
          .toList()
          .filterByVisibleInGui();
      final picked = previewEventFrom(remaining);
      RoomPreviewFallback.record(
        room,
        redactedEventId: lastId,
        targetEventId: lastTargetId,
        fallback: picked?.getDisplayEvent(currentTimeline),
        optimistic: true,
      );
    }

    final previewTargetId = affectsPreview
        ? (lastTargetId != null && targetIds.contains(lastTargetId)
              ? lastTargetId
              : lastId)
        : null;

    // Запускаем рассыпание сразу, без перекрытия ленты модальным спиннером.
    setState(() {});
    unawaited(
      _sendRedactions(
        targets,
        coordinator,
        optimisticPreviewEventId: affectsPreview ? lastId : null,
        optimisticPreviewTargetId: previewTargetId,
      ),
    );
    return true;
  }

  Future<void> _sendRedactions(
    List<Event> targets,
    MessageDissolveCoordinator coordinator, {
    String? optimisticPreviewEventId,
    String? optimisticPreviewTargetId,
  }) async {
    final succeededIds = <String>{};
    for (final event in targets) {
      try {
        if (event.status.isSent) {
          if (event.canRedact) {
            await event.redactEvent();
          } else {
            final client = currentRoomBundle.firstWhere(
              (cl) => event.senderId == cl!.userID,
              orElse: () => null,
            );
            if (client == null) {
              coordinator.rollbackLocalDelete(event.eventId);
              if (mounted) setState(() {});
              continue;
            }
            final bundleRoom = client.getRoomById(roomId);
            if (bundleRoom == null) {
              coordinator.rollbackLocalDelete(event.eventId);
              if (mounted) setState(() {});
              continue;
            }
            await Event.fromJson(event.toJson(), bundleRoom).redactEvent();
          }
        } else {
          await cancelPendingSend(event);
          coordinator.markSyncedRedaction(event.eventId);
        }
        succeededIds.add(event.eventId);
      } catch (e, s) {
        coordinator.rollbackLocalDelete(event.eventId);
        if (mounted) {
          setState(() {});
          ErrorReporter(
            context,
            'Error while redacting event',
          ).onErrorCallback(e, s);
        }
      }
    }

    if (optimisticPreviewEventId != null &&
        optimisticPreviewTargetId != null &&
        !succeededIds.contains(optimisticPreviewTargetId)) {
      RoomPreviewFallback.clear(
        room,
        redactedEventId: optimisticPreviewEventId,
      );
    }

    // Если удалённое сообщение было закреплено — снимаем закреп, чтобы в шапке
    // чата не оставался след удалённого сообщения.
    if (succeededIds.isNotEmpty &&
        room.canChangeStateEvent(EventTypes.RoomPinnedEvents)) {
      final currentPinned = room.pinnedEventIds;
      if (currentPinned.any(succeededIds.contains)) {
        final nextPinned = currentPinned
            .where((id) => !succeededIds.contains(id))
            .toList();
        unawaited(room.setPinnedEvents(nextPinned).catchError((_) => ''));
      }
    }
  }

  String? _findNextOlderVisibleId(
    List<Event> rawEvents,
    String eventId, {
    Set<String> excludedIds = const {},
  }) {
    final idx = rawEvents.indexWhere((e) => e.eventId == eventId);
    if (idx == -1) return null;
    for (var i = idx + 1; i < rawEvents.length; i++) {
      final candidate = rawEvents[i];
      if (excludedIds.contains(candidate.eventId)) continue;
      if (!candidate.redacted && candidate.isVisibleInGui) {
        return candidate.eventId;
      }
    }
    return null;
  }

  void _syncPreviewFallbackIfNeeded(Timeline observed) {
    final rawLast = room.lastEvent;
    if (rawLast == null || previewEventFrom([rawLast]) != null) return;
    final visible = observed.events.filterByVisibleInGui();
    final picked = previewEventFrom(visible);
    RoomPreviewFallback.record(
      room,
      redactedEventId: rawLast.eventId,
      fallback: picked?.getDisplayEvent(observed),
    );
  }

  /// Перехватывает удаление сообщения до перерисовки кадра (`Timeline.onChange`
  /// вызывается синхронно после `setRedactionEvent`, пока `RepaintBoundary`
  /// ещё хранит пиксели пузыря) и запускает рассыпание и откат превью.
  void _onTimelineEventChanged(Timeline observed, int index) {
    if (!mounted || index < 0 || index >= observed.events.length) return;
    final event = observed.events[index];
    if (!event.redacted) return;

    final coordinator = MessageDissolveCoordinator.maybeOf(this);
    coordinator?.markSyncedRedaction(event.eventId);

    if (room.lastEvent?.eventId == event.eventId) {
      final visible = observed.events.filterByVisibleInGui();
      final picked = previewEventFrom(visible);
      RoomPreviewFallback.record(
        room,
        redactedEventId: event.eventId,
        fallback: picked?.getDisplayEvent(observed),
      );
    }

    selectedEvents.removeWhere((e) => e.eventId == event.eventId);

    if (MediaQuery.disableAnimationsOf(context)) return;
    final activeCoordinator = MessageDissolveCoordinator.forController(this);
    if (activeCoordinator.wasRedactionHandled(event.eventId)) return;

    final ownMessage =
        event.displayAuthorId == room.client.userID && !isChannelPost(event);
    final theme = Theme.of(context);
    final data = DissolvingMessageData.captureFromBubbleKey(
      event: event,
      bubbleKey: bubbleKeyOf(event.eventId),
      ownMessage: ownMessage,
      devicePixelRatio: MediaQuery.devicePixelRatioOf(context),
      fallbackColor: ownMessage
          ? theme.bubbleColor
          : theme.colorScheme.surfaceContainerHigh,
      nextOlderEventId: _findNextOlderVisibleId(observed.events, event.eventId),
    );
    if (data != null) {
      activeCoordinator.startRemoteDissolve(data);
    }
  }

  void finishDissolving(String eventId) {
    final coordinator = MessageDissolveCoordinator.maybeOf(this);
    if (coordinator == null) return;
    if (coordinator.finishDissolving(eventId) && mounted) {
      setState(() {});
    }
  }

  List<Client?> get currentRoomBundle {
    // Без `!`: геттер бандла возвращает список всегда, а элемент списка типизован
    // как `Client?` — `c!` падал бы на первом же null. Оба падения видел прод
    // (GlitchTip 1918: красный экран при построении меню сообщения).
    final clients = List<Client?>.from(Matrix.of(context).currentBundle);
    clients.removeWhere((c) => c?.getRoomById(roomId) == null);
    return clients;
  }

  bool get canRedactSelectedEvents {
    if (isArchived) return false;
    // Единый предикат с одиночным меню: `canRedactEvent` уже несёт гейт канала
    // (только реальное redact-право) и room-filtered bundle-грант для чатов.
    return selectedEvents.every(canRedactEvent);
  }

  bool get canPinSelectedEvents {
    if (isArchived ||
        !room.canChangeStateEvent(EventTypes.RoomPinnedEvents) ||
        selectedEvents.length != 1 ||
        !selectedEvents.single.status.isSent ||
        activeThreadId != null) {
      return false;
    }
    return true;
  }

  bool get canEditSelectedEvents {
    if (isArchived ||
        selectedEvents.length != 1 ||
        !selectedEvents.first.status.isSent) {
      return false;
    }
    return currentRoomBundle.any(
      (cl) => selectedEvents.first.senderId == cl!.userID,
    );
  }

  void forwardEventsAction() async {
    // Гейт в самом методе, а не только на кнопке (см. copyEventsAction).
    if (room.isContentProtected) return;
    if (selectionHasProtectedWidget) return;
    if (_blockedByUpdate()) return;
    if (selectedEvents.isEmpty) return;
    final timeline = this.timeline;
    if (timeline == null) return;

    // Помечаем каждое пересланное как forwarded (LABA-1991) той же трубой, что и
    // одиночная пересылка. Галерейные события разворачиваются в ВЕСЬ альбом с
    // новым id/reindex/n=факт (иначе получатель ловит вечные фантом-спиннеры).
    final contents = await buildForwardedContentsForEvents(
      room.client,
      timeline,
      List<Event>.from(selectedEvents),
    );
    if (!mounted) return; // fetchSenderUser — сетевой await, виджет мог уйти
    final items = contents.map(ContentShareItem.new).toList();

    await showScaffoldDialog(
      context: context,
      builder: (context) => ShareScaffoldDialog(items: items),
    );
    if (!mounted) return;
    setState(() => selectedEvents.clear());
  }

  /// Для медиа повтор берёт байты из in-memory `room.pendingSendFiles[txid]`
  /// (`pending_send_echo.dart`). Если их нет (перезапуск приложения очистил
  /// память), `sendAgain` SDK вызывает `cancelSend` и УДАЛЯЕТ сообщение
  /// вместо повторной отправки (LABA-2239). Общий страж для ВСЕХ точек «отправить
  /// повторно» (панель выделения и контекстное меню): показывает тост и
  /// возвращает true — вызвавший НЕ должен звать `sendAgain`, а оставить событие
  /// в ошибке.
  bool _warnIfUnresendableMissingMedia(Event event) {
    if (!event.isUnresendableMissingMedia) return false;
    showAppToast(
      context,
      L10n.of(context).fileNoLongerAvailableToResend,
      tone: AppToastTone.error,
    );
    return true;
  }

  Future<void> sendAgainAction() async {
    if (_blockedByUpdate()) return;
    final event = selectedEvents.first;
    if (event.status.isError) {
      // После перезапуска байты в кэше SDK: поднять до проверки «недоступен».
      await restorePendingBytes(event);
      if (!mounted) return;
      if (_warnIfUnresendableMissingMedia(event)) {
        setState(() => selectedEvents.clear());
        return;
      }
      // Общая точка повтора: сброс устаревшего класса ошибки (D-3),
      // анти-дабл-тап и владение серии отправки альбома.
      FailedMediaResender.resend(event);
    }
    final allEditEvents = event
        .aggregatedEvents(timeline!, RelationshipTypes.edit)
        .where((e) => e.status.isError);
    for (final e in allEditEvents) {
      e.sendAgain();
    }
    setState(() => selectedEvents.clear());
  }

  void replyAction({Event? replyTo}) {
    if (_blockedByUpdate()) return;
    setState(() {
      replyEvent = replyTo ?? selectedEvents.first;
      selectedEvents.clear();
    });
    _persistReplyDraft();
    inputFocus.requestFocus();
  }

  static const int _maxScrollToEventRetries = 2;

  /// eventId строки ленты, в которой показано событие: скрытый член альбома
  /// своей строки не имеет — его рисует anchor. Ленты нет (перезагрузка
  /// упала) — сам [eventId].
  String _rowIdOf(String eventId) {
    final events = timeline?.events;
    if (events == null) return eventId;
    return galleryAnchorMap(
          events.filterByVisibleInGui(threadId: activeThreadId),
        )[eventId] ??
        eventId;
  }

  Future<void> scrollToEventId(
    String eventId, {
    bool highlightEvent = true,
    int retryDepth = 0,
  }) async {
    final isAlive = _activeOpeningScrollGuard;
    if (isAlive != null && !isAlive()) return;
    // GlitchTip #2088: сюда приходят после долгих await (диалог закрепов на
    // медленной сети), когда лента перезагружается или чат уже закрыт —
    // dispose обнуляет timeline. Ждём текущую загрузку; ленты нет — выходим.
    // Ошибку загрузки уже показал _tryLoadTimeline — здесь не пробрасываем.
    if (timeline == null) {
      try {
        await loadTimelineFuture;
      } catch (_) {
        return;
      }
      if (timeline == null) return;
    }
    // Ниже setState: чат мог закрыться или позиционирование могло быть отменено.
    if (!mounted || (isAlive != null && !isAlive())) return;
    _cancelReadFragmentLoad();
    final foundEvent = timeline!.events.firstWhereOrNull(
      (event) => event.eventId == eventId,
    );

    final eventIndex = foundEvent == null
        ? -1
        : scrollTargetIndex(
            timeline!.events,
            eventId,
            threadId: activeThreadId,
          );

    if (eventIndex == -1) {
      if (retryDepth >= _maxScrollToEventRetries) {
        Logs().w(
          'scrollToEventId: событие $eventId не найдено после '
          '$retryDepth перезагрузок timeline, прекращаю попытки',
        );
        return;
      }
      timeline?.cancelSubscriptions();
      setState(() {
        timeline = null;
        _scrolledUp = false;
        loadTimelineFuture =
            _getTimeline(
              eventContextId: eventId,
              contextIsReadPosition: eventId == readMarkerEventId,
              isAlive: isAlive,
            ).onError(
              ErrorReporter(
                context,
                'Unable to load timeline after scroll to ID',
              ).onErrorCallback,
            );
      });
      await loadTimelineFuture;
      if (!mounted || (isAlive != null && !isAlive())) return;
      // Повтор — после кадра с новым таймлайном; ждём его, чтобы вызывающий
      // (позиционирование на сепараторе) увидел конец всей цепочки.
      final retried = Completer<void>();
      WidgetsBinding.instance.addPostFrameCallback((timeStamp) {
        if (!mounted || (isAlive != null && !isAlive())) {
          retried.complete();
          return;
        }
        final prevGuard = _activeOpeningScrollGuard;
        if (isAlive != null) _activeOpeningScrollGuard = isAlive;
        retried.complete(
          scrollToEventId(
            eventId,
            highlightEvent: highlightEvent,
            retryDepth: retryDepth + 1,
          ).whenComplete(() {
            if (isAlive != null &&
                identical(_activeOpeningScrollGuard, isAlive)) {
              _activeOpeningScrollGuard = prevGuard;
            }
          }),
        );
      });
      return retried.future;
    }
    if (isAlive != null && !isAlive()) return;
    if (highlightEvent) {
      setState(() {
        scrollToEventIdMarker = _rowIdOf(eventId);
      });
    }
    // При первичном открытии на отсечке (`isAlive != null && !highlightEvent`)
    // позиционируемся безанимационно (instantJumpToEventRow) вместо долгого
    // анимированного scrollToIndex — пользователь сразу получает целевую
    // позицию без скролла от конца чата (LABA-3364). Reply/pin навигация
    // (`highlightEvent == true`) сохраняет плавный scrollToIndex.
    if (isAlive != null && !highlightEvent) {
      final jumped = await instantJumpToEventRow(
        scrollController,
        rowId: _rowIdOf(eventId),
        targetIndex: eventIndex,
        isAlive: () => mounted && isAlive(),
      );
      if (!mounted || !isAlive()) return;
      if (!jumped) {
        await scrollController.scrollToIndex(
          eventIndex,
          duration: const Duration(milliseconds: 1),
          preferPosition: AutoScrollPosition.middle,
        );
      }
    } else {
      await scrollController.scrollToIndex(
        eventIndex,
        duration: LizaThemes.animationDuration,
        preferPosition: AutoScrollPosition.middle,
      );
    }
    if (!mounted || (isAlive != null && !isAlive())) return;
    _updateScrollController();
  }

  /// Стабилизирует положение ленты в живом конце (`pixels == 0`) после
  /// `scrollDown()`, дожидаясь перекладки layout (до 3 кадров при переменной
  /// высоте пузырей), и только затем отправляет квитанцию по актуальной
  /// геометрии (P0-2/P0-3/R05/R06/R23).
  Future<void> _settleScrollDownToBottom({
    required int posEpoch,
    required bool Function() stillActive,
    required Timeline? expectedTimeline,
  }) async {
    _scrollDownPending = true;
    var settledAtBottom = false;
    try {
      if (scrollController.hasClients) {
        scrollController.jumpTo(0);
      }
      for (var attempt = 0; attempt < 3; attempt++) {
        await WidgetsBinding.instance.endOfFrame;
        if (!stillActive() ||
            !identical(timeline, expectedTimeline) ||
            !scrollController.hasClients) {
          return;
        }
        final position = scrollController.position;
        if (!position.hasContentDimensions) continue;
        if (position.pixels > 0.5) {
          scrollController.jumpTo(0);
          continue;
        }
        settledAtBottom = true;
        break;
      }
      // P1.3: после последнего корректирующего jumpTo(0) обязательно ждём кадр
      // перекладки layout, и только при подтверждённом pixels <= 1.0 разрешаем
      // отправку квитанции по свежей геометрии.
      if (!settledAtBottom) {
        await WidgetsBinding.instance.endOfFrame;
        if (!stillActive() ||
            !identical(timeline, expectedTimeline) ||
            !scrollController.hasClients) {
          return;
        }
        final position = scrollController.position;
        settledAtBottom =
            position.hasContentDimensions && position.pixels <= 1.0;
      }
    } finally {
      if (_positioningEpoch == posEpoch) {
        _scrollDownPending = false;
      }
    }
    if (!stillActive() || !identical(timeline, expectedTimeline)) return;
    if (!settledAtBottom) {
      _updateScrollController();
      return;
    }
    if (_scrolledUp && _newestMessagesVisible) {
      setState(() => _scrolledUp = false);
    }
    setReadMarker();
    _latchDotNewest();
  }

  void scrollDown() async {
    final epoch = ++_openingEpoch;
    final posEpoch = ++_positioningEpoch;
    final capturedClient = room.client;
    final capturedUserId = capturedClient.userID;
    _openPositioningPending = false;
    _openPositioningFailed = false;
    _hideListDuringOpenPositioning = false;
    _futureAnchorPending = false;
    _futureInsertAnchor = null;
    _cancelReadFragmentLoad();
    bool stillActive() =>
        mounted &&
        _openingEpoch == epoch &&
        _positioningEpoch == posEpoch &&
        capturedClient.userID == capturedUserId;
    // `timeline == null` — лента грузится/перезагружается (сюда доходит
    // post-frame прыжок из updateView, если между microtask и кадром
    // scrollToEventId обнулил таймлайн). Перезагружать нечего — только прыжок.
    if (timeline?.allowNewEvent == false) {
      timeline?.cancelSubscriptions();
      setState(() {
        timeline = null;
        _scrolledUp = false;
        loadTimelineFuture =
            _getTimeline(
              isAlive: stillActive,
            ).onError(
              ErrorReporter(
                context,
                'Unable to load timeline after scroll down',
              ).onErrorCallback,
            );
      });
      await loadTimelineFuture;
      if (!stillActive()) {
        return;
      }
      final reloadedTimeline = timeline;
      await _settleScrollDownToBottom(
        posEpoch: posEpoch,
        stillActive: stillActive,
        expectedTimeline: reloadedTimeline,
      );
      return;
    }
    // Лента живёт в FutureBuilder: echo/шаринг могут прилететь до её монтирования.
    if (!scrollController.hasClients) return;
    if (_scrolledUp) setState(() => _scrolledUp = false);
    await _settleScrollDownToBottom(
      posEpoch: posEpoch,
      stillActive: stillActive,
      expectedTimeline: timeline,
    );
  }

  void onEmojiSelected(dynamic _, Emoji? emoji) {
    typeEmoji(emoji);
    onInputBarChanged(sendController.text);
  }

  EmojiHistoryStore emojiHistoryFor(EmojiUsage usage) => EmojiHistoryStore(
    Matrix.of(context).store,
    room.client.userID ?? '',
    usage,
    client: room.client,
  );

  void typeEmoji(Emoji? emoji) {
    if (emoji == null) return;
    sendController.value = insertEmojiIntoText(
      sendController.text,
      sendController.selection,
      emoji.emoji,
    );
    unawaited(emojiHistoryFor(EmojiUsage.text).record(emoji.emoji));
  }

  /// Вставка эмодзи в текст композера с нормализацией каретки.
  ///
  /// Вынесено публичной статикой ради стража
  /// `ledger:RL-composer-emoji-picker-toggle` (AC-3): нефокусированный/свежий
  /// `TextEditingController` имеет `selection.collapsed(offset:-1)`
  /// (`start==end==baseOffset==-1`). Наивный `replaceRange(-1,-1)` на непустом
  /// тексте бросил бы `RangeError`, а `baseOffset+len` поставил бы курсор ВНУТРЬ
  /// вставленного эмодзи. Кнопка эмодзи на ПК/веб открывает пикер на поле, где
  /// каретки может не быть (autofocus без клика, восстановленный reply-черновик),
  /// поэтому нормализуем: нет валидной каретки — вставляем в конец текста.
  static TextEditingValue insertEmojiIntoText(
    String text,
    TextSelection selection,
    String emoji,
  ) {
    final hasCaret = selection.start >= 0 && selection.end >= 0;
    final start = hasCaret ? selection.start : text.length;
    final end = hasCaret ? selection.end : text.length;
    final newText = text.isEmpty ? emoji : text.replaceRange(start, end, emoji);
    return TextEditingValue(
      text: newText,
      selection: TextSelection.collapsed(
        // UTF-8 combined emoji может иметь length > 1 — курсор ставим ЗА него.
        offset: start + emoji.length,
      ),
    );
  }

  void emojiPickerBackspace() {
    sendController
      ..text = sendController.text.characters.skipLast(1).toString()
      ..selection = TextSelection.fromPosition(
        TextPosition(offset: sendController.text.length),
      );
  }

  void clearSelectedEvents() => setState(() {
    selectedEvents.clear();
    showEmojiPicker = false;
  });

  void clearSingleSelectedEvent() {
    if (selectedEvents.length <= 1) {
      clearSelectedEvents();
    }
  }

  void editSelectedEventAction() {
    if (_blockedByUpdate()) return;
    editEventAction(selectedEvents.first);
    setState(() => selectedEvents.clear());
  }

  void editEventAction(Event event) {
    if (_blockedByUpdate()) return;
    final client = currentRoomBundle.firstWhere(
      (cl) => event.senderId == cl!.userID,
      orElse: () => null,
    );
    if (client == null) {
      return;
    }
    setSendingClient(client);
    setState(() {
      pendingText = sendController.text;
      pendingSpans = sendController.spans;
      editEvent = event;
      // INV-E12: только getDisplayEvent — он подменяет content на m.new_content,
      // где SDK-префикса «* » ещё нет (иначе повторная правка тянула бы его в
      // поле и сдвигала все спаны на два символа).
      final displayEvent = event.getDisplayEvent(timeline!);
      final editBody = displayEvent.fileEditBody;
      final isMedia = displayEvent.isMediaEvent;
      final plainFallback =
          editBody ??
          (isMedia
              ? ''
              : lizaBodyWithSender(
                  displayEvent,
                  MatrixLocals(L10n.of(context)),
                  withSenderNamePrefix: false,
                  hideReply: true,
                ));
      // Восстанавливаем явное форматирование правки (снятие INV-11): текст и
      // спаны разбираются из formatted_body одним проходом, но принимаются лишь
      // при посимвольном совпадении с плоским телом — иначе всё как раньше.
      final prefill = resolveEditPrefill(
        plainFallback: plainFallback,
        format: displayEvent.content['format'] as String?,
        formattedBody: displayEvent.content['formatted_body'] as String?,
        isMedia: isMedia,
      );
      sendController.text = prefill.text;
      // Порядок обязателен: `set value` диффует старые спаны на новый текст,
      // поэтому спаны (в т.ч. ПУСТЫЕ — сброс) ставим строго после текста.
      sendController.setSpans(prefill.spans, prefill.text.length);
    });
    inputFocus.requestFocus();
  }

  // === Контекстное меню в стиле Liza: действия над ОДНИМ сообщением ===
  //
  // Long-press (mobile) / правый клик (desktop) открывает единый заякоренный
  // поповер (`message_context_menu.dart`) с рядом реакций сверху и вертикальным
  // списком действий. Ядро каждого действия — функция от [Event]; поповер НЕ
  // пишет в [selectedEvents] (иначе мерцает select-mode chrome). Мультивыбор
  // (нижняя панель + перекраска AppBar) остаётся, но входится только пунктом
  // «Выбрать» → [onSelectMessage].

  // Стабильные ключи RepaintBoundary пузырей — чтобы синхронно снять снимок
  // пузыря для «вылетающей» анимации поповера.
  final Map<String, GlobalKey> _bubbleKeys = {};

  GlobalKey bubbleKeyOf(String eventId) =>
      _bubbleKeys.putIfAbsent(eventId, GlobalKey.new);

  Route<void>? _messageContextMenuRoute;

  /// Поповер живёт на корневом навигаторе и переживает закрытие чата (уход в
  /// фон с Low memory, смена маршрута) — следующая его перестройка звала
  /// методы задиспоженного контроллера (GlitchTip #1918). Снимаем после кадра:
  /// во время dispose дерево заблокировано, правка Navigator здесь запрещена.
  void _closeMessageContextMenu() {
    final route = _messageContextMenuRoute;
    _messageContextMenuRoute = null;
    if (route == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (route.isActive) route.navigator?.removeRoute(route);
    });
  }

  void onMessageContextMenu(Event event) {
    if (event.redacted) return;
    final timeline = this.timeline;
    if (timeline == null) return;
    final renderObject = bubbleKeyOf(
      event.eventId,
    ).currentContext?.findRenderObject();
    // size.isEmpty — пузырь ещё без layout в этом кадре: снимок 0×0 дал бы
    // деление 0/0 в раскладке поповера.
    if (renderObject is! RenderRepaintBoundary || renderObject.size.isEmpty) {
      return;
    }
    final snapshot = renderObject.toImageSync(
      pixelRatio: snapshotPixelRatio(
        renderObject.size,
        MediaQuery.devicePixelRatioOf(context),
      ),
    );
    final bubbleRect =
        renderObject.localToGlobal(Offset.zero) & renderObject.size;
    _messageContextMenuRoute = showMessageContextMenu(
      controller: this,
      event: event,
      timeline: timeline,
      snapshot: snapshot,
      bubbleRect: bubbleRect,
      ownMessage: event.senderId == room.client.userID,
    );
  }

  bool canEditEvent(Event event) =>
      !isArchived &&
      !isFluidPageEvent(event) &&
      event.status.isSent &&
      currentRoomBundle.any((cl) => event.senderId == cl?.userID);

  bool canRedactEvent(Event event) {
    if (isArchived || !event.status.isSent) return false;
    // В канале удалять пост может только тот, у кого реальное право: свой
    // активный аккаунт (SDK `event.canRedact`) либо redact-PL модератора. Здесь
    // НЕ добираем bundle-грант «пост отправлен другим аккаунтом моего бандла»:
    // у мультиаккаунт-бандла, владеющего админ-аккаунтом канала, `_redactEvents`
    // дослал бы редакцию ОТ ИМЕНИ админа → «обычный» аккаунт реально удалял бы
    // пост. Реальному отдельному подписчику (PL=0) сервер и так отвечает 403.
    // В обычных чатах bundle-грант (удалить своё сообщение с другого аккаунта)
    // сохраняем. [[RL-channel-no-delete-others-post-nonmod]]
    if (room.isChannel) return event.canRedact;
    return event.canRedact ||
        currentRoomBundle.any((cl) => event.senderId == cl?.userID);
  }

  bool canPinEvent(Event event) =>
      !isArchived &&
      room.canChangeStateEvent(EventTypes.RoomPinnedEvents) &&
      event.status.isSent &&
      activeThreadId == null;

  bool canSaveEvent(Event event) => {
    MessageTypes.Video,
    MessageTypes.Image,
    MessageTypes.Sticker,
    MessageTypes.Audio,
    MessageTypes.File,
  }.contains(event.messageType);

  void replyToEvent(Event event) {
    if (_blockedByUpdate()) return;
    setState(() => replyEvent = event);
    _persistReplyDraft();
    inputFocus.requestFocus();
  }

  void copyEvent(Event event) {
    // Гейт в самом методе, а не только на пункте меню (см. copyEventsAction).
    if (room.isContentProtected) return;
    if (isProtectedTgWidget(event)) return;
    final timeline = this.timeline;
    if (timeline == null) return;
    unawaited(
      copyTextToClipboard(
        copyTextForEvent(
          event.getDisplayEvent(timeline),
          MatrixLocals(L10n.of(context)),
        ),
      ),
    );
  }

  /// Кладёт в буфер ФРАГМЕНТ, выделенный пользователем в живом слое поповера
  /// (`SelectableTextOverlay`), — а не всё событие. Жалоба 2026-09-08:
  /// «копирую фразу — копируется всё сообщение целиком».
  void copySelectedText(String text) {
    // Гейт в самом методе, а не только на пункте меню (см. copyEventsAction):
    // это новая точка выноса контента наружу.
    if (room.isContentProtected) return;
    if (text.isEmpty) return;
    unawaited(copyTextToClipboard(text));
  }

  void saveEvent(Event event) {
    // Гейт в самом методе, а не только на пункте меню (см. copyEventsAction).
    if (room.isContentProtected) return;
    event.saveFile(context);
  }

  /// Можно ли скопировать медиа события в системный буфер обмена как картинку.
  ///
  /// Только растровые изображения/стикеры — единственное, что осмысленно ложится
  /// в image-буфер и вставляется картинкой в другое приложение (Liza «Copy
  /// Media»). Видео/аудио/файлы копировать «как медиа» нельзя — для них есть
  /// «Сохранить файл». Web/Linux исключены: `Pasteboard.writeImage` там не
  /// поддержан (Linux — тихий no-op в плагине; web — квирки Clipboard API с
  /// протухающим жестом после await загрузки).
  bool canCopyMedia(Event event) => canCopyMediaDecision(
    messageType: event.messageType,
    isSent: event.status.isSent,
    redacted: event.redacted,
    platformSupportsImageClipboard:
        !PlatformInfos.isWeb && !PlatformInfos.isLinux,
  );

  /// Скачивает (из SDK-кэша или сети) и расшифровывает вложение, кладёт байты
  /// картинки в системный буфер обмена. Прогресс-диалог — оригинал мог быть ещё
  /// не скачан (пользователь видел только превью). Мессенджер/локализацию берём
  /// ДО await — контекст поповера к этому моменту уже закрыт.
  Future<void> copyMediaEvent(Event event) async {
    // Гейт в самом методе, а не только на пункте меню (см. copyEventsAction).
    if (room.isContentProtected) return;
    final l10n = L10n.of(context);
    final toast = AppToastMessenger.of(context);
    final overlay = toast.overlay;
    final result = await event.downloadWithProgress(context);
    final file = result.result;
    if (file == null) return; // ошибка уже показана диалогом
    try {
      await Pasteboard.writeImage(file.bytes);
    } catch (e, s) {
      Logs().w('Failed to copy image to clipboard', e, s);
      toast.show(l10n.oopsSomethingWentWrong, tone: AppToastTone.error);
      return;
    }
    if (mounted) {
      showCopyToast(context, l10n.imageCopiedToClipboard, overlay: overlay);
    } else if (overlay != null && overlay.mounted) {
      showCopyToast(
        overlay.context,
        l10n.imageCopiedToClipboard,
        overlay: overlay,
      );
    }
  }

  Future<void> forwardEvent(Event event) async {
    if (isProtectedTgWidget(event)) return;
    if (_blockedByUpdate()) return;
    final timeline = this.timeline;
    if (timeline == null) return;
    // Помечаем как пересланное (LABA-1991) единой трубой, общей со всеми путями
    // форварда. Форвард якоря-галереи разворачивает ВЕСЬ альбом (новый id,
    // reindex, n=факт), иначе получатель видит вечные фантом-спиннеры.
    final contents = await buildForwardedContentsForEvents(
      room.client,
      timeline,
      [event],
    );
    if (!mounted) return; // fetchSenderUser — сетевой await, виджет мог уйти
    await showScaffoldDialog(
      context: context,
      builder: (context) => ShareScaffoldDialog(
        items: contents.map(ContentShareItem.new).toList(),
      ),
    );
  }

  Future<void> redactEvent(Event event) async {
    if (_blockedByUpdate()) return;
    await _redactEvents([event]);
  }

  // Не голый `cancelSend`: без флага отмены серия отправки дошлёт файл после
  // паузы сети, и удалённое сообщение воскреснет (LABA-2622).
  void deleteLocalEvent(Event event) => cancelPendingSend(event);

  Future<void> resendEvent(Event event) async {
    if (_blockedByUpdate()) return;
    if (event.status.isError) await restorePendingBytes(event);
    if (!mounted) return;
    if (_warnIfUnresendableMissingMedia(event)) return;
    if (event.status.isError) FailedMediaResender.resend(event);
    final timeline = this.timeline;
    if (timeline == null) return;
    for (final editEvent
        in event
            .aggregatedEvents(timeline, RelationshipTypes.edit)
            .where((e) => e.status.isError)) {
      editEvent.sendAgain();
    }
  }

  void togglePinEvent(Event event) {
    if (_blockedByUpdate()) return;
    final pinnedEventIds = room.pinnedEventIds;
    if (pinnedEventIds.contains(event.eventId)) {
      pinnedEventIds.removeWhere((id) => id == event.eventId);
    } else {
      pinnedEventIds.add(event.eventId);
    }
    showFutureLoadingDialog(
      context: context,
      future: () => room.setPinnedEvents(pinnedEventIds),
    );
  }

  /// Возвращает `true`, если жалоба отправлена (не отменена) — вызывающий из
  /// мультивыбора по этому флагу решает, сбрасывать ли выделение.
  Future<bool> reportEvent(Event event) async {
    // Степень оскорбительности (`score`) убрана из спецификации жалоб, и
    // matrix 8.1 её больше не принимает — спрашиваем только причину.
    final reason = await showTextInputDialog(
      context: context,
      title: L10n.of(context).whyDoYouWantToReportThis,
      okLabel: L10n.of(context).ok,
      cancelLabel: L10n.of(context).cancel,
      hintText: L10n.of(context).reason,
    );
    if (reason == null || reason.isEmpty) return false;
    final result = await showFutureLoadingDialog(
      context: context,
      future: () => Matrix.of(
        context,
      ).client.reportEvent(event.roomId!, event.eventId, reason: reason),
    );
    if (result.error != null) return false;
    if (!mounted) return false;
    showAppToast(
      context,
      L10n.of(context).contentHasBeenReported,
      tone: AppToastTone.success,
    );
    return true;
  }

  /// Уже отправленные текущим пользователем реакции на [event] — для дедупа в
  /// ряду быстрых реакций поповера (повторный тап снимает реакцию).
  Set<String> sentReactionsOf(Event event) {
    final timeline = this.timeline;
    if (timeline == null) return {};
    return event
        .aggregatedEvents(timeline, RelationshipTypes.reaction)
        .where(
          (e) => e.senderId == room.client.userID && e.type == 'm.reaction',
        )
        .map(
          (e) => e.content
              .tryGetMap<String, Object?>('m.relates_to')
              ?.tryGet<String>('key'),
        )
        .whereType<String>()
        .toSet();
  }

  void toggleReaction(Event event, String emoji) {
    if (_blockedByUpdate()) return;
    if (!identical(event.room.client, room.client)) return;
    final timeline = this.timeline;
    if (timeline == null) return;
    if (_openPositioningPending) {
      _leaveOpeningToUser();
    }
    HumanInputTracker.mark(roomId);
    final existing = event
        .aggregatedEvents(timeline, RelationshipTypes.reaction)
        .firstWhereOrNull(
          (e) =>
              e.senderId == room.client.userID &&
              e.type == 'm.reaction' &&
              e.content
                      .tryGetMap<String, Object?>('m.relates_to')
                      ?.tryGet<String>('key') ==
                  emoji,
        );
    if (existing != null) {
      // На старых каналах порог m.room.redaction наследует
      // events_default: 100 — сервер вернёт M_FORBIDDEN. Молча не трогаем
      // реакцию, вместо того чтобы показывать «Нет прав доступа».
      if (!event.room.canRedactOwnReaction) return;
      existing.redactEvent();
    } else {
      if (!event.room.canSendReaction) return;
      // Захватываем аккаунт до отправки: во время await пользователь может
      // переключиться на другой. Снятие реакции сюда не попадает.
      final history = EmojiHistoryStore(
        Matrix.of(context).store,
        event.room.client.userID ?? '',
        EmojiUsage.reaction,
        client: event.room.client,
      );
      unawaited(
        event.room
            .sendReaction(event.eventId, emoji)
            .then((eventId) async {
              if (eventId != null) await history.record(emoji);
            })
            .catchError((Object error, StackTrace stack) {
              Logs().w('Не удалось добавить реакцию', error, stack);
            }),
      );
    }
  }

  void goToNewRoomAction() async {
    final result = await showFutureLoadingDialog(
      context: context,
      future: () async {
        final users = await room.requestParticipants(
          [Membership.join, Membership.leave],
          true,
          false,
        );
        users.sort((a, b) => a.powerLevel.level.compareTo(b.powerLevel.level));
        final via = users
            .map((user) => user.id.domain)
            .whereType<String>()
            .toSet()
            .take(10)
            .toList();
        return room.client.joinRoom(
          room
              .getState(EventTypes.RoomTombstone)!
              .parsedTombstoneContent
              .replacementRoom,
          via: via,
        );
      },
    );
    if (result.error != null) return;
    if (!mounted) return;
    context.go('/rooms/${result.result!}');

    await showFutureLoadingDialog(context: context, future: room.leave);
  }

  void onSelectMessage(Event event) {
    if (!event.redacted) {
      if (selectedEvents.contains(event)) {
        setState(() => selectedEvents.remove(event));
      } else {
        setState(() => selectedEvents.add(event));
      }
      selectedEvents.sort(
        (a, b) => a.originServerTs.compareTo(b.originServerTs),
      );
    }
  }

  int? findChildIndexCallback(Key key, Map<String, int> thisEventsKeyMap) {
    // this method is called very often. As such, it has to be optimized for speed.
    if (key is! ValueKey) {
      return null;
    }
    final eventId = key.value;
    if (eventId is! String) {
      return null;
    }
    // first fetch the last index the event was at
    final index = thisEventsKeyMap[eventId];
    if (index == null) {
      return null;
    }
    // we need to +1 as 0 is the typing thing at the bottom
    return index + 1;
  }

  void onInputBarSubmitted(String _) {
    send();
    FocusScope.of(context).requestFocus(inputFocus);
  }

  void onAddPopupMenuButtonSelected(AddPopupMenuActions choice) {
    room.client.getConfig();

    switch (choice) {
      case AddPopupMenuActions.gallery:
        openGalleryAction();
        return;
      case AddPopupMenuActions.camera:
        openCameraAction();
        return;
      case AddPopupMenuActions.file:
        sendFileSourceAction();
        return;
      case AddPopupMenuActions.poll:
        showAdaptiveBottomSheet(
          context: context,
          builder: (context) => StartPollBottomSheet(
            room: room,
            alwaysDisclosed: isNewsBotDm(room),
          ),
        );
        return;
      case AddPopupMenuActions.location:
        sendLocationAction();
        return;
      case AddPopupMenuActions.createMiniApp:
        // Команда боту BotFather: он отвечает карточкой «Внешний mini App».
        // parseCommands: false — шлём «/newapp» текстом, не как Matrix-команду.
        room.sendTextEvent('/newapp', parseCommands: false);
        return;
    }
  }

  void unpinEvent(String eventId) async {
    if (_blockedByUpdate()) return;
    final response = await showOkCancelAlertDialog(
      context: context,
      title: L10n.of(context).unpin,
      message: L10n.of(context).confirmEventUnpin,
      okLabel: L10n.of(context).unpin,
      cancelLabel: L10n.of(context).cancel,
    );
    if (response == OkCancelResult.ok) {
      final events = room.pinnedEventIds
        ..removeWhere((oldEvent) => oldEvent == eventId);
      showFutureLoadingDialog(
        context: context,
        future: () => room.setPinnedEvents(events),
      );
    }
  }

  void pinEvent() {
    if (_blockedByUpdate()) return;
    final pinnedEventIds = room.pinnedEventIds;
    final selectedEventIds = selectedEvents.map((e) => e.eventId).toSet();
    final unpin =
        selectedEventIds.length == 1 &&
        pinnedEventIds.contains(selectedEventIds.single);
    if (unpin) {
      pinnedEventIds.removeWhere(selectedEventIds.contains);
    } else {
      pinnedEventIds.addAll(selectedEventIds);
    }
    showFutureLoadingDialog(
      context: context,
      future: () => room.setPinnedEvents(pinnedEventIds),
    );
  }

  Timer? _storeInputTimeoutTimer;
  static const Duration _storeInputTimeout = Duration(milliseconds: 500);

  void _saveInputDraft() {
    if (editEvent != null) return;
    unawaited(
      _draft.save(
        widget.room,
        sendController.text,
        sendController.serializeSpans(),
      ),
    );
  }

  void onInputBarChanged(String text) {
    if (_inputTextIsEmpty != text.isEmpty) {
      setState(() {
        _inputTextIsEmpty = text.isEmpty;
      });
    }

    // Inline query остаётся приватным: даже URL внутри него не отправляется
    // сервису предпросмотра ссылок и не порождает typing-сигнал в комнате.
    final inlineInput = RegExp(r'^@[A-Za-z0-9_]{1,64}\s').hasMatch(text);
    _updateMessageLinkPreview(inlineInput ? '' : text);

    _storeInputTimeoutTimer?.cancel();
    _storeInputTimeoutTimer = Timer(_storeInputTimeout, _saveInputDraft);
    if (text.endsWith(' ') && Matrix.of(context).hasComplexBundles) {
      final clients = currentRoomBundle;
      for (final client in clients) {
        final prefix = client!.sendPrefix;
        if ((prefix.isNotEmpty) &&
            text.toLowerCase() == '${prefix.toLowerCase()} ') {
          setSendingClient(client);
          setState(() {
            sendController.clear();
          });
          return;
        }
      }
    }
    if (!inlineInput && AppSettings.sendTypingNotifications.value) {
      typingCoolDown?.cancel();
      typingCoolDown = Timer(const Duration(seconds: 2), () {
        typingCoolDown = null;
        currentlyTyping = false;
        if (WidgetsBinding.instance.lifecycleState ==
            AppLifecycleState.resumed) {
          // Typing — fire-and-forget; errno 9/60 после фона не должны
          // всплывать как unhandled.
          room.setTyping(false).catchError((_) {});
        }
      });
      typingTimeout ??= Timer(const Duration(seconds: 30), () {
        typingTimeout = null;
        currentlyTyping = false;
      });
      if (!currentlyTyping) {
        currentlyTyping = true;
        // Typing — fire-and-forget.
        room
            .setTyping(
              true,
              timeout: const Duration(seconds: 30).inMilliseconds,
            )
            .catchError((_) {});
      }
    }
  }

  bool _inputTextIsEmpty = true;

  bool get isArchived =>
      {Membership.leave, Membership.ban}.contains(room.membership);

  void showEventInfo([Event? event]) =>
      (event ?? selectedEvents.single).showInfoDialog(context);

  void onPhoneButtonTap() async {
    if (_blockedByUpdate()) return;
    // VoIP required Android SDK 21
    if (PlatformInfos.isAndroid) {
      DeviceInfoPlugin().androidInfo.then((value) {
        if (value.version.sdkInt < 21) {
          Navigator.pop(context);
          showOkAlertDialog(
            context: context,
            title: L10n.of(context).unsupportedAndroidVersion,
            message: L10n.of(context).unsupportedAndroidVersionLong,
            okLabel: L10n.of(context).close,
          );
        }
      });
    }
    final callType = await showModalActionPopup<CallType>(
      context: context,
      title: L10n.of(context).warning,
      message: L10n.of(context).videoCallsBetaWarning,
      cancelLabel: L10n.of(context).cancel,
      actions: [
        AdaptiveModalAction(
          label: L10n.of(context).voiceCall,
          icon: const Icon(Icons.phone_outlined),
          value: CallType.kVoice,
        ),
        AdaptiveModalAction(
          label: L10n.of(context).videoCall,
          icon: const Icon(Icons.video_call_outlined),
          value: CallType.kVideo,
        ),
      ],
    );
    if (callType == null) return;

    final voipPlugin = Matrix.of(context).voipPlugin;
    try {
      await voipPlugin!.inviteToCall(room, callType);
    } catch (e) {
      showAppToast(
        context,
        e.toLocalizedString(context),
        tone: AppToastTone.error,
      );
    }
  }

  void cancelReplyEventAction() {
    setState(() {
      if (editEvent != null) {
        sendController.text = pendingText;
        sendController.setSpans(pendingSpans, pendingText.length);
        pendingText = '';
        pendingSpans = const [];
      }
      replyEvent = null;
      editEvent = null;
    });
    _persistReplyDraft();
  }

  /// Пересчитать превью ссылки-на-сообщение по тексту композера.
  void _updateMessageLinkPreview(String text) {
    final link = MessageLink.firstFrom(text);
    if (link == null) {
      _dismissedLinkPreview = null;
      if (messageLinkPreview != null) {
        setState(() => messageLinkPreview = null);
      }
      return;
    }
    if (link != _dismissedLinkPreview) _dismissedLinkPreview = null;
    final next = link == _dismissedLinkPreview ? null : link;
    if (next != messageLinkPreview) {
      setState(() => messageLinkPreview = next);
    }
  }

  /// Крестик на превью: скрыть карточку, текст ссылки оставить (как в Liza).
  void cancelMessageLinkPreview() => setState(() {
    _dismissedLinkPreview = messageLinkPreview;
    messageLinkPreview = null;
  });

  late final ValueNotifier<bool> _displayChatDetailsColumn;

  void toggleDisplayChatDetailsColumn() async {
    await AppSettings.displayChatDetailsColumn.setItem(
      !_displayChatDetailsColumn.value,
    );
    _displayChatDetailsColumn.value = !_displayChatDetailsColumn.value;
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Row(
      children: [
        Expanded(child: ChatView(this)),
        ValueListenableBuilder(
          valueListenable: _displayChatDetailsColumn,
          builder: (context, displayChatDetailsColumn, _) =>
              !LizaThemes.isThreeColumnMode(context) ||
                  room.membership != Membership.join ||
                  !displayChatDetailsColumn
              ? const SizedBox(height: double.infinity, width: 0)
              : Container(
                  width: LizaThemes.columnWidth,
                  clipBehavior: Clip.hardEdge,
                  decoration: BoxDecoration(
                    border: Border(
                      left: BorderSide(width: 1, color: theme.dividerColor),
                    ),
                  ),
                  child: ChatDetails(
                    roomId: roomId,
                    embeddedCloseButton: IconButton(
                      icon: const Icon(Icons.close),
                      onPressed: toggleDisplayChatDetailsColumn,
                    ),
                  ),
                ),
        ),
      ],
    );
  }
}

/// Маршрут набранной `/`-команды (см. [ChatController.routeComposerCommand]):
/// текстом боту, исполнить Matrix-командой SDK или спросить пользователя.
enum ComposerCommandRoute { bot, matrix, unknown }

enum AddPopupMenuActions {
  gallery,
  camera,
  file,
  poll,
  location,
  createMiniApp,
}

enum _FileSource { files, gallery }

enum _CameraMode { photo, video }

/// Экран канала для читателя БЕЗ подписки: живая лента + «Подписаться».
///
/// Комната в `client.rooms` не регистрируется — иначе канал попал бы в список
/// чатов, что и было исходной жалобой пользователя.
///
/// Лента здесь намеренно примитивна (`ListTile` с текстом): полноценный рендер
/// через `Message`/`Timeline` — отдельная задача, сначала убеждаемся, что живой
/// хвост вообще доезжает до читателя.
class ChannelPeekPage extends StatefulWidget {
  const ChannelPeekPage({
    super.key,
    required this.roomId,
    this.eventId,
    this.roomBuilder,
  });

  final String roomId;

  /// Диплинк на конкретный пост канала: после подписки экран обязан открыться
  /// именно на нём, а не в хвосте ленты. `shareItems` намеренно нет — шарить в
  /// канал, где ты не участник, нельзя.
  final String? eventId;

  /// Подменяемый билдер открытой комнаты — используется только в host-тестах
  /// для проверки перехода `ChannelPeekPage -> ChatPageWithRoom` без запуска
  /// полного `ChatController`.
  @visibleForTesting
  final Widget Function(Room room, String? eventId)? roomBuilder;

  @override
  State<ChannelPeekPage> createState() => _ChannelPeekPageState();
}

class _ChannelPeekPageState extends State<ChannelPeekPage>
    with WidgetsBindingObserver {
  ChannelPeekSnapshot? _snapshot;
  ChannelPeekStream? _stream;
  Room? _peekRoom;
  bool _loading = true;
  bool _denied = false;
  Client? _client;
  List<Client> _allClients = const [];
  final List<StreamSubscription<SyncUpdate>> _syncSubscriptions = [];
  final ScrollController _scrollController = ScrollController();

  /// Сколько ждём завершения первого `/sync` на холодном старте / после свежего
  /// входа (например, переход по `#/rooms/!id?event=$ev` в вебе), прежде чем
  /// считать, что пользователь не состоит в комнате.
  static const Duration _initialSyncWaitTimeout = Duration(seconds: 12);

  Room? _findJoinedRoom() {
    final primary = _client;
    if (primary == null) return null;
    return findRoomAcrossClients(primary, _allClients, widget.roomId);
  }

  /// Таймлайн пересобирается при КАЖДОЙ смене снимка: список событий SDK
  /// правит только из sync, а для не-joined комнаты sync не приходит.
  ///
  /// Строить его в `build()` нельзя: конструктор `Timeline` заводит пять
  /// подписок на клиентские стримы (`timeline.dart:332-351`), и без парного
  /// `cancelSubscriptions()` каждая перерисовка оставляла бы их висеть.
  Timeline? _timeline;

  /// Пересобрать таймлайн под новый список событий, отменив подписки старого.
  void _rebuildTimeline(Room room, List<Event> events) {
    _timeline?.cancelSubscriptions();
    _timeline = buildPeekTimeline(room, events);
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Клиента берём здесь, а не в initState: Matrix.of — это Provider.of, и
    // хотя сейчас он с listen:false (в initState формально сработал бы),
    // опираться на это хрупко — смена реализации Matrix.of молча сломала бы
    // экран. didChangeDependencies зовётся до первого build и может повторяться,
    // поэтому загрузку запускаем ровно один раз.
    if (_client != null) return;
    final matrix = Matrix.of(context);
    _client = matrix.client;
    _allClients = List<Client>.from(matrix.widget.clients);
    // Слушаем sync всех залогиненных клиентов: если комната приедет позже
    // (холодный старт веба / свежий логин / принятый инвайт), экран сразу
    // переключится на ChatPageWithRoom вместо вечной заглушки.
    final seen = <Client>{};
    for (final c in [_client!, ..._allClients]) {
      if (!seen.add(c)) continue;
      _syncSubscriptions.add(
        c.onSync.stream.listen((_) {
          if (!mounted) return;
          if (_findJoinedRoom() != null) {
            _stream?.dispose();
            _stream = null;
            setState(() {});
          }
        }),
      );
    }
    _load();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Долгий peek держит соединение и presence ONLINE — в фоне он не нужен.
    if (state == AppLifecycleState.resumed) {
      _stream?.start();
    } else {
      _stream?.dispose();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    for (final sub in _syncSubscriptions) {
      sub.cancel();
    }
    _syncSubscriptions.clear();
    _stream?.dispose();
    _timeline?.cancelSubscriptions();
    _scrollController.dispose();
    super.dispose();
  }

  /// Дожидается загрузки локального стора и первого `/sync` у клиентов,
  /// которые ещё ни разу не синхронизировались (холодный старт Web / новый
  /// логин с `waitForFirstSync: false`), чтобы не показывать ложное
  /// «Вы больше не участвуете в этом чате» до прихода списка комнат.
  Future<bool> _waitForInitialRooms() async {
    final clients = <Client>[];
    final seen = <Client>{};
    for (final c in [?_client, ..._allClients]) {
      if (seen.add(c)) clients.add(c);
    }
    if (clients.isEmpty) return false;

    await Future.wait(
      clients.map(
        (c) => c.roomsLoading?.catchError((_) {}) ?? Future<void>.value(),
      ),
    );
    if (!mounted) return false;
    if (_findJoinedRoom() != null) return true;

    final pendingSync = clients
        .where(
          (c) =>
              c.isLogged() &&
              c.onSync.value == null &&
              (c.prevBatch == null || c.rooms.isEmpty),
        )
        .toList();
    if (pendingSync.isEmpty) return false;

    final completer = Completer<bool>();
    final subs = <StreamSubscription<SyncUpdate>>[];
    var remaining = pendingSync.length;

    void finish(bool found) {
      if (!completer.isCompleted) completer.complete(found);
    }

    for (final c in pendingSync) {
      var syncedOnce = false;
      subs.add(
        c.onSync.stream.listen((_) {
          if (_findJoinedRoom() != null) {
            finish(true);
            return;
          }
          if (!syncedOnce) {
            syncedOnce = true;
            remaining--;
            if (remaining <= 0) finish(false);
          }
        }),
      );
    }

    try {
      return await completer.future.timeout(
        _initialSyncWaitTimeout,
        onTimeout: () => _findJoinedRoom() != null,
      );
    } finally {
      for (final sub in subs) {
        await sub.cancel();
      }
    }
  }

  Future<void> _load() async {
    final client = _client!;
    if (await _waitForInitialRooms()) {
      if (mounted) setState(() {});
      return;
    }
    if (!mounted) return;
    if (_findJoinedRoom() != null) {
      setState(() {});
      return;
    }
    final ChannelPeekSnapshot? snapshot;
    try {
      snapshot = await loadChannelPeekSnapshot(client, widget.roomId);
    } catch (e, s) {
      // loadChannelPeekSnapshot глотает только СЕТЕВОЙ отказ (там `null`);
      // ошибка конвертации летит сюда. Без этого catch экран навсегда завис
      // бы в спиннере — тихий баг вместо шумного. Показываем заглушку и лог.
      Logs().e('ChannelPeek: снимок ленты ${widget.roomId} упал', e, s);
      if (mounted) {
        setState(() {
          _loading = false;
          _denied = true;
        });
      }
      return;
    }
    if (!mounted) return;
    if (snapshot == null) {
      setState(() {
        _loading = false;
        _denied = true;
      });
      return;
    }
    // Комнату берём ИЗ снимка, а не строим заново: в ней уже проставлен state
    // канала (`m.room.create`, имя, аватар, привязанный чат). Своя пустая
    // комната сделала бы `isChannel`/`hasComments` ложными — канал рисовался бы
    // как обычный чат, без статистики постов и без плашки комментариев.
    final room = snapshot.room;
    setState(() {
      _peekRoom = room;
      _snapshot = snapshot;
      // `!` — снимок уже проверен на null выше, но promotion не доживает до
      // замыкания setState.
      _rebuildTimeline(room, snapshot!.events);
      _loading = false;
    });
    _stream = ChannelPeekStream(
      client: client,
      roomId: widget.roomId,
      room: room,
      from: snapshot.nextToken,
      onEvents: (events) {
        if (!mounted) return;
        setState(() {
          // Лента рисуется reverse: свежие события идут в НАЧАЛО списка, а
          // long-poll отдаёт их в прямом порядке — отсюда reversed.
          final merged = [...events.reversed, ...?_snapshot?.events];
          _rebuildTimeline(room, merged);
          _snapshot = ChannelPeekSnapshot(
            events: merged,
            nextToken: _stream?.token,
            room: room,
          );
        });
      },
    )..start();
  }

  void _onSubscribed() {
    _stream?.dispose();
    _stream = null;
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    // Передача экрана после подписки делается ЗДЕСЬ, а не рассчётом на
    // перестроение ChatPage: тот StatelessWidget и читает клиента через
    // Provider с listen:false, поэтому приезд комнаты в sync его не будит —
    // без этой проверки читатель остался бы в peek-ленте навсегда.
    final joinedRoom = _findJoinedRoom();
    if (joinedRoom != null) {
      if (widget.roomBuilder != null) {
        return widget.roomBuilder!(joinedRoom, widget.eventId);
      }
      // Ключ ОБЯЗАН совпадать с обычной веткой (routes.dart): иначе Flutter
      // считает это другим экраном и пересоздаёт ChatController с потерей
      // состояния при переходе peek → подписан.
      return ChatPageWithRoom(
        key: Key('chat_page_${widget.roomId}_${widget.eventId}'),
        room: joinedRoom,
        eventId: widget.eventId,
      );
    }
    if (_loading) {
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }
    final peekRoom = _peekRoom;
    if (_denied || peekRoom == null) {
      return Scaffold(
        appBar: AppBar(title: Text(L10n.of(context).oopsSomethingWentWrong)),
        body: Center(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Text(L10n.of(context).youAreNoLongerParticipatingInThisChat),
          ),
        ),
      );
    }
    // Лента канала не показывает системный шум и удалённые посты — как и
    // обычная лента (chat_event_list.dart). Без этого фильтра peek-ветка рисует
    // сырой снимок: удалённый пост (redaction «диагностика») висит надгробием,
    // а редакции/реакции просачиваются отдельными строками. Фильтр применяем
    // при рендере, снимок/токены не трогаем. Устойчив к пустому peek-state:
    // при провале fillPeekRoomState (isChannel=false) валидные посты и «канал
    // создан» остаются, деградирует лишь скрытие удалённых.
    final events = (_snapshot?.events ?? const <Event>[])
        .filterByVisibleInGui();
    final timeline = _timeline;
    if (timeline == null) {
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }
    final theme = Theme.of(context);
    final colors = [theme.secondaryBubbleColor, theme.bubbleColor];
    return Scaffold(
      appBar: AppBar(title: Text(peekRoom.getLocalizedDisplayname())),
      body: Column(
        children: [
          Expanded(
            child: ListView.builder(
              reverse: true,
              controller: _scrollController,
              itemCount: events.length,
              itemBuilder: (context, i) => Message(
                events[i],
                // Соседи задают склейку пузырей серии и плашку времени.
                // Ориентация имён — как в chat_event_list.dart:195-196 при том
                // же reverse и том же порядке данных (свежее первым): Message
                // вешает на nextEvent ВЕРХНИЙ скруглённый угол, на
                // previousEvent — нижний, поэтому «next» здесь по БОЛЬШЕМУ
                // индексу, а не по меньшему.
                nextEvent: i + 1 < events.length ? events[i + 1] : null,
                previousEvent: i > 0 ? events[i - 1] : null,
                timeline: timeline,
                scrollController: _scrollController,
                colors: colors,
                // Читателю без подписки взаимодействие недоступно: выделение,
                // ответ, упоминание, правка и переход в тред требуют членства.
                // Пустые замыкания, а не «отключить виджет»: пост обязан
                // выглядеть как в обычной ленте.
                onSelect: (_) {},
                onInfoTab: (_) {},
                scrollToEventId: (_) {},
                onSwipe: () {},
                onMention: () {},
                onEdit: () {},
                enterThread: null,
              ),
            ),
          ),
          ChannelSubscribeBar(
            roomId: widget.roomId,
            client: _client!,
            onSubscribed: _onSubscribed,
          ),
        ],
      ),
    );
  }
}

/// Бюджет привязан к точной цели и переживает обычные updateView.
class _CancellableAutoScrollController extends SimpleAutoScrollController {
  _CancellableAutoScrollController({required this.shouldCancelAutoScroll})
    : super(beginGetter: (r) => r.top, endGetter: (r) => r.bottom);

  final bool Function() shouldCancelAutoScroll;

  @override
  Future<void> animateTo(
    double offset, {
    required Duration duration,
    required Curve curve,
  }) {
    // Прерывает внутренний цикл animateTo в `scroll_to_index 3.0.1` сразу
    // после пользовательского скролла/нажатия «Вниз»/отправки.
    if (isAutoScrolling && shouldCancelAutoScroll()) {
      return Future<void>.value();
    }
    return super.animateTo(offset, duration: duration, curve: curve);
  }
}

class _ReadMarkerAttempt {
  final Room room;
  Timeline timeline;
  final String? scope;
  final String? userId;
  final Client viewClient;
  final ReadMarkerTarget target;
  int sends = 0;
  bool acknowledged = false;
  bool permanentFailure = false;
  bool reconciled = false;
  bool checkedServerTail = false;
  int? outboxGeneration;

  /// Квитанция уходила на сервер и упала по сети. Только такую досылаем после
  /// ухода с экрана: [timer] ставится и для повтора ещё НЕ отправленной.
  bool networkFailed = false;
  Timer? timer;

  _ReadMarkerAttempt({
    required this.room,
    required this.timeline,
    required this.scope,
    required this.userId,
    required this.viewClient,
    required this.target,
  });
}

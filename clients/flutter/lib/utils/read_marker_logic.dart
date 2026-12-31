import 'dart:async';
import 'dart:ui';

import 'package:flutter/foundation.dart';

import 'package:collection/collection.dart';
import 'package:matrix/matrix.dart';

import 'package:liza/utils/matrix_sdk_extensions/filtered_timeline_extension.dart';
import 'package:liza/utils/matrix_sdk_extensions/history_import_event.dart';

/// Строка ленты, под которой рисуется отсечка для [markerId]. `m.fully_read`
/// бывает на событии, у которого строки нет: правка (Лиза сама ставит курсор
/// на правку, LABA-3010), реакция или удаление с другого клиента. Тогда отсечка
/// не рисовалась вовсе (Эталон UNREAD-DIVIDER, 07.12: 77 из 1647 маркеров
/// прода). Граница непрочитанного та же — под ближайшей СТАРШЕЙ видимой
/// строкой. [allEvents] и [visibleEvents] — от новых к старым. Возвращает
/// [markerId], если он сам видим или в ленте его нет; `null` — маркер скрыт,
/// а старше него видимых строк в загруженной ленте нет.
String? dividerRowId(
  List<Event> allEvents,
  List<Event> visibleEvents,
  String markerId,
) {
  if (markerId.isEmpty) return markerId;
  final visibleIds = {for (final e in visibleEvents) e.eventId};
  if (visibleIds.contains(markerId)) return markerId;
  final at = allEvents.indexWhere((e) => e.eventId == markerId);
  if (at == -1) return markerId;
  for (var i = at + 1; i < allEvents.length; i++) {
    if (visibleIds.contains(allEvents[i].eventId)) return allEvents[i].eventId;
  }
  return null;
}

/// Сколько видимых чужих сообщений лежит под отсечкой (новее [markerId]).
/// `-1` — маркера в ленте нет. Знаменатель «Эталона» UNREAD-DIVIDER: серверный
/// счётчик в заглушённых чатах равен 0 при видимой отсечке.
int unreadBelowDivider(
  List<Event> visibleEvents,
  String markerId,
  String? myUserId,
) {
  final at = visibleEvents.indexWhere((e) => e.eventId == markerId);
  if (at == -1) return -1;
  return visibleEvents
      .take(at)
      .where((e) => countsAsUnread(e, myUserId))
      .length;
}

/// Непрочитанное — чужая строка-сообщение. Одна формула для отсечки, числа в
/// строке списка чатов и датчика `unread_count`.
bool countsAsUnread(Event event, String? myUserId) =>
    event.senderId != myUserId && !event.isState;

/// Число в строке списка чатов: видимые чужие сообщения новее [anchorId]
/// (и не новее [untilEventId], если зафиксирована верхняя граница снимка на
/// момент входа). [newestFirst] — все события ленты от новых к старым, включая
/// скрытые (якорь-квитанция может стоять на реакции или правке). `-1` — якоря
/// или указанной верхней границы нет в непрерывной ленте.
int countUnreadAfter(
  List<Event> newestFirst,
  String anchorId,
  String? myUserId, {
  String? untilEventId,
}) {
  final at = newestFirst.indexWhere((e) => e.eventId == anchorId);
  if (at == -1) return -1;
  var start = 0;
  if (untilEventId != null && untilEventId.isNotEmpty) {
    final untilIdx = newestFirst.indexWhere((e) => e.eventId == untilEventId);
    if (untilIdx == -1 || untilIdx > at) return -1;
    start = untilIdx;
  }
  return newestFirst
      .sublist(start, at)
      .where((e) => e.isVisibleInGui && countsAsUnread(e, myUserId))
      .length;
}

/// Чистая логика продвижения сепаратора «Непрочитанное» за собственные
/// сообщения (п.2.3). Сервер не шлёт m.read автору на его же событие, поэтому
/// room.fullyRead отстаёт на последнее ЧУЖОЕ сообщение и сепаратор всплывал
/// НАД своим свежим сообщением.
///
/// [visibleEvents] — события от НОВЫХ к старым (как timeline.events). [markerId]
/// — текущий eventId метки (обычно room.fullyRead). Возвращает новый eventId
/// метки:
/// - '' — если выше нет непрочитанных ЧУЖИХ сообщений (метку снять);
/// - eventId соседа, который старше первого непрочитанного чужого, — чтобы
///   черта легла ровно над ним, а свои свежие сообщения остались выше неё
///   (прочитаны);
/// - исходный [markerId] — если двигать не нужно (метка на новейшем событии,
///   не найдена или уже стоит верно).
String advanceReadMarkerPastMine(
  List<Event> visibleEvents,
  String markerId,
  String myUserId,
) {
  if (markerId.isEmpty) return markerId;
  final markerIdx = visibleEvents.indexWhere((e) => e.eventId == markerId);
  // markerIdx == 0 → метка на новейшем событии, «после» неё ничего нет.
  if (markerIdx <= 0) return markerId;

  // Самое СТАРОЕ непрочитанное чужое СООБЩЕНИЕ после метки (наибольший индекс
  // < markerIdx с чужим senderId). Идём от markerIdx-1 (старейшее в зоне) к 0.
  // State-события (вступление, смена имени) не «непрочитанное»: с частичной
  // квитанцией (модель популярных мессенджеров) метка иначе вставала бы над чужим join'ом.
  var firstUnreadOtherIdx = -1;
  for (var j = markerIdx - 1; j >= 0; j--) {
    if (visibleEvents[j].senderId != myUserId && !visibleEvents[j].isState) {
      firstUnreadOtherIdx = j;
      break;
    }
  }
  // Все события после метки — мои или служебные: сепаратор бессмыслен.
  if (firstUnreadOtherIdx == -1) return '';

  // Метка рисуется ПОД своим событием → ставим её на соседа, который СТАРШЕ
  // первого непрочитанного чужого (индекс +1).
  return visibleEvents[firstUnreadOtherIdx + 1].eventId;
}

/// Видны ли на экране новейшие сообщения (живой конец таймлайна) — решение по
/// ТЕКУЩИМ scroll-метрикам, а НЕ по кэш-флагу `_scrolledUp`.
///
/// Зачем (баг «аватарка прочтения у собеседника появляется только после нашего
/// ответа»): `_scrolledUp` выставляется по переходным layout-фреймам (mount,
/// появление клавиатуры, когда `maxScrollExtent` на миг > 0) и в маленьком чате
/// (контент помещается целиком) структурно не сбрасывается — `_updateScroll`
/// контроллер на `maxScrollExtent <= 0` рано выходил. Залипший `_scrolledUp`
/// глушил гейт отправки квитанции в `_sendReadMarkerNow` для ВСЕХ реактивных
/// вызовов (новое сообщение/resume/докрут), поэтому собеседник не видел нашу
/// `m.read`, пока мы не отправим сообщение (оно сбрасывало скролл вниз).
///
/// Новейшее видно, когда мы у живого конца таймлайна ([allowNewEvent]) и либо
/// весь контент помещается на экран (`maxScrollExtent <= 0`), либо скролл стоит
/// у низа (reverse-list: `pixels` ≈ 0; тот же порог 2.0, что и гистерезис в
/// `_updateScrollController`).
bool newestMessagesVisible({
  required double maxScrollExtent,
  required double pixels,
  required bool allowNewEvent,
}) {
  if (!allowNewEvent) return false;
  return maxScrollExtent <= 0 || pixels < 2.0;
}

/// План действий по квитанции/сепаратору «Непрочитанное» при ОТКРЫТИИ чата —
/// по позиции сепаратора в загруженном окне таймлайна.
///
/// История. LABA-1894 («залипание счётчика-бейджа»): при открытии чата, где
/// сепаратор уехал вверх (`readMarkerEventIndex > 1`), `_tryLoadTimeline`
/// скроллил к сепаратору и делал ранний `return` БЕЗ квитанции вовсе — гейт
/// `_scrolledUp` дальше глушил все реактивные вызовы, и счётчик залипал до
/// ручного докрута. Фикс 2026-07-31 слал квитанцию на ПОСЛЕДНЕЕ событие
/// («открытие = всё прочитано»). Запрос Саши Н. 2026-09-17 («увидел часть из 12,
/// вернулся — всё прочитано и пролистано вниз») это отменил: принята
/// модель популярных мессенджеров «прочитано = увидено».
///
/// Правило теперь: квитанция при открытии ОБЯЗАНА уйти (корень LABA-1894
/// сохраняем), но КУДА — зависит от позиции:
/// - маркера нет или он на самом новейшем событии (`index <= 0`) → на последнее
///   событие ([markLastEvent]), сепаратор снимается штатно;
/// - есть хотя бы одно непрочитанное (`index >= 1`, включая ровно 1 длинное
///   сообщение, LABA-3364) → позиционируемся на отсечке ([scrollToDivider]) и
///   после показа шлём квитанцию на новейшее ВИДИМОЕ событие
///   ([markVisibleAfterPosition]). Если 1 непрочитанное короткое и помещается
///   целиком, clamp оставляет ленту у низа и оно честно засчитывается.
///
/// [readMarkerEventIndex] — позиция сепаратора в окне (как считает
/// `_tryLoadTimeline`): `-1` нет/не найден, `0` на последнем, `>=1` есть
/// непрочитанные ниже него.
/// [canMarkLastEvent] — есть последнее событие и `timeline.allowNewEvent`.
typedef OpenChatReadMarkerPlan = ({
  bool scrollToDivider,
  bool markLastEvent,
  bool markVisibleAfterPosition,
  bool preserveDivider,
});

OpenChatReadMarkerPlan openChatReadMarkerPlan({
  required int readMarkerEventIndex,
  required bool canMarkLastEvent,
  bool inReadFragment = false,
}) {
  // Край куска — не низ живой ленты: и у самого края встаём на отсечку.
  // При >= 1 (включая ровно 1 длинное сообщение) позиционируемся на начале
  // непрочитанного; для короткого clamp оставит ленту у низа.
  final scrollToDivider = inReadFragment || readMarkerEventIndex >= 1;
  return (
    scrollToDivider: scrollToDivider,
    markLastEvent: canMarkLastEvent && !scrollToDivider,
    markVisibleAfterPosition: scrollToDivider,
    preserveDivider: scrollToDivider,
  );
}

/// Единый выбор актуальной позиции чтения комнаты для отсечки, фрагмента и
/// повторного открытия (LABA-3364): согласован со счётчиком непрочитанных
/// (`Room.unreadCountAnchor`) и не откатывается к устаревшему `m.fully_read`,
/// если подтверждённый HTTP 200 ACK или собственная квитанция SDK уже ушли
/// вперёд.
///
/// - Если переданы [timelineEvents] (от новых к старым) и хотя бы один из
///   доказанных курсоров присутствует в ленте, выбирается самый НОВЫЙ из них
///   (минимальный индекс в [timelineEvents]).
/// - Иначе (до загрузки ленты или когда якорь дальше окна) используется тот же
///   приоритет, что у `unreadCountAnchor`: подтверждённый ACK, если он
///   доказательно новее SDK ([acknowledgedIsNewerThanSdk]), затем собственная
///   квитанция SDK, затем `fullyRead`, затем ACK.
String resolveReadPositionEventId({
  required String fullyRead,
  String? ownPrivateReceiptId,
  String? ownPublicReceiptId,
  String? latestOwnReceiptId,
  String? acknowledgedCursorId,
  bool acknowledgedIsNewerThanSdk = false,
  List<Event>? timelineEvents,
}) {
  final candidates = <String>[
    if (acknowledgedCursorId != null && acknowledgedCursorId.isNotEmpty)
      acknowledgedCursorId,
    if (ownPrivateReceiptId != null && ownPrivateReceiptId.isNotEmpty)
      ownPrivateReceiptId,
    if (ownPublicReceiptId != null && ownPublicReceiptId.isNotEmpty)
      ownPublicReceiptId,
    if (latestOwnReceiptId != null && latestOwnReceiptId.isNotEmpty)
      latestOwnReceiptId,
    if (fullyRead.isNotEmpty) fullyRead,
  ];
  if (candidates.isEmpty) return '';

  if (timelineEvents != null && timelineEvents.isNotEmpty) {
    String? newest;
    var newestIdx = -1;
    for (final id in candidates.toSet()) {
      final idx = timelineEvents.indexWhere((e) => e.eventId == id);
      if (idx >= 0 && (newestIdx < 0 || idx < newestIdx)) {
        newest = id;
        newestIdx = idx;
      }
    }
    if (newest != null) return newest;
  }

  if (acknowledgedIsNewerThanSdk &&
      acknowledgedCursorId != null &&
      acknowledgedCursorId.isNotEmpty) {
    return acknowledgedCursorId;
  }
  if (latestOwnReceiptId != null && latestOwnReceiptId.isNotEmpty) {
    return latestOwnReceiptId;
  }
  if (ownPrivateReceiptId != null && ownPrivateReceiptId.isNotEmpty) {
    return ownPrivateReceiptId;
  }
  if (ownPublicReceiptId != null && ownPublicReceiptId.isNotEmpty) {
    return ownPublicReceiptId;
  }
  if (fullyRead.isNotEmpty) return fullyRead;
  return acknowledgedCursorId ?? '';
}

/// Откуда открывать чат с непрочитанным — по загруженной ленте и месту чтения.
@immutable
sealed class OpenReadPosition {
  const OpenReadPosition();
}

/// Непрочитанного нет.
class ReadPositionNone extends OpenReadPosition {
  const ReadPositionNone();
  @override
  bool operator ==(Object other) => other is ReadPositionNone;
  @override
  int get hashCode => 0;
}

/// Место чтения в загруженной ленте, [index] — его строка среди видимых.
class ReadPositionInWindow extends OpenReadPosition {
  const ReadPositionInWindow(this.index);
  final int index;
  @override
  bool operator ==(Object other) =>
      other is ReadPositionInWindow && other.index == index;
  @override
  int get hashCode => index;
  @override
  String toString() => 'ReadPositionInWindow($index)';
}

/// Место чтения скрыто под импортом истории, [firstUnreadId] — первое
/// непрочитанное живое сообщение над ним.
class ReadPositionImportBoundary extends OpenReadPosition {
  const ReadPositionImportBoundary(this.firstUnreadId);
  final String firstUnreadId;
  @override
  bool operator ==(Object other) =>
      other is ReadPositionImportBoundary &&
      other.firstUnreadId == firstUnreadId;
  @override
  int get hashCode => firstUnreadId.hashCode;
  @override
  String toString() => 'ReadPositionImportBoundary($firstUnreadId)';
}

/// Место чтения дальше загруженной ленты — нужен кусок вокруг него.
class ReadPositionFragment extends OpenReadPosition {
  const ReadPositionFragment();
  @override
  bool operator ==(Object other) => other is ReadPositionFragment;
  @override
  int get hashCode => 1;
}

/// [events] — вся загруженная лента от новых к старым в серверном порядке.
///
/// Импорт записан в конец ленты, уведомлений не создаёт и непрочитанным не
/// считается. Если под живыми сообщениями он тянется до края окна, а места
/// чтения в окне нет, оно не новее импорта — значит, вся живая часть над ним не
/// прочитана. Живое сообщение внутри импорта это рассуждение ломает.
OpenReadPosition openReadPosition({
  required List<Event> events,
  required String markerId,
  required String? myUserId,
  String? threadId,
}) {
  if (markerId.isEmpty || events.isEmpty) return const ReadPositionNone();
  if (events.any((e) => e.eventId == markerId)) {
    return ReadPositionInWindow(
      events
          .filterByVisibleInGui(exceptionEventId: markerId, threadId: threadId)
          .indexWhere((e) => e.eventId == markerId),
    );
  }
  final importStart = events.indexWhere((e) => e.historyImport != null);
  if (importStart == -1) return const ReadPositionFragment();
  final importReachesEdge = events
      .skip(importStart)
      .every((e) => e.historyImport != null || e.isState || !e.isVisibleInGui);
  if (!importReachesEdge) return const ReadPositionFragment();
  final firstUnread = events
      .take(importStart)
      .toList()
      .filterByVisibleInGui(threadId: threadId)
      .lastWhereOrNull((e) => e.senderId != myUserId && !e.isState);
  return firstUnread == null
      ? const ReadPositionNone()
      : ReadPositionImportBoundary(firstUnread.eventId);
}

/// Тег ленты для геометрии «видимости»: [index] — индекс в списке видимых
/// событий (reverse-list: меньший = новее), [eventId] — из `ValueKey` тега,
/// [rect] — прямоугольник строки В СИСТЕМЕ КООРДИНАТ viewport'а.
typedef VisibleTag = ({int index, String eventId, Rect rect});

/// Новейшее событие, реально увиденное (модель популярных мессенджеров «прочитано =
/// увидено»): строка считается увиденной, когда её НИЖНИЙ край внутри
/// viewport'а — сообщение дочитано до конца. Прежнее «пересечение > 0»
/// засчитывало 1 px верхушки: после открытия на сепараторе первое непрочитанное
/// выглядывало снизу и сразу уходило в квитанцию, и при следующем входе отсечка
/// вставала ПОСЛЕ него (Саша Н., 2026-10-28). Строка выше viewport'а
/// засчитывается, только когда до её низа докрутили. Смонтированность ничего не
/// значит: `ListView` держит `cacheExtent` за краем экрана. Порядок — по
/// индексу тега (не по позиции в `tagMap`: индексы там сдвигаются между
/// вставкой события и rebuild'ом, поэтому eventId берётся из ключа тега, а не
/// из `events[index]`).
String? newestVisibleEventId(Iterable<VisibleTag> tags, Size viewport) {
  final sorted = tags.toList()..sort((a, b) => a.index.compareTo(b.index));
  for (final tag in sorted) {
    if (tag.rect.height <= 0) continue;
    final bottom = tag.rect.bottom;
    if (bottom > 0 && bottom <= viewport.height + _subpixelTolerance) {
      return tag.eventId;
    }
  }
  return null;
}

const double _subpixelTolerance = 0.5;

/// Доля высоты viewport'а от верха, на которую при открытии чата встаёт
/// отсечка «Непрочитанное» (низ строки `m.fully_read`): как в популярных мессенджерах — у
/// верха, сверху виден хвост прочитанного, ниже — начало непрочитанного.
const double unreadDividerViewportFraction = 0.22;

/// Новое значение `pixels`, при котором низ строки с отсечкой окажется на
/// [fraction] высоты viewport'а. [dividerBottom] — низ строки в координатах
/// viewport'а при текущих [pixels]. Лента `reverse`: рост `pixels` сдвигает
/// контент на экране ВНИЗ, поэтому сдвиг = цель − текущее положение. Clamp по
/// границам прокрутки: у края загруженной истории отсечка встанет ниже/выше
/// цели, но останется на экране.
double dividerScrollPixels({
  required double pixels,
  required double dividerBottom,
  required double viewportHeight,
  required double minScrollExtent,
  required double maxScrollExtent,
  double fraction = unreadDividerViewportFraction,
}) {
  final target = viewportHeight * fraction;
  return (pixels + target - dividerBottom).clamp(
    minScrollExtent,
    maxScrollExtent,
  );
}

/// Своё действие в чате (сообщение из композера, кнопка карточки бота,
/// XL-кнопка) → прокрутка к низу, чтобы ответ бота был виден без ручного
/// скролла (запрос Саши Н. 2026-09-17 «нажал кнопку, прокрутка к новому
/// сообщению не сработала»). Единая точка — local-echo из
/// `client.onTimelineEvent` (в отличие от `Timeline.onInsert` он приходит и
/// при `allowNewEvent == false`).
///
/// Скроллит ТОЛЬКО: моё, ещё отправляемое (`status.isSending` — synced-версия
/// с другого устройства не в счёт), видимое в ленте (`isVisibleInGui` режет
/// реакции, правки, redaction — реакция на сообщение тремя экранами выше не
/// должна утаскивать вниз) и из текущего контекста (главная лента vs тред).
/// Allowlist по `relationshipType == null` не подходит: он резал бы ответы
/// (reply) и callback карточек с кастомным `rel_type`.
bool shouldScrollDownOnOwnEcho(
  Event event, {
  required String? myUserId,
  required String roomId,
  required String? activeThreadId,
}) {
  if (myUserId == null) return false;
  if (event.room.id != roomId) return false;
  if (event.senderId != myUserId) return false;
  if (!event.status.isSending) return false;
  if (!event.isVisibleInGui) return false;
  if (activeThreadId == null) {
    return event.relationshipType != RelationshipTypes.thread;
  }
  return event.relationshipType == RelationshipTypes.thread &&
      event.relationshipEventId == activeThreadId;
}

/// Реакция `ChatController` на свой local-echo (см. [shouldScrollDownOnOwnEcho]).
enum OwnEchoScrollAction {
  /// Живая лента: прыгнуть к низу после ближайшего rebuild (флаг для updateView).
  deferJumpToBottom,

  /// Исторический контекст (`!allowNewEvent`): echo в такую ленту не попадает —
  /// перезагрузить таймлайн на живой конец (`scrollDown()`).
  reloadToLiveEnd,

  /// Лента грузится или перезагружается: ничего не делать.
  none,
}

/// Чистое решение для `_onOwnEcho`. `timeline == null` — штатное состояние в
/// момент echo, а не ошибка: сам `scrollDown()` обнуляет таймлайн на время
/// перезагрузки с исторического контекста, а SDK на ОДНУ отправку файла шлёт
/// несколько echo со `status.sending` (pending → encrypting → uploading →
/// send). Второе и последующие прилетают в окно перезагрузки; звать на них
/// `scrollDown()` нельзя — он разыменовывал `timeline!` и ронял чат каскадом
/// (GlitchTip #2042, сборка 3762, 3 падения за 44 мс). Делать тоже нечего:
/// перезагрузка на живой конец сама прыгнет к низу, а первичная загрузка
/// открывает ленту у низа.
OwnEchoScrollAction ownEchoScrollAction({required bool? allowNewEvent}) {
  if (allowNewEvent == null) return OwnEchoScrollAction.none;
  return allowNewEvent
      ? OwnEchoScrollAction.deferJumpToBottom
      : OwnEchoScrollAction.reloadToLiveEnd;
}

/// Что должен сделать scroll-listener чата по текущим метрикам.
enum ScrollUpdateAction {
  /// Ничего не менять (в т.ч. во время программного авто-скролла).
  none,

  /// Показать кнопку «вниз» (пользователь прокрутил выше низа): setState.
  setScrolledUpTrue,

  /// Пользователь докрутил к низу: сбросить флаг «вниз» и отправить квитанцию.
  setScrolledUpFalseAndMark,

  /// Контент помещается целиком у низа: сбросить флаг (если стоял) и досыл
  /// квитанции.
  markAtBottom,
}

/// Решение scroll-listener'а `_updateScrollController` по живым метрикам.
/// Вынесено из виджета, чтобы покрыть тестом инвариант против цикла «тряски».
///
/// Баг «экран трясётся в цикле при входе в чат с непрочитанным»: во время
/// программной прокрутки к сепаратору «Непрочитанное» (`scrollToIndex` из
/// `scroll_to_index`) listener дёргается на КАЖДОМ кадре анимации. В зоне
/// `pixels < 1` он звал `setReadMarker`, тот сбрасывал `readMarkerEventId` →
/// сепаратор (~48px) исчезал → менялась геометрия списка → поисковый цикл
/// `scrollToIndex` пересчитывал offset и прыгал заново → незатухающий цикл
/// (плюс `setState` в listener во время активной анимации давал двойной
/// рендер). Ключ фикса: пока идёт авто-скролл ([isAutoScrolling]), НЕ трогаем
/// layout вовсе — контроллер сам довезёт до цели и по завершении авто-скролла
/// сделает финальный notify, на котором listener доотправит квитанцию.
///
/// [scrolledUp] — текущее состояние флага в контроллере. Пороги (2.0/1.0)
/// совпадают с прежним `_updateScrollController` (гистерезис против
/// subpixel-осцилляции).
ScrollUpdateAction scrollControllerUpdateAction({
  required double maxScrollExtent,
  required double pixels,
  required bool allowNewEvent,
  required bool scrolledUp,
  required bool isAutoScrolling,
}) {
  // Пока контроллер сам анимирует прокрутку — молчим. Иначе layout-меняющий
  // побочный эффект (сброс маркера → исчезновение сепаратора) сорвёт цель
  // авто-скролла и запустит цикл.
  if (isAutoScrolling) return ScrollUpdateAction.none;

  if (maxScrollExtent <= 0 && allowNewEvent) {
    return ScrollUpdateAction.markAtBottom;
  }
  // В куске ленты флаг уже стоит — не перерисовываем на каждый пиксель.
  if (!scrolledUp && (!allowNewEvent || pixels > 2.0)) {
    return ScrollUpdateAction.setScrolledUpTrue;
  }
  if (!allowNewEvent) return ScrollUpdateAction.none;
  if (pixels < 1.0 && scrolledUp) {
    return ScrollUpdateAction.setScrolledUpFalseAndMark;
  }
  return ScrollUpdateAction.none;
}

/// Насколько пользователь СМОТРИТ на чат — единый источник и для квитанции
/// «прочитано», и для решения «глушить ли баннер по активной комнате».
///
/// - [full] — окно в фокусе (`resumed`): полная квитанция, баннер по открытому
///   чату не нужен.
/// - [partialOnly] — десктоп, окно видимо без фокуса ОС (`inactive`), экран не
///   заблокирован. На macOS `inactive` — это и окно на втором мониторе, и окно,
///   из-под браузера торчащее краем (движок шлёт `hidden` только когда не видно
///   НИ ОДНОГО пикселя), поэтому «смотрит» тут не доказано. Допускается лишь
///   частичная квитанция по явной прокрутке (жест = внимание); полная —
///   откладывается до `resumed`. Иначе локальный баннер из sync снимался бы
///   квитанцией через 0,3 с, и человек узнавал о сообщении от APNs через
///   минуты (заявка №31, 2026-09-18). Lock screen даёт тот же `inactive` —
///   квитанций нет вовсе (с серверной read-grace они глушили бы пуш на телефон).
/// - [none] — `paused`/`hidden`/`detached`, мобильный `inactive`.
enum ReadableForeground { none, partialOnly, full }

ReadableForeground readableForeground({
  required AppLifecycleState? lifecycle,
  required bool isDesktop,
  required bool screenLocked,
}) {
  if (lifecycle == AppLifecycleState.resumed) return ReadableForeground.full;
  if (isDesktop && lifecycle == AppLifecycleState.inactive && !screenLocked) {
    return ReadableForeground.partialOnly;
  }
  return ReadableForeground.none;
}

/// Решение гейта отправки квитанции по [readable] и типу квитанции. [isFull] —
/// квитанция «до последнего события» (гасит счётчик и снимает баннеры).
enum ReadMarkerGate {
  /// Слать.
  send,

  /// Полная квитанция из окна без фокуса — отложить до `resumed`
  /// (`didChangeAppLifecycleState` дошлёт её сам).
  deferFull,

  /// Не смотрит — не слать.
  blocked,
}

///
/// [humanInput] — человек только что сам действовал в этом чате (отправил,
/// поставил реакцию, нажал кнопку бота — [HumanInputTracker]). Это
/// доказательство внимания сильнее lifecycle: из десктопного окна `inactive`
/// полная квитанция уходит сразу, а не ждёт `resumed` (заявка №60: на Windows
/// окно, в котором человек печатал и отвечал, 6 минут не слало ни одной
/// квитанции). `none` (свёрнуто, скрыто, экран заблокирован) не повышается
/// никогда — иначе квитанция без человека заглушила бы пуш на телефоне
/// (read-grace).
ReadMarkerGate readMarkerGate({
  required ReadableForeground readable,
  required bool isFull,
  bool humanInput = false,
}) {
  switch (readable) {
    case ReadableForeground.none:
      return ReadMarkerGate.blocked;
    case ReadableForeground.partialOnly:
      if (humanInput) return ReadMarkerGate.send;
      return isFull ? ReadMarkerGate.deferFull : ReadMarkerGate.send;
    case ReadableForeground.full:
      return ReadMarkerGate.send;
  }
}

/// Последнее ДЕЙСТВИЕ ЧЕЛОВЕКА в чате: отправка из композера, реакция, кнопка
/// бота. Взводят только UI-точки — НЕ local-echo: эхо порождают и автоповтор
/// неотправленного (FailedSendRetryService), и XL-ключ при открытии чата, и
/// синк с другого устройства, а квитанция «прочитано» без человека перед
/// экраном глушит пуш на телефоне (read-grace). Глобально по roomId, а не в
/// ChatController: реакцию ставит и чип под сообщением, у которого нет
/// доступа к контроллеру.
abstract final class HumanInputTracker {
  /// Сколько действие считается свежим для гейта квитанции.
  static const Duration window = Duration(seconds: 5);

  static final Map<String, DateTime> _last = {};
  static final StreamController<String> _inputs =
      StreamController<String>.broadcast();

  /// roomId каждого нового действия — ChatController шлёт по нему квитанцию
  /// (реакция сама прокрутки и квитанции не вызывает).
  static Stream<String> get onInput => _inputs.stream;

  static void mark(String roomId, {DateTime? now}) {
    _last[roomId] = now ?? DateTime.now();
    _inputs.add(roomId);
  }

  static bool isRecent(
    String roomId, {
    Duration within = window,
    DateTime? now,
  }) {
    final last = _last[roomId];
    if (last == null) return false;
    return (now ?? DateTime.now()).difference(last) <= within;
  }

  @visibleForTesting
  static void reset() => _last.clear();
}

/// Решает, писать ли в лог очередное подавление квитанции после действия
/// человека (заявка №60, фальсификатор гипотезы про lifecycle Windows): не
/// чаще раза на чат за [interval], но каждую СМЕНУ причины — сразу.
class SuppressedReadMarkerLogThrottle {
  SuppressedReadMarkerLogThrottle({
    this.interval = const Duration(seconds: 60),
  });

  final Duration interval;
  String? _lastReason;
  DateTime? _lastAt;

  bool shouldLog(String reason, {DateTime? now}) {
    final t = now ?? DateTime.now();
    final lastAt = _lastAt;
    if (reason == _lastReason &&
        lastAt != null &&
        t.difference(lastAt) < interval) {
      return false;
    }
    _lastReason = reason;
    _lastAt = t;
    return true;
  }
}

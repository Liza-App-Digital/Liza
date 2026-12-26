import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

import 'package:collection/collection.dart';
import 'package:matrix/matrix.dart';
import 'package:scroll_to_index/scroll_to_index.dart';

import 'package:liza/pages/chat/events/gallery.dart';
import 'package:liza/utils/journey_screens.dart';
import 'package:liza/utils/matrix_sdk_extensions/filtered_timeline_extension.dart';
import 'package:liza/utils/read_marker_logic.dart';

/// Прямоугольники смонтированных тегов ленты в координатах viewport'а
/// (`localToGlobal` относительно viewport'а — Flutter сам учитывает
/// reverse-направление). eventId — из `ValueKey` тега: индексы `tagMap`
/// сдвигаются между вставкой события и rebuild'ом. `null` — viewport'а ещё
/// нет (ранний кадр).
({List<VisibleTag> tags, Size viewport})? collectTagGeometry(
  AutoScrollController controller,
) {
  RenderBox? viewport;
  final tags = <VisibleTag>[];
  for (final entry in controller.tagMap.entries) {
    final key = entry.value.widget.key;
    if (key is! ValueKey<String>) continue;
    final ctx = entry.value.context;
    if (!ctx.mounted) continue;
    final box = ctx.findRenderObject();
    if (box is! RenderBox || !box.attached || !box.hasSize) continue;
    if (viewport == null) {
      try {
        final RenderObject vp = RenderAbstractViewport.of(box);
        if (vp is! RenderBox) return null;
        viewport = vp;
      } catch (_) {
        return null;
      }
    }
    final origin = box.localToGlobal(Offset.zero, ancestor: viewport);
    tags.add((index: entry.key, eventId: key.value, rect: origin & box.size));
  }
  if (viewport == null) return null;
  return (tags: tags, viewport: viewport.size);
}

/// Индекс строки ленты, к которой крутить ради [eventId]. Индекс тега =
/// индекс события в ленте (`AutoScrollTag(index: i)` в chat_event_list.dart);
/// унаследованный из FluffyChat `eventIndex + 1` центрировал соседа СТАРШЕ
/// цели. Скрытый член альбома своей строки не имеет — целимся в anchor.
/// Скрытое событие (правка, state) — по ленте с ним как исключением: его
/// место займёт ближайшая старшая видимая строка. `-1` — события в ленте нет.
int scrollTargetIndex(List<Event> events, String eventId, {String? threadId}) {
  final targetId =
      galleryAnchorMap(
        events.filterByVisibleInGui(threadId: threadId),
      )[eventId] ??
      eventId;
  final target = events.firstWhereOrNull((e) => e.eventId == targetId);
  if (target == null) return -1;
  return events
      .filterByVisibleInGui(exceptionEventId: targetId, threadId: threadId)
      .indexOf(target);
}

// Ленивая раскладка длинной ленты может занять больше 3 кадров; при найденной
// строке цикл выходит сразу, лишние попытки ничего не стоят.
const int _dividerAlignAttempts = 6;

/// Доводит прокрутку так, чтобы низ строки [rowId] (там рисуется отсечка
/// «Непрочитанное») встал на [unreadDividerViewportFraction] высоты экрана от
/// верха. `scrollToIndex` лишь монтирует строку и центрирует её — длинное
/// прочитанное сообщение по центру уводило отсечку за нижний край (Саша Н.,
/// 2026-10-28). Строка могла ещё не разложиться за один кадр (ленивая сборка
/// длинной ленты) — несколько попыток. [isAlive] — экран ещё открыт.
///
/// Возвращает, где оказался низ строки после доводки (для «Эталона»), либо
/// null — строка не разложилась.
Future<DividerAlignment?> alignRowBottomToDivider(
  AutoScrollController controller,
  String rowId, {
  required bool Function() isAlive,
}) async {
  var found = false;
  DividerAlignment? result;
  for (var attempt = 0; attempt < _dividerAlignAttempts; attempt++) {
    await WidgetsBinding.instance.endOfFrame;
    if (!isAlive() || !controller.hasClients) return result;
    final geometry = collectTagGeometry(controller);
    final row = geometry?.tags.firstWhereOrNull((t) => t.eventId == rowId);
    if (geometry == null || row == null) continue;
    found = true;
    final position = controller.position;
    final target = dividerScrollPixels(
      pixels: position.pixels,
      dividerBottom: row.rect.bottom,
      viewportHeight: geometry.viewport.height,
      minScrollExtent: position.minScrollExtent,
      maxScrollExtent: position.maxScrollExtent,
    );
    // Прыжок сдвигает строку ровно на разницу пикселей (dividerScrollPixels).
    result = (
      dividerBottom: row.rect.bottom + (target - position.pixels),
      viewportHeight: geometry.viewport.height,
    );
    if ((target - position.pixels).abs() < 1) return result;
    controller.jumpTo(target);
  }
  if (!found) {
    Logs().w(
      'alignRowBottomToDivider: строки $rowId нет на экране за '
      '$_dividerAlignAttempts кадров — отсечка там, где оставил scrollToIndex',
    );
  }
  return result;
}

/// Определяет, вмешался ли пользователь прокруткой во время ожидания кадра
/// перед повторной доводкой разделителя (P-09 UNREAD-DIVIDER).
///
/// `userScrollDirection != ScrollDirection.idle` выставляется ТОЛЬКО
/// пользовательским жестом/колесом — проверяем его независимо от
/// `isAutoScrolling`, чтобы не пропустить пользовательский жест.
bool hasUserInterruptedDividerRetry({
  required ScrollDirection userScrollDirection,
  required bool isAutoScrolling,
  required double currentPixels,
  required double initialPixels,
}) {
  if (userScrollDirection != ScrollDirection.idle) return true;
  if (!isAutoScrolling && (currentPixels - initialPixels).abs() > 1.0) {
    return true;
  }
  return false;
}

/// Ограниченная однократная повторная попытка доводки разделителя после
/// `row_absent` в длинной ленте (P-09 UNREAD-DIVIDER). Немедленно прерывается
/// при пользовательском скролле, смене комнаты/timeline или размонтировании.
Future<DividerAlignment?> retryAlignRowBottomToDivider(
  AutoScrollController controller,
  String rowId, {
  required int Function() recomputeIndex,
  required bool Function() isAlive,
}) async {
  if (!isAlive() || !controller.hasClients) return null;
  final initialPixels = controller.position.pixels;
  var userInteracted = hasUserInterruptedDividerRetry(
    userScrollDirection: controller.position.userScrollDirection,
    isAutoScrolling: controller.isAutoScrolling,
    currentPixels: initialPixels,
    initialPixels: initialPixels,
  );
  if (userInteracted) return null;

  void detectUserScroll() {
    if (!controller.hasClients) return;
    if (hasUserInterruptedDividerRetry(
      userScrollDirection: controller.position.userScrollDirection,
      isAutoScrolling: controller.isAutoScrolling,
      currentPixels: controller.position.pixels,
      initialPixels: initialPixels,
    )) {
      userInteracted = true;
    }
  }

  controller.addListener(detectUserScroll);
  try {
    await WidgetsBinding.instance.endOfFrame;
    if (userInteracted || !isAlive() || !controller.hasClients) return null;
    if (hasUserInterruptedDividerRetry(
      userScrollDirection: controller.position.userScrollDirection,
      isAutoScrolling: controller.isAutoScrolling,
      currentPixels: controller.position.pixels,
      initialPixels: initialPixels,
    )) {
      return null;
    }
    final index = recomputeIndex();
    if (index < 0) return null;
    await controller.scrollToIndex(
      index,
      duration: Duration.zero,
      preferPosition: AutoScrollPosition.middle,
    );
    if (userInteracted || !isAlive()) return null;
    return await alignRowBottomToDivider(
      controller,
      rowId,
      isAlive: () => !userInteracted && isAlive(),
    );
  } finally {
    controller.removeListener(detectUserScroll);
  }
}

/// Строка, за которую держим ленту, пока снизу вставляются новые: новейшая на
/// экране и её нижний край.
typedef RowAnchor = ({String rowId, double bottom});

RowAnchor? newestRowAnchor(AutoScrollController controller) {
  if (!controller.hasClients) return null;
  final geometry = collectTagGeometry(controller);
  final row = geometry?.tags
      .where(
        (t) =>
            t.rect.height > 0 &&
            t.rect.bottom > 0 &&
            t.rect.top < geometry.viewport.height,
      )
      .sorted((a, b) => a.index.compareTo(b.index))
      .firstOrNull;
  return row == null ? null : (rowId: row.eventId, bottom: row.rect.bottom);
}

/// Возвращает строку [anchor] на прежнее место после вставки снизу: в
/// reverse-ленте отступ считается от низа, и вставка увозит экран к концу.
/// [indexOf] — индекс строки в ленте или -1.
Future<void> restoreRowAnchor(
  AutoScrollController controller,
  RowAnchor anchor, {
  required int Function() indexOf,
  required bool Function() isAlive,
}) async {
  for (var attempt = 0; attempt < _dividerAlignAttempts; attempt++) {
    await WidgetsBinding.instance.endOfFrame;
    if (!isAlive() || !controller.hasClients) return;
    final row = collectTagGeometry(
      controller,
    )?.tags.firstWhereOrNull((t) => t.eventId == anchor.rowId);
    if (row == null) {
      final index = indexOf();
      if (index == -1) return;
      await controller.scrollToIndex(
        index,
        duration: const Duration(milliseconds: 1),
        preferPosition: AutoScrollPosition.begin,
      );
      continue;
    }
    final shift = row.rect.bottom - anchor.bottom;
    if (shift.abs() < 1) return;
    final position = controller.position;
    controller.jumpTo(
      (position.pixels - shift).clamp(
        position.minScrollExtent,
        position.maxScrollExtent,
      ),
    );
  }
}

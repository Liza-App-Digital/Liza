import 'dart:math' as math;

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
  var expectedPixels = controller.position.pixels;
  var programmaticJump = false;
  var userInteracted = hasUserInterruptedDividerRetry(
    userScrollDirection: controller.position.userScrollDirection,
    isAutoScrolling: controller.isAutoScrolling,
    currentPixels: expectedPixels,
    initialPixels: expectedPixels,
  );
  if (userInteracted) return null;

  void detectUserScroll() {
    if (!controller.hasClients) return;
    if (hasUserInterruptedDividerRetry(
      userScrollDirection: controller.position.userScrollDirection,
      // Во время программного `instantJumpToEventRow` / `alignRowBottomToDivider`
      // проверяем только реальный жест (`userScrollDirection != idle`), иначе
      // собственный `jumpTo` прерывал бы повтор (P1.1).
      isAutoScrolling: controller.isAutoScrolling || programmaticJump,
      currentPixels: controller.position.pixels,
      initialPixels: expectedPixels,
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
      initialPixels: expectedPixels,
    )) {
      return null;
    }
    final index = recomputeIndex();
    if (index < 0) return null;
    programmaticJump = true;
    final jumped = await instantJumpToEventRow(
      controller,
      rowId: rowId,
      targetIndex: index,
      isAlive: () => !userInteracted && isAlive(),
    );
    programmaticJump = false;
    if (controller.hasClients) expectedPixels = controller.position.pixels;
    if (userInteracted || !isAlive()) return null;
    if (!jumped) {
      await controller.scrollToIndex(
        index,
        duration: const Duration(milliseconds: 1),
        preferPosition: AutoScrollPosition.middle,
      );
      if (controller.hasClients) expectedPixels = controller.position.pixels;
      if (userInteracted || !isAlive()) return null;
    }
    programmaticJump = true;
    try {
      return await alignRowBottomToDivider(
        controller,
        rowId,
        isAlive: () => !userInteracted && isAlive(),
      );
    } finally {
      programmaticJump = false;
    }
  } finally {
    controller.removeListener(detectUserScroll);
  }
}

/// Безанимационно подводит reverse-ленту к строке [rowId] (индекс [targetIndex]
/// в списке видимых событий), пока её тег не появится в `controller.tagMap`.
///
/// В отличие от `AutoScrollController.scrollToIndex(duration: 250ms)`,
/// использует мгновенные `jumpTo` + `endOfFrame` с оценкой шага по средней
/// высоте смонтированных строк: 0 мс анимации, `isAutoScrolling` не поднимается,
/// немедленно прерывается при смене поколения ([isAlive]) или пользовательском
/// жесте. После возврата `true` точное выравнивание отсечки выполняет
/// [alignRowBottomToDivider].
Future<bool> instantJumpToEventRow(
  AutoScrollController controller, {
  required String rowId,
  required int targetIndex,
  required bool Function() isAlive,
  int maxSteps = 60,
}) async {
  var stalledAtBound = 0;
  for (var step = 0; step < maxSteps; step++) {
    if (!isAlive() || !controller.hasClients) return false;
    final position = controller.position;
    if (!position.hasContentDimensions) {
      await WidgetsBinding.instance.endOfFrame;
      continue;
    }
    final geometry = collectTagGeometry(controller);
    if (geometry != null &&
        geometry.tags.any((tag) => tag.eventId == rowId)) {
      return true;
    }
    if (geometry == null || geometry.tags.isEmpty) {
      await WidgetsBinding.instance.endOfFrame;
      continue;
    }
    final viewportHeight = geometry.viewport.height;
    var minIdx = geometry.tags.first.index;
    var maxIdx = geometry.tags.first.index;
    var totalHeight = 0.0;
    var sizedCount = 0;
    for (final tag in geometry.tags) {
      if (tag.index < minIdx) minIdx = tag.index;
      if (tag.index > maxIdx) maxIdx = tag.index;
      if (tag.rect.height > 0) {
        totalHeight += tag.rect.height;
        sizedCount++;
      }
    }
    final minHeight = math.min(32.0, viewportHeight);
    final maxHeight = math.max(minHeight, viewportHeight);
    final avgHeight = sizedCount > 0
        ? (totalHeight / sizedCount).clamp(minHeight, maxHeight)
        : math.min(80.0, maxHeight);
    final double delta;
    if (targetIndex > maxIdx) {
      final estimated = (targetIndex - maxIdx) * avgHeight;
      delta = math.min(
        math.max(viewportHeight * 0.85, estimated),
        viewportHeight * 3.0,
      );
    } else if (targetIndex < minIdx) {
      final estimated = (minIdx - targetIndex) * avgHeight;
      delta = -math.min(
        math.max(viewportHeight * 0.85, estimated),
        viewportHeight * 3.0,
      );
    } else {
      // Индекс уже между смонтированными тегами, но нужный ещё не разложен —
      // подождём кадр (при скрытом члене/перестройке).
      if (++stalledAtBound >= 3) return false;
      await WidgetsBinding.instance.endOfFrame;
      continue;
    }
    final targetPixels = (position.pixels + delta).clamp(
      position.minScrollExtent,
      position.maxScrollExtent,
    );
    if ((targetPixels - position.pixels).abs() < 0.5) {
      // На границе ленивого SliverList maxScrollExtent может подрасти в
      // следующем кадре; ждём до 3 кадров, прежде чем сдаться.
      if (++stalledAtBound >= 3) return false;
      await WidgetsBinding.instance.endOfFrame;
      continue;
    }
    stalledAtBound = 0;
    controller.jumpTo(targetPixels);
    await WidgetsBinding.instance.endOfFrame;
  }
  if (!isAlive() || !controller.hasClients) return false;
  final finalGeom = collectTagGeometry(controller);
  return finalGeom?.tags.any((tag) => tag.eventId == rowId) ?? false;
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

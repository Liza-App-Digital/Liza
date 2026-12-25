import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

import 'package:matrix/matrix.dart';

import 'package:liza/pages/chat/chat.dart';
import 'package:liza/pages/chat/events/message.dart';

/// Максимальная сторона снимка пузыря для текстуры частиц.
const _maxDissolveSnapshotSide = 4096.0;

/// Верхний предел числа частиц на один пузырь (один GPU drawRawAtlas).
const _maxParticlesPerBubble = 1400;

/// Базовый логический размер одной частицы — мелкая воздушная пыль.
const _baseParticleCellSize = 2.2;

/// Данные одного рассыпающегося сообщения.
///
/// Владеет GPU-текстурой [image] (если снимок удалось снять синхронно) и
/// гарантированно освобождает её через [dispose] после завершения или отмены
/// анимации.
class DissolvingMessageData {
  final Event event;
  final ui.Image? image;
  final double imagePixelRatio;
  final Size bubbleSize;
  final double rowHeight;
  final double rowWidth;
  final Offset bubbleOffsetInRow;
  final bool ownMessage;
  final Color fallbackColor;
  final String? nextOlderEventId;

  bool _disposed = false;

  DissolvingMessageData({
    required this.event,
    required this.image,
    required this.imagePixelRatio,
    required this.bubbleSize,
    required this.rowHeight,
    required this.rowWidth,
    required this.bubbleOffsetInRow,
    required this.ownMessage,
    required this.fallbackColor,
    this.nextOlderEventId,
  });

  String get eventId => event.eventId;
  bool get isDisposed => _disposed;

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    image?.dispose();
  }

  /// Синхронно снимает снимок и геометрию пузыря по его [bubbleKey] до того,
  /// как сообщение пропадёт из ленты. Возвращает `null`, если пузырь не
  /// смонтирован, не разложен или нулевого размера (например, вне экрана).
  static DissolvingMessageData? captureFromBubbleKey({
    required Event event,
    required GlobalKey bubbleKey,
    required bool ownMessage,
    required double devicePixelRatio,
    required Color fallbackColor,
    String? nextOlderEventId,
  }) {
    final bubbleContext = bubbleKey.currentContext;
    if (bubbleContext == null || !bubbleContext.mounted) return null;
    final ro = bubbleContext.findRenderObject();
    if (ro is! RenderRepaintBoundary || !ro.hasSize || ro.size.isEmpty) {
      return null;
    }

    final bubbleSize = ro.size;
    RenderBox? messageBox;
    bubbleContext.visitAncestorElements((element) {
      if (element.widget is Message) {
        final ancestorRo = element.renderObject;
        if (ancestorRo is RenderBox && ancestorRo.hasSize) {
          messageBox = ancestorRo;
        }
        return false;
      }
      return true;
    });

    final rowHeight = messageBox?.size.height ?? (bubbleSize.height + 8.0);
    final rowWidth = messageBox?.size.width ?? bubbleSize.width;
    final bubbleOffsetInRow = messageBox != null
        ? messageBox!.globalToLocal(ro.localToGlobal(Offset.zero))
        : Offset.zero;

    final maxBySide = _maxDissolveSnapshotSide / bubbleSize.longestSide;
    final pixelRatio = math
        .min(math.min(devicePixelRatio, 2.0), maxBySide)
        .clamp(0.5, 2.0);

    ui.Image? image;
    var needsPaint = false;
    assert(() {
      needsPaint = ro.debugNeedsPaint;
      return true;
    }());
    if (!needsPaint) {
      try {
        image = ro.toImageSync(pixelRatio: pixelRatio);
      } catch (_) {
        image = null;
      }
    }

    return DissolvingMessageData(
      event: event,
      image: image,
      imagePixelRatio: pixelRatio,
      bubbleSize: bubbleSize,
      rowHeight: rowHeight,
      rowWidth: rowWidth,
      bubbleOffsetInRow: bubbleOffsetInRow,
      ownMessage: ownMessage,
      fallbackColor: fallbackColor,
      nextOlderEventId: nextOlderEventId,
    );
  }
}

/// Координатор активных анимаций рассыпания и оптимистичного скрытия для
/// конкретного [ChatController].
///
/// Подключается через [Expando], чтобы не ломать тестовые `Fake` контроллеры и
/// не тратить память, пока в чате ничего не удалялось.
class MessageDissolveCoordinator {
  static final Expando<MessageDissolveCoordinator> _byController = Expando();

  static MessageDissolveCoordinator? maybeOf(ChatController controller) =>
      _byController[controller];

  static MessageDissolveCoordinator forController(ChatController controller) =>
      _byController[controller] ??= MessageDissolveCoordinator();

  static void disposeFor(ChatController controller) {
    final existing = _byController[controller];
    if (existing == null) return;
    existing.dispose();
    _byController[controller] = null;
  }

  final Map<String, DissolvingMessageData> _dissolving = {};
  final Set<String> _optimisticRedactedIds = {};
  final Set<String> _handledRedactionIds = {};

  bool get hasActive =>
      _dissolving.isNotEmpty || _optimisticRedactedIds.isNotEmpty;

  Map<String, DissolvingMessageData> get dissolving =>
      Map.unmodifiable(_dissolving);

  bool isDissolving(String eventId) => _dissolving.containsKey(eventId);

  bool isOptimisticallyRedacted(String eventId) =>
      _optimisticRedactedIds.contains(eventId);

  bool wasRedactionHandled(String eventId) =>
      _handledRedactionIds.contains(eventId);

  DissolvingMessageData? dataOf(String eventId) => _dissolving[eventId];

  /// Пометить событие как оптимистично удаляемое локально. Если передан
  /// [data], запускает анимацию рассыпания на месте пузыря.
  void startLocalDelete(String eventId, {DissolvingMessageData? data}) {
    _optimisticRedactedIds.add(eventId);
    _handledRedactionIds.add(eventId);
    if (data != null) {
      _dissolving.remove(eventId)?.dispose();
      _dissolving[eventId] = data;
    }
  }

  /// Запустить анимацию рассыпания для события, удалённого удалённо по sync.
  bool startRemoteDissolve(DissolvingMessageData data) {
    if (_handledRedactionIds.contains(data.eventId) ||
        _dissolving.containsKey(data.eventId)) {
      data.dispose();
      return false;
    }
    _handledRedactionIds.add(data.eventId);
    _dissolving[data.eventId] = data;
    return true;
  }

  /// Завершить анимацию и освободить GPU-текстуру.
  bool finishDissolving(String eventId) {
    final removed = _dissolving.remove(eventId);
    if (removed == null) return false;
    removed.dispose();
    return true;
  }

  /// Очистить флаг оптимистичного скрытия, когда `/sync` уже принёс
  /// `event.redacted == true`. До прихода `/sync` флаг удерживаем, чтобы
  /// сообщение не моргнуло обратно после завершения анимации.
  void markSyncedRedaction(String eventId) {
    _optimisticRedactedIds.remove(eventId);
  }

  /// Откатить оптимистичное удаление при сетевой/серверной ошибке.
  void rollbackLocalDelete(String eventId) {
    _optimisticRedactedIds.remove(eventId);
    _handledRedactionIds.remove(eventId);
    _dissolving.remove(eventId)?.dispose();
  }

  void dispose() {
    for (final item in _dissolving.values) {
      item.dispose();
    }
    _dissolving.clear();
    _optimisticRedactedIds.clear();
    _handledRedactionIds.clear();
  }
}

/// Вставляет рассыпающиеся сообщения в отфильтрованную ленту на их точные
/// позиции, не нарушая порядок и без мутации исходных списков.
List<Event> mergeDissolvingEvents({
  required List<Event> visibleEvents,
  required List<Event> rawTimelineEvents,
  required Map<String, DissolvingMessageData> dissolving,
}) {
  if (dissolving.isEmpty) return visibleEvents;

  final result = List<Event>.of(visibleEvents);
  final resultIds = {for (final e in result) e.eventId};

  // Сортируем рассыпающиеся элементы по их порядку в rawTimelineEvents (от
  // новых к старым), чтобы множественное удаление сохраняло исходный порядок.
  final rawIndexById = <String, int>{
    for (var i = 0; i < rawTimelineEvents.length; i++)
      rawTimelineEvents[i].eventId: i,
  };
  final pending =
      dissolving.values.where((d) => !resultIds.contains(d.eventId)).toList()
        ..sort((a, b) {
          final ia = rawIndexById[a.eventId] ?? 1 << 30;
          final ib = rawIndexById[b.eventId] ?? 1 << 30;
          return ia.compareTo(ib);
        });

  for (final data in pending) {
    var insertAt = result.length;
    final rawIndex = rawIndexById[data.eventId];
    if (rawIndex != null) {
      for (var k = rawIndex + 1; k < rawTimelineEvents.length; k++) {
        final olderId = rawTimelineEvents[k].eventId;
        final pos = result.indexWhere((e) => e.eventId == olderId);
        if (pos != -1) {
          insertAt = pos;
          break;
        }
      }
    } else if (data.nextOlderEventId != null) {
      final pos = result.indexWhere((e) => e.eventId == data.nextOlderEventId);
      if (pos != -1) insertAt = pos;
    }
    result.insert(insertAt, data.event);
    resultIds.add(data.eventId);
  }
  return result;
}

/// Предрасчитанная сетка частиц и буферы для одного вызова `Canvas.drawRawAtlas`.
@visibleForTesting
class DissolveParticleGrid {
  final int count;
  final double pixelRatio;
  final Float32List rects;
  final Float32List transforms;
  final Int32List colors;

  final Float32List _baseX;
  final Float32List _baseY;
  final Float32List _anchorX;
  final Float32List _anchorY;
  final Float32List _radius;
  final Float32List _delay;
  final Float32List _life;
  final Float32List _vx;
  final Float32List _vy;
  final Float32List _spin;
  final Float32List _flutterPhase;
  final Float32List _flutterAmp;
  final Float32List _minScale;

  /// Логические координаты, радиус и альфа для резервной отрисовки без `ui.Image`.
  final Float32List fallbackX;
  final Float32List fallbackY;
  final Float32List fallbackRadius;
  final Uint8List fallbackAlpha;

  DissolveParticleGrid._({
    required this.count,
    required this.pixelRatio,
    required this.rects,
    required this.transforms,
    required this.colors,
    required Float32List baseX,
    required Float32List baseY,
    required Float32List anchorX,
    required Float32List anchorY,
    required Float32List radius,
    required Float32List delay,
    required Float32List life,
    required Float32List vx,
    required Float32List vy,
    required Float32List spin,
    required Float32List flutterPhase,
    required Float32List flutterAmp,
    required Float32List minScale,
    required this.fallbackX,
    required this.fallbackY,
    required this.fallbackRadius,
    required this.fallbackAlpha,
  }) : _baseX = baseX,
       _baseY = baseY,
       _anchorX = anchorX,
       _anchorY = anchorY,
       _radius = radius,
       _delay = delay,
       _life = life,
       _vx = vx,
       _vy = vy,
       _spin = spin,
       _flutterPhase = flutterPhase,
       _flutterAmp = flutterAmp,
       _minScale = minScale;

  factory DissolveParticleGrid.build({
    required Size bubbleSize,
    required double pixelRatio,
    required int seed,
    required bool ownMessage,
    int? imageWidth,
    int? imageHeight,
  }) {
    final width = math.max(bubbleSize.width, 1.0);
    final height = math.max(bubbleSize.height, 1.0);
    final area = width * height;
    final cellSize = math
        .max(_baseParticleCellSize, math.sqrt(area / _maxParticlesPerBubble))
        .clamp(2.0, 4.5);

    final cols = math.max(1, (width / cellSize).ceil());
    final rows = math.max(1, (height / cellSize).ceil());
    final count = cols * rows;

    final rects = Float32List(count * 4);
    final transforms = Float32List(count * 4);
    final colors = Int32List(count);
    final baseX = Float32List(count);
    final baseY = Float32List(count);
    final anchorX = Float32List(count);
    final anchorY = Float32List(count);
    final radius = Float32List(count);
    final delay = Float32List(count);
    final life = Float32List(count);
    final vx = Float32List(count);
    final vy = Float32List(count);
    final spin = Float32List(count);
    final flutterPhase = Float32List(count);
    final flutterAmp = Float32List(count);
    final minScale = Float32List(count);
    final fallbackX = Float32List(count);
    final fallbackY = Float32List(count);
    final fallbackRadius = Float32List(count);
    final fallbackAlpha = Uint8List(count);

    final rand = math.Random(seed);
    final maxImgW = (imageWidth ?? (width * pixelRatio).round())
        .toDouble()
        .clamp(1.0, double.infinity);
    final maxImgH = (imageHeight ?? (height * pixelRatio).round())
        .toDouble()
        .clamp(1.0, double.infinity);
    final dirX = ownMessage ? -1.0 : 1.0;

    var idx = 0;
    for (var r = 0; r < rows; r++) {
      final y0 = r * cellSize;
      final y1 = math.min(y0 + cellSize, height);
      final cellH = math.max(y1 - y0, 0.5);
      final cy = y0 + cellH * 0.5;
      final ny = (cy / height).clamp(0.0, 1.0);

      for (var c = 0; c < cols; c++) {
        final x0 = c * cellSize;
        final x1 = math.min(x0 + cellSize, width);
        final cellW = math.max(x1 - x0, 0.5);
        final cx = x0 + cellW * 0.5;
        final nx = (cx / width).clamp(0.0, 1.0);

        final srcL = (x0 * pixelRatio).clamp(0.0, maxImgW - 0.5);
        final srcT = (y0 * pixelRatio).clamp(0.0, maxImgH - 0.5);
        final srcR = (x1 * pixelRatio).clamp(srcL + 0.5, maxImgW);
        final srcB = (y1 * pixelRatio).clamp(srcT + 0.5, maxImgH);

        final rOff = idx * 4;
        rects[rOff] = srcL;
        rects[rOff + 1] = srcT;
        rects[rOff + 2] = srcR;
        rects[rOff + 3] = srcB;

        baseX[idx] = cx;
        baseY[idx] = cy;
        anchorX[idx] = (srcR - srcL) * 0.5;
        anchorY[idx] = (srcB - srcT) * 0.5;
        radius[idx] = math.max(cellW, cellH) * 0.48;

        // Мягкая волна от края пузыря к центру ленты + органический шум.
        final wave = ownMessage
            ? (1.0 - nx) * 0.72 + (1.0 - ny) * 0.28
            : nx * 0.72 + (1.0 - ny) * 0.28;
        final d = (wave * 0.22 + rand.nextDouble() * 0.12).clamp(0.0, 0.34);
        delay[idx] = d;
        life[idx] = (0.44 + rand.nextDouble() * 0.22).clamp(0.38, 1.0 - d);

        final isFineMist = rand.nextDouble() < 0.32;
        final speedMult = isFineMist ? 1.4 : 1.0;

        vx[idx] =
            (dirX * (6.0 + rand.nextDouble() * 14.0) +
                (rand.nextDouble() - 0.5) * 26.0) *
            speedMult;
        vy[idx] =
            (-(6.0 + rand.nextDouble() * 18.0) +
                (rand.nextDouble() - 0.5) * 16.0) *
            speedMult;
        spin[idx] = (rand.nextDouble() - 0.5) * 0.7;
        flutterPhase[idx] = rand.nextDouble() * math.pi * 2.0;
        flutterAmp[idx] = (1.2 + rand.nextDouble() * 2.2) * speedMult;
        minScale[idx] = isFineMist ? 0.25 : (0.38 + rand.nextDouble() * 0.20);

        idx++;
      }
    }

    return DissolveParticleGrid._(
      count: count,
      pixelRatio: pixelRatio,
      rects: rects,
      transforms: transforms,
      colors: colors,
      baseX: baseX,
      baseY: baseY,
      anchorX: anchorX,
      anchorY: anchorY,
      radius: radius,
      delay: delay,
      life: life,
      vx: vx,
      vy: vy,
      spin: spin,
      flutterPhase: flutterPhase,
      flutterAmp: flutterAmp,
      minScale: minScale,
      fallbackX: fallbackX,
      fallbackY: fallbackY,
      fallbackRadius: fallbackRadius,
      fallbackAlpha: fallbackAlpha,
    );
  }

  /// Обновляет буферы [transforms]/[colors] (и резервные координаты) для
  /// прогресса [t] ∈ `[0.0, 1.0]` и левого верхнего угла пузыря ([originX], [originY]).
  void computeFrame(double t, double originX, double originY) {
    final invRatio = 1.0 / pixelRatio;
    for (var i = 0; i < count; i++) {
      final d = _delay[i];
      final l = _life[i];
      final rawLocal = (t - d) / l;
      final localT = rawLocal <= 0.0
          ? 0.0
          : rawLocal >= 1.0
          ? 1.0
          : rawLocal;

      final double px;
      final double py;
      final double scale;
      final double rot;
      final int alpha;

      if (localT == 0.0) {
        px = originX + _baseX[i];
        py = originY + _baseY[i];
        scale = 1.0;
        rot = 0.0;
        alpha = 255;
      } else {
        final inv = 1.0 - localT;
        // easeOutCubic для полёта, easeInCubic для плавного исчезновения.
        final moveT = 1.0 - inv * inv * inv;
        final fadeT = localT * localT * localT;
        final shrinkT = localT * localT;

        scale = 1.0 - (1.0 - _minScale[i]) * shrinkT;
        rot = _spin[i] * moveT;
        px =
            originX +
            _baseX[i] +
            _vx[i] * moveT +
            math.sin(localT * math.pi * 2.0 + _flutterPhase[i]) *
                _flutterAmp[i] *
                moveT;
        py = originY + _baseY[i] + _vy[i] * moveT;
        alpha = (255.0 * (1.0 - fadeT)).round().clamp(0, 255);
      }

      final effectiveScale = scale * invRatio;
      final scos = math.cos(rot) * effectiveScale;
      final ssin = math.sin(rot) * effectiveScale;
      final ax = _anchorX[i];
      final ay = _anchorY[i];

      final tOff = i * 4;
      transforms[tOff] = scos;
      transforms[tOff + 1] = ssin;
      transforms[tOff + 2] = px - scos * ax + ssin * ay;
      transforms[tOff + 3] = py - ssin * ax - scos * ay;

      colors[i] = Color.fromARGB(alpha, 255, 255, 255).toARGB32();
      fallbackX[i] = px;
      fallbackY[i] = py;
      fallbackRadius[i] = _radius[i] * scale;
      fallbackAlpha[i] = alpha;
    }
  }
}

/// Плитка-призрак удаляемого сообщения в [ChatEventList]: рассыпает снимок
/// пузыря на лёгкие частицы и мягко схлопывает высоту строки до `0`.
class MessageDissolveTile extends StatefulWidget {
  static const Duration duration = Duration(milliseconds: 520);

  final DissolvingMessageData data;
  final VoidCallback onCompleted;

  const MessageDissolveTile({
    required this.data,
    required this.onCompleted,
    super.key,
  });

  @override
  State<MessageDissolveTile> createState() => _MessageDissolveTileState();
}

class _MessageDissolveTileState extends State<MessageDissolveTile>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;
  late final DissolveParticleGrid _grid;
  bool _completedNotified = false;

  @override
  void initState() {
    super.initState();
    _grid = DissolveParticleGrid.build(
      bubbleSize: widget.data.bubbleSize,
      pixelRatio: widget.data.imagePixelRatio,
      seed: widget.data.eventId.hashCode,
      ownMessage: widget.data.ownMessage,
      imageWidth: widget.data.image?.width,
      imageHeight: widget.data.image?.height,
    );
    _controller = AnimationController(
      vsync: this,
      duration: MessageDissolveTile.duration,
    );
    _controller.addStatusListener((status) {
      if (status == AnimationStatus.completed && !_completedNotified) {
        _completedNotified = true;
        widget.onCompleted();
      }
    });
    _controller.forward();
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return IgnorePointer(
      child: LayoutBuilder(
        builder: (context, constraints) {
          final currentWidth = constraints.hasBoundedWidth
              ? constraints.maxWidth
              : widget.data.rowWidth;
          final originX = widget.data.ownMessage
              ? currentWidth -
                    (widget.data.rowWidth - widget.data.bubbleOffsetInRow.dx)
              : widget.data.bubbleOffsetInRow.dx;

          return AnimatedBuilder(
            animation: _controller,
            builder: (context, _) {
              final t = _controller.value;
              final heightFactor = t <= 0.28
                  ? 1.0
                  : 1.0 - Curves.easeInOutCubic.transform((t - 0.28) / 0.72);
              return SizedBox(
                width: double.infinity,
                height: (widget.data.rowHeight * heightFactor).clamp(
                  0.0,
                  double.infinity,
                ),
                child: CustomPaint(
                  painter: _MessageDissolvePainter(
                    data: widget.data,
                    grid: _grid,
                    progress: t,
                    originX: originX,
                    originY: widget.data.bubbleOffsetInRow.dy,
                  ),
                ),
              );
            },
          );
        },
      ),
    );
  }
}

class _MessageDissolvePainter extends CustomPainter {
  final DissolvingMessageData data;
  final DissolveParticleGrid grid;
  final double progress;
  final double originX;
  final double originY;

  static final Paint _atlasPaint = Paint()..filterQuality = FilterQuality.low;

  const _MessageDissolvePainter({
    required this.data,
    required this.grid,
    required this.progress,
    required this.originX,
    required this.originY,
  });

  @override
  void paint(Canvas canvas, Size size) {
    if (progress >= 1.0) return;
    grid.computeFrame(progress, originX, originY);

    final image = data.image;
    if (image != null && !data.isDisposed) {
      canvas.drawRawAtlas(
        image,
        grid.transforms,
        grid.rects,
        grid.colors,
        BlendMode.modulate,
        null,
        _atlasPaint,
      );
      return;
    }

    final paint = Paint()..style = PaintingStyle.fill;
    final baseColor = data.fallbackColor;
    for (var i = 0; i < grid.count; i++) {
      final alpha = grid.fallbackAlpha[i];
      if (alpha <= 0) continue;
      paint.color = baseColor.withAlpha(alpha);
      canvas.drawCircle(
        Offset(grid.fallbackX[i], grid.fallbackY[i]),
        grid.fallbackRadius[i],
        paint,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _MessageDissolvePainter oldDelegate) =>
      oldDelegate.progress != progress ||
      oldDelegate.originX != originX ||
      oldDelegate.originY != originY ||
      !identical(oldDelegate.data, data);
}

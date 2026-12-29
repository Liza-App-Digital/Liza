import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:matrix/matrix.dart';

import 'package:liza/utils/app_foreground_clock.dart';
import 'package:liza/utils/journey.dart';
import 'package:liza/utils/media_qoe_session.dart';

/// Учитываем показ отдельно от sync и HTTP. Ключ остаётся на устройстве.
abstract final class ResultScreen {
  static final _listeners = <String, Set<VoidCallback>>{};
  static final _pending = JourneyPending<_Result>(
    ttl: const Duration(minutes: 3),
    onExpire: (_, result) => result.finish('unknown'),
  );

  static String _key(Event e, bool voice) =>
      '${e.room.client.clientName}|${e.room.id}|${e.eventId}|$voice';

  static void ready(
    Event e,
    String surface,
    int start,
    AppClockMark mark, {
    int? serverMs,
    int? sendMs,
    bool audio = false,
  }) {
    if (Journey.sink == null) return;
    final now = Journey.clock();
    final key = _key(e, surface == 'transcribe');
    _pending.put(
      key,
      _Result(start, now, mark, {
        'surface': surface,
        'server_ms': ?serverMs,
        'send_ms': ?sendMs,
        'audio': audio,
        ...MediaQoe.tags(roomId: e.room.id, eventId: e.eventId),
      }),
    );
    for (final notify in _listeners[key] ?? const <VoidCallback>{}) {
      notify();
    }
  }

  static void detach(String name) =>
      _pending.removeWhere((key) => key.startsWith('$name|'));

  static void resetForTest() => _pending.clear();

  static void shown(Event event, {bool voice = false}) {
    if (AppForegroundClock.inBackground) return;
    _pending.take(_key(event, voice))?.finish('shown');
  }

  static Widget track(Event event, Widget child, {bool voice = false}) {
    // Сохраняем дерево дочернего сообщения при повторном build после показа.
    return _ScreenProbe(event: event, voice: voice, child: child);
  }
}

class _Result {
  _Result(this.start, this.ready, this.mark, this.data);
  final int start, ready;
  final AppClockMark mark;
  final Map<String, Object> data;
  void finish(String outcome) {
    final now = Journey.clock();
    Journey.record('result_screen', outcome, {
      ...data,
      'wait_ms': (now - start).clamp(0, 86400000),
      'ready_ms': (ready - start).clamp(0, 86400000),
      'bg_during': mark.bgDuring,
    });
  }
}

class _ScreenProbe extends StatefulWidget {
  const _ScreenProbe({
    required this.event,
    required this.voice,
    required this.child,
  });
  final Event event;
  final bool voice;
  final Widget child;
  @override
  State<_ScreenProbe> createState() => _ScreenProbeState();
}

class _ScreenProbeState extends State<_ScreenProbe>
    with WidgetsBindingObserver {
  ScrollPosition? position;
  bool scheduled = false;
  bool get pending => ResultScreen._pending.containsKey(
    ResultScreen._key(widget.event, widget.voice),
  );
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    subscribe();
  }

  String get key => ResultScreen._key(widget.event, widget.voice);
  void subscribe() => (ResultScreen._listeners[key] ??= {}).add(onReady);
  void unsubscribe(String oldKey) {
    final listeners = ResultScreen._listeners[oldKey];
    listeners?.remove(onReady);
    if (listeners?.isEmpty == true) ResultScreen._listeners.remove(oldKey);
  }

  void onReady() {
    position?.removeListener(check);
    if (pending) position?.addListener(check);
    check();
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  @override
  void didUpdateWidget(_ScreenProbe oldWidget) {
    super.didUpdateWidget(oldWidget);
    final oldKey = ResultScreen._key(oldWidget.event, oldWidget.voice);
    if (oldKey == key) return;
    unsubscribe(oldKey);
    subscribe();
    onReady();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    position?.removeListener(check);
    position = Scrollable.maybeOf(context)?.position;
    if (pending) position?.addListener(check);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) check();
  }

  void check() {
    if (scheduled || !pending) return;
    scheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      scheduled = false;
      if (!mounted ||
          AppForegroundClock.inBackground ||
          !TickerMode.valuesOf(context).enabled ||
          ModalRoute.of(context)?.isCurrent == false) {
        return;
      }
      final box = context.findRenderObject();
      if (box is! RenderBox || !box.attached || !box.hasSize) return;
      final viewport = RenderAbstractViewport.maybeOf(box);
      if (viewport is! RenderBox) return;
      final parent = viewport as RenderBox;
      final rect = box.localToGlobal(Offset.zero) & box.size;
      if (!rect.overlaps(parent.localToGlobal(Offset.zero) & parent.size)) {
        return;
      }
      ResultScreen.shown(widget.event, voice: widget.voice);
      position?.removeListener(check);
    });
  }

  @override
  Widget build(BuildContext context) {
    if (pending) ModalRoute.isCurrentOf(context);
    check();
    return widget.child;
  }

  @override
  void dispose() {
    position?.removeListener(check);
    unsubscribe(key);
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }
}

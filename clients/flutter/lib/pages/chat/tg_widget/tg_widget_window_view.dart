import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat/tg_widget/tg_widget_engine.dart';

/// Что окну нужно от главного движка: документ и пересылка каждого шага
/// движка назад. Реализация — `RemoteMiniAppHostApi`; в тестах — фейк.
abstract interface class TgWidgetWindowHost {
  Future<String?> fetchWidgetDocument();
  Future<void> widgetEngineReady();
  Future<void> widgetMessage(String raw);
  Future<void> widgetPointer(Map<String, Object?> pointer);
  Future<void> widgetStage(String stage);
}

/// Движок окна для виджета: WebView отдаёт кадры сам, постер окну не нужен.
class TgWidgetWindowController {
  TgWidgetEngineHandle? _handle;

  void attach(TgWidgetEngineHandle handle) => _handle = handle;

  void detach() => _handle = null;

  Future<void> send(String json) async {
    final handle = _handle;
    if (handle == null) return;
    await handle.send(json);
  }
}

/// Живой виджет в отдельном окне ОС.
///
/// Здесь только движок и пересылка его колбэков в главное окно: сессия
/// (подпись, Web Storage, запросы боту, mxc) живёт в главном движке, потому
/// что у окна нет Matrix-клиента. Документ приходит готовым и подписанным.
class TgWidgetWindowView extends StatefulWidget {
  final TgWidgetWindowHost host;
  final TgWidgetWindowController controller;

  const TgWidgetWindowView({
    required this.host,
    required this.controller,
    super.key,
  });

  @override
  State<TgWidgetWindowView> createState() => _TgWidgetWindowViewState();
}

class _TgWidgetWindowViewState extends State<TgWidgetWindowView> {
  String? _document;
  bool _failed = false;
  final _pointer = _SlopPointerFilter();

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void dispose() {
    widget.controller.detach();
    super.dispose();
  }

  /// Канал главного окна регистрируется асинхронно и может быть ещё не готов
  /// на первом кадре: короткий ретрай, иначе окно показало бы «виджета нет»
  /// из-за гонки старта.
  static const int _documentAttempts = 20;
  static const Duration _documentRetryDelay = Duration(milliseconds: 100);

  Future<void> _load() async {
    for (var attempt = 0; attempt <= _documentAttempts; attempt++) {
      try {
        final document = await widget.host.fetchWidgetDocument();
        if (!mounted) return;
        // null — хост отказал (виджет нельзя показать живым): окно так и не
        // должно было открыться, но если оно здесь — показываем, что виджета нет.
        setState(() {
          _document = document;
          _failed = document == null;
        });
        return;
      } catch (_) {
        if (!mounted) return;
        if (attempt == _documentAttempts) {
          setState(() => _failed = true);
          return;
        }
        await Future<void>.delayed(_documentRetryDelay);
      }
    }
  }

  void _forwardPointer(PointerEvent event) {
    final payload = _pointer.filter(event);
    if (payload == null) return;
    unawaited(widget.host.widgetPointer(payload));
  }

  @override
  Widget build(BuildContext context) {
    final document = _document;
    final l10n = L10n.of(context);
    if (document == null) {
      return Center(
        child: Text(
          _failed ? l10n.widgetStopped : l10n.widgetLoading,
          key: const ValueKey('tg-widget-window-note'),
          style: TextStyle(color: Theme.of(context).colorScheme.onSurfaceVariant),
        ),
      );
    }
    return TgWidgetEngines.builder(
      TgWidgetEngineConfig(
        document: document,
        scrollable: true,
        onMessage: (raw) => unawaited(widget.host.widgetMessage(raw)),
        onCreated: (handle) {
          widget.controller.attach(handle);
          unawaited(widget.host.widgetEngineReady());
        },
        onStage: (stage) => unawaited(widget.host.widgetStage(stage)),
        onPointer: _forwardPointer,
        // Окно только нативное: iframe-активация и навигация не приходят.
        onActivation: () {},
        onUnexpectedNavigation: () {},
      ),
    );
  }
}

/// Касания через RPC: шлём down/up/cancel и только те move, что ушли за
/// порог тапа. Иначе перетаскивание по виджету гнало бы по событию на кадр.
class _SlopPointerFilter {
  int? _pointer;
  Offset? _down;
  bool _moved = false;

  Map<String, Object?>? filter(PointerEvent event) {
    if (event is PointerDownEvent) {
      _pointer = event.pointer;
      _down = event.position;
      _moved = false;
      return _payload('down', event, buttons: event.buttons);
    }
    if (event.pointer != _pointer) return null;
    if (event is PointerMoveEvent) {
      final down = _down;
      if (down == null) return null;
      if (!_moved && (event.position - down).distance > kTouchSlop) {
        _moved = true;
        return _payload('move', event);
      }
      return null;
    }
    if (event is PointerUpEvent) {
      _pointer = null;
      _down = null;
      return _payload('up', event);
    }
    if (event is PointerCancelEvent) {
      _pointer = null;
      _down = null;
      return _payload('cancel', event);
    }
    return null;
  }

  Map<String, Object?> _payload(
    String kind,
    PointerEvent event, {
    int buttons = 0,
  }) => {
    'kind': kind,
    'pointer': event.pointer,
    'x': event.position.dx,
    'y': event.position.dy,
    'buttons': buttons,
  };
}

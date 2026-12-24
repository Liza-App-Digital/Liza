import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

/// Семантический тон единого всплывающего уведомления.
enum AppToastTone {
  /// Подтверждение действия (копирование, приглашение, сохранение).
  success,

  /// Нейтральный статус или подсказка.
  info,

  /// Ошибка или предупреждение (показывается дольше, контрастный тон ошибки).
  error,
}

/// Длительность показа по умолчанию для каждого тона.
const Duration appToastSuccessDuration = Duration(milliseconds: 2000);
const Duration appToastInfoDuration = Duration(milliseconds: 2500);
const Duration appToastErrorDuration = Duration(milliseconds: 3500);

/// Отступ плашки над верхним краем поля ввода (композера) в чате.
const double appToastComposerGap = 12.0;

/// Отступ плашки от нижнего края экрана (или клавиатуры), когда композера нет.
const double appToastBottomGap = 24.0;

/// Ключ пилла единого всплывающего уведомления по умолчанию.
const Key appToastPillKey = ValueKey('app_toast_pill');

Duration defaultDurationForAppToastTone(AppToastTone tone) => switch (tone) {
  AppToastTone.success => appToastSuccessDuration,
  AppToastTone.info => appToastInfoDuration,
  AppToastTone.error => appToastErrorDuration,
};

/// Живой реестр экранных координат для позиционирования [AppToastPill]:
/// - [composerRect] — блок поля ввода (включая панель ответа, многострочный
///   текст и эмодзи-пикер) в открытом чате;
/// - [contentPaneRect] — активная правая колонка в двухколоночной раскладке,
///   чтобы на десктопе плашка центрировалась по рабочей области, а не наезжала
///   на список чатов.
class AppToastAnchorRegistry {
  static final ValueNotifier<Rect?> composerRect = ValueNotifier<Rect?>(null);
  static final ValueNotifier<Rect?> contentPaneRect = ValueNotifier<Rect?>(
    null,
  );

  static Object? _composerOwner;
  static Object? _paneOwner;

  static void updateComposer(Object owner, Rect? rect) {
    _composerOwner = owner;
    if (composerRect.value != rect) {
      composerRect.value = rect;
    }
  }

  static void clearComposer(Object owner) {
    if (identical(_composerOwner, owner)) {
      _composerOwner = null;
      if (composerRect.value != null) {
        composerRect.value = null;
      }
    }
  }

  static void updateContentPane(Object owner, Rect? rect) {
    _paneOwner = owner;
    if (contentPaneRect.value != rect) {
      contentPaneRect.value = rect;
    }
  }

  static void clearContentPane(Object owner) {
    if (identical(_paneOwner, owner)) {
      _paneOwner = null;
      if (contentPaneRect.value != null) {
        contentPaneRect.value = null;
      }
    }
  }

  @visibleForTesting
  static void resetForTesting() {
    _composerOwner = null;
    _paneOwner = null;
    composerRect.value = null;
    contentPaneRect.value = null;
  }
}

enum _AppToastAnchorKind { composer, contentPane }

/// Обёртка-якорь, сообщающая [AppToastAnchorRegistry] живые координаты поля
/// ввода чата или активной правой колонки при каждом изменении лэйаута и
/// метрик окна/клавиатуры.
class AppToastAnchor extends StatefulWidget {
  final Widget child;
  final _AppToastAnchorKind _kind;

  const AppToastAnchor.composer({required this.child, super.key})
    : _kind = _AppToastAnchorKind.composer;

  const AppToastAnchor.contentPane({required this.child, super.key})
    : _kind = _AppToastAnchorKind.contentPane;

  @override
  State<AppToastAnchor> createState() => _AppToastAnchorState();
}

class _AppToastAnchorState extends State<AppToastAnchor>
    with WidgetsBindingObserver {
  final GlobalKey _childKey = GlobalKey();
  bool _scheduled = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _scheduleMeasure();
  }

  @override
  void didUpdateWidget(covariant AppToastAnchor oldWidget) {
    super.didUpdateWidget(oldWidget);
    _scheduleMeasure();
  }

  @override
  void didChangeMetrics() {
    _scheduleMeasure();
  }

  void _scheduleMeasure() {
    if (_scheduled) return;
    _scheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _scheduled = false;
      _measure();
    });
  }

  void _measure() {
    if (!mounted) return;
    final box = _childKey.currentContext?.findRenderObject() as RenderBox?;
    if (box == null || !box.attached || !box.hasSize) return;
    final rect = box.localToGlobal(Offset.zero) & box.size;
    if (widget._kind == _AppToastAnchorKind.composer) {
      AppToastAnchorRegistry.updateComposer(this, rect);
    } else {
      AppToastAnchorRegistry.updateContentPane(this, rect);
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    if (widget._kind == _AppToastAnchorKind.composer) {
      AppToastAnchorRegistry.clearComposer(this);
    } else {
      AppToastAnchorRegistry.clearContentPane(this);
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return _LayoutNotifyBox(
      onLayout: _scheduleMeasure,
      child: KeyedSubtree(key: _childKey, child: widget.child),
    );
  }
}

class _LayoutNotifyBox extends SingleChildRenderObjectWidget {
  final VoidCallback onLayout;

  const _LayoutNotifyBox({required this.onLayout, required super.child});

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderLayoutNotifyBox(onLayout);

  @override
  void updateRenderObject(
    BuildContext context,
    covariant _RenderLayoutNotifyBox renderObject,
  ) {
    renderObject.onLayout = onLayout;
  }
}

class _RenderLayoutNotifyBox extends RenderProxyBox {
  VoidCallback onLayout;

  _RenderLayoutNotifyBox(this.onLayout);

  @override
  void performLayout() {
    super.performLayout();
    onLayout();
  }
}

/// Снимок хоста уведомлений, который безопасно переживает `await`,
/// `Navigator.pop()` и `context.go(...)`, т.к. держит корневой [OverlayState]
/// (с запасным [ScaffoldMessengerState] для минимальных тестовых деревьев).
class AppToastMessenger {
  final OverlayState? overlay;
  final ScaffoldMessengerState? fallbackMessenger;

  const AppToastMessenger._(this.overlay, this.fallbackMessenger);

  factory AppToastMessenger.of(BuildContext context) => AppToastMessenger._(
    Overlay.maybeOf(context, rootOverlay: true),
    ScaffoldMessenger.maybeOf(context),
  );

  void show(
    String message, {
    AppToastTone tone = AppToastTone.info,
    Duration? duration,
    Key pillKey = appToastPillKey,
  }) => showAppToastFromHost(
    overlay: overlay,
    fallbackMessenger: fallbackMessenger,
    message: message,
    tone: tone,
    duration: duration,
    pillKey: pillKey,
  );
}

/// Компактный неблокирующий пилл-тост над полем ввода (с отступом `12 px`).
///
/// В открытом чате автоматически парит над верхним краем композера (включая
/// панель ответа, многострочный ввод и клавиатуру) и центрируется по колонке
/// чата; на экранах без композера показывается в `24 px` от нижнего края по
/// центру активной панели. Пропускает клики сквозь себя (`IgnorePointer`);
/// повторный вызов сразу заменяет предыдущий тост без очереди.
void showAppToast(
  BuildContext context,
  String message, {
  AppToastTone tone = AppToastTone.info,
  Duration? duration,
  OverlayState? overlay,
  Key pillKey = appToastPillKey,
}) {
  final targetOverlay = overlay ?? Overlay.maybeOf(context, rootOverlay: true);
  showAppToastFromHost(
    overlay: targetOverlay,
    fallbackMessenger: ScaffoldMessenger.maybeOf(context),
    message: message,
    tone: tone,
    duration: duration,
    pillKey: pillKey,
  );
}

/// Показывает тост через заранее захваченный [OverlayState] (или запасной
/// [ScaffoldMessengerState], если в дереве нет [Overlay]).
void showAppToastFromHost({
  required OverlayState? overlay,
  required String message,
  ScaffoldMessengerState? fallbackMessenger,
  AppToastTone tone = AppToastTone.info,
  Duration? duration,
  Key pillKey = appToastPillKey,
}) {
  final effectiveDuration = duration ?? defaultDurationForAppToastTone(tone);
  if (overlay == null || !overlay.mounted) {
    if (fallbackMessenger == null || !fallbackMessenger.mounted) return;
    final colors = Theme.of(fallbackMessenger.context).colorScheme;
    final isError = tone == AppToastTone.error;
    fallbackMessenger
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          backgroundColor: isError ? colors.errorContainer : null,
          content: Text(
            message,
            maxLines: 3,
            overflow: TextOverflow.ellipsis,
            style: isError ? TextStyle(color: colors.onErrorContainer) : null,
          ),
          duration: effectiveDuration,
          showCloseIcon: false,
          persist: false,
        ),
      );
    return;
  }

  dismissActiveAppToast();

  late final OverlayEntry entry;
  entry = OverlayEntry(
    builder: (_) => _AppToastOverlay(
      message: message,
      tone: tone,
      duration: effectiveDuration,
      pillKey: pillKey,
      onFinished: () {
        if (identical(_activeAppToastEntry, entry)) {
          _activeAppToastEntry = null;
        }
        if (entry.mounted) {
          entry.remove();
        }
      },
      onDisposed: () {
        if (identical(_activeAppToastEntry, entry)) {
          _activeAppToastEntry = null;
        }
      },
    ),
  );
  _activeAppToastEntry = entry;
  overlay.insert(entry);
}

OverlayEntry? _activeAppToastEntry;

/// Немедленно скрывает активный тост, если он сейчас на экране.
void dismissActiveAppToast() {
  final current = _activeAppToastEntry;
  _activeAppToastEntry = null;
  if (current != null && current.mounted) {
    current.remove();
  }
}

/// Публичный виджет пилла единого тоста.
class AppToastPill extends StatelessWidget {
  final String message;
  final AppToastTone tone;

  const AppToastPill({required this.message, required this.tone, super.key});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;
    final neutralBg = isDark
        ? colors.surfaceContainerHighest
        : colors.inverseSurface;
    final neutralFg = isDark ? colors.onSurface : colors.onInverseSurface;
    final neutralBorder = isDark
        ? colors.outlineVariant.withAlpha(110)
        : colors.onInverseSurface.withAlpha(28);

    final (bg, fg, border, icon) = switch (tone) {
      AppToastTone.success => (
        neutralBg,
        neutralFg,
        neutralBorder,
        Icons.check_rounded,
      ),
      AppToastTone.info => (
        neutralBg,
        neutralFg,
        neutralBorder,
        Icons.info_outline_rounded,
      ),
      AppToastTone.error => (
        colors.errorContainer,
        colors.onErrorContainer,
        colors.error.withAlpha(90),
        Icons.error_outline_rounded,
      ),
    };

    return Semantics(
      liveRegion: true,
      container: true,
      child: Material(
        color: bg,
        elevation: 6,
        shadowColor: Colors.black.withAlpha(isDark ? 140 : 60),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(20),
          side: BorderSide(color: border),
        ),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 420),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(icon, size: 16, color: fg),
                const SizedBox(width: 8),
                Flexible(
                  child: Text(
                    message,
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodyMedium?.copyWith(color: fg),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _AppToastOverlay extends StatefulWidget {
  final String message;
  final AppToastTone tone;
  final Duration duration;
  final Key pillKey;
  final VoidCallback onFinished;
  final VoidCallback onDisposed;

  const _AppToastOverlay({
    required this.message,
    required this.tone,
    required this.duration,
    required this.pillKey,
    required this.onFinished,
    required this.onDisposed,
  });

  @override
  State<_AppToastOverlay> createState() => _AppToastOverlayState();
}

class _AppToastOverlayState extends State<_AppToastOverlay>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;
  late final Animation<double> _opacity;
  late final Animation<Offset> _offset;
  Timer? _hideTimer;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 150),
      reverseDuration: const Duration(milliseconds: 160),
    );
    _opacity = CurvedAnimation(parent: _controller, curve: Curves.easeOut);
    _offset = Tween<Offset>(
      begin: const Offset(0, 0.25),
      end: Offset.zero,
    ).animate(CurvedAnimation(parent: _controller, curve: Curves.easeOutCubic));
    _controller.forward();
    _hideTimer = Timer(widget.duration, _startDismiss);
  }

  void _startDismiss() {
    if (!mounted) return;
    _controller.reverse().whenComplete(() {
      if (mounted) widget.onFinished();
    });
  }

  @override
  void dispose() {
    _hideTimer?.cancel();
    _controller.dispose();
    widget.onDisposed();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final media = MediaQuery.of(context);
    final screen = media.size;
    final bottomInset = math.max(
      media.viewInsets.bottom,
      media.viewPadding.bottom,
    );
    final topSafe = media.viewPadding.top + 16;

    return ListenableBuilder(
      listenable: Listenable.merge([
        AppToastAnchorRegistry.composerRect,
        AppToastAnchorRegistry.contentPaneRect,
      ]),
      builder: (context, _) {
        final composer = AppToastAnchorRegistry.composerRect.value;
        final pane = AppToastAnchorRegistry.contentPaneRect.value;

        final hasVisibleComposer =
            composer != null &&
            composer.height > 0 &&
            composer.width > 0 &&
            composer.top > topSafe &&
            composer.top <= screen.height + 1;

        final double left;
        final double width;
        final double bottom;

        if (hasVisibleComposer) {
          left = composer.left.clamp(0.0, screen.width);
          width = math.min(composer.width, screen.width - left);
          final aboveComposer =
              (screen.height - composer.top) + appToastComposerGap;
          final maxBottom = math.max(
            bottomInset + appToastComposerGap,
            screen.height - topSafe - 56,
          );
          bottom = aboveComposer.clamp(
            bottomInset + appToastComposerGap,
            maxBottom,
          );
        } else {
          if (pane != null && pane.width > 0 && pane.left < screen.width) {
            left = pane.left.clamp(0.0, screen.width);
            width = math.min(pane.width, screen.width - left);
          } else {
            left = 0;
            width = screen.width;
          }
          bottom = bottomInset + appToastBottomGap;
        }

        return Positioned(
          left: left,
          width: width,
          bottom: bottom,
          child: IgnorePointer(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Align(
                alignment: Alignment.bottomCenter,
                child: FadeTransition(
                  opacity: _opacity,
                  child: SlideTransition(
                    position: _offset,
                    child: AppToastPill(
                      key: widget.pillKey,
                      message: widget.message,
                      tone: widget.tone,
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

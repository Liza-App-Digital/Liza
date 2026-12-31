import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show SelectionRegistrar;

import 'package:flutter_linkify/flutter_linkify.dart' show LinkCallback;
import 'package:linkify/linkify.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/utils/clipboard_safe.dart';
import 'package:liza/utils/url_launcher.dart';
import 'package:liza/widgets/adaptive_dialogs/show_modal_action_popup.dart';
import 'package:liza/widgets/copy_toast.dart';

/// Контекстное меню ССЫЛКИ (паритет с Liza, LABA-1965): правый клик
/// (desktop/web) или долгое нажатие (mobile) по ссылке показывают это меню
/// вместо контекстного меню всего сообщения. Действия — «Открыть» и
/// «Копировать ссылку». Вид адаптивный: шторка снизу на Android/Windows/Linux,
/// CupertinoActionSheet на iOS/macOS (через [showModalActionPopup]).
Future<void> showLinkContextMenu(BuildContext context, String url) async {
  final l10n = L10n.of(context);
  final overlay = Overlay.maybeOf(context, rootOverlay: true);
  final action = await showModalActionPopup<_LinkMenuAction>(
    context: context,
    title: url,
    cancelLabel: l10n.cancel,
    actions: [
      AdaptiveModalAction(
        value: _LinkMenuAction.open,
        label: l10n.open,
        icon: const Icon(Icons.open_in_new_outlined),
      ),
      AdaptiveModalAction(
        value: _LinkMenuAction.copy,
        label: l10n.copyLink,
        icon: const Icon(Icons.copy_outlined),
      ),
    ],
  );
  switch (action) {
    case _LinkMenuAction.open:
      if (context.mounted) UrlLauncher(context, url).launchUrl();
    case _LinkMenuAction.copy:
      final copied = await copyTextToClipboard(url);
      if (!copied) break;
      if (context.mounted) {
        showCopyToast(context, l10n.linkCopied, overlay: overlay);
      } else if (overlay != null && overlay.mounted) {
        showCopyToast(overlay.context, l10n.linkCopied, overlay: overlay);
      }
    case null:
      break;
  }
}

enum _LinkMenuAction { open, copy }

/// Строит инлайн-спаны текста с автоопределением ссылок (замена [LinkifySpan]),
/// где каждая ссылка по тапу открывается ([onOpen]), а по правому клику
/// (desktop) / долгому нажатию (mobile) показывает [showLinkContextMenu].
///
/// Распознаватели складываются в [recognizerPool] — вызывающая сторона обязана
/// звать [disposeRecognizers] при перестройке и в `dispose()` (иначе утечка:
/// спаны пересоздаются на каждый build ленты). Живя в самом спане, распознаватель
/// работает на любой глубине вложенных `Text.rich` — координатный hit-test не
/// нужен, Flutter сам маршрутизирует указатель по глифам.
List<InlineSpan> buildLinkifiedSpans({
  required BuildContext context,
  required String text,
  required TextStyle? textStyle,
  required TextStyle linkStyle,
  required LinkCallback onOpen,
  required List<GestureRecognizer> recognizerPool,
  LinkifyOptions options = const LinkifyOptions(humanize: false),
}) {
  final elements = linkify(
    text,
    options: options,
    linkifiers: defaultLinkifiers,
  );
  return [
    for (final element in elements)
      if (element is LinkableElement)
        TextSpan(
          text: element.text,
          style: linkStyle,
          mouseCursor: SystemMouseCursors.click,
          recognizer: buildLinkRecognizer(
            context: context,
            url: element.url,
            onOpen: () => onOpen(element),
            pool: recognizerPool,
          ),
        )
      else
        TextSpan(text: element.text, style: textStyle),
  ];
}

/// Освобождает и очищает пул распознавателей ссылок.
void disposeRecognizers(List<GestureRecognizer> pool) {
  for (final recognizer in pool) {
    recognizer.dispose();
  }
  pool.clear();
}

GestureRecognizer buildLinkRecognizer({
  required BuildContext context,
  required String url,
  required VoidCallback onOpen,
  required List<GestureRecognizer> pool,
}) {
  final selection = context
      .findAncestorStateOfType<_SelectableMessageTextState>();
  void openMenu() {
    selection?._cancel();
    if (context.mounted) showLinkContextMenu(context, url);
  }

  final recognizer = _LinkGestureRecognizer(openMenu, selection)
    ..onTap = onOpen
    ..onSecondaryTap = openMenu;
  pool.add(recognizer);
  return recognizer;
}

/// У TextSpan только один слот. Передаём первичный указатель также штатному
/// распознавателю удержания, чтобы оба участвовали в одной арене со скроллом.
class _LinkGestureRecognizer extends TapGestureRecognizer {
  final LongPressGestureRecognizer _hold = LongPressGestureRecognizer();

  final _SelectableMessageTextState? selection;

  _LinkGestureRecognizer(VoidCallback onHold, this.selection) {
    _hold.onLongPress = onHold;
  }

  @override
  void addAllowedPointer(PointerDownEvent event) {
    if (event.buttons == kPrimaryButton) {
      _hold.addPointer(event);
      if (event.kind == PointerDeviceKind.touch && selection != null) {
        // Оба касания нужны SelectionArea. Открываем только подтверждённый
        // одиночный тап, не выигрывая у выделения арену первого касания.
        selection!.linkDown(event, onTap!);
        return;
      }
    }
    super.addAllowedPointer(event);
  }

  @override
  void dispose() {
    _hold.dispose();
    super.dispose();
  }
}

/// Область выделения ровно одного сообщения. Пока пользователь выбирает
/// фрагмент, ни первый, ни второй тап не должен запустить URL или звонок.
class SelectableMessageText extends StatefulWidget {
  final Widget child;
  const SelectableMessageText({required this.child, super.key});

  // В выделение включаем только текст, без имени, цитаты, реакций и времени.
  static Widget body(BuildContext context, Widget text) {
    final scope = context
        .dependOnInheritedWidgetOfExactType<_MessageRegistrar>();
    if (scope == null) return text;
    return SelectionRegistrarScope(registrar: scope.registrar, child: text);
  }

  @override
  State<SelectableMessageText> createState() => _SelectableMessageTextState();
}

class _SelectableMessageTextState extends State<SelectableMessageText> {
  Timer? _openTimer;
  PointerDownEvent? _down;
  VoidCallback? _open;
  bool _selecting = false;

  void linkDown(PointerDownEvent event, VoidCallback open) {
    _down = event;
    _open = open;
  }

  void _cancel() {
    _down = null;
    _open = null;
    _openTimer?.cancel();
    _openTimer = null;
  }

  @override
  void dispose() {
    _cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Listener(
    onPointerDown: (event) {
      if (_openTimer != null || _selecting || _down?.pointer != event.pointer) {
        _cancel();
      }
    },
    onPointerMove: (event) {
      final down = _down;
      if (down != null &&
          (event.position - down.position).distance > kTouchSlop) {
        _cancel();
      }
    },
    onPointerCancel: (_) => _cancel(),
    onPointerUp: (event) {
      final down = _down;
      final open = _open;
      if (down == null || open == null || down.pointer != event.pointer) return;
      _down = null;
      _open = null;
      if (_selecting || event.timeStamp - down.timeStamp >= kLongPressTimeout) {
        return;
      }
      _openTimer = Timer(kDoubleTapTimeout, () {
        _openTimer = null;
        if (mounted && !_selecting) open();
      });
    },
    child: SelectionArea(
      onSelectionChanged: (content) {
        _selecting = content != null && content.plainText.isNotEmpty;
        if (_selecting) _cancel();
      },
      child: Builder(
        builder: (context) => _MessageRegistrar(
          registrar: SelectionContainer.maybeOf(context)!,
          child: SelectionContainer.disabled(child: widget.child),
        ),
      ),
    ),
  );
}

class _MessageRegistrar extends InheritedWidget {
  final SelectionRegistrar registrar;
  const _MessageRegistrar({required this.registrar, required super.child});

  @override
  bool updateShouldNotify(_MessageRegistrar oldWidget) =>
      registrar != oldWidget.registrar;
}

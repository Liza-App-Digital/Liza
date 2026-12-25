import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:web/web.dart' as web;

bool _isKeyboardLikelyClosed() {
  final viewport = web.window.visualViewport;
  final innerHeight = web.window.innerHeight;
  if (viewport == null || innerHeight <= 0) return false;
  // Когда клавиатура iOS открыта, visualViewport.height сжимается минимум на
  // ~30–40%. Порог 0.85 надёжно отличает закрытую клавиатуру от открытой.
  return viewport.height >= innerHeight * 0.85;
}

web.HTMLElement? _findFlutterTextInputElement() {
  final active = web.document.activeElement;
  if (active != null && _isFlutterTextInput(active)) {
    return active as web.HTMLElement;
  }
  final direct = web.document.querySelector(
    'input.flt-text-editing, textarea.flt-text-editing',
  );
  if (direct != null) return direct as web.HTMLElement;
  final host = web.document.querySelector('flutter-view, flt-glass-pane');
  final shadow = host?.shadowRoot;
  if (shadow != null) {
    final inside = shadow.querySelector(
      'input.flt-text-editing, textarea.flt-text-editing',
    );
    if (inside != null) return inside as web.HTMLElement;
  }
  return null;
}

bool _isFlutterTextInput(web.Element element) {
  final tag = element.tagName.toUpperCase();
  if (tag != 'INPUT' && tag != 'TEXTAREA') return false;
  return element.classList.contains('flt-text-editing');
}

/// Синхронный повторный фокус DOM-инпута Flutter Web внутри user-gesture на
/// iOS Safari: если `TextField` уже сфокусирован во Flutter (`isEditing=true`),
/// но iOS Safari не поднял клавиатуру, повторный тап иначе уходил бы в no-op
/// `TextInputShow`.
void reopenWebIosKeyboardIfClosed(FocusNode focusNode) {
  if (!_isKeyboardLikelyClosed()) return;
  final input = _findFlutterTextInputElement();
  if (input != null) {
    // Вызываем focus() синхронно в текущем user-activation окне Safari.
    try {
      input.focus();
      input.click();
    } catch (_) {}
    // Если после синхронного фокуса DOM-элемент уже активен, но Flutter
    // держал застрявшее соединение — мягко переоткрываем TextInput.
    if (focusNode.hasFocus) {
      unawaited(
        Future<void>.delayed(const Duration(milliseconds: 120), () {
          if (!focusNode.hasFocus || !_isKeyboardLikelyClosed()) return;
          final current = _findFlutterTextInputElement();
          if (current != null) {
            try {
              current.focus();
            } catch (_) {}
          }
        }),
      );
    }
    return;
  }

  // Поле считает себя в фокусе, но DOM-элемент ввода ещё не создан/отвалился:
  // сбрасываем застрявшее состояние `isEditing` и просим фокус заново.
  if (focusNode.hasFocus) {
    SystemChannels.textInput.invokeMethod<void>('TextInput.hide').ignore();
    focusNode.unfocus();
    scheduleMicrotask(() {
      if (focusNode.canRequestFocus) focusNode.requestFocus();
    });
  }
}

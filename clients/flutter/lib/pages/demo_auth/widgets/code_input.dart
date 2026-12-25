import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'package:liza/utils/web_ios_keyboard_fix.dart';

/// Канал, которым родитель подаёт в [CodeInput] код извне (СМС от системы).
/// Код идёт тем же путём, что вставка из буфера, — второго пути заполнения
/// ячеек и второго источника `onCompleted` нет.
class CodeInputFeed {
  void Function(String code)? _sink;

  void push(String code) => _sink?.call(code);
}

/// Поле ввода кода: отдельные ячейки, автопереход, вставка из буфера.
class CodeInput extends StatefulWidget {
  const CodeInput({
    super.key,
    required this.length,
    required this.onCompleted,
    this.enabled = true,
    this.autofocus = true,
    this.feed,
  });

  final int length;
  final ValueChanged<String> onCompleted;
  final bool enabled;
  final bool autofocus;
  final CodeInputFeed? feed;

  @override
  State<CodeInput> createState() => _CodeInputState();
}

class _CodeInputState extends State<CodeInput> {
  late final List<TextEditingController> _controllers;
  late final List<FocusNode> _nodes;
  late final List<String> _prevValues;

  /// Последний отданный наружу код: повторная доставка ТОГО ЖЕ кода
  /// (автозаполнение iOS + системный диалог Android) не шлёт второй запрос
  /// проверки. Другой код (правка цифры на месте, новая СМС после
  /// «Отправить повторно») отправляется сразу.
  String? _lastSubmitted;

  @override
  void initState() {
    super.initState();
    widget.feed?._sink = _applyPasted;
    _controllers = List.generate(widget.length, (_) => TextEditingController());
    _nodes = List.generate(widget.length, (_) => FocusNode());
    _prevValues = List.filled(widget.length, '');
    for (var i = 0; i < widget.length; i++) {
      final index = i;
      _nodes[index].addListener(() {
        if (_nodes[index].hasFocus) {
          final text = _controllers[index].text;
          if (text.isNotEmpty) {
            _controllers[index].selection = TextSelection.collapsed(
              offset: text.length,
            );
          }
        }
      });
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted &&
          widget.enabled &&
          widget.autofocus &&
          shouldAutofocusAuthInput(
            isWeb: kIsWeb,
            platform: defaultTargetPlatform,
          )) {
        _nodes.first.requestFocus();
      }
    });
  }

  @override
  void dispose() {
    if (widget.feed?._sink == _applyPasted) widget.feed?._sink = null;
    for (final controller in _controllers) {
      controller.dispose();
    }
    for (final node in _nodes) {
      node.dispose();
    }
    super.dispose();
  }

  String get _code => _controllers.map((c) => c.text).join();

  void _onChanged(int index, String value) {
    final digits = value.replaceAll(RegExp(r'\D'), '');
    final prev = _prevValues[index];

    // Правка одной цифры в УЖЕ заполненной ячейке: заменяем только её и
    // переходим в следующую, не стирая остальные 5 ячеек.
    if (digits.length == 2 && prev.length == 1) {
      final nextDigit = digits[0] == prev
          ? digits[1]
          : digits[1] == prev
          ? digits[0]
          : digits[1];
      _controllers[index].value = TextEditingValue(
        text: nextDigit,
        selection: const TextSelection.collapsed(offset: 1),
      );
      _prevValues[index] = nextDigit;
      if (index < widget.length - 1) {
        _nodes[index + 1].requestFocus();
      }
      if (_code.length == widget.length) {
        _complete(_nodes[index]);
      } else {
        _lastSubmitted = null;
      }
      setState(() {});
      return;
    }

    // Вставка полного 6-значного кода в ячейку, где уже стояла 1 цифра
    // (получается 7 цифр): снимаем прежнюю цифру, чтобы не отправить сдвиг.
    if (digits.length == widget.length + 1 && prev.length == 1) {
      final cleaned = digits.startsWith(prev)
          ? digits.substring(1)
          : digits.endsWith(prev)
          ? digits.substring(0, widget.length)
          : digits.substring(0, widget.length);
      _applyPasted(cleaned);
      return;
    }

    // Вставка целого кода из буфера/автозаполнения СМС.
    if (digits.length > 1) {
      _applyPasted(digits);
      return;
    }

    _prevValues[index] = digits;
    if (digits.isNotEmpty && index < widget.length - 1) {
      _nodes[index + 1].requestFocus();
    }
    if (_code.length == widget.length) {
      _complete(_nodes[index]);
    } else {
      _lastSubmitted = null;
    }
    setState(() {});
  }

  void _applyPasted(String value) {
    if (!mounted) return;
    final digits = value.replaceAll(RegExp(r'\D'), '');
    for (var i = 0; i < widget.length; i++) {
      final ch = i < digits.length ? digits[i] : '';
      _controllers[i].text = ch;
      _prevValues[i] = ch;
    }
    final filled = digits.length.clamp(0, widget.length);
    if (filled >= widget.length) {
      _complete(_nodes[widget.length - 1]);
    } else {
      _lastSubmitted = null;
      _nodes[filled].requestFocus();
    }
    setState(() {});
  }

  void _complete(FocusNode node) {
    node.unfocus();
    final code = _code;
    if (code == _lastSubmitted) return;
    _lastSubmitted = code;
    widget.onCompleted(code);
  }

  KeyEventResult _onKey(int index, KeyEvent event) {
    // Backspace в пустой ячейке возвращает курсор назад.
    if (event is KeyDownEvent &&
        event.logicalKey == LogicalKeyboardKey.backspace &&
        _controllers[index].text.isEmpty &&
        index > 0) {
      _controllers[index - 1].clear();
      _prevValues[index - 1] = '';
      _lastSubmitted = null;
      _nodes[index - 1].requestFocus();
      setState(() {});
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    return AutofillGroup(
      child: LayoutBuilder(
        builder: (context, constraints) {
          const maxCellWidth = 48.0;
          const minCellWidth = 34.0;
          final available = constraints.maxWidth.isFinite
              ? constraints.maxWidth
              : (maxCellWidth + 8) * widget.length;
          final gap = available < 320 ? 4.0 : 8.0;
          final cellWidth =
              ((available - gap * (widget.length - 1)) / widget.length).clamp(
                minCellWidth,
                maxCellWidth,
              );

          return Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: List.generate(widget.length, (index) {
              return Padding(
                padding: EdgeInsets.only(
                  left: index == 0 ? 0 : gap / 2,
                  right: index == widget.length - 1 ? 0 : gap / 2,
                ),
                child: SizedBox(
                  width: cellWidth,
                  child: Focus(
                    onKeyEvent: (_, event) => _onKey(index, event),
                    child: Listener(
                      onPointerUp: (_) =>
                          reopenWebIosKeyboardIfClosed(_nodes[index]),
                      child: TextField(
                        controller: _controllers[index],
                        focusNode: _nodes[index],
                        enabled: widget.enabled,
                        onTap: () =>
                            reopenWebIosKeyboardIfClosed(_nodes[index]),
                        textAlign: TextAlign.center,
                      keyboardType: TextInputType.number,
                      // Подсказка кода из СМС (iOS «Из сообщений») — только у
                      // первой ячейки: на всех шести система предлагала бы код
                      // на каждой.
                      autofillHints: index == 0
                          ? const [AutofillHints.oneTimeCode]
                          : null,
                      style: theme.textTheme.headlineSmall,
                      decoration: InputDecoration(
                        counterText: '',
                        contentPadding: const EdgeInsets.symmetric(
                          vertical: 12,
                        ),
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(8),
                        ),
                      ),
                      inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                      onChanged: (value) => _onChanged(index, value),
                    ),
                    ),
                  ),
                ),
              );
            }),
          );
        },
      ),
    );
  }
}

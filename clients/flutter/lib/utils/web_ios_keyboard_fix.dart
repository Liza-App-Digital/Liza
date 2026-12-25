import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

import 'web_ios_keyboard_fix_stub.dart'
    if (dart.library.js_interop) 'web_ios_keyboard_fix_web.dart'
    as impl;

/// Автофокус полей входа (код СМС/почты, пароль) на мобильном Web (iOS Safari)
/// отключаем: WebKit блокирует открытие виртуальной клавиатуры при программном
/// `.focus()` вне пользовательского жеста, но `HybridTextEditing` в Flutter Web
/// при этом переводит `isEditing = true`, и последующие тапы по полю попадают в
/// no-op `TextInput.show` — клавиатура не открывается до 3–4 тапов.
bool shouldAutofocusAuthInput({
  required bool isWeb,
  required TargetPlatform platform,
}) => !(isWeb && platform == TargetPlatform.iOS);

/// На iOS Safari Web синхронно фокусирует DOM-элемент активного текстового поля
/// Flutter внутри пользовательского жеста (`pointerup` / `tap`), если поле уже
/// имеет фокус Flutter, а виртуальная клавиатура не поднялась.
void reopenWebIosKeyboardIfClosed(FocusNode focusNode) {
  if (!kIsWeb || defaultTargetPlatform != TargetPlatform.iOS) return;
  impl.reopenWebIosKeyboardIfClosed(focusNode);
}

import 'package:flutter/foundation.dart';

/// Не-Web платформы: DOM-видимость вкладки недоступна.
bool? currentDocumentHidden() => null;

/// Не-Web платформы: слушатель `visibilitychange` не требуется.
VoidCallback? listenDocumentVisibility(void Function(bool hidden) onChange) =>
    null;

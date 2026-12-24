import 'package:flutter/material.dart';

import 'package:liza/widgets/app_toast.dart';

/// Длительность показа тоста подтверждения копирования.
const Duration copyToastDuration = Duration(milliseconds: 1500);

/// Компактный неблокирующий тост подтверждения копирования (над полем ввода с
/// отступом `12 px` в чате или внизу активной панели на остальных экранах).
/// Обёртка над [showAppToast] с коротким таймером 1.5 с и ключом
/// `copy_toast_pill`.
void showCopyToast(
  BuildContext context,
  String message, {
  Duration duration = copyToastDuration,
  OverlayState? overlay,
}) => showAppToast(
  context,
  message,
  tone: AppToastTone.success,
  duration: duration,
  overlay: overlay,
  pillKey: const ValueKey('copy_toast_pill'),
);

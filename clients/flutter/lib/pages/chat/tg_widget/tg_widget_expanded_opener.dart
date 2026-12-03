import 'package:matrix/matrix.dart';

import 'package:liza/pages/chat/mini_app_manager.dart';

/// Открыть развёрнутый виджет: отдельным окном ОС или панелью мини-аппа.
/// Одна точка входа для угловой кнопки, пункта меню и `LizaWidget.expand()`.
typedef TgWidgetExpandedOpener =
    void Function(
      Event event,
      Timeline? timeline,
      String title, {
      bool allowDetach,
    });

void openTgWidgetExpanded(
  Event event,
  Timeline? timeline,
  String title, {
  bool allowDetach = true,
}) {
  MiniAppManager.instance.openWidget(
    event,
    timeline: timeline,
    title: title,
    allowDetach: allowDetach,
  );
}

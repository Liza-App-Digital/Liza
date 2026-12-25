import 'dart:collection';

import 'package:receive_sharing_intent/receive_sharing_intent.dart';

/// Защита от двойного открытия `ShareScaffoldDialog` при входящем «Поделиться».
///
/// На iOS под `UIScene` (или на холодном старте, когда срабатывают и
/// `getInitialMedia()`, и `getMediaStream()`) один и тот же батч файлов мог
/// приходить дважды подряд → открывались два диалога «Выбрать чат» друг поверх
/// друга, и пользователю приходилось нажимать «×» дважды.
class IncomingShareDeduplicator {
  IncomingShareDeduplicator({
    DateTime Function()? now,
    this.dedupWindow = const Duration(seconds: 3),
  }) : _now = now ?? DateTime.now;

  final DateTime Function() _now;
  final Duration dedupWindow;

  bool _dialogOpen = false;
  String? _lastSignature;
  DateTime? _lastHandledAt;
  final Queue<(String, List<SharedMediaFile>)> _queuedBatches = Queue();

  bool get isDialogOpen => _dialogOpen;

  /// Детерминированная подпись батча входящих файлов/текстов.
  static String signatureOf(List<SharedMediaFile> files) => files
      .map(
        (f) =>
            '${f.type.name}|${f.path}|${f.mimeType ?? ''}|${f.message?.trim() ?? ''}',
      )
      .join('\n');

  /// Возвращает `true`, если для [files] нужно открыть пикер чата.
  /// Дубль (повтор той же подписи пока пикер открыт или в пределах
  /// [dedupWindow]) отклоняется. Если пикер открыт, но пришла НОВАЯ отличная
  /// порция файлов — она добавляется в FIFO-очередь (без перезаписи), а не
  /// теряется.
  bool tryBegin(List<SharedMediaFile> files) {
    if (files.isEmpty) return false;
    final signature = signatureOf(files);
    final now = _now();
    if (_dialogOpen) {
      final duplicateQueued =
          signature == _lastSignature ||
          _queuedBatches.any((entry) => entry.$1 == signature);
      if (!duplicateQueued) {
        _queuedBatches.addLast((signature, List<SharedMediaFile>.from(files)));
      }
      return false;
    }
    if (_lastSignature == signature &&
        _lastHandledAt != null &&
        now.difference(_lastHandledAt!) < dedupWindow) {
      return false;
    }
    _dialogOpen = true;
    _lastSignature = signature;
    _lastHandledAt = now;
    return true;
  }

  /// Вызывается при закрытии `ShareScaffoldDialog`. Возвращает следующую
  /// отложенную отличную порцию файлов в FIFO-порядке, если она пришла во
  /// время открытого диалога.
  List<SharedMediaFile>? markClosed() {
    _dialogOpen = false;
    if (_queuedBatches.isEmpty) return null;
    return _queuedBatches.removeFirst().$2;
  }
}

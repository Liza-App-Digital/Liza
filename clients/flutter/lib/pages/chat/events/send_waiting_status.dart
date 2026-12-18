import 'dart:async';

import 'package:flutter/material.dart';

import 'package:matrix/matrix.dart';

import 'package:liza/utils/upload_stall_guard.dart';

/// «Ждёт сети» у своего сообщения в `sending` (LABA-3012, Пакет D): заливка
/// стоит без прогресса дольше [UploadStallGuard.waitingAfter] либо sync в
/// сетевой ошибке и сообщение отправляется дольше того же порога. Отличие от
/// «!»: попытка жива и повторяется сама; голый спиннер этого не говорил.
bool isSendWaitingForNetwork(Event event, {DateTime? now}) {
  if (!event.status.isSending) return false;
  final txid = event.transactionId ?? event.eventId;
  if (UploadStallGuard.isStalled(txid)) return true;
  if (!UploadStallGuard.syncDown) return false;
  final age = (now ?? DateTime.now()).difference(event.originServerTs);
  return age >= UploadStallGuard.waitingAfter;
}

/// Перерисовывает [builder] при смене «Ждёт сети» у [event]: по сигналам
/// сторожа и по таймеру до порога возраста, пока sync лежит.
class SendWaitingBuilder extends StatefulWidget {
  const SendWaitingBuilder({
    required this.event,
    required this.builder,
    super.key,
  });

  final Event event;
  final Widget Function(BuildContext context, bool waiting) builder;

  @override
  State<SendWaitingBuilder> createState() => _SendWaitingBuilderState();
}

class _SendWaitingBuilderState extends State<SendWaitingBuilder> {
  Timer? _ageTimer;

  @override
  void initState() {
    super.initState();
    UploadStallGuard.changes.addListener(_onChange);
  }

  @override
  void dispose() {
    UploadStallGuard.changes.removeListener(_onChange);
    _ageTimer?.cancel();
    super.dispose();
  }

  void _onChange() {
    if (mounted) setState(() {});
  }

  void _armAgeTimer() {
    _ageTimer?.cancel();
    _ageTimer = null;
    final event = widget.event;
    if (!event.status.isSending || !UploadStallGuard.syncDown) return;
    final left =
        UploadStallGuard.waitingAfter -
        DateTime.now().difference(event.originServerTs);
    if (left <= Duration.zero) return;
    _ageTimer = Timer(left, _onChange);
  }

  @override
  Widget build(BuildContext context) {
    _armAgeTimer();
    return widget.builder(context, isSendWaitingForNetwork(widget.event));
  }
}

/// Тап по «Ждёт сети»: оборвать текущий заход заливки — авто-досыл
/// (`FailedSendRetryService`) сразу начнёт новый. Без идущей заливки (текст,
/// ждёт только sync) делать нечего: SDK повторит сам.
void restartWaitingSend(Event event) {
  UploadStallGuard.abortNow(event.transactionId ?? event.eventId);
}

import 'dart:async';

import 'package:matrix/matrix.dart';

/// Цитата ответа, которая сама «оживает», когда ключ пришёл позже.
///
/// `Timeline.getEventById` кладёт событие вне загруженного окна в приватный
/// кэш таймлайна навсегда (matrix 16–18). `Timeline` по новому ключу
/// перерасшифровывает только `timeline.events`, кэш — нет, поэтому цитата
/// оставалась «не удалось расшифровать» до перезахода в чат. `Room.getEventById`
/// берёт копию из БД и расшифровывает её заново на каждом вызове.
Future<Event?> replyEventHealed(Event event, Timeline timeline) async {
  final reply = await event.getReplyEvent(timeline);
  if (reply == null || !reply.isUnableToDecrypt) return reply;
  try {
    final fresh = await timeline.room.getEventById(reply.eventId);
    if (fresh != null && !fresh.isUnableToDecrypt) return fresh;
  } catch (e, s) {
    Logs().d('replyEventHealed: повторное чтение не удалось', e, s);
  }
  return reply;
}

/// Новый ключ одной из отслеживаемых комнат → [onKey]. Экран чата перерисуется:
/// `Timeline` сам перерасшифровывает только своё окно, а цитаты ответов
/// ([replyEventHealed]) и закреп читают события мимо него.
class SessionKeyRedraw {
  SessionKeyRedraw(this.onKey);

  final void Function() onKey;
  final Map<String, StreamSubscription<String>> _subscriptions = {};

  void listen(Room room) {
    _subscriptions[room.id] ??= room.onSessionKeyReceived.stream.listen(
      (_) => onKey(),
    );
  }

  void cancel() {
    for (final subscription in _subscriptions.values) {
      subscription.cancel();
    }
    _subscriptions.clear();
  }
}

import 'package:collection/collection.dart';
import 'package:matrix/matrix.dart';

/// Кусок ленты, загруженный вокруг события: у SDK он живёт по правилам живой
/// ленты, и часть из них для куска неверна.
extension ReadFragmentTimeline on Timeline {
  /// Limited-sync вычищает из ленты всё, чего нет в его ответе. Для живой ленты
  /// это верно, а кусок опустел бы прямо под пальцем читающего.
  void keepFragmentOnLimitedSync() {
    roomSub?.cancel();
    roomSub = room.client.onSync.stream.listen((sync) {
      final update = sync.rooms?.join?[room.id]?.timeline;
      if (update?.limited != true || !allowNewEvent) return;
      final keep = {for (final e in update?.events ?? const []) e.eventId};
      events.removeWhere((e) => !keep.contains(e.eventId));
      // История дальше идёт от нового начала, а не от края вычищенного куска.
      chunk.prevBatch = update?.prevBatch ?? chunk.prevBatch;
    });
  }

  /// [requestFuture], который не рвёт ленту на стыке с живым концом. Событие,
  /// пришедшее в `/sync` между ответом «будущего нет» и его разбором, SDK в
  /// кусок не кладёт и больше не запрашивает.
  Future<void> requestFutureUpToLive({required int historyCount}) async {
    for (var attempt = 0; attempt < 2; attempt++) {
      final token = chunk.nextBatch;
      final count = events.length;
      try {
        await requestFuture(historyCount: historyCount);
      } finally {
        // При ошибке SDK оставляет флаг поднятым и больше не грузит никогда.
        isRequestingFuture = false;
      }
      final last = room.lastEvent;
      if (!allowNewEvent ||
          events.length != count ||
          last == null ||
          !last.status.isSynced ||
          events.firstWhereOrNull((e) => e.eventId == last.eventId) != null) {
        return;
      }
      if (attempt == 0) {
        chunk.nextBatch = token;
        allowNewEvent = false;
      }
    }
  }
}

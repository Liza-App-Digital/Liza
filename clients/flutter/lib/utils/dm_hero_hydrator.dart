import 'dart:async';

import 'package:matrix/matrix.dart';

/// Пауза перед повтором DM, у которой state партнёра так и не появился
/// (сервер не ответил, профиль скрыт).
const dmHeroRetryAfter = Duration(minutes: 10);

/// Выбирает DM-комнаты, которым нужно поднять state партнёра в память.
///
/// После `clearCache()` (миграция схемы БД SDK, свежий логин) комнаты
/// приходят initial sync-ом как partial: member-события лежат только в БД, в
/// памяти их нет, и аватар партнёра рисуется буквой, имя — логином. Стартовый
/// прогрев в этот момент видит ноль комнат, поэтому добор идёт по sync.
///
/// - state партнёра нет → берём, если ещё не пробовали или прошло [retryAfter];
/// - state неполный (нет имени или аватара) → один заход за сессию: у многих
///   аватара нет вовсе, бесконечный повтор стал бы штормом `/profile`.
List<Room> roomsNeedingHeroHydration(
  Iterable<Room> rooms,
  Map<String, DateTime> attemptedAt,
  DateTime now, {
  Duration retryAfter = dmHeroRetryAfter,
}) {
  final result = <Room>[];
  for (final room in rooms) {
    if (!room.isDirectChat) continue;
    final partnerId = room.directChatMatrixID;
    if (partnerId == null) continue;
    final last = attemptedAt[room.id];
    final state = room.getState(EventTypes.RoomMember, partnerId);
    if (state == null) {
      if (last == null || now.difference(last) >= retryAfter) {
        result.add(room);
      }
      continue;
    }
    final user = state.asUser(room);
    final complete =
        (user.displayName ?? '').isNotEmpty &&
        (user.avatarUrl?.toString() ?? '').isNotEmpty;
    if (!complete && last == null) result.add(room);
  }
  return result;
}

/// Добор state DM-партнёров на каждом sync — один экземпляр на клиент.
///
/// Прогоны не пересекаются (single-flight), комнаты идут последовательно с
/// таймаутом на каждую: пачка `/profile` при 30+ DM нагружает Synapse.
class DmHeroHydrator {
  DmHeroHydrator(
    this.client, {
    required this.hydrateRoom,
    DateTime Function()? clock,
    this.perRoomTimeout = const Duration(seconds: 10),
  }) : _clock = clock ?? DateTime.now;

  final Client client;
  final Future<void> Function(Room room) hydrateRoom;
  final Duration perRoomTimeout;
  final DateTime Function() _clock;

  final Map<String, DateTime> _attemptedAt = {};
  Future<void>? _running;
  bool _disposed = false;

  /// Запускает прогон, если предыдущий закончился; иначе отдаёт текущий.
  Future<void> run() => _running ??= _run().whenComplete(() => _running = null);

  Future<void> _run() async {
    final rooms = roomsNeedingHeroHydration(
      client.rooms,
      _attemptedAt,
      _clock(),
    );
    for (final room in rooms) {
      if (_disposed) return;
      // Отметка ДО await: следующий sync не возьмёт комнату повторно, даже
      // если эта гидратация упадёт или зависнет.
      _attemptedAt[room.id] = _clock();
      try {
        await hydrateRoom(room).timeout(perRoomTimeout);
      } catch (e) {
        Logs().d('[DM] гидратация героя ${room.id} не удалась', e);
      }
    }
  }

  void dispose() {
    _disposed = true;
    _attemptedAt.clear();
  }
}

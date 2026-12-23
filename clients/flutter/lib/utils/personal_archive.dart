import 'dart:async';

import 'package:matrix/matrix.dart';

import 'package:liza/utils/chat_topology.dart';
import 'package:liza/utils/miniapp_room.dart';

/// Личный архив (как в Telegram): чат убран из общего списка только у меня,
/// я остаюсь участником и сохраняю права. Отметка — тег комнаты в `m.tag`,
/// поэтому синхронизируется между устройствами пользователя.
///
/// Время архивации лежит в теге (`ts`, мс), а не в `order`: `order` по
/// спецификации — число в [0, 1], и чужие клиенты сортируют по нему.
const personalArchiveTag = 'ru.liza.archived';
const _archivedAtKey = 'ts';

/// Можно ли убрать чат в личный архив. Пространства (компании) и чат с Лизой
/// — нет: первое не чат, второе закреплено сверху списка.
bool canArchivePersonally(Room room, {required String lizaMxid}) =>
    room.membership == Membership.join &&
    !room.isSpace &&
    !room.isHiddenChat &&
    !isLizaAssistantRoom(room, lizaMxid);

int? personalArchivedAt(Room room) {
  final tag = room.tags[personalArchiveTag];
  return tag == null ? null : _archivedAt(tag);
}

int _archivedAt(Tag tag) {
  final ts = tag.additionalProperties[_archivedAtKey];
  return ts is num ? ts.toInt() : 0;
}

/// Типы событий, возвращающие чат из архива. Уже, чем `roomPreviewLastEvents`:
/// там есть и завершение звонка, и участники группового звонка. Зашифрованным
/// здесь остаётся только то, что не удалось расшифровать: пропустить сообщение
/// хуже, чем лишний раз показать чат.
const _returningTypes = {
  EventTypes.Message,
  EventTypes.Encrypted,
  EventTypes.Sticker,
  EventTypes.CallInvite,
  PollEventContent.startType,
};

/// Возвращает ли событие чат в список: новое сообщение от другого после
/// архивации. Правка и удалённое сообщение — не новое. Связь `m.replace`
/// открыта и у зашифрованных событий.
bool _returnsFromArchive(
  MatrixEvent event, {
  required String? ownId,
  required int archivedAt,
}) =>
    _returningTypes.contains(event.type) &&
    event.senderId != ownId &&
    event.originServerTs.millisecondsSinceEpoch > archivedAt &&
    event.unsigned?['redacted_because'] == null &&
    event.content.tryGetMap<String, Object?>('m.relates_to')?['rel_type'] !=
        RelationshipTypes.edit;

/// Чат сейчас в личном архиве.
///
/// Как в Telegram: чат с включёнными уведомлениями возвращается в общий список,
/// когда после архивации в нём написал кто-то другой. Чат с выключенными
/// уведомлениями остаётся в архиве. Здесь возврат вычисляется по последнему
/// событию, чтобы сработать сразу; закрепляет его [ArchiveReturnWatcher].
bool isPersonallyArchived(Room room) {
  if (room.membership != Membership.join) return false;
  final archivedAt = personalArchivedAt(room);
  if (archivedAt == null) return false;
  if (room.pushRuleState != PushRuleState.notify) return true;
  final last = room.lastEvent;
  return last == null ||
      !_returnsFromArchive(
        last,
        ownId: room.client.userID,
        archivedAt: archivedAt,
      );
}

/// Время архивации. Берём серверное время последнего события: с серверным же
/// временем сравниваются новые сообщения, а часы устройства могут врать.
/// Неотправленное событие и заглушка SDK после пропуска ленты стоят по часам
/// устройства — для них серверного времени нет.
int _archiveTimestamp(Room room) {
  final last = room.lastEvent;
  final fromServer =
      last != null &&
      last.status.isSynced &&
      last.type != EventTypes.refreshingLastEvent;
  return (fromServer ? last.originServerTs : DateTime.now())
      .millisecondsSinceEpoch;
}

Future<void> archivePersonally(Room room) => room.client.setRoomTag(
  room.client.userID!,
  room.id,
  personalArchiveTag,
  Tag(additionalProperties: {_archivedAtKey: _archiveTimestamp(room)}),
);

/// Закрепляет возврат чата из архива — снимает тег, когда написал другой.
///
/// Одного вычисления мало: оно смотрит на последнее событие, поэтому мой ответ
/// или отключение уведомлений снова прятали бы вернувшийся чат в архив.
class ArchiveReturnWatcher {
  final Client client;
  late final StreamSubscription<Event> _eventSub;
  late final StreamSubscription<SyncUpdate> _syncSub;

  /// События порции, которая сейчас обрабатывается. Из самой порции их брать
  /// нельзя: SDK оставляет в ней шифротекст, и голос в опросе или завершение
  /// звонка не отличить от сообщения.
  final _events = <String, List<Event>>{};

  /// Чаты, чей возврат ещё не закреплён (сбой сети — повтор на следующем sync),
  /// и время архивации, к которой он относится.
  final _pending = <String, int>{};
  bool _running = false;

  // Без rateLimit: решение принимается по содержимому каждой порции.
  ArchiveReturnWatcher(this.client) {
    _eventSub = client.onTimelineEvent.stream.listen((event) {
      // Тег здесь не проверяем: он может прийти в этой же порции, но позже.
      if (_returningTypes.contains(event.type)) {
        _events.putIfAbsent(event.room.id, () => []).add(event);
      }
    });
    _syncSub = client.onSync.stream.listen((_) => _onSync());
  }

  void dispose() {
    _eventSub.cancel();
    _syncSub.cancel();
  }

  void _onSync() {
    final received = Map.of(_events);
    _events.clear();
    for (final room in client.rooms) {
      final archivedAt = personalArchivedAt(room);
      if (archivedAt == null ||
          room.membership != Membership.join ||
          room.pushRuleState != PushRuleState.notify) {
        continue;
      }
      final events = received[room.id] ?? const <Event>[];
      if (!isPersonallyArchived(room) ||
          events.any(
            (event) => _returnsFromArchive(
              event,
              ownId: client.userID,
              archivedAt: archivedAt,
            ),
          )) {
        _pending[room.id] = archivedAt;
      }
    }
    if (_pending.isNotEmpty) unawaited(_flush());
  }

  Future<void> _flush() async {
    if (_running) return;
    _running = true;
    // Сбой по одному чату не должен задерживать остальные.
    final failed = <String>{};
    try {
      while (true) {
        final next = _pending.entries
            .where((entry) => !failed.contains(entry.key))
            .firstOrNull;
        final userId = client.userID;
        if (next == null || userId == null) return;
        final MapEntry(key: roomId, value: archivedAt) = next;
        try {
          // Другое устройство могло заархивировать чат заново, а его тег сюда
          // ещё не дошёл: удаление безусловное, поэтому сверяемся с сервером.
          final tag = (await client.getRoomTags(
            userId,
            roomId,
          ))?[personalArchiveTag];
          if (tag != null && _archivedAt(tag) == archivedAt) {
            await client.deleteRoomTag(userId, roomId, personalArchiveTag);
          }
          if (_pending[roomId] == archivedAt) _pending.remove(roomId);
        } catch (e, s) {
          failed.add(roomId);
          Logs().w('[Archive] return not saved, retry on next sync', e, s);
        }
      }
    } finally {
      _running = false;
    }
  }
}

Future<void> unarchivePersonally(Room room) =>
    room.removeTag(personalArchiveTag);

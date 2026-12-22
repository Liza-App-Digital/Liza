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
  if (tag == null) return null;
  final ts = tag.additionalProperties[_archivedAtKey];
  return ts is num ? ts.toInt() : 0;
}

/// Чат сейчас в личном архиве.
///
/// Как в Telegram: чат с включёнными уведомлениями возвращается в общий список,
/// когда после архивации в нём написал кто-то другой. Чат с выключенными
/// уведомлениями остаётся в архиве. Тег при этом не снимается — возврат
/// вычисляется, поэтому одинаков на всех устройствах и не требует записи.
bool isPersonallyArchived(Room room) {
  if (room.membership != Membership.join) return false;
  final archivedAt = personalArchivedAt(room);
  if (archivedAt == null) return false;
  if (room.pushRuleState != PushRuleState.notify) return true;
  final last = room.lastEvent;
  if (last == null) return true;
  final newFromOthers =
      last.senderId != room.client.userID &&
      last.originServerTs.millisecondsSinceEpoch > archivedAt;
  return !newFromOthers;
}

Future<void> archivePersonally(Room room) => room.client.setRoomTag(
  room.client.userID!,
  room.id,
  personalArchiveTag,
  Tag(
    additionalProperties: {
      _archivedAtKey: DateTime.now().millisecondsSinceEpoch,
    },
  ),
);

Future<void> unarchivePersonally(Room room) =>
    room.removeTag(personalArchiveTag);

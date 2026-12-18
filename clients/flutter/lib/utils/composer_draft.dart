import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:matrix/matrix.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/utils/reply_draft_store.dart';

/// Личный текст черновика хранится по паре аккаунт + комната. Ключи без
/// аккаунта служат для совместимости и одноразовой подстановки из других экранов.
class RoomComposerDraft {
  final SharedPreferences _prefs;
  final String roomId;
  final String userId;

  RoomComposerDraft(this._prefs, {required this.roomId, required this.userId});

  static final _revisions = Expando<ValueNotifier<int>>();

  static ValueNotifier<int> revision(Room room) =>
      _revisions[room] ??= ValueNotifier(0);

  factory RoomComposerDraft.forRoom(SharedPreferences prefs, Room room) =>
      RoomComposerDraft(
        prefs,
        roomId: room.id,
        userId: room.client.userID ?? '',
      );

  String get _key => 'draft_v2_${jsonEncode([userId, roomId])}';
  String? get text => userId.isEmpty ? null : _prefs.getString(_key);
  String? get formatting => _prefs.getString('${_key}_fmt');

  String? get preview {
    final value = text?.trim();
    if (value == null ||
        value.isEmpty ||
        value == '/' ||
        RegExp(r'^@[A-Za-z0-9_]{1,64}\s').hasMatch(value)) {
      return null;
    }
    return value.replaceAll(RegExp(r'\s+'), ' ');
  }

  /// Более ранние черновики читаем только после открытия комнаты. В списке
  /// у текста без владельца нет превью. При подстановке сохраняем оба текста.
  void takeInitialText(Room room) {
    final initial = _prefs.getString('draft_$roomId');
    if (initial == null || userId.isEmpty) return;
    if (initial.trim().isNotEmpty) {
      final own = text;
      final combine = own != null && own.trim().isNotEmpty && initial != own;
      unawaited(
        save(
          room,
          combine ? '$own\n\n$initial' : initial,
          combine ? null : _prefs.getString('draftfmt_$roomId'),
        ),
      );
    }
    unawaited(_prefs.remove('draft_$roomId'));
    unawaited(_prefs.remove('draftfmt_$roomId'));
  }

  Future<void> save(Room room, String value, [String? spans]) async {
    if (userId.isEmpty || room.client.userID != userId || room.id != roomId) {
      return;
    }
    final empty = value.trim().isEmpty;
    final changes = <Future<bool>>[
      if (empty) _prefs.remove(_key) else _prefs.setString(_key, value),
      if (empty || spans == null)
        _prefs.remove('${_key}_fmt')
      else
        _prefs.setString('${_key}_fmt', spans),
    ];
    // Сброс при закрытии может происходить в dispose во время построения списка.
    scheduleMicrotask(() => revision(room).value++);
    await Future.wait(changes);
  }
}

/// Подставить текст в композер чата, который сейчас откроется.
///
/// Контракт черновика живёт в `ChatController`: `_loadDraft` читает
/// `draft_<roomId>` в `initState`, `draftfmt_<roomId>` хранит спаны
/// форматирования той же длины, `draft_reply_<roomId>` — событие, на которое
/// отвечает черновик. Пишем только текст: старые спаны легли бы на чужую длину
/// (случайное форматирование), а живой reply отправил бы заявку ответом на
/// старое событие. Собственный недописанный текст пользователя не затираем —
/// дописываем ниже.
Future<void> writeComposerDraft(
  SharedPreferences prefs,
  String roomId,
  String text,
) async {
  final existing = prefs.getString('draft_$roomId');
  final merged = existing == null || existing.trim().isEmpty
      ? text
      : '$existing\n\n$text';
  await prefs.setString('draft_$roomId', merged);
  await prefs.remove('draftfmt_$roomId');
  await prefs.remove(ReplyDraftStore.keyFor(roomId));
}

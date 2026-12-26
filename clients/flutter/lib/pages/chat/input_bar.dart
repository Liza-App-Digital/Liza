import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'package:emoji_picker_flutter/emoji_picker_flutter.dart';
import 'package:matrix/matrix.dart';
import 'package:slugify/slugify.dart';

import 'package:liza/config/app_config.dart';
import 'package:liza/config/setting_keys.dart';
import 'package:liza/l10n/l10n.dart';
import 'package:liza/utils/bot_commands_registry.dart';
import 'package:liza/utils/markdown_context_builder.dart';
import 'package:liza/utils/miniapp_room.dart';
import 'package:liza/utils/platform_infos.dart';
import 'package:liza/utils/pending_send_echo.dart';
import 'package:liza/utils/emoji_history_store.dart';
import 'package:liza/widgets/mxc_image.dart';
import '../../widgets/avatar.dart';
import '../../widgets/matrix.dart';
import '../../widgets/user_role_badge.dart';
import '../chat_details/chat_capsules_section.dart';
import 'chat_avatar_dialog.dart';
import 'command_hints.dart';

/// Выделенная подсказка-команда `/menu` для чата с BotFather (LABA-2201) и
/// службы поддержки (DM и hub): видимой кнопки «Меню» в композере больше нет.
///
/// При вводе «/…» в диалоге с BotFather команду `/menu` показываем первой и
/// выделенной — очевидный способ вернуться к стартовому меню. Возвращает запись
/// подсказки (`highlight=true`), если [room] — чат BotFather и строка поиска
/// [commandSearch] (то, что после «/», нижним регистром) является префиксом
/// «menu» (пусто, `m`, `me`, `men`, `menu`). Иначе — null. Вынесено из виджета
/// для юнит-теста без монтирования (ledger:RL-botfather-menu-command).
Map<String, String?>? botFatherMenuCommandSuggestion(
  Room room,
  String commandSearch,
) {
  if ('menu'.contains(commandSearch) &&
      (isBotFatherRoom(room) ||
          isSupportBotDm(room) ||
          isSupportHubRoom(room))) {
    return {'type': 'command', 'name': 'menu', 'highlight': 'true'};
  }
  return null;
}

bool _isBotParticipantMxid(String mxid, {bool Function(String)? isBotOrAi}) {
  final localpart = mxid.split(':').first.replaceFirst('@', '');
  return mxid.domain == botsHomeserver ||
      botFatherLocalparts.contains(localpart) ||
      (isBotOrAi?.call(mxid) ?? false);
}

/// Участники-боты/агенты в групповом чате (кроме себя). В DM возвращает пусто.
List<String> roomBotParticipants(
  Room room, {
  bool Function(String)? isBotOrAi,
}) {
  if (room.directChatMatrixID != null) return const [];
  final myId = room.client.userID;
  final bots = <String>[];
  final seen = <String>{};
  for (final member in room.getParticipants(const [Membership.join])) {
    final mxid = member.id;
    if (mxid == myId || !seen.add(mxid)) continue;
    if (_isBotParticipantMxid(mxid, isBotOrAi: isBotOrAi) ||
        BotCommandsRegistry.instance
            .commandsFor(room.client, mxid, scope: 'group', roomId: room.id)
            .isNotEmpty) {
      bots.add(mxid);
    }
  }
  return bots;
}

/// Подсказки «/» из меню бота-собеседника DM или ботов-участников группы
/// (ledger:RL-bot-commands-composer-menu). Совпадение — по префиксу.
/// В группе при совпадении имени команды у нескольких ботов (или с локальной
/// командой из [reservedNames]) добавляется адресация `команда@localpart`.
List<Map<String, String?>> botCommandSuggestions(
  Room room,
  String commandSearch, {
  Iterable<String> groupBots = const [],
  Set<String> skipNames = const {},
  Set<String> reservedNames = const {},
}) {
  final botMxid = room.directChatMatrixID;
  if (botMxid != null) {
    return [
      for (final c in BotCommandsRegistry.instance.commandsFor(
        room.client,
        botMxid,
        scope: 'private',
        roomId: room.id,
      ))
        if (!skipNames.contains(c.command) &&
            c.command.startsWith(commandSearch))
          {
            'type': 'botcommand',
            'name': c.command,
            'description': c.description,
          },
    ];
  }
  final uniqueBots = <String>[];
  final seenBots = <String>{};
  for (final mxid in groupBots) {
    if (seenBots.add(mxid)) uniqueBots.add(mxid);
  }
  if (uniqueBots.isEmpty) return const [];

  final entries = <(String, BotCommand)>[];
  final counts = <String, int>{};
  for (final mxid in uniqueBots) {
    for (final c in BotCommandsRegistry.instance.commandsFor(
      room.client,
      mxid,
      scope: 'group',
      roomId: room.id,
    )) {
      if (skipNames.contains(c.command)) continue;
      entries.add((mxid, c));
      counts[c.command] = (counts[c.command] ?? 0) + 1;
    }
  }
  final out = <Map<String, String?>>[];
  for (final (mxid, c) in entries) {
    final needsAddress =
        (counts[c.command] ?? 0) > 1 || reservedNames.contains(c.command);
    final localpart = mxid.split(':').first.replaceFirst('@', '');
    final name = needsAddress ? '${c.command}@$localpart' : c.command;
    if (c.command.startsWith(commandSearch) || name.startsWith(commandSearch)) {
      out.add({
        'type': 'botcommand',
        'name': name,
        'description': c.description,
      });
    }
  }
  return out;
}

/// True, если есть хотя бы один бот в комнате (DM-собеседник или участник
/// группы), зарегистрировавший команду [name] в `BotCommandsRegistry`.
bool roomHasBotCommand(BuildContext context, Room room, String name) {
  final partner = room.directChatMatrixID;
  if (partner != null) {
    return BotCommandsRegistry.instance.hasCommand(
      room.client,
      partner,
      name,
      scope: 'private',
      roomId: room.id,
    );
  }
  final bots = roomBotParticipants(
    room,
    isBotOrAi: Matrix.of(context).isBotOrAiUser,
  );
  return bots.any(
    (mxid) => BotCommandsRegistry.instance.hasCommand(
      room.client,
      mxid,
      name,
      scope: 'group',
      roomId: room.id,
    ),
  );
}

/// True для личных чатов (DM) с ботами, ИИ-ассистентом, BotFather и поддержкой:
/// в них по «/» показываются только команды этого бота (без `/avatar` и `/capsule`).
bool isBotDmRoom(BuildContext context, Room room) {
  final partner = room.directChatMatrixID;
  if (partner == null) return false;
  return isBotFatherRoom(room) ||
      isSupportBotDm(room) ||
      _isBotParticipantMxid(
        partner,
        isBotOrAi: Matrix.of(context).isBotOrAiUser,
      ) ||
      BotCommandsRegistry.instance
          .commandsFor(room.client, partner, scope: 'private', roomId: room.id)
          .isNotEmpty;
}

class InputBar extends StatefulWidget {
  /// Позиция каретки, пригодная для `substring`. `-1` (каретки нет вовсе) —
  /// НЕ исключительная ситуация: `Autocomplete` зовёт `displayStringForOption`
  /// уже ПОСЛЕ очистки композера в `send()`, а сеттер `TextEditingController.text`
  /// принудительно ставит `TextSelection.collapsed(offset: -1)`. Тогда каретку
  /// считаем концом текста — та же конвенция, что в `Chat.insertEmojiIntoText`.
  static int caretOffset(String text, int baseOffset) =>
      baseOffset < 0 ? text.length : baseOffset.clamp(0, text.length);

  /// Аппаратный Enter сначала обрабатывает FocusNode композера, минуя
  /// колбэк TextField. Выбираем только видимую подсказку этого поля.
  static bool submitChatAction(FocusNode focus) =>
      focus.context
          ?.findAncestorStateOfType<_InputBarState>()
          ?._submitChatAction() ??
      false;

  final Room room;
  final int? minLines;
  final int? maxLines;
  final TextInputType? keyboardType;
  final TextInputAction? textInputAction;
  final ValueChanged<String>? onSubmitted;
  final VoidCallback? onSubmitImage;
  final FocusNode? focusNode;
  final TextEditingController? controller;
  final InputDecoration decoration;
  final ValueChanged<String>? onChanged;
  final bool? autofocus;
  final bool readOnly;
  final List<Emoji> suggestionEmojis;
  final VoidCallback? onCreateCapsule;

  const InputBar({
    required this.room,
    this.minLines,
    this.maxLines,
    this.keyboardType,
    this.onSubmitted,
    this.onSubmitImage,
    this.focusNode,
    this.controller,
    required this.decoration,
    this.onChanged,
    this.autofocus,
    this.textInputAction,
    this.readOnly = false,
    required this.suggestionEmojis,
    this.onCreateCapsule,
    super.key,
  });

  // Future-загрузки полного списка участников по room.id. Статика, чтобы
  // переживать пересоздания InputBar и не дёргать /members на каждый ввод
  // `@`. Если загрузка уже завершилась успешно, помечаем roomId в
  // `_participantsLoaded`. При ошибке ключ удаляется, чтобы следующий ввод
  // `@` ретрайнул загрузку.
  static final Map<String, Future<void>> _participantsLoad = {};
  static final Set<String> _participantsLoaded = {};

  @visibleForTesting
  static void resetParticipantsLoadCache() {
    _participantsLoad.clear();
    _participantsLoaded.clear();
  }

  @override
  State<InputBar> createState() => _InputBarState();
}

class _InputBarState extends State<InputBar> {
  Room get room => widget.room;
  TextEditingController? get controller => widget.controller;
  List<Emoji> get suggestionEmojis => widget.suggestionEmojis;
  FocusNode? get focusNode => widget.focusNode;

  final _highlightedAction = GlobalKey();
  final _participantsRevision = ValueNotifier<int>(0);
  Future<void>? _watchedParticipantsLoad;

  @override
  void initState() {
    super.initState();
    _preloadParticipantsIfNeeded();
  }

  @override
  void didUpdateWidget(covariant InputBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.room.id != widget.room.id) {
      _watchedParticipantsLoad = null;
      _preloadParticipantsIfNeeded();
    }
  }

  @override
  void dispose() {
    _participantsRevision.dispose();
    super.dispose();
  }

  void _preloadParticipantsIfNeeded() {
    final target = widget.room;
    if (InputBar._participantsLoaded.contains(target.id)) return;
    final joinedCount = target.summary.mJoinedMemberCount ?? 0;
    if (joinedCount > target.getParticipants(const [Membership.join]).length) {
      unawaited(_ensureParticipantsLoaded());
    }
  }

  bool get _avatarRightsPending =>
      room.partial && room.getState(EventTypes.RoomPowerLevels) == null;

  bool _submitChatAction() {
    final input = controller;
    if (input == null || !_hasCommandPrefix(input.value)) return false;
    final selected = _highlightedAction.currentWidget as ListTile?;
    if (selected == null) return false;
    selected.onTap?.call();
    return true;
  }

  void _openChatAction(String name) {
    final input = controller;
    if (input == null || !RegExp(r'^/\w*\s*$').hasMatch(input.text)) return;
    final target = room;
    // При выборе текстовой подсказки Autocomplete запоминает её и пропускает
    // пересчёт вариантов. Очищаем «/» как обычный ввод, чтобы при возврате
    // фокуса не всплывало старое меню с уже выбранным действием.
    input.clear();
    widget.onChanged?.call('');
    focusNode?.unfocus();
    FocusManager.instance.primaryFocus?.unfocus();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !identical(room, target)) return;
      if (name == 'avatar') {
        unawaited(showChatAvatarDialog(context, target));
      } else if (name == 'capsule') {
        final onCreateCapsule = widget.onCreateCapsule;
        if (onCreateCapsule != null) {
          onCreateCapsule();
        } else {
          unawaited(openChatCapsuleUpload(context, target));
        }
      }
    });
  }

  void _watchParticipantsLoad(String roomId, Future<void> future) {
    if (identical(_watchedParticipantsLoad, future)) return;
    _watchedParticipantsLoad = future;
    unawaited(
      future.whenComplete(() {
        if (!mounted || widget.room.id != roomId) return;
        _participantsRevision.value++;
      }),
    );
  }

  Future<void> _ensureParticipantsLoaded() {
    final target = widget.room;
    final roomId = target.id;
    final existing = InputBar._participantsLoad[roomId];
    if (existing != null) {
      if (!InputBar._participantsLoaded.contains(roomId)) {
        _watchParticipantsLoad(roomId, existing);
      }
      return existing;
    }
    final future = target
        .requestParticipants(
          [...Membership.values]..remove(Membership.leave),
          false, // suppressWarning
          true, // cache: true — кэшировать в БД и в неэнкрипт чатах
        )
        .then((_) {
          InputBar._participantsLoaded.add(roomId);
        })
        .catchError((Object e, StackTrace st) {
          // Снимаем флаг, чтобы следующий ввод `@` ретрайнул запрос.
          InputBar._participantsLoad.remove(roomId);
          InputBar._participantsLoaded.remove(roomId);
          Logs().w('requestParticipants failed for $roomId', e, st);
        });
    InputBar._participantsLoad[roomId] = future;
    _watchParticipantsLoad(roomId, future);
    return future;
  }

  List<Map<String, String?>> _buildPinnedSuggestions(
    TextEditingValue text,
    BuildContext context,
  ) {
    final suggestions = getSuggestions(text);
    // Pin AI accounts first in mention suggestions (Liza first among AI)
    final matrix = Matrix.of(context);
    final aiItems = suggestions
        .where((s) => s['type'] == 'user' && matrix.isAiUser(s['mxid'] ?? ''))
        .toList();
    if (aiItems.isNotEmpty) {
      suggestions.removeWhere(
        (s) => s['type'] == 'user' && matrix.isAiUser(s['mxid'] ?? ''),
      );
      aiItems.sort((a, b) {
        if (a['mxid'] == MatrixState.lizaMxid) return -1;
        if (b['mxid'] == MatrixState.lizaMxid) return 1;
        return 0;
      });
      suggestions.insertAll(0, aiItems);
    }
    return suggestions;
  }

  Future<List<Map<String, String?>>> _getSuggestionsWithAiPinning(
    TextEditingValue text,
    BuildContext context,
  ) async {
    final target = room;
    // При вводе `@` сразу показываем уже закешированных локально участников
    // комнаты без блокирующего ожидания сети; полный состав догружается в фоне
    // и обновляет открытый поповер через `_participantsRevision`. Ждём сеть
    // только если в локальном кеше вообще нет ни одного другого участника.
    if (_hasUserMatch(text)) {
      final hasCachedParticipants = target.getParticipants().any(
        (user) => user.id != target.client.userID,
      );
      final loadFuture = _ensureParticipantsLoaded();
      if (!hasCachedParticipants) {
        await loadFuture;
      }
    }
    // «/» в личном чате: дождаться меню собеседника (setMyCommands), если его
    // ещё нет в кэше (загрузка бампает `BotCommandsRegistry.revision`), иначе
    // подсказки появились бы только после следующего символа — Autocomplete
    // пересчитывает варианты лишь на изменение текста. Меню грузится и здесь,
    // а не только при открытии чата: бот вне bots.liza.ru или с ещё не
    // подтянутой ролью иначе оставался без подсказок. Для людей — пустой список.
    final partner = target.directChatMatrixID;
    if (_hasCommandPrefix(text)) {
      if (partner != null) {
        await BotCommandsRegistry.instance.ensureLoaded(
          target.client,
          partner,
          scope: 'private',
          roomId: target.id,
        );
      } else {
        if (_avatarRightsPending) {
          // Черновик «/» может восстановиться раньше прав из локальной БД.
          // До их загрузки SDK считает смену аватарки доступной всем.
          try {
            await target.postLoad();
          } catch (e, st) {
            Logs().w('Не удалось загрузить права чата для меню «/»', e, st);
          }
        }
        final joinedCount = target.summary.mJoinedMemberCount ?? 0;
        if (joinedCount >
            target.getParticipants(const [Membership.join]).length) {
          await _ensureParticipantsLoaded();
        }
        if (!context.mounted || !identical(room, target)) return const [];
        final bots = roomBotParticipants(
          target,
          isBotOrAi: Matrix.of(context).isBotOrAiUser,
        );
        if (bots.isNotEmpty) {
          await Future.wait([
            for (final botMxid in bots)
              BotCommandsRegistry.instance.ensureLoaded(
                target.client,
                botMxid,
                scope: 'group',
                roomId: target.id,
              ),
          ]);
        }
      }
    }
    if (!context.mounted || !identical(room, target)) return const [];
    return _buildPinnedSuggestions(text, context);
  }

  bool _hasCommandPrefix(TextEditingValue text) {
    final caret = text.selection.baseOffset;
    if (caret < 0 || caret != text.selection.extentOffset) return false;
    return RegExp(r'^/\w*$').hasMatch(text.text.substring(0, caret));
  }

  bool _hasUserMatch(TextEditingValue text) {
    if (text.selection.baseOffset != text.selection.extentOffset ||
        text.selection.baseOffset < 0) {
      return false;
    }
    final searchText = text.text.substring(0, text.selection.baseOffset);
    return RegExp(
          r'(?:\s|^)@([-\w\p{L}]*)$',
          unicode: true,
        ).firstMatch(searchText) !=
        null;
  }

  List<Map<String, String?>> getSuggestions(TextEditingValue text) {
    if (text.selection.baseOffset != text.selection.extentOffset ||
        text.selection.baseOffset < 0) {
      return []; // no entries if there is selected text
    }
    final searchText = text.text.substring(0, text.selection.baseOffset);
    final ret = <Map<String, String?>>[];
    const maxResults = 30;

    final commandMatch = RegExp(r'^/(\w*)$').firstMatch(searchText);
    if (commandMatch != null) {
      final commandSearch = commandMatch[1]!.toLowerCase();
      final botDm = isBotDmRoom(context, room);
      // BotFather и поддержка: команда /menu возвращает стартовое меню (LABA-2201).
      // Показываем первой и выделенной, без дублирования с setMyCommands.
      final menuSuggestion = botFatherMenuCommandSuggestion(
        room,
        commandSearch,
      );
      if (menuSuggestion != null) {
        ret.add(menuSuggestion);
      }
      final skipNames = <String>{if (menuSuggestion != null) 'menu'};
      if (botDm) {
        // Личный чат с ботом/агентом: строго белый список его собственных команд.
        ret.addAll(
          botCommandSuggestions(room, commandSearch, skipNames: skipNames),
        );
      } else {
        // Обычный чат или группа (в т.ч. с добавленными ботами/агентами):
        // допустимые действия чата + явно объявленные команды ботов комнаты.
        final canAvatar =
            !_avatarRightsPending &&
            avatarRestriction(room, L10n.of(context)) == null;
        final reservedNames = <String>{'capsule', if (canAvatar) 'avatar'};
        if (canAvatar && 'avatar'.startsWith(commandSearch)) {
          ret.add(const {'type': 'chatAction', 'name': 'avatar'});
        }
        if ('capsule'.startsWith(commandSearch)) {
          ret.add(const {'type': 'chatAction', 'name': 'capsule'});
        }
        if (room.directChatMatrixID == null) {
          final groupBots = roomBotParticipants(
            room,
            isBotOrAi: Matrix.of(context).isBotOrAiUser,
          );
          ret.addAll(
            botCommandSuggestions(
              room,
              commandSearch,
              groupBots: groupBots,
              skipNames: skipNames,
              reservedNames: reservedNames,
            ),
          );
        }
      }
      if (ret.length > maxResults) return ret.sublist(0, maxResults);
      return ret;
    }
    final emojiMatch = RegExp(
      r'(?:\s|^):(?:([\p{L}\p{N}_-]+)~)?([\p{L}\p{N}_-]+)$',
      unicode: true,
    ).firstMatch(searchText);
    if (emojiMatch != null) {
      final packSearch = emojiMatch[1];
      final emoteSearch = emojiMatch[2]!.toLowerCase();
      final emotePacks = room.getImagePacks(ImagePackUsage.emoticon);
      if (packSearch == null || packSearch.isEmpty) {
        for (final pack in emotePacks.entries) {
          for (final emote in pack.value.images.entries) {
            if (emote.key.toLowerCase().contains(emoteSearch)) {
              ret.add({
                'type': 'emote',
                'name': emote.key,
                'pack': pack.key,
                'pack_avatar_url': pack.value.pack.avatarUrl?.toString(),
                'pack_display_name': pack.value.pack.displayName ?? pack.key,
                'mxc': emote.value.url.toString(),
              });
            }
            if (ret.length > maxResults) {
              break;
            }
          }
          if (ret.length > maxResults) {
            break;
          }
        }
      } else if (emotePacks[packSearch] != null) {
        for (final emote in emotePacks[packSearch]!.images.entries) {
          if (emote.key.toLowerCase().contains(emoteSearch)) {
            ret.add({
              'type': 'emote',
              'name': emote.key,
              'pack': packSearch,
              'pack_avatar_url': emotePacks[packSearch]!.pack.avatarUrl
                  ?.toString(),
              'pack_display_name':
                  emotePacks[packSearch]!.pack.displayName ?? packSearch,
              'mxc': emote.value.url.toString(),
            });
          }
          if (ret.length > maxResults) {
            break;
          }
        }
      }

      // aside of emote packs, also propose normal (tm) unicode emojis
      final matchingUnicodeEmojis = suggestionEmojis
          .where((emoji) => emoji.name.toLowerCase().contains(emoteSearch))
          .toList();

      // sort by the index of the search term in the name in order to have
      // best matches first
      // (thanks for the hint by github.com/nextcloud/circles devs)
      matchingUnicodeEmojis.sort((a, b) {
        final indexA = a.name.indexOf(emoteSearch);
        final indexB = b.name.indexOf(emoteSearch);
        if (indexA == -1 || indexB == -1) {
          if (indexA == indexB) return 0;
          if (indexA == -1) {
            return 1;
          } else {
            return 0;
          }
        }
        return indexA.compareTo(indexB);
      });
      for (final emoji in matchingUnicodeEmojis) {
        ret.add({
          'type': 'emoji',
          'emoji': emoji.emoji,
          'label': emoji.name,
          'current_word': ':$emoteSearch',
        });
        if (ret.length > maxResults) {
          break;
        }
      }
    }
    final userMatch = RegExp(
      r'(?:\s|^)@([-\w\p{L}]*)$',
      unicode: true,
    ).firstMatch(searchText);
    if (userMatch != null) {
      // Полный список участников гарантированно подгружается перед вызовом
      // getSuggestions через _ensureParticipantsLoaded в _getSuggestionsWithAiPinning.
      // Здесь итерируем уже свежий room.getParticipants().
      final userSearch = userMatch[1]!.toLowerCase();
      for (final user in room.getParticipants()) {
        if (user.id == room.client.userID) continue;
        if (userSearch.isEmpty ||
            (user.displayName != null &&
                (user.displayName!.toLowerCase().contains(userSearch) ||
                    slugify(
                      user.displayName!.toLowerCase(),
                    ).contains(userSearch))) ||
            user.id.split(':')[0].toLowerCase().contains(userSearch)) {
          ret.add({
            'type': 'user',
            'mxid': user.id,
            'mention': user.mention,
            'displayname': user.displayName,
            'avatar_url': user.avatarUrl?.toString(),
          });
        }
        if (ret.length > maxResults) {
          break;
        }
      }
    }
    final roomMatch = RegExp(r'(?:\s|^)#([-\w]+)$').firstMatch(searchText);
    if (roomMatch != null) {
      final roomSearch = roomMatch[1]!.toLowerCase();
      for (final r in room.client.rooms) {
        if (r.getState(EventTypes.RoomTombstone) != null) {
          continue; // we don't care about tombstoned rooms
        }
        final state = r.getState(EventTypes.RoomCanonicalAlias);
        if ((state != null &&
                ((state.content['alias'] is String &&
                        state.content
                            .tryGet<String>('alias')!
                            .split(':')[0]
                            .toLowerCase()
                            .contains(roomSearch)) ||
                    (state.content['alt_aliases'] is List &&
                        (state.content['alt_aliases'] as List).any(
                          (l) =>
                              l is String &&
                              l
                                  .split(':')[0]
                                  .toLowerCase()
                                  .contains(roomSearch),
                        )))) ||
            (r.name.toLowerCase().contains(roomSearch))) {
          ret.add({
            'type': 'room',
            'mxid': (r.canonicalAlias.isNotEmpty) ? r.canonicalAlias : r.id,
            'displayname': r.getLocalizedDisplayname(),
            'avatar_url': r.avatar?.toString(),
          });
        }
        if (ret.length > maxResults) {
          break;
        }
      }
    }
    return ret;
  }

  Widget buildSuggestion(
    BuildContext context,
    Map<String, String?> suggestion,
    void Function(Map<String, String?>) onSelected,
    Client? client, {
    bool highlighted = false,
  }) {
    final theme = Theme.of(context);
    const size = 30.0;
    if (suggestion['type'] == 'chatAction') {
      final command = suggestion['name']!;
      final l10n = L10n.of(context);
      final hint = command == 'avatar'
          ? l10n.generateChatAvatar
          : l10n.createCapsule;
      return Tooltip(
        message: hint,
        waitDuration: const Duration(days: 1),
        child: ListTile(
          key: highlighted ? _highlightedAction : null,
          selected: highlighted && !PlatformInfos.isMobile,
          onTap: () => _openChatAction(command),
          title: Text(
            '/$command',
            style: const TextStyle(fontFamily: 'RobotoMono'),
          ),
          subtitle: Text(
            hint,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.bodySmall,
          ),
        ),
      );
    }
    if (suggestion['type'] == 'botcommand') {
      return ListTile(
        onTap: () => onSelected(suggestion),
        title: Text(
          '/${suggestion['name']!}',
          style: const TextStyle(fontFamily: 'RobotoMono'),
        ),
        subtitle: (suggestion['description'] ?? '').isEmpty
            ? null
            : Text(
                suggestion['description']!,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
      );
    }
    if (suggestion['type'] == 'command') {
      final command = suggestion['name']!;
      final hint = commandHint(L10n.of(context), command);
      // Выделенная команда (напр. /menu у BotFather, LABA-2201): подсветка
      // фона, иконка меню и акцентный жирный текст — чтобы бросалась в глаза
      // среди прочих подсказок.
      final highlight = suggestion['highlight'] == 'true';
      return Tooltip(
        message: hint,
        waitDuration: const Duration(days: 1), // don't show on hover
        child: ListTile(
          onTap: () => onSelected(suggestion),
          tileColor: highlight
              ? theme.colorScheme.primaryContainer.withValues(alpha: 0.5)
              : null,
          leading: highlight
              ? Icon(Icons.menu, color: theme.colorScheme.primary)
              : null,
          title: Text(
            commandExample(command),
            style: TextStyle(
              fontFamily: 'RobotoMono',
              fontWeight: highlight ? FontWeight.bold : null,
              color: highlight ? theme.colorScheme.primary : null,
            ),
          ),
          subtitle: Text(
            hint,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.bodySmall,
          ),
        ),
      );
    }
    if (suggestion['type'] == 'emoji') {
      final label = suggestion['label']!;
      return Tooltip(
        message: label,
        waitDuration: const Duration(days: 1), // don't show on hover
        child: ListTile(
          onTap: () => onSelected(suggestion),
          leading: SizedBox.square(
            dimension: size,
            child: Text(
              suggestion['emoji']!,
              style: const TextStyle(fontSize: 16),
            ),
          ),
          title: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis),
        ),
      );
    }
    if (suggestion['type'] == 'emote') {
      return ListTile(
        onTap: () => onSelected(suggestion),
        leading: MxcImage(
          // ensure proper ordering ...
          key: ValueKey(suggestion['name']),
          uri: suggestion['mxc'] is String
              ? Uri.parse(suggestion['mxc'] ?? '')
              : null,
          width: size,
          height: size,
          isThumbnail: false,
        ),
        title: Row(
          crossAxisAlignment: .center,
          children: <Widget>[
            Text(suggestion['name']!),
            Expanded(
              child: Align(
                alignment: Alignment.centerRight,
                child: Opacity(
                  opacity: suggestion['pack_avatar_url'] != null ? 0.8 : 0.5,
                  child: suggestion['pack_avatar_url'] != null
                      ? Avatar(
                          mxContent: Uri.tryParse(
                            suggestion.tryGet<String>('pack_avatar_url') ?? '',
                          ),
                          name: suggestion.tryGet<String>('pack_display_name'),
                          size: size * 0.9,
                          client: client,
                        )
                      : Text(suggestion['pack_display_name']!),
                ),
              ),
            ),
          ],
        ),
      );
    }
    if (suggestion['type'] == 'user' || suggestion['type'] == 'room') {
      final url = Uri.parse(suggestion['avatar_url'] ?? '');
      final mxid = suggestion.tryGet<String>('mxid') ?? '';
      final isUser = suggestion['type'] == 'user';
      return ListTile(
        onTap: () => onSelected(suggestion),
        leading: Avatar(
          mxContent: url,
          name: suggestion.tryGet<String>('displayname') ?? mxid,
          size: size,
          client: client,
          isHexagonal: isUser && Matrix.of(context).isAiUser(mxid),
        ),
        title: Wrap(
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 6,
          children: [
            Text(suggestion['displayname'] ?? suggestion['mxid']!),
            if (isUser)
              UserRoleBadge(
                userId: mxid,
                fontSize: 9,
                padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
              ),
          ],
        ),
      );
    }
    return const SizedBox.shrink();
  }

  String insertSuggestion(Map<String, String?> suggestion) {
    final text = controller!.text;
    // GlitchTip issue 184 (29 событий, 13 юзеров, 3 месяца): `''.substring(0, -1)`
    // ронял `_onChangedField` в uncaught async zone — подсказки после отправки
    // переставали обновляться, а `_selection` внутри Autocomplete залипал не-null,
    // из-за чего следующая отправка с пустого поля бросала снова (серии событий).
    final cursor = InputBar.caretOffset(text, controller!.selection.baseOffset);
    final replaceText = text.substring(0, cursor);
    var startText = '';
    // Ветка исполняется только когда `replaceText != text`, а `replaceText` —
    // это `text.substring(0, cursor)`; значит здесь гарантированно
    // `cursor < text.length`, и `cursor + 1` за границу не выходит.
    final afterText = replaceText == text ? '' : text.substring(cursor + 1);
    var insertText = '';
    if (suggestion['type'] == 'command' || suggestion['type'] == 'botcommand') {
      insertText = '${suggestion['name']!} ';
      startText = replaceText.replaceAllMapped(
        RegExp(r'^(/\w*)$'),
        (Match m) => '/$insertText',
      );
    }
    if (suggestion['type'] == 'emoji') {
      insertText = '${suggestion['emoji']!} ';
      startText = replaceText.replaceAllMapped(
        suggestion['current_word']!,
        (Match m) => insertText,
      );
    }
    if (suggestion['type'] == 'emote') {
      var isUnique = true;
      final insertEmote = suggestion['name'];
      final insertPack = suggestion['pack'];
      final emotePacks = room.getImagePacks(ImagePackUsage.emoticon);
      for (final pack in emotePacks.entries) {
        if (pack.key == insertPack) {
          continue;
        }
        for (final emote in pack.value.images.entries) {
          if (emote.key == insertEmote) {
            isUnique = false;
            break;
          }
        }
        if (!isUnique) {
          break;
        }
      }
      insertText = ':${isUnique ? '' : '${insertPack!}~'}$insertEmote: ';
      startText = replaceText.replaceAllMapped(
        RegExp(r'(\s|^)(:(?:[-\w]+~)?[-\w]+)$'),
        (Match m) => '${m[1]}$insertText',
      );
    }
    if (suggestion['type'] == 'user') {
      insertText = '${suggestion['mention']!} ';
      startText = replaceText.replaceAllMapped(
        RegExp(r'(\s|^)(@[-\w\p{L}]*)$', unicode: true),
        (Match m) => '${m[1]}$insertText',
      );
    }
    if (suggestion['type'] == 'room') {
      insertText = '${suggestion['mxid']!} ';
      startText = replaceText.replaceAllMapped(
        RegExp(r'(\s|^)(#[-\w]+)$'),
        (Match m) => '${m[1]}$insertText',
      );
    }

    return startText + afterText;
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Autocomplete<Map<String, String?>>(
      focusNode: focusNode,
      textEditingController: controller,
      optionsBuilder: (text) => _getSuggestionsWithAiPinning(text, context),
      onSelected: (suggestion) {
        // displayStringForOption вызывается и без выбора. Историю обновляем
        // только здесь, когда Autocomplete уже вставил выбранный эмодзи.
        final emoji = suggestion['emoji'];
        final userId = room.client.userID;
        if (suggestion['type'] == 'emoji' && emoji != null && userId != null) {
          unawaited(
            EmojiHistoryStore(
              Matrix.of(context).store,
              userId,
              EmojiUsage.text,
            ).record(emoji),
          );
        }
        // /menu (BotFather) — исполняем сразу по выбору из подсказок, без
        // ручного Enter (LABA-2201): команда без аргументов, поведение как в
        // Liza. К этому моменту Autocomplete уже подставил в поле «/menu ».
        // ВАЖНО: onSelected вызывается ВНУТРИ обновления поля самим Autocomplete
        // (он в этот момент правит controller/фокус). Синхронный send() отсюда
        // (setState + очистка controller) конфликтует с этим обновлением и
        // оставляет поле ввода «мёртвым» — печатать больше нельзя. Поэтому
        // откладываем отправку на следующий кадр, когда Autocomplete завершил
        // своё обновление.
        if (suggestion['type'] == 'command' && suggestion['name'] == 'menu') {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            widget.onSubmitted?.call(controller?.text ?? '');
          });
        }
      },
      fieldViewBuilder: (context, controller, focusNode, _) => TextField(
        controller: controller,
        focusNode: focusNode,
        readOnly: widget.readOnly,
        contextMenuBuilder: (c, e) => markdownContextBuilder(
          c,
          e,
          controller,
          onPasteImage: widget.onSubmitImage,
        ),
        contentInsertionConfiguration: ContentInsertionConfiguration(
          onContentInserted: (KeyboardInsertedContent content) {
            final data = content.data;
            if (data == null) return;

            final insertedName = content.uri.split('/').last;
            final file = MatrixFile(
              mimeType: content.mimeType,
              bytes: data,
              // Вставка из клавиатуры/буфера часто даёт пустой uri → пустое имя,
              // из-за которого у получателя диалог «Сохранить как» пустой.
              name: insertedName.isEmpty ? 'pasted_image' : insertedName,
            );
            final room = widget.room;
            final txid = room.client.generateUniqueTransactionId();
            withSendingTxidHeld(
              room,
              txid,
              () => room.sendFileEvent(
                file,
                txid: txid,
                shrinkImageMaxDimension: 1600,
              ),
            );
          },
        ),
        minLines: widget.minLines,
        maxLines: widget.maxLines,
        keyboardType: widget.keyboardType!,
        textInputAction: widget.textInputAction,
        autofocus: widget.autofocus!,
        smartDashesType: SmartDashesType.disabled,
        smartQuotesType: SmartQuotesType.disabled,
        inputFormatters: [
          LengthLimitingTextInputFormatter((maxPDUSize / 3).floor()),
        ],
        onSubmitted: (text) {
          if (!_submitChatAction()) widget.onSubmitted?.call(text);
        },
        maxLength: AppSettings.textMessageMaxLength.value,
        decoration: widget.decoration,
        onChanged: (text) {
          // fix for the library for now
          // it sets the types for the callback incorrectly
          widget.onChanged!(text);
        },
        textCapitalization: TextCapitalization.sentences,
      ),
      optionsViewBuilder: (c, onSelected, s) => ValueListenableBuilder<int>(
        valueListenable: _participantsRevision,
        builder: (context, _, _) {
          final currentValue = controller?.value;
          final suggestions =
              currentValue != null && _hasUserMatch(currentValue)
                  ? _buildPinnedSuggestions(currentValue, context)
                  : s.toList();
          if (suggestions.isEmpty) return const SizedBox.shrink();
          final selected = AutocompleteHighlightedOption.of(c).clamp(
            0,
            suggestions.length - 1,
          );
          // Ограничиваем высоту попровера ~5 элементами; внутри уже есть скролл
          // через ListView. Иначе при @ без фильтра список разворачивается на
          // весь экран.
          return Align(
            alignment: Alignment.bottomCenter,
            child: Material(
              elevation: theme.appBarTheme.scrolledUnderElevation ?? 4,
              shadowColor: theme.appBarTheme.shadowColor,
              borderRadius: BorderRadius.circular(AppConfig.borderRadius),
              clipBehavior: Clip.hardEdge,
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 280),
                child: ListView.builder(
                  shrinkWrap: true,
                  padding: EdgeInsets.zero,
                  itemCount: suggestions.length,
                  itemBuilder: (context, i) => buildSuggestion(
                    c,
                    suggestions[i],
                    onSelected,
                    Matrix.of(context).client,
                    highlighted: i == selected,
                  ),
                ),
              ),
            ),
          );
        },
      ),
      displayStringForOption: insertSuggestion,
      optionsViewOpenDirection: OptionsViewOpenDirection.up,
    );
  }
}

import 'package:flutter/material.dart';

import 'package:matrix/matrix.dart';

import 'package:liza/utils/avatar_stats.dart';
import 'package:liza/utils/reader_profile_resolver.dart';
import 'package:liza/widgets/avatar.dart';
import 'package:liza/widgets/story_avatar_ring.dart';

/// Проверяет, что [uri] — непустой `mxc://` (или другой валидный URI с хостом).
///
/// В Matrix/Synapse `m.room.member` может содержать `"avatar_url": ""` (пустая
/// строка парсится в `Uri()` с пустым `host`), из-за чего простая проверка
/// `uri != null` ошибочно считала аватарку заданной и не запускала догрузку
/// глобального профиля.
Uri? validAvatarUri(Uri? uri) =>
    uri != null && uri.host.isNotEmpty && uri.toString() != 'null' ? uri : null;

/// Единая аватарка пользователя внутри комнаты (сообщения, реакции, список
/// участников, опросы, полоска прочитавших, поиск и т.п.).
///
/// Порядок разрешения:
/// 1. Живой `m.room.member` комнаты (если там валидный `mxc://` и он не
///    помечен как сбойный — 0 сетевых запросов профиля).
/// 2. Если `m.room.member` отсутствует, содержит пустой `""` / `null`
///    `avatar_url` или его миниатюра не загрузилась — глобальный профиль через
///    клиентский [ReaderProfileResolver] (кэш БД 24ч, дедуп, без мутации room
///    state).
/// 3. Всегда передаёт `client: user.room.client` в [Avatar], чтобы в
///    мультиаккаунтных и компанейских чатах медиа качались с нужного сервера.
class UserAvatar extends StatefulWidget {
  /// Автодогрузка глобального профиля для аватарок участников в комнатах.
  ///
  /// В общих виджет-тестах выключена (`test/flutter_test_config.dart`):
  /// 10-секундный таймаут `getUserProfile`/`sqflite` остаётся живым таймером
  /// после dispose нерелевантных тестов `Message`/`ParticipantListItem`.
  /// Для [ReaderAvatar] (полоска прочитавших) и тестов аватарок включена явно.
  @visibleForTesting
  static bool autoResolveProfiles = true;

  final User user;
  final String? name;
  final double size;
  final VoidCallback? onTap;
  final String? presenceUserId;
  final Color? presenceBackgroundColor;
  final BorderRadius? borderRadius;
  final BorderSide? border;
  final Color? backgroundColor;
  final Color? textColor;
  final bool isHexagonal;
  final bool isDeleted;
  final StoryRingState? storyRing;
  final VoidCallback? onStoryTap;
  final bool letterWhileLoading;

  /// Учитывать монтирование и сбой миниатюры в счётчиках GS-A ([AvatarStats]).
  /// Включается только для читательской полоски ([ReaderAvatar]), чтобы не
  /// смешивать знаменатель мониторинга.
  final bool trackReaderStats;

  const UserAvatar({
    required this.user,
    this.name,
    this.size = Avatar.defaultSize,
    this.onTap,
    this.presenceUserId,
    this.presenceBackgroundColor,
    this.borderRadius,
    this.border,
    this.backgroundColor,
    this.textColor,
    this.isHexagonal = false,
    this.isDeleted = false,
    this.storyRing,
    this.onStoryTap,
    this.letterWhileLoading = true,
    this.trackReaderStats = false,
    super.key,
  });

  @override
  State<UserAvatar> createState() => _UserAvatarState();
}

class _UserAvatarState extends State<UserAvatar> {
  Uri? _failedRoomAvatar;

  ReaderProfileResolver get _resolver =>
      ReaderProfileResolver.of(widget.user.room.client);

  User? get _stateUser => widget.user.room
      .getState(EventTypes.RoomMember, widget.user.id)
      ?.asUser(widget.user.room);

  Uri? get _roomAvatar =>
      validAvatarUri(_stateUser?.avatarUrl) ??
      validAvatarUri(widget.user.avatarUrl);

  @override
  void initState() {
    super.initState();
    if (widget.trackReaderStats) {
      AvatarStats.instance.recordEvent(AvatarEvent.mounted);
    }
    _ensure();
  }

  @override
  void didUpdateWidget(UserAvatar old) {
    super.didUpdateWidget(old);
    if (old.user.id != widget.user.id ||
        !identical(old.user.room, widget.user.room) ||
        old.user.avatarUrl != widget.user.avatarUrl ||
        old.isDeleted != widget.isDeleted ||
        _roomAvatar == null) {
      if (old.user.id != widget.user.id ||
          !identical(old.user.room, widget.user.room) ||
          old.user.avatarUrl != widget.user.avatarUrl) {
        _failedRoomAvatar = null;
      }
      _ensure();
    }
  }

  void _ensure() {
    if (widget.isDeleted) return;
    if (!widget.trackReaderStats && !UserAvatar.autoResolveProfiles) return;
    if (_roomAvatar == null) {
      _resolver.ensure(widget.user.id);
    }
  }

  void _onImageFailed(Uri failedUrl) {
    if (widget.trackReaderStats) {
      AvatarStats.instance.recordEvent(AvatarEvent.letterKnownPhoto);
    }
    if (failedUrl == _roomAvatar && _failedRoomAvatar != failedUrl) {
      setState(() => _failedRoomAvatar = failedUrl);
    }
    _resolver.recheckAfterThumbFailure(widget.user.id, failedUrl);
  }

  @override
  Widget build(BuildContext context) {
    final user = widget.user;
    final stateUser = _stateUser;
    final stateAvatar =
        validAvatarUri(stateUser?.avatarUrl) ?? validAvatarUri(user.avatarUrl);

    // watch на каждый build: вытесненный из LRU notifier не оставляет виджет
    // подписанным на мёртвую запись.
    return ValueListenableBuilder<ReaderProfile?>(
      valueListenable: _resolver.watch(user.id),
      builder: (context, resolved, _) {
        final resolvedAvatar = validAvatarUri(resolved?.avatarUrl);
        final stateAvatarFailed =
            stateAvatar != null &&
            (stateAvatar == _failedRoomAvatar ||
                _resolver.isKnownFailedThumb(user.id, stateAvatar));

        final effectiveAvatar = stateAvatar != null && !stateAvatarFailed
            ? stateAvatar
            : resolvedAvatar != null &&
                  (!stateAvatarFailed || resolvedAvatar != stateAvatar)
            ? resolvedAvatar
            : stateAvatar;

        final explicitName = widget.name;
        final stateName = stateUser?.displayName;
        final resolvedName = resolved?.displayName;
        final effectiveName = (explicitName != null && explicitName.isNotEmpty)
            ? explicitName
            : (stateName != null && stateName.isNotEmpty)
            ? stateUser!.calcDisplayname()
            : (resolvedName != null && resolvedName.isNotEmpty)
            ? resolvedName
            : user.calcDisplayname();

        return Avatar(
          mxContent: effectiveAvatar,
          name: effectiveName,
          size: widget.size,
          onTap: widget.onTap,
          client: user.room.client,
          presenceUserId: widget.presenceUserId,
          presenceBackgroundColor: widget.presenceBackgroundColor,
          borderRadius: widget.borderRadius,
          border: widget.border,
          backgroundColor: widget.backgroundColor,
          textColor: widget.textColor,
          isHexagonal: widget.isHexagonal,
          isDeleted: widget.isDeleted,
          storyRing: widget.storyRing,
          onStoryTap: widget.onStoryTap,
          letterWhileLoading: widget.letterWhileLoading,
          onImageFailed: effectiveAvatar == null
              ? null
              : () => _onImageFailed(effectiveAvatar),
        );
      },
    );
  }
}

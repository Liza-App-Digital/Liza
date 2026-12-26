import 'package:flutter/material.dart';
import 'package:matrix/matrix.dart';

import 'package:liza/widgets/user_avatar.dart';

/// Аватарка читателя («прочитано до сюда», лист «кто прочитал»).
///
/// Тонкая обёртка над [UserAvatar] с `letterWhileLoading: true` (буква → фото
/// без промежуточного кадра иконки `person_2`) и учётом счётчиков GS-A
/// (`trackReaderStats: true`).
///
/// Спека: docs/superpowers/specs/2026-11-23-reader-avatars-and-avatar-monitoring-design.md
/// ledger:RL-seen-by-strip-avatar-resolution
class ReaderAvatar extends StatelessWidget {
  final User user;
  final double size;
  final bool isHexagonal;
  const ReaderAvatar({
    required this.user,
    required this.size,
    this.isHexagonal = false,
    super.key,
  });

  @override
  Widget build(BuildContext context) => UserAvatar(
    user: user,
    size: size,
    isHexagonal: isHexagonal,
    letterWhileLoading: true,
    trackReaderStats: true,
  );
}

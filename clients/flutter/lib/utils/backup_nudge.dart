import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';
import 'package:matrix/matrix.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/l10n/l10n.dart';

/// Мягкое напоминание сохранить ключ восстановления (LABA-3049): без ключа
/// зашифрованные личные чаты не читаются на новом устройстве. Не модальное,
/// не блокирует, не чаще [interval] и только пока ключ не сохранён.
abstract final class BackupNudge {
  static const interval = Duration(days: 14);
  static const lastShownKey = 'backup_nudge.last_shown_ms';

  /// Пора ли показывать: ни разу не показывали либо прошёл [interval].
  static bool isDue({required int? lastShownMs, required DateTime now}) =>
      lastShownMs == null ||
      now.millisecondsSinceEpoch - lastShownMs >= interval.inMilliseconds;

  /// Зовётся при открытии шифрованного чата. Любой сбой молчит: напоминание
  /// не должно ломать открытие чата.
  static Future<void> maybeShow(BuildContext context, Room room) async {
    try {
      if (!room.encrypted) return;
      final client = room.client;
      if (await client.encryption?.keyManager.isCached() != false) return;
      final prefs = await SharedPreferences.getInstance();
      final now = DateTime.now();
      if (!isDue(lastShownMs: prefs.getInt(lastShownKey), now: now)) return;
      if (!context.mounted) return;
      await prefs.setInt(lastShownKey, now.millisecondsSinceEpoch);
      final l10n = L10n.of(context);
      final router = GoRouter.of(context);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(l10n.backupNudgeBody),
          duration: const Duration(seconds: 12),
          persist: false,
          action: SnackBarAction(
            label: l10n.backupNudgeAction,
            onPressed: () => router.push('/backup'),
          ),
        ),
      );
    } catch (_) {}
  }
}

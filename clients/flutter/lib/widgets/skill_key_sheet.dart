import 'package:flutter/material.dart';

import 'package:matrix/matrix.dart';
import 'package:url_launcher/url_launcher.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/widgets/app_toast.dart';

/// Форма ввода ключа внешнего MCP, открытая кнопкой карточки.
///
/// Ключ уходит служебным событием в E2EE-комнату с Лизой; сервер стирает событие
/// после сохранения. В account_data и локальное хранилище ключ не пишем.
Future<void> showSkillKeySheet(
  BuildContext context, {
  required Room room,
  required String skillId,
  required String label,
  String? helpUrl,
}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    builder: (_) => _SkillKeySheet(
      room: room,
      skillId: skillId,
      label: label,
      helpUrl: helpUrl,
    ),
  );
}

class _SkillKeySheet extends StatefulWidget {
  const _SkillKeySheet({
    required this.room,
    required this.skillId,
    required this.label,
    this.helpUrl,
  });

  final Room room;
  final String skillId;
  final String label;
  final String? helpUrl;

  @override
  State<_SkillKeySheet> createState() => _SkillKeySheetState();
}

class _SkillKeySheetState extends State<_SkillKeySheet> {
  final _controller = TextEditingController();
  bool _saving = false;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    final key = _controller.text.trim();
    if (key.isEmpty || _saving) return;
    setState(() => _saving = true);
    try {
      await widget.room.sendEvent({
        'msgtype': 'com.liza.skill.key',
        'body': 'Ключ навыка',
        'skill_id': widget.skillId,
        'api_key': key,
      });
      if (!mounted) return;
      final messenger = AppToastMessenger.of(context);
      final sent = L10n.of(context).skillKeySent;
      Navigator.of(context).pop();
      messenger.show(sent, tone: AppToastTone.success);
    } catch (_) {
      if (!mounted) return;
      setState(() => _saving = false);
      showAppToast(
        context,
        L10n.of(context).skillKeyFailed,
        tone: AppToastTone.error,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = L10n.of(context);
    final theme = Theme.of(context);
    final help = widget.helpUrl;
    return Padding(
      padding: EdgeInsets.only(
        left: 20,
        right: 20,
        top: 16,
        bottom: MediaQuery.of(context).viewInsets.bottom + 20,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(l10n.skillKeyTitle, style: theme.textTheme.titleLarge),
          const SizedBox(height: 6),
          Text(
            widget.label,
            style: theme.textTheme.bodyMedium?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 16),
          TextField(
            controller: _controller,
            autofocus: true,
            obscureText: true,
            autocorrect: false,
            enableSuggestions: false,
            decoration: InputDecoration(
              labelText: l10n.skillKeyHint,
              border: const OutlineInputBorder(),
            ),
            onSubmitted: (_) => _save(),
          ),
          const SizedBox(height: 8),
          Text(
            l10n.skillKeyPrivacy,
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
          if (help != null && help.isNotEmpty)
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton(
                onPressed: () => launchUrl(Uri.parse(help)),
                child: Text(l10n.skillKeyHelp),
              ),
            ),
          const SizedBox(height: 8),
          FilledButton(
            onPressed: _saving ? null : _save,
            child: _saving
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : Text(l10n.skillKeySave),
          ),
        ],
      ),
    );
  }
}

import 'package:flutter/material.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/demo_auth/demo_auth_service.dart';
import 'package:liza/widgets/app_toast.dart';

/// Максимальная длина текста обращения — зеркало `MAX_TEXT_LENGTH` в auth-proxy.
const _kSupportMaxTextLength = 4000;

final _kSupportEmailRe = RegExp(r'^[^\s@]+@[^\s@]+\.[^\s@]{2,}$');

/// Человекочитаемый текст ошибки формы поддержки (без сырых snake_case кодов).
String localizedSupportError(String code, L10n l10n) => switch (code) {
  'invalid_email' => l10n.demoAuthInvalidEmail,
  'rate_limited' => l10n.demoAuthRateLimited,
  'send_failed' => l10n.demoAuthEmailSendFailed,
  _ => l10n.demoAuthGenericError,
};

/// Форма обращения в поддержку с экранов входа.
///
/// Человек сюда попадает из тупика (код не приходит, попытки исчерпаны),
/// поэтому форма минимальна: обратный адрес и текст.
Future<void> showSupportDialog(
  BuildContext context, {
  String? ticket,
  String? step,
  String? errorCode,
  String? initialEmail,
  DemoAuthService? service,
}) {
  return showDialog<void>(
    context: context,
    builder: (context) => _SupportDialog(
      ticket: ticket,
      step: step,
      errorCode: errorCode,
      initialEmail: initialEmail,
      service: service,
    ),
  );
}

class _SupportDialog extends StatefulWidget {
  const _SupportDialog({
    this.ticket,
    this.step,
    this.errorCode,
    this.initialEmail,
    this.service,
  });

  final String? ticket;
  final String? step;
  final String? errorCode;
  final String? initialEmail;
  final DemoAuthService? service;

  @override
  State<_SupportDialog> createState() => _SupportDialogState();
}

class _SupportDialogState extends State<_SupportDialog> {
  late final DemoAuthService _service = widget.service ?? DemoAuthService();
  late final TextEditingController _email = TextEditingController(
    text: widget.initialEmail ?? '',
  );
  final TextEditingController _text = TextEditingController();

  bool _sending = false;
  String? _error;

  @override
  void dispose() {
    _email.dispose();
    _text.dispose();
    super.dispose();
  }

  bool get _isValid =>
      _kSupportEmailRe.hasMatch(_email.text.trim()) &&
      _text.text.trim().isNotEmpty;

  Future<void> _send() async {
    if (_sending || !_isValid) return;
    setState(() {
      _sending = true;
      _error = null;
    });
    try {
      await _service.sendSupportRequest(
        email: _email.text.trim(),
        text: _text.text.trim(),
        ticket: widget.ticket,
        step: widget.step,
        errorCode: widget.errorCode,
      );
      if (!mounted) return;
      Navigator.of(context).pop();
      showAppToast(
        context,
        L10n.of(context).supportContactSent,
        tone: AppToastTone.success,
      );
    } on DemoAuthException catch (err) {
      if (!mounted) return;
      setState(() {
        _sending = false;
        _error = localizedSupportError(err.code, L10n.of(context));
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _sending = false;
        _error = L10n.of(context).demoAuthGenericError;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = L10n.of(context);
    return AlertDialog(
      title: Text(l10n.supportContactTitle),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: _email,
              enabled: !_sending,
              keyboardType: TextInputType.emailAddress,
              autocorrect: false,
              decoration: InputDecoration(labelText: l10n.supportContactEmail),
              onChanged: (_) => setState(() => _error = null),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _text,
              enabled: !_sending,
              maxLines: 4,
              maxLength: _kSupportMaxTextLength,
              decoration: InputDecoration(
                labelText: l10n.supportContactText,
                counterText: '',
              ),
              onChanged: (_) => setState(() => _error = null),
            ),
            if (_error != null) ...[
              const SizedBox(height: 12),
              Text(
                _error!,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: _sending ? null : () => Navigator.of(context).pop(),
          child: Text(l10n.cancel),
        ),
        ElevatedButton(
          onPressed: _sending || !_isValid ? null : _send,
          child: _sending
              ? const SizedBox.square(
                  dimension: 16,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : Text(l10n.supportContactSend),
        ),
      ],
    );
  }
}

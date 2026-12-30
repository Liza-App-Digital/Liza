import 'package:flutter/material.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/opening/invitation_card.dart';
import 'package:liza/utils/auth_proxy_service.dart';

/// До авторизации не показываем состав, имя закрытого чата или пригласившего.
class InvitationLogin extends StatefulWidget {
  const InvitationLogin({
    required this.code,
    required this.service,
    required this.onSignIn,
    required this.onRegister,
    required this.onClose,
    required this.busy,
    this.phone,
    this.error,
    this.expandPhone = false,
    super.key,
  });

  final String code;
  final AuthProxyService service;
  final VoidCallback onSignIn;
  final void Function(String token) onRegister;
  final VoidCallback onClose;
  final bool busy;
  final Widget? phone;
  final String? error;
  final bool expandPhone;

  @override
  State<InvitationLogin> createState() => _InvitationLoginState();
}

class _InvitationLoginState extends State<InvitationLogin> {
  late Future<Map<String, dynamic>> _preview;
  late bool _phone;

  @override
  void initState() {
    super.initState();
    _phone = widget.expandPhone;
    _preview = _load();
  }

  Future<Map<String, dynamic>> _load() async {
    final data = await widget.service.previewInvite(code: widget.code);
    final type = data['registration_type'];
    if (data['status'] != 'login_required' ||
        !const ['personal', 'company'].contains(type) ||
        (type == 'company' &&
            (data['target_kind'] != 'space' ||
                (data['company_name'] as String?)?.trim().isNotEmpty !=
                    true))) {
      throw const FormatException();
    }
    return data;
  }

  @override
  Widget build(BuildContext context) {
    final l = L10n.of(context);
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (popped, _) {
        if (!popped && !widget.busy) widget.onClose();
      },
      child: Scaffold(
        backgroundColor: Theme.of(context).colorScheme.surfaceContainerLow,
        body: FutureBuilder<Map<String, dynamic>>(
          future: _preview,
          builder: (context, snapshot) {
            final data = snapshot.data;
            final unavailable = snapshot.error is AuthProxyException
                ? (snapshot.error as AuthProxyException).statusCode
                : null;
            final invalid = unavailable == 404 || unavailable == 410;
            final loading = snapshot.connectionState != ConnectionState.done;
            final company = data?['registration_type'] == 'company';
            final token = data?['registration_token'] as String?;
            final close = widget.busy ? null : widget.onClose;
            return InvitationPanel(
              icon: company ? Icons.business_outlined : Icons.mail_outline,
              title: invalid
                  ? l.inviteNoLongerValid
                  : unavailable == 403
                  ? l.inviteNoAccess
                  : snapshot.hasError
                  ? l.inviteCheckFailed
                  : company
                  ? l.inviteToCompanyTitle(data!['company_name'] as String)
                  : l.inviteReview,
              onClose: close,
              children: [
                if (loading)
                  const Center(child: CircularProgressIndicator.adaptive())
                else if (snapshot.hasError && !invalid && unavailable != 403)
                  InvitationButton(
                    l.retry,
                    () => setState(() => _preview = _load()),
                  )
                else if (data != null) ...[
                  InvitationNote(
                    company
                        ? l.inviteRegisterCompany
                        : data['action'] == 'open'
                        ? l.inviteRegisterProfile
                        : l.inviteRegisterPersonal,
                  ),
                  if (widget.error != null)
                    InvitationNote(widget.error!, warning: true),
                  InvitationButton(
                    l.inviteSignIn,
                    widget.onSignIn,
                    busy: widget.busy,
                  ),
                  if (widget.phone != null) ...[
                    const SizedBox(height: 8),
                    TextButton(
                      onPressed: widget.busy
                          ? null
                          : () => setState(() => _phone = !_phone),
                      child: Text(
                        l.inviteViaPhone,
                        textAlign: TextAlign.center,
                      ),
                    ),
                    const SizedBox(height: 8),
                    if (_phone) ...[widget.phone!, const SizedBox(height: 16)],
                  ] else
                    const SizedBox(height: 16),
                  if (token != null && token.isNotEmpty)
                    OutlinedButton(
                      style: OutlinedButton.styleFrom(
                        padding: const EdgeInsets.symmetric(
                          vertical: 14,
                          horizontal: 18,
                        ),
                      ),
                      onPressed: widget.busy
                          ? null
                          : () => widget.onRegister(token),
                      child: Text(
                        company ? l.inviteCreateWork : l.inviteCreatePersonal,
                        textAlign: TextAlign.center,
                      ),
                    )
                  else ...[
                    InvitationNote(l.inviteCheckFailed, warning: true),
                    TextButton(
                      onPressed: widget.busy
                          ? null
                          : () => setState(() => _preview = _load()),
                      child: Text(l.retry),
                    ),
                  ],
                  const SizedBox(height: 8),
                ],
                TextButton(
                  onPressed: close,
                  child: Text(data != null ? l.inviteGiveUp : l.close),
                ),
              ],
            );
          },
        ),
      ),
    );
  }
}

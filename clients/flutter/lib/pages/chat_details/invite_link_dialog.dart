import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';
import 'package:matrix/matrix.dart';
import 'package:pretty_qr_code/pretty_qr_code.dart';

import 'package:liza/widgets/adaptive_dialogs/show_ok_cancel_alert_dialog.dart';
import 'package:liza/pages/opening/invitation_card.dart';
import 'package:liza/utils/invitation_preview.dart';
import 'package:liza/l10n/l10n.dart';
import 'package:liza/utils/auth_proxy_service.dart';
import 'package:liza/utils/clipboard_safe.dart';
import 'package:liza/widgets/copy_toast.dart';

/// Диалог "Получить ссылку-приглашение" для рума.
/// Открывается по кнопке в chat_details_view при наличии room.canInvite.
class InviteLinkDialog extends StatefulWidget {
  final Room room;

  /// Аккаунт, реально СОСТОЯЩИЙ в комнате (call-site передаёт room.client).
  /// Его access_token используется и для create, и для revoke — оба запроса
  /// обязаны идти через ОДИН клиент. В cross-HS бандле это может быть аккаунт
  /// с другого HS, видящий комнату федеративно: auth-proxy резолвит его mxid
  /// по всем нашим HS и проверяет членство/PL через Admin API. server_name
  /// выбирается отдельно по формату room.id.
  final Client client;

  /// ScaffoldMessenger из контекста, где открыли диалог: контекст самого
  /// диалога живёт в overlay без Scaffold под ним, поэтому
  /// ScaffoldMessenger.of(context) внутри диалога падает на _scaffolds.isNotEmpty.
  final ScaffoldMessengerState scaffoldMessenger;

  @visibleForTesting
  final AuthProxyService? authProxy;

  const InviteLinkDialog({
    super.key,
    required this.room,
    required this.client,
    required this.scaffoldMessenger,
    this.authProxy,
  });

  /// До v12 используем домен комнаты. У нового формата ID без домена
  /// состояние доступно через домашний сервер участника.
  static String inviteServerName(String roomId, {String? account}) {
    final source = roomId.contains(':') ? roomId : account;
    if (source == null || !source.contains(':')) throw const FormatException();
    return source.substring(source.indexOf(':') + 1);
  }

  @override
  State<InviteLinkDialog> createState() => _InviteLinkDialogState();
}

class _InviteLinkDialogState extends State<InviteLinkDialog> {
  late final _service = widget.authProxy ?? AuthProxyService();
  InviteLinkInfo? _info;
  InvitationPreview? _preview;
  bool _miniApp = false;
  Object? _error;
  bool _loading = true;
  bool _revoking = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load({bool? requireApproval}) async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final client = widget.client;
      final serverName = InviteLinkDialog.inviteServerName(
        widget.room.id,
        account: client.userID,
      );
      final accessToken = client.accessToken;
      if (accessToken == null) {
        throw StateError('No access_token in Matrix client');
      }
      final info = await _service.createInvite(
        serverName: serverName,
        roomId: widget.room.id,
        accessToken: accessToken,
        expectedCode: requireApproval == null ? null : _info!.code,
        requireApproval: requireApproval,
      );
      final data = await _service.previewInvite(
        code: info.code,
        accessToken: accessToken,
      );
      if (!mounted) return;
      if (client.accessToken != accessToken) throw const FormatException();
      final miniApp = data['status'] == 'miniapp_invite';
      final preview = miniApp
          ? null
          : InvitationPreview.fromServer(data, account: client.userID!);
      if (requireApproval != null &&
          (info.code != _info?.code ||
              (preview?.action == InvitationAction.request) !=
                  requireApproval)) {
        throw const FormatException('Approval mode not confirmed');
      }
      if (!miniApp &&
          (preview?.roomId != widget.room.id ||
              preview?.status != InvitationState.joined)) {
        throw const FormatException();
      }
      setState(() {
        _miniApp = miniApp;
        _preview = preview;
        _info = info;
        _loading = false;
      });
    } catch (e) {
      Logs().e('[InviteLinkDialog] createInvite failed');
      if (!mounted) return;
      setState(() {
        _error = requireApproval == null ? e : _ApprovalError();
        _loading = false;
      });
    }
  }

  Future<void> _changeApproval(bool enabled) async {
    if (_revoking || _loading || _info == null) return;
    final l = L10n.of(context);
    final confirmed = await showOkCancelAlertDialog(
      context: context,
      title: enabled ? l.inviteEnableApproval : l.inviteDisableApproval,
      message: enabled
          ? l.inviteEnableApprovalHint
          : l.inviteDisableApprovalHint,
      okLabel: l.confirm,
    );
    if (!mounted || confirmed != OkCancelResult.ok || _loading || _revoking) {
      return;
    }
    if (widget.client.userID != _preview?.account) {
      setState(() => _error = _ApprovalError());
      return;
    }
    await _load(requireApproval: enabled);
  }

  Future<void> _copy() async {
    final url = _info?.url;
    if (url == null) return;
    final copiedText = L10n.of(context).inviteLinkCopied;
    final overlay = Overlay.maybeOf(context, rootOverlay: true);
    final copied = await copyTextToClipboard(url);
    if (!mounted || !copied) return;
    showCopyToast(context, copiedText, overlay: overlay);
  }

  Future<void> _revoke() async {
    final info = _info;
    if (info == null || _revoking) return;
    final l = L10n.of(context);
    final decision = await showOkCancelAlertDialog(
      context: context,
      title: l.revokeInviteLink,
      message: l.inviteRevokeHint,
      isDestructive: true,
      okLabel: l.revokeInviteLink,
    );
    if (!mounted || decision != OkCancelResult.ok) return;
    setState(() {
      _revoking = true;
    });
    try {
      final client = widget.client;
      final accessToken = client.accessToken;
      if (accessToken == null) {
        throw StateError('No access_token in Matrix client');
      }
      await _service.revokeInvite(code: info.code, accessToken: accessToken);
      if (!mounted) return;
      // перегенерируем ссылку: createInvite вернёт новую (после revoke
      // активной ссылки нет, find-or-create создаст новую).
      setState(() {
        _info = null;
        _revoking = false;
      });
      await _load();
    } catch (e) {
      Logs().e('[InviteLinkDialog] revokeInvite failed');
      if (!mounted) return;
      setState(() {
        _revoking = false;
        _error = e;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = L10n.of(context);
    void close() => Navigator.of(context).pop();
    if (_loading || _revoking || _error != null) {
      return InvitationPanel(
        icon: Icons.link_rounded,
        title: l.shareInviteLink,
        onClose: close,
        children: [
          if (_error == null)
            const Center(child: CircularProgressIndicator.adaptive())
          else ...[
            InvitationNote(
              _error is _ApprovalError
                  ? l.inviteApprovalFailed
                  : l.inviteCheckFailed,
              warning: true,
            ),
            InvitationButton(l.retry, _load),
          ],
        ],
      );
    }
    final room = widget.room;
    final approval = _preview?.action == InvitationAction.request;
    final manager = room.canInvite && room.ownPowerLevel.level >= 50;
    final acceptsRequests = const {
      JoinRules.knock,
      JoinRules.knockRestricted,
    }.contains(room.joinRules);
    return ShareInvitationCard(
      key: ValueKey(_info!.code),
      url: _info!.url,
      preview: _preview,
      miniApp: _miniApp,
      onCopy: _copy,
      onRevoke: approval && !manager ? null : _revoke,
      onApprovalChanged: manager ? _changeApproval : null,
      acceptsRequests: acceptsRequests,
      onOpenAccess: room.canChangeJoinRules
          ? () {
              final router = GoRouter.of(context);
              close();
              router.push('/rooms/${room.id}/details/access');
            }
          : null,
      onClose: close,
    );
  }
}

class _ApprovalError {}

class ShareInvitationCard extends StatefulWidget {
  const ShareInvitationCard({
    required this.url,
    required this.preview,
    required this.onCopy,
    required this.onRevoke,
    required this.onClose,
    this.miniApp = false,
    this.onApprovalChanged,
    this.onOpenAccess,
    this.acceptsRequests = false,
    super.key,
  }) : assert(miniApp || preview != null);

  final String url;
  final InvitationPreview? preview;
  final bool miniApp;
  final VoidCallback onCopy;
  final VoidCallback? onRevoke;
  final ValueChanged<bool>? onApprovalChanged;
  final VoidCallback? onOpenAccess;
  final bool acceptsRequests;
  final VoidCallback onClose;

  @override
  State<ShareInvitationCard> createState() => _ShareInvitationCardState();
}

class _ShareInvitationCardState extends State<ShareInvitationCard> {
  bool _qr = false;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final l = L10n.of(context);
    final p = widget.preview;
    return InvitationPanel(
      icon: Icons.link_rounded,
      title: l.shareInviteLink,
      onClose: widget.onClose,
      children: [
        if (p != null) ...[
          if (!p.isSpace || p.roomName != p.companyName)
            InvitationFact(
              p.isChannel ? Icons.campaign_outlined : Icons.forum_outlined,
              p.isChannel ? l.inviteChannelName : l.inviteRoomName,
              p.roomName,
            ),
          InvitationFact(
            p.personalGroup ? Icons.people_outline : Icons.business_outlined,
            p.isSpace
                ? l.company
                : p.isChannel
                ? l.inviteChannelCompany
                : l.inviteCompanyLabel,
            p.companyName ?? l.invitePersonalGroup,
          ),
          if (widget.onApprovalChanged != null &&
              !p.isSpace &&
              !p.isChannel &&
              !p.isDirect) ...[
            SwitchListTile.adaptive(
              contentPadding: EdgeInsets.zero,
              title: Text(
                l.inviteRequireApproval,
                style: theme.textTheme.titleMedium,
              ),
              value: p.action == InvitationAction.request,
              onChanged:
                  widget.acceptsRequests || p.action == InvitationAction.request
                  ? widget.onApprovalChanged
                  : null,
            ),
            if (!widget.acceptsRequests &&
                p.action != InvitationAction.request) ...[
              Text(
                l.inviteApprovalSettings,
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: colors.onSurfaceVariant,
                ),
              ),
              if (widget.onOpenAccess != null)
                Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: TextButton(
                    onPressed: widget.onOpenAccess,
                    child: Text(l.accessAndVisibility),
                  ),
                ),
            ],
            const SizedBox(height: 12),
          ],
          InvitationNote(switch (p.action) {
            InvitationAction.request => l.inviteShareRequest,
            InvitationAction.company => l.inviteShareCompany,
            InvitationAction.subscribe => l.inviteShareChannel,
            InvitationAction.chat =>
              p.personalGroup ? l.inviteSharePersonal : l.inviteShareGuest,
          }),
        ],
        if (_qr)
          Center(
            child: Container(
              constraints: const BoxConstraints(maxWidth: 216),
              padding: const EdgeInsets.all(18),
              margin: const EdgeInsets.only(bottom: 16),
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(14),
              ),
              child: PrettyQrView.data(data: widget.url),
            ),
          ),
        Container(
          padding: const EdgeInsets.fromLTRB(14, 4, 4, 4),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: colors.outlineVariant),
          ),
          child: Row(
            children: [
              Expanded(
                child: SelectableText(
                  widget.url,
                  textDirection: TextDirection.ltr,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: colors.primary,
                  ),
                ),
              ),
              IconButton(
                tooltip: _qr ? l.inviteHideQr : l.inviteShowQr,
                onPressed: () => setState(() => _qr = !_qr),
                icon: Icon(
                  _qr ? Icons.keyboard_arrow_up : Icons.qr_code_rounded,
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 16),
        InvitationButton(l.copyLink, widget.onCopy),
        if (widget.onRevoke != null) ...[
          const SizedBox(height: 4),
          TextButton(
            onPressed: widget.onRevoke,
            style: TextButton.styleFrom(foregroundColor: colors.error),
            child: Text(l.revokeInviteLink, textAlign: TextAlign.center),
          ),
        ],
      ],
    );
  }
}

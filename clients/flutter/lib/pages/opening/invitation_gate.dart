import 'dart:async';

import 'package:flutter/material.dart';

import 'package:go_router/go_router.dart';
import 'package:matrix/matrix.dart';

import 'package:liza/utils/single_space_service.dart';
import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/opening/invitation_card.dart';
import 'package:liza/utils/auth_proxy_service.dart';
import 'package:liza/utils/deep_link_target.dart';
import 'package:liza/utils/invitation_preview.dart';
import 'package:liza/utils/join_request_decision.dart';
import 'package:liza/utils/pending_invite_code.dart';
import 'package:liza/utils/web_url_normalizer.dart';
import 'package:liza/widgets/matrix.dart';

/// Короткие ссылки и Matrix-приглашения используют одинаковое подтверждение.
/// До нажатия кнопки выполняются только запросы чтения.
class InvitationGate extends StatefulWidget {
  const InvitationGate({
    required this.client,
    required this.onOpen,
    required this.onClose,
    this.code,
    this.roomId,
    this.via,
    this.service,
    super.key,
  }) : assert((code == null) != (roomId == null));

  final Client client;
  final String? code;
  final String? roomId;
  final List<String>? via;
  final AuthProxyService? service;
  final void Function(Client, DeepLinkTarget) onOpen;
  final VoidCallback onClose;

  @override
  State<InvitationGate> createState() => _InvitationGateState();
}

enum _Problem {
  invalid,
  denied,
  retry,
  update,
  uncertain,
  changed,
  withdrawal,
  resolved,
}

class _InvitationGateState extends State<InvitationGate> {
  late final _service = widget.service ?? AuthProxyService();
  InvitationPreview? _preview;
  _Problem? _problem;
  String? _displayName;
  int _revision = 0;
  bool _sending = false;
  bool _withdrawn = false;
  bool _closed = false;
  bool _checkingResult = false;
  late Client _client;
  String? _account;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(InvitationGate oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.client != oldWidget.client ||
        widget.code != oldWidget.code ||
        widget.roomId != oldWidget.roomId ||
        _client.userID != _account) {
      _load();
    }
  }

  bool _current(int revision) =>
      mounted &&
      !_closed &&
      revision == _revision &&
      _client.userID == _account &&
      _client.isLogged();

  _Problem _failure(Object error) => switch (error) {
    AuthProxyException(statusCode: 404 || 410) => _Problem.invalid,
    AuthProxyException(statusCode: 403) => _Problem.denied,
    AuthProxyException(statusCode: 428) => _Problem.update,
    _ => _Problem.retry,
  };

  Future<void> _profile(int revision) async {
    try {
      final profile = await _client.fetchOwnProfile();
      if (_current(revision)) {
        setState(() => _displayName = profile.displayName);
      }
    } catch (_) {
      // Полный MXID остаётся видимым даже без необязательного имени.
    }
  }

  Future<void> _load({_Problem? notice, Client? client}) async {
    final revision = ++_revision;
    _client = client ?? widget.client;
    _account = _client.userID;
    setState(() {
      _preview = null;
      _withdrawn = false;
      _displayName = null;
      _problem = null;
      _sending = false;
    });
    if (_account == null ||
        !_client.isLogged() ||
        _client.accessToken == null) {
      setState(() => _problem = _Problem.retry);
      return;
    }
    unawaited(_profile(revision));
    try {
      final code = widget.code;
      final InvitationPreview preview;
      if (code != null) {
        final data = await _service.previewInvite(
          code: code,
          accessToken: _client.accessToken,
        );
        if (!_current(revision)) return;
        if (data['status'] == 'user_invite' ||
            data['status'] == 'miniapp_invite') {
          await _open(InviteRedeemResult.fromJson(data), revision);
          return;
        }
        preview = InvitationPreview.fromServer(data, account: _account!);
      } else {
        preview = await previewMatrixInvitation(
          _client,
          widget.roomId!,
          via: widget.via,
        );
      }
      if (!_current(revision)) return;
      setState(() {
        _preview = preview;
        _checkingResult = false;
        _problem =
            preview.status == InvitationState.ready ||
                (preview.status == InvitationState.requested &&
                    notice == _Problem.resolved)
            ? notice
            : null;
      });
    } catch (e) {
      if (_current(revision)) {
        final reason = _failure(e);
        setState(
          () => _problem = _checkingResult && reason == _Problem.retry
              ? _Problem.uncertain
              : reason,
        );
      }
    }
  }

  void _close() {
    if (_closed || _sending) return;
    _closed = true;
    ++_revision;
    widget.onClose();
  }

  Future<void> _open(InviteRedeemResult result, int revision) async {
    if (!_current(revision)) return;
    final target = await resolveInviteTarget(
      client: _client,
      service: _service,
      code: widget.code ?? '',
      resolved: result,
    );
    if (!_current(revision)) return;
    if (target is DeepLinkFailure || target is DeepLinkNeutral) {
      throw const FormatException();
    }
    _closed = true;
    widget.onOpen(_client, target);
  }

  Future<void> _withdraw() async {
    final preview = _preview;
    final revision = _revision;
    if (_sending ||
        preview == null ||
        preview.status != InvitationState.requested ||
        !_current(revision)) {
      return;
    }
    if (!await confirmRequestWithdrawal(context) || !_current(revision)) return;
    if (Matrix.of(context).client != _client ||
        _client.userID != preview.account) {
      await _load(client: Matrix.of(context).client, notice: _Problem.changed);
      return;
    }
    setState(() {
      _sending = true;
      _problem = null;
    });
    try {
      await decideJoinRequest(
        client: _client,
        account: preview.account,
        roomId: preview.roomId,
      );
      if (!_current(revision)) return;
      setState(() => _withdrawn = true);
    } on JoinRequestChanged {
      if (_current(revision)) {
        await _load(client: _client, notice: _Problem.resolved);
      }
    } catch (_) {
      if (_current(revision)) setState(() => _problem = _Problem.withdrawal);
    } finally {
      if (_current(revision)) setState(() => _sending = false);
    }
  }

  Future<void> _confirm() async {
    final preview = _preview;
    final revision = _revision;
    if (_sending ||
        preview == null ||
        !_current(revision) ||
        preview.account != _client.userID ||
        preview.status == InvitationState.personalOnly ||
        preview.status == InvitationState.requested) {
      return;
    }
    if (Matrix.of(context).client != _client) {
      await _load(client: Matrix.of(context).client, notice: _Problem.changed);
      return;
    }
    setState(() => _sending = true);
    try {
      final code = widget.code;
      final InviteRedeemResult result;
      if (preview.status == InvitationState.joined) {
        result = InviteRedeemResult(
          status: 'already_joined',
          roomId: preview.roomId,
          targetKind: preview.isSpace ? 'space' : 'group',
        );
      } else if (code != null) {
        result = await _service.redeemInvite(
          code: code,
          accessToken: _client.accessToken!,
          consentToken: preview.consentToken!,
        );
      } else {
        final fresh = await previewMatrixInvitation(
          _client,
          preview.roomId,
          via: widget.via,
        );
        if (!_current(revision)) return;
        if (Matrix.of(context).client != _client) {
          await _load(
            client: Matrix.of(context).client,
            notice: _Problem.changed,
          );
          return;
        }
        if (!fresh.sameTerms(preview) ||
            fresh.status != InvitationState.ready) {
          setState(() {
            _preview = fresh;
            _problem = _Problem.changed;
            _sending = false;
          });
          return;
        }
        final request = fresh.action == InvitationAction.request;
        if (request) {
          await _client.knockRoom(fresh.roomId, via: widget.via);
        } else {
          await _client.joinRoom(fresh.roomId, via: widget.via);
        }
        result = InviteRedeemResult(
          status: request ? 'join_requested' : 'joined',
          roomId: fresh.roomId,
          targetKind: fresh.isSpace ? 'space' : 'group',
        );
      }
      if (!_current(revision)) return;
      if (result.roomId != preview.roomId ||
          !const [
            'joined',
            'already_joined',
            'join_requested',
          ].contains(result.status)) {
        throw const FormatException();
      }
      if (result.status == 'join_requested' &&
          (code == null || result.chatRequest)) {
        setState(() {
          _sending = false;
          _problem = null;
          _preview = preview.requestSent();
        });
        return;
      }
      await _open(result, revision);
    } catch (e) {
      if (!_current(revision)) return;
      final reason = _failure(e);
      if (reason != _Problem.retry) {
        setState(() {
          _sending = false;
          _problem = reason;
          _preview = null;
        });
        return;
      }
      // При потере ответа проверяем статус через GET. Запись не повторяем.
      final changed = e is AuthProxyException && e.statusCode == 409;
      _checkingResult = !changed;
      await _load(
        client: _client,
        notice: changed ? _Problem.changed : _Problem.uncertain,
      );
    }
  }

  Future<bool> _personal(Client client) async {
    final service = SingleSpaceService(client);
    await service.fetch();
    return service.instanceClassKnown &&
        !service.guardDisabled &&
        !service.isCompanyInstance;
  }

  Future<void> _chooseAccount() async {
    if (_sending || _closed) return;
    final matrix = Matrix.of(context);
    final l = L10n.of(context);
    final revision = _revision;
    final personalOnly = _preview?.status == InvitationState.personalOnly;
    final options = matrix.widget.clients
        .where((c) => c.isLogged() && (!personalOnly || c != _client))
        .toList();
    // Отказ не переключает аккаунт. Проверка выполняется для других сессий
    // только после действия «Выбрать личный аккаунт».
    final personal = {
      if (personalOnly)
        for (final c in options) c: _personal(c),
    };
    final selected = await showDialog<Object>(
      context: context,
      builder: (context) => SimpleDialog(
        title: Text(personalOnly ? l.inviteSelectPersonal : l.selectAccount),
        children: [
          for (final client in options)
            FutureBuilder<bool>(
              future: personal[client],
              initialData: !personalOnly,
              builder: (context, snapshot) {
                if (snapshot.connectionState == ConnectionState.waiting) {
                  return const LinearProgressIndicator();
                }
                if (snapshot.data != true || !client.isLogged()) {
                  return const SizedBox.shrink();
                }
                return ListTile(
                  leading: const Icon(Icons.person_outline),
                  title: Text(client.userID!),
                  selected: client == _client,
                  onTap: () => Navigator.pop(context, client),
                );
              },
            ),
          if (widget.code != null)
            ListTile(
              leading: const Icon(Icons.person_add_alt_outlined),
              title: Text(l.addAccount),
              onTap: () => Navigator.pop(context, true),
            ),
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(l.close),
          ),
        ],
      ),
    );
    if (!mounted || !_current(revision) || selected == null) return;
    if (selected is Client && selected.isLogged()) {
      matrix.setActiveClient(selected);
      await _load(client: selected);
    } else if (selected == true && widget.code != null) {
      PendingInviteCode.set(widget.code);
      context.go('/rooms/settings/addaccount');
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = L10n.of(context);
    final message = switch (_problem) {
      _Problem.invalid => l.inviteNoLongerValid,
      _Problem.denied => l.inviteNoAccess,
      _Problem.update => l.inviteOffline,
      _Problem.retry => l.inviteCheckFailed,
      _Problem.changed => l.invitePreviewChanged,
      _Problem.uncertain => l.inviteCheckStatus,
      _Problem.withdrawal => l.withdrawJoinRequestFailed,
      _Problem.resolved => l.joinRequestChanged,
      null => null,
    };
    final preview = _preview;
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (popped, _) {
        if (!popped) _close();
      },
      child: _withdrawn
          ? RequestWithdrawnPanel(onClose: _close)
          : preview != null
          ? InvitationCard(
              preview: preview,
              displayName: _displayName,
              onClose: _close,
              onConfirm: _confirm,
              onWithdraw: _withdraw,
              onSwitch: _chooseAccount,
              busy: _sending,
              notice: message,
            )
          : InvitationPanel(
              icon: message == null ? Icons.link : Icons.link_off,
              title: message ?? l.openingLink,
              onClose: _close,
              children: [
                if (message == null)
                  const Center(child: CircularProgressIndicator.adaptive())
                else if (_problem == _Problem.retry ||
                    _problem == _Problem.uncertain)
                  InvitationButton(
                    _problem == _Problem.uncertain
                        ? l.inviteRetryJoin
                        : l.retry,
                    () => _load(client: _client),
                  ),
                TextButton(onPressed: _close, child: Text(l.close)),
              ],
            ),
    );
  }
}

class InvitationPage extends StatelessWidget {
  const InvitationPage({
    required this.code,
    required this.onResolved,
    super.key,
  });

  final String code;
  final void Function(Client, DeepLinkTarget) onResolved;

  @override
  Widget build(BuildContext context) {
    final matrix = Matrix.of(context);
    void finish(String path) {
      if (PendingInviteCode.current == code) PendingInviteCode.clear();
      context.go(path);
      normalizeWebUrlAfterDeepLink(path);
    }

    return Scaffold(
      backgroundColor: Theme.of(context).colorScheme.surfaceContainerLow,
      body: InvitationGate(
        key: ValueKey(code),
        client: matrix.client,
        code: code,
        onClose: () => finish('/rooms'),
        onOpen: (client, target) {
          onResolved(client, target);
          finish(deepLinkRoutePath(target));
        },
      ),
    );
  }
}

/// Результат true означает, что членство подтверждено и дошло до клиента.
Future<bool> confirmRoomInvitation(
  BuildContext context,
  Client client,
  String roomId, {
  List<String>? via,
}) async {
  final router = GoRouter.of(context);
  final result = await showDialog<bool>(
    context: context,
    barrierDismissible: false,
    builder: (context) => InvitationGate(
      client: client,
      roomId: roomId,
      via: via,
      onClose: () => Navigator.pop(context, false),
      onOpen: (account, target) {
        Navigator.pop(
          context,
          account == client && target is! DeepLinkJoinRequest,
        );
        if (account != client) router.go(deepLinkRoutePath(target));
      },
    ),
  );
  return result == true;
}

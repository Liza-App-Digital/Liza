import 'dart:async';

import 'package:flutter/material.dart';

import 'package:async/async.dart';
import 'package:flutter_contacts/flutter_contacts.dart';
import 'package:go_router/go_router.dart';
import 'package:matrix/matrix.dart';
import 'package:permission_handler/permission_handler.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/utils/auth_proxy_service.dart';
import 'package:liza/utils/direct_chat_draft.dart';
import 'package:liza/utils/invite_target.dart';
import 'package:liza/utils/liza_share.dart';
import 'package:liza/utils/platform_infos.dart';
import 'package:liza/widgets/matrix.dart';
import 'contact_list_tile.dart';
import 'dm_contacts_view.dart';

export 'contact_list_tile.dart';

/// Экран, когда доступ к контактам запрещён: объяснение + переход в настройки.
class ContactsPermissionView extends StatelessWidget {
  final VoidCallback onOpenSettings;

  const ContactsPermissionView({super.key, required this.onOpenSettings});

  @override
  Widget build(BuildContext context) {
    final l10n = L10n.of(context);
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.contacts_outlined, size: 64),
            const SizedBox(height: 16),
            Text(l10n.contactsPermissionDenied, textAlign: TextAlign.center),
            const SizedBox(height: 16),
            FilledButton(
              onPressed: onOpenSettings,
              child: Text(l10n.openSettings),
            ),
          ],
        ),
      ),
    );
  }
}

/// Разрешённый контакт из книги (после дедупа телефонов).
class _ContactEntry {
  final String displayName;
  final List<String> phones;
  String? mxid;

  _ContactEntry(this.displayName, this.phones);
}

class ContactsPage extends StatefulWidget {
  /// Телефонная книга есть только на Android/iOS; на десктопе и web экран
  /// показывает собеседников из личных чатов ([DmContactsView]). Параметр —
  /// для тестов: `PlatformInfos.isMobile` в них всегда false.
  final bool useDeviceContacts;

  ContactsPage({super.key, bool? useDeviceContacts})
    : useDeviceContacts = useDeviceContacts ?? PlatformInfos.isMobile;

  @override
  State<ContactsPage> createState() => _ContactsPageState();
}

enum _Stage { loading, denied, ready, error }

class _ContactsPageState extends State<ContactsPage> {
  _Stage _stage = _Stage.loading;
  List<_ContactEntry> _onLiza = const [];
  List<_ContactEntry> _toInvite = const [];
  CancelableOperation<Map<String, String>>? _lookupOp;
  late Client _account;
  late ValueNotifier<int> _rolesVersion;

  @override
  void initState() {
    super.initState();
    final matrix = Matrix.of(context);
    _account = matrix.client;
    _rolesVersion = matrix.userRoleService.rolesVersion
      ..addListener(_checkAccount);
    // Разрешение спрашиваем ЛЕНИВО — при открытии экрана, а не на ремаунт
    // ChatList (иначе системный диалог всплывал бы на каждый ремаунт).
    if (widget.useDeviceContacts) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _load());
    }
  }

  @override
  void dispose() {
    _rolesVersion.removeListener(_checkAccount);
    _lookupOp?.cancel();
    super.dispose();
  }

  void _checkAccount() {
    if (!mounted || identical(_account, Matrix.of(context).client)) return;
    _lookupOp?.cancel();
    setState(() {
      _account = Matrix.of(context).client;
      _stage = _Stage.loading;
      _onLiza = _toInvite = const [];
    });
    if (widget.useDeviceContacts) _load();
  }

  Future<void> _load() async {
    if (!mounted) return;
    final client = _account;
    bool current() => mounted && identical(_account, client);
    final granted = await FlutterContacts.requestPermission(readonly: true);
    if (!current()) return;
    if (!granted) {
      setState(() => _stage = _Stage.denied);
      return;
    }
    try {
      final contacts = await FlutterContacts.getContacts(withProperties: true);
      if (!current()) return;

      final entries = <_ContactEntry>[];
      final allPhones = <String>{};
      for (final c in contacts) {
        final phones = c.phones
            .map((p) => p.number.trim())
            .where((n) => n.isNotEmpty)
            .toSet()
            .toList();
        if (phones.isEmpty) continue;
        entries.add(_ContactEntry(c.displayName, phones));
        allPhones.addAll(phones);
      }

      final accessToken = client.accessToken ?? '';
      final phoneList = allPhones.toList();
      // Сервер ограничивает батч 500 номерами (anti-enumeration) — большую книгу
      // бьём на чанки, иначе >500 уникальных номеров → 429 → экран ошибки.
      const chunkSize = 500;
      final matches = <String, String>{};
      for (var i = 0; i < phoneList.length; i += chunkSize) {
        final end = (i + chunkSize).clamp(0, phoneList.length);
        _lookupOp = CancelableOperation.fromFuture(
          AuthProxyService()
              .lookupContacts(
                phones: phoneList.sublist(i, end),
                accessToken: accessToken,
              )
              .timeout(const Duration(seconds: 10)),
        );
        final part = await _lookupOp!.valueOrCancellation(null);
        if (part == null || !current()) return;
        matches.addAll(part);
      }

      final onLiza = <_ContactEntry>[];
      final toInvite = <_ContactEntry>[];
      for (final e in entries) {
        for (final phone in e.phones) {
          final mxid = matches[phone];
          if (mxid != null && sameUserDirectory(client.userID, mxid)) {
            e.mxid = mxid;
            break;
          }
        }
        (e.mxid != null ? onLiza : toInvite).add(e);
      }
      onLiza.sort((a, b) => a.displayName.compareTo(b.displayName));
      toInvite.sort((a, b) => a.displayName.compareTo(b.displayName));
      setState(() {
        _onLiza = onLiza;
        _toInvite = toInvite;
        _stage = _Stage.ready;
      });
    } catch (e, s) {
      Logs().w('[Contacts] load failed', e, s);
      if (current()) setState(() => _stage = _Stage.error);
    }
  }

  void _write(String mxid) {
    if (!sameUserDirectory(Matrix.of(context).client.userID, mxid)) return;
    // Чат/приглашение — только с первым сообщением: существующий DM открываем
    // сразу, иначе ведём в черновик (комната родится при отправке). Федерация
    // между нашими HS не полная — отказ startDirectChat теперь всплывёт при
    // первой отправке из черновика, не при тапе «Написать».
    openDirectChatOrDraft(
      GoRouter.of(context),
      Matrix.of(context).client,
      mxid,
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = L10n.of(context);
    return Scaffold(
      key: ObjectKey(_account),
      appBar: AppBar(title: Text(l10n.contactsTitle)),
      body: !widget.useDeviceContacts
          ? const DmContactsView()
          : switch (_stage) {
              _Stage.loading => const Center(
                child: CircularProgressIndicator(),
              ),
              _Stage.denied => ContactsPermissionView(
                onOpenSettings: openAppSettings,
              ),
              _Stage.error => Center(child: Text(l10n.oopsSomethingWentWrong)),
              _Stage.ready => _buildList(context, l10n),
            },
    );
  }

  Widget _buildList(BuildContext context, L10n l10n) {
    if (_onLiza.isEmpty && _toInvite.isEmpty) {
      return Center(child: Text(l10n.noContactsToShow));
    }
    final children = <Widget>[
      if (_onLiza.isNotEmpty) _SectionHeader(title: l10n.contactsOnLiza),
      ..._onLiza.map(
        (e) => ContactListTile(
          displayName: e.displayName,
          subtitle: e.phones.first,
          mxid: e.mxid,
          onWrite: _write,
          onInvite: () => LizaShare.shareInvitePeople(context),
        ),
      ),
      if (_toInvite.isNotEmpty) _SectionHeader(title: l10n.contactsInviteHint),
      ..._toInvite.map(
        (e) => ContactListTile(
          displayName: e.displayName,
          subtitle: e.phones.first,
          mxid: null,
          onWrite: _write,
          onInvite: () => LizaShare.shareInvitePeople(context),
        ),
      ),
    ];
    return ListView.builder(
      itemCount: children.length,
      itemBuilder: (context, i) => children[i],
    );
  }
}

class _SectionHeader extends StatelessWidget {
  final String title;
  const _SectionHeader({required this.title});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
      child: Text(
        title,
        style: theme.textTheme.titleSmall?.copyWith(
          color: theme.colorScheme.primary,
        ),
      ),
    );
  }
}

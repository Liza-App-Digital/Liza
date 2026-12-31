import 'dart:async';

import 'package:flutter/material.dart';

import 'package:device_info_plus/device_info_plus.dart';
import 'package:matrix/matrix.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/new_private_chat/new_private_chat_view.dart';
import 'package:liza/utils/clipboard_safe.dart';
import 'package:liza/widgets/copy_toast.dart';
import 'package:liza/pages/new_private_chat/qr_scanner_modal.dart';
import 'package:liza/utils/adaptive_bottom_sheet.dart';
import 'package:liza/utils/invite_target.dart';
import 'package:liza/utils/federated_user_search_service.dart';
import 'package:liza/utils/liza_share.dart';
import 'package:liza/utils/platform_infos.dart';
import 'package:liza/utils/url_launcher.dart';
import 'package:liza/widgets/matrix.dart';
import '../../widgets/adaptive_dialogs/user_dialog.dart';
import 'package:liza/widgets/app_toast.dart';

class NewPrivateChat extends StatefulWidget {
  const NewPrivateChat({super.key});

  @override
  NewPrivateChatController createState() => NewPrivateChatController();
}

class NewPrivateChatController extends State<NewPrivateChat> {
  final TextEditingController controller = TextEditingController();
  final FocusNode textFieldFocus = FocusNode();

  Future<PeopleAndBots>? searchResponse;

  Timer? _searchCoolDown;

  /// Номер актуального поиска: поздние роли переразбивают выдачу, только
  /// если за это время не начался новый поиск (RL-search-people-vs-bots-sections).
  int _searchSeq = 0;

  static const Duration _coolDown = Duration(milliseconds: 500);

  late Client _account;
  late ValueNotifier<int> _rolesVersion;

  @override
  void initState() {
    super.initState();
    final matrix = Matrix.of(context);
    _account = matrix.client;
    _rolesVersion = matrix.userRoleService.rolesVersion
      ..addListener(_checkAccount);
  }

  void _checkAccount() {
    if (!mounted || identical(_account, Matrix.of(context).client)) return;
    _account = Matrix.of(context).client;
    controller.clear();
    searchUsers();
  }

  @override
  void dispose() {
    _rolesVersion.removeListener(_checkAccount);
    _searchCoolDown?.cancel();
    controller.dispose();
    textFieldFocus.dispose();
    super.dispose();
  }

  void searchUsers([String? input]) {
    final searchTerm = (input ?? controller.text).trim();
    final seq = ++_searchSeq;
    _searchCoolDown?.cancel();
    if (searchTerm.isEmpty) {
      setState(() => searchResponse = null);
      return;
    }
    final pending = Completer<PeopleAndBots>();
    setState(() {
      searchResponse = pending.future;
    });
    _searchCoolDown = Timer(_coolDown, () {
      pending.complete(_searchUser(searchTerm, seq));
    });
  }

  Future<PeopleAndBots> _searchUser(String searchTerm, int seq) async {
    final matrix = Matrix.of(context);
    final client = matrix.client;
    bool current() =>
        mounted && seq == _searchSeq && identical(matrix.client, client);
    final direct = externalPersonalAddress(client.userID, searchTerm);
    if (direct != null) {
      final people = await matrix.federatedUserSearchService.directTarget(
        direct,
      );
      return current() ? PeopleAndBots(people: people) : const PeopleAndBots();
    }
    final addressQuery = isAddressQuery(searchTerm);
    if (addressQuery && !isFullUserAddress(searchTerm)) {
      return const PeopleAndBots();
    }

    // Публичный resolve ника служит для ссылок. В каталоге выдачу определяет
    // только авторизованный поиск, включая точный ввод и вставку из буфера.
    final handleFuture = matrix.userHandleService.searchHandles(searchTerm);
    final local = await client.searchUserDirectory(searchTerm);
    if (!current()) return const PeopleAndBots();
    // Расширенный поиск внутри своего справочника работает от двух символов,
    // локальный directory — от одного.
    final federated = searchTerm.length >= 2
        ? await matrix.federatedUserSearchService.searchUsers(searchTerm)
        : const <FederatedUserEntry>[];
    final handleMatches = await handleFuture;
    if (!current()) return const PeopleAndBots();
    final profiles = mergeSearchResults(
      local: local.results,
      federated: [
        ...federated,
        // Дедуп по MXID — внутри mergeSearchResults, побеждает профиль из
        // directory (он полнее).
        ...handleMatches.map((m) => FederatedUserEntry(userId: m.mxid)),
      ],
    );

    final scoped = profiles.where((profile) {
      final id = profile.userId;
      return (!addressQuery || id == searchTerm) &&
          (sameUserDirectory(client.userID, id) ||
              isAgentAddress(id) ||
              matrix.isAiUser(id));
    }).toList();
    final hydrated = await hydrateProfilesWithoutDisplayName(client, scoped);
    if (!current()) return const PeopleAndBots();

    PeopleAndBots partition() => partitionPeopleAndBots(
      hydrated,
      isBotOrAi: matrix.isBotOrAiUser,
      lizaMxid: MatrixState.lizaMxid,
    );

    // Роли решают раздел («Боты и ИИ» — по роли ai) и нужны UserRoleBadge
    // для пользователей вне общих комнат (их нет в mHeroes, префетч
    // matrix.dart их не покрывает). Разбиваем ПОСЛЕ ролей, но ждём не дольше
    // таймаута; поздний ответ переразбивает показанную выдачу, если поиск
    // всё ещё актуален.
    await waitForRolesBounded(
      matrix.userRoleService.fetchRoles(hydrated.map((p) => p.userId)),
      onLate: () {
        if (!current()) return;
        // Блочное тело: стрелка вернула бы Future, а setState такое запрещает.
        setState(() {
          searchResponse = Future.value(partition());
        });
      },
    );

    return current() ? partition() : const PeopleAndBots();
  }

  void inviteAction() => LizaShare.shareInviteLink(context);

  void openScannerAction() async {
    if (PlatformInfos.isAndroid) {
      final info = await DeviceInfoPlugin().androidInfo;
      if (info.version.sdkInt < 21) {
        showAppToast(
          context,
          L10n.of(context).unsupportedAndroidVersionLong,
          tone: AppToastTone.error,
        );
        return;
      }
    }
    await showAdaptiveBottomSheet(
      context: context,
      builder: (_) => QrScannerModal(
        onScan: (link) => UrlLauncher(context, link).openMatrixToUrl(),
      ),
    );
  }

  void copyUserId() async {
    final overlay = Overlay.maybeOf(context, rootOverlay: true);
    final copied = await copyTextToClipboard(
      Matrix.of(context).client.userID!,
    );
    if (!mounted || !copied) return;
    showCopyToast(
      context,
      L10n.of(context).copiedToClipboard,
      overlay: overlay,
    );
  }

  void openUserModal(Profile profile) =>
      UserDialog.show(context: context, profile: profile);

  @override
  Widget build(BuildContext context) => NewPrivateChatView(this);
}

import 'dart:async';

import 'package:flutter/material.dart';

import 'package:matrix/matrix.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/archive/archive_view.dart';
import 'package:liza/utils/liza_client.dart';
import 'package:liza/utils/matrix_sdk_extensions/matrix_locals.dart';
import 'package:liza/utils/personal_archive.dart';
import 'package:liza/widgets/adaptive_dialogs/show_modal_action_popup.dart';
import 'package:liza/widgets/adaptive_dialogs/show_ok_cancel_alert_dialog.dart';
import 'package:liza/widgets/future_loading_dialog.dart';
import 'package:liza/widgets/matrix.dart';

class Archive extends StatefulWidget {
  const Archive({super.key});

  @override
  ArchiveController createState() => ArchiveController();
}

/// Потолок ожидания покинутых чатов. Сервер собирает их полной синхронизацией
/// всех чатов (у пользователя с сотнями чатов — ~30 с), после чего SDK
/// расшифровывает их последние сообщения. Без потолка зависание любого шага
/// оставляло пустой экран со спиннером навсегда (жалоба Романа, 18–20.12).
const leftRoomsLoadTimeout = Duration(seconds: 90);

class ArchiveController extends State<Archive> {
  /// Покинутые чаты (Matrix `leave`).
  List<Room> archive = [];

  /// Загрузка покинутых чатов. Создаётся один раз и при «Повторить» — не в
  /// `build()`: иначе каждая перерисовка запускала тяжёлую синхронизацию заново.
  late Future<List<Room>> leftRooms;

  StreamSubscription? _syncSub;

  @override
  void initState() {
    super.initState();
    leftRooms = _loadLeftRooms();
    // Личный архив — теги из sync: перерисовываемся на каждом синке.
    _syncSub = Matrix.of(context).client.onSync.stream.listen((_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _syncSub?.cancel();
    super.dispose();
  }

  Future<List<Room>> _loadLeftRooms() async {
    final client = Matrix.of(context).client;
    final watch = Stopwatch()..start();
    try {
      final rooms = await client.loadArchive().timeout(leftRoomsLoadTimeout);
      Logs().i(
        '[Archive] loaded ${rooms.length} left rooms in ${watch.elapsedMilliseconds} ms',
      );
      return archive = rooms;
    } catch (e, s) {
      Logs().w(
        '[Archive] left rooms failed after ${watch.elapsedMilliseconds} ms',
        e,
        s,
      );
      rethrow;
    }
  }

  void retryLeftRooms() {
    final next = _loadLeftRooms();
    setState(() {
      leftRooms = next;
    });
  }

  /// Чаты из личного архива: я в них участник, они есть в `client.rooms`
  /// локально, поэтому показываются сразу, без похода на сервер.
  List<Room> get personallyArchived =>
      Matrix.of(context).client.rooms.where(isPersonallyArchived).toList();

  void archivedRoomMenu(Room room) async {
    final action = await showModalActionPopup<bool>(
      context: context,
      title: room.getLocalizedDisplayname(MatrixLocals(L10n.of(context))),
      cancelLabel: L10n.of(context).cancel,
      actions: [
        AdaptiveModalAction(
          label: L10n.of(context).unarchiveChatAction,
          value: true,
          icon: const Icon(Icons.unarchive_outlined),
        ),
      ],
    );
    if (action != true || !mounted) return;
    await showFutureLoadingDialog(
      context: context,
      future: () => unarchivePersonally(room),
    );
  }

  /// Принимает [Room], а не индекс: подтверждение — это пауза на решение
  /// человека, за которую список может перестроиться (параллельное «Очистить
  /// архив», новый архивный чат). Удаление по идентичности — SDK сравнивает
  /// `Room` по `id`.
  void forgetRoomAction(Room room) async {
    await showFutureLoadingDialog(
      context: context,
      future: () async {
        Logs().v('Forget room ${room.id}');
        await room.forget();
        archive.remove(room);
      },
    );
    if (!mounted) return;
    setState(() {});
  }

  void forgetAllAction() async {
    final archive = this.archive;
    final client = Matrix.of(context).client;
    if (archive.isEmpty) return;
    if (await showOkCancelAlertDialog(
          useRootNavigator: false,
          context: context,
          title: L10n.of(context).areYouSure,
          okLabel: L10n.of(context).yes,
          cancelLabel: L10n.of(context).cancel,
          message: L10n.of(context).clearArchive,
          isDestructive: true,
        ) !=
        OkCancelResult.ok) {
      return;
    }
    await showFutureLoadingDialog(
      context: context,
      futureWithProgress: (onProgress) async {
        final count = archive.length;
        while (archive.isNotEmpty) {
          onProgress(1 - (archive.length / count));
          Logs().v('Forget room ${archive.last.id}');
          await archive.last.forget();
          archive.removeLast();
        }
      },
    );
    if (client is LizaClient) client.clearArchivesFromCache();
    setState(() {});
  }

  @override
  Widget build(BuildContext context) => ArchiveView(this);
}

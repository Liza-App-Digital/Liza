import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:http/http.dart' as http;
import 'package:matrix/matrix.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat/capsule_preview.dart';
import 'package:liza/pages/chat/capsule_sections.dart';
import 'package:liza/pages/chat/mini_app_manager.dart' show capsuleUploadPath;
import 'package:liza/pages/chat/mini_app_registry.dart';
import 'package:liza/pages/chat/mini_app_web_view.dart';
import 'package:liza/utils/date_time_extension.dart';
import 'package:liza/widgets/adaptive_dialogs/show_ok_cancel_alert_dialog.dart';
import 'package:liza/widgets/future_loading_dialog.dart';
import 'package:liza/widgets/app_toast.dart';

/// Быстрое действие над капсулой: имя — сегмент пути
/// `POST /liza/chat-capsules/{id}/{action}` и ключ в `actions` ответа списка.
enum ChatCapsuleAction { publish, unpublish, archive, restore, retry }

class ChatCapsuleProcessing {
  final String stage;
  final int? downloadedBytes;
  final int? totalBytes;
  final int? partsDone;
  final int? partsTotal;
  final DateTime? retryAt;
  final String? errorCode;

  ChatCapsuleProcessing.fromJson(Map<dynamic, dynamic> data)
    : stage = data['stage'] is String ? data['stage'] as String : '',
      downloadedBytes = _count(data['downloaded_bytes']),
      totalBytes = _count(data['total_bytes']),
      partsDone = _count(data['parts_done']),
      partsTotal = _count(data['parts_total']),
      retryAt = data['retry_at'] is String
          ? DateTime.tryParse(data['retry_at'] as String)
          : null,
      errorCode = data['error_code'] is String
          ? data['error_code'] as String
          : null;

  static int? _count(Object? value) =>
      value is int && value >= 0 ? value : null;
}

/// Капсула созвона, привязанная к чату (ответ `GET /liza/chat-capsules`).
class ChatCapsule {
  final String id;
  final String title;
  final DateTime? startedAt;
  final int? durationSec;

  /// Статус сборки: ready | queued | processing | error. Пусто — старый сервер,
  /// считаем готовой.
  final String status;
  final ChatCapsuleProcessing? processing;

  /// Капсула видна через публикацию, а не привязку к чату: только просмотр.
  final bool mirror;

  /// Источник зеркала в ответе API. В списке его не показываем
  final String? originType;
  final String? originName;

  /// Опубликована ли капсула хотя бы в одну папку — то есть видна ли она
  /// участникам других чатов этой папки. Старый сервер поля не шлёт:
  /// считаем капсулу неопубликованной.
  final bool published;
  final Set<String> publishedFolderIds;

  /// Действия, разрешённые сервером (`actions.<name> == true`). Старый сервер
  /// поля не шлёт — набор пуст, меню нет.
  final Set<ChatCapsuleAction> actions;

  const ChatCapsule({
    required this.id,
    required this.title,
    this.startedAt,
    this.durationSec,
    this.status = '',
    this.processing,
    this.mirror = false,
    this.originType,
    this.originName,
    this.published = false,
    this.publishedFolderIds = const {},
    this.actions = const {},
  });

  bool get ready => status.isEmpty || status == 'ready';

  String get stage => switch (processing?.stage) {
    final String stage when stage.isNotEmpty => stage,
    _ when ready => 'ready',
    _ when status == 'error' => 'failed',
    _ => status,
  };

  bool get hasIssue => !ready && (stage == 'failed' || stage == 'retry_wait');

  bool get active => !ready && stage != 'failed';
}

class ChatCapsuleFolder {
  final String id;
  final String name;
  final bool isPrimary;
  final bool canLink;
  final bool canMovePrimary;

  const ChatCapsuleFolder({
    required this.id,
    required this.name,
    required this.isPrimary,
    required this.canLink,
    this.canMovePrimary = false,
  });
}

class ChatCapsules {
  final String appId;
  final List<ChatCapsule> items;

  /// Отсутствие данных отличается от чата без папок.
  final List<ChatCapsuleFolder>? folders;
  final bool? canManageFolders;

  const ChatCapsules(
    this.appId,
    this.items, {
    this.folders,
    this.canManageFolders,
  });
}

List<ChatCapsuleFolder>? _parseFolders(Object? rows) {
  if (rows is! List) return null;
  final folders = <ChatCapsuleFolder>[];
  for (final row in rows) {
    if (row is! Map) return null;
    final id = row['id'];
    final name = row['name'];
    if (id is! String || id.isEmpty || name is! String) return null;
    folders.add(
      ChatCapsuleFolder(
        id: id,
        name: name,
        isPrimary: row['is_primary'] == true,
        canLink: row['can_link'] == true,
        canMovePrimary: row['can_move_primary'] == true,
      ),
    );
  }
  if (folders.where((folder) => folder.isPrimary).length > 1 ||
      folders.map((folder) => folder.id).toSet().length != folders.length) {
    return null;
  }
  return folders;
}

/// Разбор ответа liza-bot-api. `null` — раздел не показываем: капсулы выключены или
/// у человека нет почты (мини-апп капсул его всё равно не впустит).
ChatCapsules? parseChatCapsules(Map<String, dynamic> data) {
  final appId = data['app_id'];
  if (appId is! String || appId.isEmpty || data['reason'] != null) return null;
  final rows = data['capsules'];
  if (rows is! List) return null;
  final items = <ChatCapsule>[];
  for (final r in rows) {
    if (r is! Map) continue;
    final id = r['id'];
    if (id is! String || id.isEmpty) continue;
    final title = r['title'];
    final started = r['started_at'];
    final duration = r['duration_sec'];
    final rawActions = r['actions'];
    final processing = r['processing'];
    final publications = r['published_to'];
    final origin = r['origin'];
    final originMap = origin is Map ? origin : null;
    items.add(
      ChatCapsule(
        id: id,
        title: title is String && title.isNotEmpty ? title : id,
        startedAt: started is String ? DateTime.tryParse(started) : null,
        durationSec: duration is num ? duration.toInt() : null,
        status: r['status'] is String ? r['status'] as String : '',
        processing: processing is Map
            ? ChatCapsuleProcessing.fromJson(processing)
            : null,
        mirror: r['mirror'] == true,
        originType: originMap?['type'] is String
            ? originMap!['type'] as String
            : null,
        originName: originMap?['name'] is String
            ? originMap!['name'] as String
            : null,
        published: r['published'] == true,
        publishedFolderIds: {
          if (publications is List)
            for (final ref in publications)
              if (ref is Map && ref['type'] == 'folder' && ref['id'] is String)
                ref['id'] as String,
        },
        actions: {
          if (rawActions is Map)
            for (final a in ChatCapsuleAction.values)
              if (rawActions[a.name] == true) a,
        },
      ),
    );
  }
  final canManage = data['can_manage_folders'];
  return ChatCapsules(
    appId,
    items,
    folders: _parseFolders(data['folders']),
    canManageFolders: canManage is bool ? canManage : null,
  );
}

typedef ChatCapsulesLoader = Future<ChatCapsules?> Function(Room room);
typedef ChatCapsulesOpener =
    Future<void> Function(
      BuildContext context,
      Room room,
      ChatCapsules data,
      String startPath,
    );

enum CapsuleImportSide { source, target }

Future<ChatCapsules?> loadChatCapsules(
  Room room, {
  CapsuleImportSide? importSide,
  http.Client? httpClient,
}) async {
  final req = capsulesRequest(room, '');
  if (req == null) return null;
  final client = httpClient ?? room.client.httpClient;
  try {
    final url = importSide == null
        ? req.url
        : req.url.replace(
            queryParameters: {
              ...req.url.queryParameters,
              'import_side': importSide.name,
            },
          );
    final resp = await client
        .get(url, headers: req.headers)
        .timeout(Duration(seconds: importSide == null ? 12 : 45));
    if (resp.statusCode >= 500 || resp.statusCode == 429) {
      throw http.ClientException('HTTP ${resp.statusCode}', req.url);
    }
    if (resp.statusCode != 200) return null;
    final data = jsonDecode(utf8.decode(resp.bodyBytes));
    if (data is! Map<String, dynamic>) return null;
    final result = parseChatCapsules(data);
    if (importSide != null &&
        result != null &&
        result.items.length != (data['capsules'] as List).length) {
      return null;
    }
    return result;
  } catch (e) {
    Logs().w('[ChatCapsules] load failed: $e');
    rethrow;
  }
}

Future<void> openChatCapsuleUpload(
  BuildContext context,
  Room room, {
  ChatCapsulesLoader loader = loadChatCapsules,
  ChatCapsulesOpener open = openChatCapsules,
}) async {
  final result = await showFutureLoadingDialog(
    context: context,
    future: () => loader(room),
  );
  if (!context.mounted || result.isError) return;
  final data = result.asValue!.value;
  if (data == null) {
    showAppToast(
      context,
      L10n.of(context).chatCapsuleUploadDenied,
      tone: AppToastTone.error,
    );
    return;
  }
  await open(context, room, data, capsuleUploadPath);
}

Future<void> openChatCapsules(
  BuildContext context,
  Room room,
  ChatCapsules data,
  String startPath,
) async {
  CatalogApp? app;
  try {
    final catalog = await MiniAppRegistry.instance.fetch(room.client);
    for (final a in catalog) {
      if (a.appId == data.appId) app = a;
    }
  } catch (e) {
    Logs().w('[ChatCapsules] каталог не загрузился: $e');
  }
  if (!context.mounted) return;
  if (app == null) {
    showAppToast(
      context,
      L10n.of(context).miniAppLoadFailed,
      tone: AppToastTone.error,
    );
    return;
  }
  await MiniAppWebView.open(
    context: context,
    appUrl: app.url,
    appId: app.appId,
    appName: app.name,
    room: room,
    appType: app.type,
    appStartPath: startPath,
  );
}

// Ограничение порции совпадает с /liza/chat-capsules/import в liza-bot-api.
const capsuleImportBatchSize = 5;

class PrimaryFolderConflict implements Exception {
  const PrimaryFolderConflict();
}

Future<void> linkChatCapsules(
  Room source,
  Room target,
  List<String> ids, {
  bool folders = false,
  bool movePrimary = false,
  String? expectedPrimaryId,
}) async {
  final req = capsulesRequest(target, '/import');
  if (req == null ||
      !identical(source.client, target.client) ||
      source.id == target.id ||
      ids.isEmpty ||
      (movePrimary && (folders || ids.length != 1)) ||
      ids.length > capsuleImportBatchSize) {
    throw StateError('Invalid capsule import');
  }
  final request = http.Request('POST', req.url)
    ..followRedirects = false
    ..headers.addAll(req.headers)
    ..headers['Content-Type'] = 'application/json'
    ..body = jsonEncode({
      'source_room_id': source.id,
      if (movePrimary) ...{
        'move_primary_id': ids.single,
        'expected_primary_id': expectedPrimaryId,
      } else if (folders)
        'folder_ids': ids
      else
        'capsule_ids': ids,
    });
  final response = await target.client.httpClient
      .send(request)
      .then(http.Response.fromStream)
      .timeout(const Duration(seconds: 90));
  if (movePrimary && response.statusCode == 409) {
    throw const PrimaryFolderConflict();
  }
  if (response.statusCode != 200) throw StateError('Capsule import failed');
  final data = jsonDecode(utf8.decode(response.bodyBytes));
  if (movePrimary) {
    if (data is! Map || data['primary_id'] != ids.single) {
      throw const FormatException('Invalid primary folder response');
    }
    return;
  }
  final linked = data is Map
      ? data[folders ? 'linked_folders' : 'linked']
      : null;
  if (linked is! List || !listEquals<Object?>(linked, ids)) {
    throw const FormatException('Invalid capsule import response');
  }
}

enum ChatCapsuleActionStatus { ok, forbidden, unavailable, failed }

class ChatCapsuleActionResult {
  final ChatCapsuleActionStatus status;

  /// Текст сервера для 404/409/422: строковый `detail` или `detail.message`.
  final String? detail;

  /// `detail.code`, когда сервис капсул отдал `detail` объектом.
  final String? code;

  const ChatCapsuleActionResult(this.status, [this.detail, this.code]);
}

typedef ChatCapsuleActionRunner =
    Future<ChatCapsuleActionResult> Function(
      Room room,
      String capsuleId,
      ChatCapsuleAction action,
    );

Future<ChatCapsuleActionResult> postChatCapsuleAction(
  Room room,
  String capsuleId,
  ChatCapsuleAction action, {
  http.Client? httpClient,
}) async {
  final req = capsulesRequest(
    room,
    '/${Uri.encodeComponent(capsuleId)}/${action.name}',
  );
  if (req == null) {
    return const ChatCapsuleActionResult(ChatCapsuleActionStatus.failed);
  }
  final client = httpClient ?? http.Client();
  try {
    final resp = await client
        .post(req.url, headers: req.headers)
        .timeout(const Duration(seconds: 20));
    final code = resp.statusCode;
    if (code >= 200 && code < 300) {
      return const ChatCapsuleActionResult(ChatCapsuleActionStatus.ok);
    }
    if (code == 403) {
      return const ChatCapsuleActionResult(ChatCapsuleActionStatus.forbidden);
    }
    if (code == 502 || code == 503) {
      return const ChatCapsuleActionResult(ChatCapsuleActionStatus.unavailable);
    }
    if (code == 404 || code == 409 || code == 422) {
      final (:message, code: errorCode) = _detail(resp);
      return ChatCapsuleActionResult(
        ChatCapsuleActionStatus.failed,
        message,
        errorCode,
      );
    }
    return const ChatCapsuleActionResult(ChatCapsuleActionStatus.failed);
  } catch (e) {
    Logs().w('[ChatCapsules] ${action.name} failed: $e');
    return const ChatCapsuleActionResult(ChatCapsuleActionStatus.failed);
  } finally {
    if (httpClient == null) client.close();
  }
}

/// `detail` бывает строкой или объектом `{code, message?}` (сервис капсул,
/// мост отдаёт его ответ как есть).
({String? message, String? code}) _detail(http.Response resp) {
  String? nonEmpty(Object? v) => v is String && v.isNotEmpty ? v : null;
  try {
    final data = jsonDecode(utf8.decode(resp.bodyBytes));
    final detail = data is Map ? data['detail'] : null;
    if (detail is Map) {
      return (
        message: nonEmpty(detail['message']),
        code: nonEmpty(detail['code']),
      );
    }
    return (message: nonEmpty(detail), code: null);
  } catch (_) {
    return (message: null, code: null);
  }
}

/// Раздел «Капсулы созвонов» в деталях чата: капсулы, привязанные к чату, открываются
/// в мини-аппе капсул (`?capsule=<id>`), «Все капсулы чата» — его список (`?room=1`).
class ChatCapsulesSection extends StatefulWidget {
  final Room room;
  final ChatCapsulesLoader loader;
  final ChatCapsulesOpener open;
  final ChatCapsuleActionRunner runAction;

  const ChatCapsulesSection({
    required this.room,
    this.loader = loadChatCapsules,
    this.open = openChatCapsules,
    this.runAction = postChatCapsuleAction,
    super.key,
  });

  static const int maxShown = 3;

  @override
  State<ChatCapsulesSection> createState() => _ChatCapsulesSectionState();
}

class _ChatCapsulesSectionState extends State<ChatCapsulesSection> {
  static const _pollInterval = Duration(seconds: 10);
  ChatCapsules? _data;
  Map<String, CapsulePreviewData> _previews = {};
  String? _openedId;
  CapsuleSection? _selected;
  Timer? _poll;
  int _request = 0;
  late final AppLifecycleListener _lifecycle;

  /// Во время запроса блокируем повторный вызов меню той же капсулы.
  final Set<String> _busy = {};

  @override
  void initState() {
    super.initState();
    _lifecycle = AppLifecycleListener(
      onResume: () {
        if (ModalRoute.of(context)?.isCurrent != false) unawaited(_refresh());
      },
    );
    unawaited(_refresh());
  }

  @override
  void didUpdateWidget(ChatCapsulesSection oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.room.id != widget.room.id ||
        oldWidget.room.client != widget.room.client) {
      _data = null;
      _previews = {};
      _openedId = null;
      _selected = null;
      _busy.clear();
      unawaited(_refresh());
    }
  }

  @override
  void dispose() {
    _poll?.cancel();
    _lifecycle.dispose();
    super.dispose();
  }

  Future<void> _refresh() async {
    _poll?.cancel();
    final request = ++_request;
    try {
      final data = await widget.loader(widget.room);
      if (!mounted || request != _request) return;
      final visible =
          data?.items.take(ChatCapsulesSection.maxShown) ??
          const <ChatCapsule>[];
      final ids = [
        for (final item in visible)
          if (item.ready) item.id,
      ];
      // Не показываем промежуточный список без счётчиков. При обновлении
      // сохраняем предыдущий результат до завершения обоих запросов.
      final rows = ids.isEmpty
          ? const <String, Map>{}
          : await loadCapsulePreviews(widget.room, ids);
      if (!mounted || request != _request) return;
      final previews = {
        for (final row in rows.entries)
          row.key: CapsulePreviewData.fromJson(row.value),
      };
      setState(() {
        _data = data;
        _previews = previews;
        // Открытая причина сбоя относится только к текущей попытке
        final stillOpen = _selected != null
            ? previews[_openedId]?.sections.containsKey(_selected) == true
            : visible.any((c) => c.id == _openedId && c.hasIssue);
        if (!stillOpen) {
          _openedId = null;
          _selected = null;
        }
      });
    } catch (_) {
      // Сохраняем последнее состояние при временном сбое. Ответ об отказе
      // в доступе приходит как null и скрывает раздел.
      if (!mounted || request != _request) return;
    }
    if (_data?.items.take(ChatCapsulesSection.maxShown).any((c) => c.active) ==
        true) {
      _poll = Timer(_pollInterval, _refresh);
    }
  }

  String _actionLabel(L10n l10n, ChatCapsuleAction a) => switch (a) {
    ChatCapsuleAction.publish => l10n.publish,
    ChatCapsuleAction.unpublish => l10n.chatCapsuleUnpublish,
    ChatCapsuleAction.archive => l10n.chatCapsuleArchive,
    ChatCapsuleAction.restore => l10n.chatCapsuleRestore,
    ChatCapsuleAction.retry => l10n.retry,
  };

  Future<void> _runAction(ChatCapsule c, ChatCapsuleAction action) async {
    final room = widget.room;
    if (!_canAct(room, c.id, action)) return;
    final l10n = L10n.of(context);
    if (action == ChatCapsuleAction.archive) {
      final confirmed = await showOkCancelAlertDialog(
        context: context,
        title: l10n.chatCapsuleArchiveConfirm,
        message: c.title,
        okLabel: l10n.chatCapsuleArchive,
        cancelLabel: l10n.cancel,
        isDestructive: true,
      );
      if (confirmed != OkCancelResult.ok || !_canAct(room, c.id, action)) {
        return;
      }
    }
    setState(() => _busy.add(c.id));
    final result = await widget.runAction(room, c.id, action);
    if (!mounted ||
        room.id != widget.room.id ||
        room.client != widget.room.client) {
      return;
    }
    if (result.status == ChatCapsuleActionStatus.ok) await _refresh();
    if (!mounted ||
        room.id != widget.room.id ||
        room.client != widget.room.client) {
      return;
    }
    setState(() => _busy.remove(c.id));
    final error = switch (result.status) {
      ChatCapsuleActionStatus.ok => null,
      ChatCapsuleActionStatus.forbidden => l10n.chatCapsuleNoPermission,
      ChatCapsuleActionStatus.unavailable => l10n.chatCapsulesUnavailable,
      ChatCapsuleActionStatus.failed =>
        result.code == 'no_folder'
            ? l10n.chatCapsuleNoFolder
            : result.detail ?? l10n.oopsSomethingWentWrong,
    };
    if (error != null) {
      showAppToast(context, error, tone: AppToastTone.error);
    }
  }

  /// Цвет и иконка быстрого действия. «Опубликовать» — акцент, «Снять с
  /// публикации» — цвет остановки и деструктивных действий, как в дизайн-системе.
  /// Цвет дублирует слово, а не заменяет его.
  ({Color? color, IconData? icon}) _actionStyle(
    ThemeData theme,
    ChatCapsuleAction a,
  ) => switch (a) {
    ChatCapsuleAction.publish => (
      color: theme.colorScheme.primary,
      icon: Icons.public_outlined,
    ),
    ChatCapsuleAction.unpublish => (
      color: theme.colorScheme.error,
      icon: Icons.visibility_off_outlined,
    ),
    ChatCapsuleAction.archive ||
    ChatCapsuleAction.restore ||
    ChatCapsuleAction.retry => (color: null, icon: null),
  };

  PopupMenuItem<ChatCapsuleAction> _menuItem(
    ThemeData theme,
    L10n l10n,
    ChatCapsuleAction a,
  ) {
    final (color: color, icon: icon) = _actionStyle(theme, a);
    return PopupMenuItem(
      value: a,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (icon != null) ...[
            Icon(icon, size: 20, color: color),
            const SizedBox(width: 8),
          ],
          Flexible(
            child: Text(
              _actionLabel(l10n, a),
              style: color == null ? null : TextStyle(color: color),
            ),
          ),
        ],
      ),
    );
  }

  // Пока открыто меню или подтверждение, могли смениться чат и права.
  bool _canAct(Room room, String id, ChatCapsuleAction action) =>
      mounted &&
      widget.room.id == room.id &&
      widget.room.client == room.client &&
      !_busy.contains(id) &&
      _data?.items.any(
            (item) => item.id == id && item.actions.contains(action),
          ) ==
          true;

  Future<void> _showActions(ChatCapsule c, Offset point) async {
    final room = widget.room;
    final theme = Theme.of(context);
    final l10n = L10n.of(context);
    final overlay =
        Navigator.of(context).overlay!.context.findRenderObject()! as RenderBox;
    final local = overlay.globalToLocal(point);
    Tooltip.dismissAllToolTips();
    final action = await showMenu<ChatCapsuleAction>(
      context: context,
      position: RelativeRect.fromRect(
        local & Size.zero,
        Offset.zero & overlay.size,
      ),
      items: [
        for (final a in ChatCapsuleAction.values)
          if (a != ChatCapsuleAction.retry && c.actions.contains(a))
            _menuItem(theme, l10n, a),
      ],
    );
    if (action == null || !_canAct(room, c.id, action)) return;
    if (action == ChatCapsuleAction.publish ||
        action == ChatCapsuleAction.unpublish) {
      await _open(
        _data!,
        '?capsule=${Uri.encodeQueryComponent(c.id)}'
        '&publish=1&room=${Uri.encodeQueryComponent(room.id)}',
      );
    } else {
      await _runAction(c, action);
    }
  }

  Widget _withActions(ChatCapsule c, Widget tile) {
    if (_busy.contains(c.id)) {
      return Stack(
        children: [
          tile,
          const PositionedDirectional(
            start: 16,
            end: 16,
            bottom: 0,
            child: LinearProgressIndicator(minHeight: 2),
          ),
        ],
      );
    }
    if (!c.actions.any((a) => a != ChatCapsuleAction.retry)) return tile;
    // Подсказки остаются при наведении, но не перехватывают удержание.
    return TooltipTheme(
      data: TooltipTheme.of(
        context,
      ).copyWith(triggerMode: TooltipTriggerMode.manual),
      child: Builder(
        builder: (rowContext) {
          void openFromKeyboard() {
            final row = rowContext.findRenderObject()! as RenderBox;
            _showActions(c, row.localToGlobal(row.size.center(Offset.zero)));
          }

          return CallbackShortcuts(
            bindings: {
              const SingleActivator(LogicalKeyboardKey.contextMenu):
                  openFromKeyboard,
              const SingleActivator(LogicalKeyboardKey.f10, shift: true):
                  openFromKeyboard,
            },
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onLongPressStart: (details) =>
                  _showActions(c, details.globalPosition),
              onSecondaryTapUp: (details) =>
                  _showActions(c, details.globalPosition),
              child: tile,
            ),
          );
        },
      ),
    );
  }

  Future<void> _open(ChatCapsules data, String startPath) async {
    await widget.open(context, widget.room, data, startPath);
    if (mounted) unawaited(_refresh());
  }

  String _subtitle(BuildContext context, ChatCapsule c) {
    final parts = [
      if (c.startedAt != null) c.startedAt!.toLocal().localizedTime(context),
      if (c.durationSec != null && c.durationSec! > 0)
        L10n.of(context).chatCapsuleMinutes((c.durationSec! / 60).ceil()),
    ];
    return parts.join(' · ');
  }

  Widget _readyRow(BuildContext context, ChatCapsule c, ChatCapsules data) {
    final colors = Theme.of(context).colorScheme;
    final preview = _previews[c.id];
    final selected = _openedId == c.id ? _selected : null;
    final basePath =
        '?capsule=${Uri.encodeQueryComponent(c.id)}&room=${Uri.encodeQueryComponent(widget.room.id)}';
    void select(CapsuleSection? section) {
      setState(() {
        _openedId = section == null ? null : c.id;
        _selected = section;
      });
    }

    final subtitle = _readySubtitle(
      context,
      c,
      preview != null && preview.sections.isNotEmpty
          ? CapsuleCounters(
              preview: preview,
              selected: selected,
              onSelect: select,
              compact: true,
            )
          : null,
    );
    // Заголовок и метаданные центрируем в одинаковых строках независимо от прав.
    Widget line(Widget content) => ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 34),
      child: Align(alignment: AlignmentDirectional.centerStart, child: content),
    );

    return Column(
      key: ValueKey(c.id),
      mainAxisSize: MainAxisSize.min,
      children: [
        _withActions(
          c,
          ListTile(
            dense: true,
            minVerticalPadding: 0,
            onTap: () => _open(data, basePath),
            title: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                line(
                  Tooltip(
                    message: c.title,
                    child: Text(
                      c.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                        color: colors.onSurface,
                      ),
                    ),
                  ),
                ),
                if (subtitle != null) line(subtitle),
              ],
            ),
          ),
        ),
        if (selected != null &&
            preview != null &&
            preview.sections.containsKey(selected))
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: CapsuleSectionList(
              key: ValueKey(selected),
              compact: true,
              section: selected,
              entries: preview.sections[selected]!,
              onClose: () => select(null),
              onSeek: (seconds) => _open(data, '$basePath&t=$seconds'),
            ),
          ),
      ],
    );
  }

  Widget? _readySubtitle(
    BuildContext context,
    ChatCapsule c,
    Widget? counters,
  ) {
    if (c.startedAt == null && (c.durationSec ?? 0) <= 0) {
      return counters == null
          ? null
          : Align(alignment: AlignmentDirectional.centerEnd, child: counters);
    }
    final meta = _readyMeta(context, c);
    if (counters == null) return meta;
    return LayoutBuilder(
      builder: (context, constraints) {
        // Оставляем место дате и длительности при увеличенном шрифте
        final reserved = MediaQuery.textScalerOf(context).scale(74) + 6;
        return Row(
          children: [
            Expanded(child: meta),
            const SizedBox(width: 6),
            ConstrainedBox(
              constraints: BoxConstraints(
                maxWidth: (constraints.maxWidth - reserved).clamp(
                  constraints.maxWidth / 2,
                  constraints.maxWidth,
                ),
              ),
              child: counters,
            ),
          ],
        );
      },
    );
  }

  Widget _readyMeta(BuildContext context, ChatCapsule c) {
    final date = c.startedAt?.toLocal();
    String two(int value) => value.toString().padLeft(2, '0');
    final day = date == null ? null : '${two(date.day)}.${two(date.month)}';
    final duration = c.durationSec;
    final minutes = duration != null && duration > 0
        ? L10n.of(context).chatCapsuleMinutes((duration / 60).ceil())
        : null;
    final full = [
      if (date != null) '$day, ${two(date.hour)}:${two(date.minute)}',
      ?minutes,
    ].join(' · ');
    final style = Theme.of(context).textTheme.bodySmall!.copyWith(
      color: Theme.of(context).colorScheme.onSurfaceVariant,
      fontSize: 12,
      letterSpacing: 0,
    );
    return LayoutBuilder(
      builder: (context, constraints) {
        final painter = TextPainter(
          textDirection: Directionality.of(context),
          textScaler: MediaQuery.textScalerOf(context),
          maxLines: 1,
        );
        var text = day ?? minutes ?? '';
        for (final candidate in [
          full,
          [?day, ?minutes].join(' · '),
        ]) {
          painter.text = TextSpan(text: candidate, style: style);
          painter.layout();
          if (painter.width <= constraints.maxWidth) {
            text = candidate;
            break;
          }
        }
        painter.dispose();
        return Tooltip(
          message: full,
          child: Text(
            text,
            style: style,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        );
      },
    );
  }

  String _processingError(L10n l10n, String? code) => switch (code) {
    'download_failed' => l10n.chatCapsuleDownloadFailed,
    'recording_too_large' => l10n.chatCapsuleRecordingTooLarge,
    'audio_failed' => l10n.chatCapsuleAudioFailed,
    'transcription_unavailable' => l10n.chatCapsuleTranscriptionUnavailable,
    'transcription_failed' => l10n.chatCapsuleTranscriptionFailed,
    _ => l10n.chatCapsuleBuildFailed,
  };

  Widget _processingStatus(L10n l10n, ChatCapsule c) {
    final (label, icon) = switch (c.stage) {
      'queued' => (l10n.chatCapsuleQueued, Icons.schedule),
      'downloading' => (l10n.chatCapsuleDownloading, Icons.download_outlined),
      'preparing_audio' => (l10n.chatCapsulePreparingAudio, Icons.graphic_eq),
      'transcribing' => (
        l10n.chatCapsuleTranscribing,
        Icons.record_voice_over_outlined,
      ),
      'assembling' => (l10n.chatCapsuleAssembling, Icons.inventory_2_outlined),
      'ready' => (l10n.chatCapsuleReady, Icons.check_circle_outline),
      _ => (l10n.chatCapsuleProcessing, Icons.autorenew),
    };
    final progress = c.processing;
    final bytes = progress?.downloadedBytes;
    final totalBytes = progress?.totalBytes;
    final parts = progress?.partsDone;
    final totalParts = progress?.partsTotal;
    final count = switch (c.stage) {
      'downloading'
          when bytes != null &&
              totalBytes != null &&
              totalBytes > 0 &&
              bytes <= totalBytes =>
        l10n.chatCapsuleDownloadPercent((bytes * 100 / totalBytes).floor()),
      'transcribing'
          when parts != null &&
              totalParts != null &&
              totalParts > 0 &&
              parts <= totalParts =>
        l10n.chatCapsuleParts(parts, totalParts),
      _ => null,
    };
    return Semantics(
      liveRegion: true,
      child: Row(
        children: [
          Icon(icon, size: 18),
          const SizedBox(width: 6),
          Flexible(child: Text(count == null ? label : '$label · $count')),
        ],
      ),
    );
  }

  Widget _processingRow(BuildContext context, L10n l10n, ChatCapsule c) {
    final meta = _subtitle(context, c);
    final colors = Theme.of(context).colorScheme;
    final failed = c.stage == 'failed';
    final expanded = c.hasIssue && _openedId == c.id;
    final canRetry = c.actions.contains(ChatCapsuleAction.retry);
    final retryAt = c.processing?.retryAt;
    final retryLabel = retryAt == null
        ? l10n.chatCapsuleRetryWait
        : l10n.chatCapsuleRetryAt(
            MaterialLocalizations.of(context).formatTimeOfDay(
              TimeOfDay.fromDateTime(retryAt.toLocal()),
              alwaysUse24HourFormat: true,
            ),
          );

    return Semantics(
      expanded: c.hasIssue ? expanded : null,
      liveRegion: c.hasIssue,
      child: _withActions(
        c,
        ListTile(
          dense: true,
          minVerticalPadding: 6,
          onTap: c.hasIssue
              ? () => setState(() {
                  _openedId = expanded ? null : c.id;
                  _selected = null;
                })
              : null,
          title: Text(
            c.title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
          ),
          subtitle: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (c.hasIssue)
                Row(
                  children: [
                    if (meta.isNotEmpty) ...[
                      Flexible(
                        child: Text(
                          meta,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      const SizedBox(width: 8),
                    ],
                    if (failed)
                      Tooltip(
                        message: l10n.chatCapsuleProcessingFailed,
                        child: Icon(
                          Icons.error_outline_rounded,
                          color: colors.error,
                          size: 20,
                        ),
                      )
                    else
                      Flexible(child: Text(retryLabel)),
                    Icon(
                      expanded ? Icons.expand_less : Icons.expand_more,
                      size: 20,
                    ),
                  ],
                )
              else ...[
                if (meta.isNotEmpty) Text(meta),
                _processingStatus(l10n, c),
              ],
              if (expanded) ...[
                const SizedBox(height: 4),
                Text(_processingError(l10n, c.processing?.errorCode)),
                if (failed && !canRetry) Text(l10n.chatCapsuleAskToRetry),
              ],
              if (canRetry && (!c.hasIssue || expanded))
                TextButton.icon(
                  onPressed: _busy.contains(c.id)
                      ? null
                      : () => _runAction(c, ChatCapsuleAction.retry),
                  icon: const Icon(Icons.refresh, size: 18),
                  label: Text(l10n.retry),
                ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final data = _data;
    if (data == null) return const SizedBox.shrink();
    final theme = Theme.of(context);
    final l10n = L10n.of(context);
    final allLabel = l10n.chatCapsulesAll(data.items.length);
    void openAll() => _open(data, '?room=1');

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Divider(color: theme.dividerColor),
        ListTile(
          title: Text(
            l10n.chatCapsules,
            style: TextStyle(
              color: theme.colorScheme.secondary,
              fontWeight: FontWeight.bold,
            ),
          ),
          // В списке можно управлять папками даже до первой загрузки.
          trailing: data.items.isEmpty
              ? IconButton(
                  tooltip: allLabel,
                  onPressed: openAll,
                  icon: const Icon(Icons.list_outlined),
                )
              : null,
        ),
        Padding(
          padding: EdgeInsets.fromLTRB(16, 4, 16, data.items.isEmpty ? 4 : 16),
          child: SizedBox(
            width: double.infinity,
            child: FilledButton.tonalIcon(
              style: FilledButton.styleFrom(minimumSize: const Size(0, 44)),
              onPressed: () => _open(data, capsuleUploadPath),
              icon: const Icon(Icons.file_upload_outlined),
              label: Text(l10n.uploadCapsule, textAlign: TextAlign.center),
            ),
          ),
        ),
        for (final c in data.items.take(ChatCapsulesSection.maxShown))
          if (c.ready)
            _readyRow(context, c, data)
          else
            _processingRow(context, l10n, c),
        if (data.items.isNotEmpty)
          ListTile(
            leading: const Icon(Icons.list_outlined),
            title: Text(allLabel),
            trailing: const Icon(Icons.chevron_right_outlined),
            onTap: openAll,
          ),
      ],
    );
  }
}

import 'dart:async';
import 'dart:convert';

import 'package:flutter/widgets.dart';
import 'package:matrix/matrix.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/config/themes.dart';
import 'package:liza/pages/chat/mini_app_interactive.dart';
import 'package:liza/pages/chat/mini_app_permissions.dart';
import 'package:liza/widgets/app_lock.dart';

const capsuleUploadPath = '?room=1&upload=1';

/// Ключ SharedPreferences: appId → true (окно ОС) / false (панель в Лизе).
const kMiniAppPlacementKey = 'liza.miniapp.placement.v1';

/// Можно ли сейчас открепить mini App в окно ОС: окна поддержаны и не включён
/// пин-код (окно ОС живёт вне экрана блокировки Лизы).
bool miniAppDetachAllowed(BuildContext context) {
  if (!MiniAppManager.instance.windowsSupported) return false;
  try {
    return !AppLock.of(context).isActive;
  } catch (_) {
    // Нет AppLockWidget выше (тесты) — блокировки нет.
    return true;
  }
}

/// Сколько ширины боковая панель оставляет приложению при ПОЛНОМ списке чатов:
/// порог двух колонок.
const double kMiniAppMinChildWidth =
    LizaThemes.columnWidth * 2 + LizaThemes.navRailWidth + 1;

/// Ширина боковой панели miniApp по умолчанию (широкое окно).
const double kMiniAppDefaultPanelWidth = 440;

/// С какой ширины окна miniApp по умолчанию открывается закреплённой панелью
/// сбоку, а не на весь экран: двухколоночный режим (841) + панель по умолчанию.
const double kMiniAppDockedByDefaultMinWidth =
    kMiniAppMinChildWidth + kMiniAppDefaultPanelWidth;

/// Что показывает панель: mini App (WebView по URL), «жидкая» HTML-страница
/// из события чата (ответ ИИ-бота, см. FluidPageView) либо развёрнутый
/// виджет (живой виджет из сообщения во весь экран панели).
enum MiniAppKind { miniApp, html, widget }

/// Идентификатор панели с HTML-страницей: одна на окно, новая страница
/// заменяет прежнюю.
const String kFluidPageAppId = 'liza-page';

/// Идентификатор панели с развёрнутым виджетом: один на окно, новый виджет
/// заменяет прежний (как страница).
const String kWidgetExpandedAppId = 'widget-expanded';

/// Описание одного открытого MiniApp-инстанса.
class MiniAppInstance {
  final String appUrl;
  final String appId;
  final String appName;
  final Room room;

  /// 'first_party' (наш доверенный app, прямой WebView) либо 'third_party'
  /// (сторонний код — грузится изолированно через shell + sandboxed iframe).
  final String appType;

  /// Deep-link на конкретную страницу mini App (`#!/tproduct/123`). Пусто —
  /// открываем главную.
  final String appStartPath;
  final String startParam;
  final String? botMxid;
  final String? joinRequestQueryId;
  final String interactiveSessionId;
  final MiniAppInteractiveState interactiveState;
  final String? accountUserId;
  final String? accountToken;

  /// Поколение инстанса: растёт, когда уже открытый app переоткрывают с другим
  /// deep-link. Входит в ключ контента — WebView пересоздаётся на новом пути.
  final int generation;

  /// Открыт отдельным окном ОС (десктоп), а не панелью в окне Лизы.
  final bool detached;

  /// Для [MiniAppKind.html] — событие `m.file` text/html с маркером
  /// `com.liza.page`; [appUrl] тогда равен его eventId.
  final MiniAppKind kind;
  final Event? pageEvent;

  /// Для [MiniAppKind.widget] — исходное событие виджета и таймлайн (из него
  /// берутся правки `chat_data`/`public_data`).
  final Event? widgetEvent;
  final Timeline? widgetTimeline;

  MiniAppInstance({
    required this.appUrl,
    required this.appId,
    required this.appName,
    required this.room,
    this.appType = 'first_party',
    this.appStartPath = '',
    this.startParam = '',
    this.botMxid,
    this.joinRequestQueryId,
    String? interactiveSessionId,
    this.generation = 0,
    this.detached = false,
    this.kind = MiniAppKind.miniApp,
    this.pageEvent,
    this.widgetEvent,
    this.widgetTimeline,
  }) : interactiveSessionId = interactiveSessionId ?? miniAppCapability(),
       interactiveState = MiniAppInteractiveState()..setVisible(!detached),
       accountUserId = room.client.userID,
       accountToken = room.client.accessToken;

  String get contentKey => '$appId#$generation';

  /// Панель живёт как страница: занимает панель целиком и сворачивает список
  /// чатов. Место (окно ОС или панель) выбирается на каждый разворот, а не
  /// здесь: см. [open].
  bool get isPageLike => kind != MiniAppKind.miniApp;

  bool get sessionCurrent =>
      interactiveState.active &&
      accountUserId == room.client.userID &&
      accountToken == room.client.accessToken;

  /// Тот же app на новом месте или пути — с новым поколением: контент
  /// пересоздаётся (другой движок или новый deep-link).
  MiniAppInstance moved({String? appStartPath, bool? detached}) {
    interactiveState.invalidate();
    return MiniAppInstance(
      appUrl: appUrl,
      appId: appId,
      appName: appName,
      room: room,
      appType: appType,
      appStartPath: appStartPath ?? this.appStartPath,
      startParam: startParam,
      botMxid: botMxid,
      joinRequestQueryId: joinRequestQueryId,
      generation: generation + 1,
      detached: detached ?? this.detached,
      kind: kind,
      pageEvent: pageEvent,
      widgetEvent: widgetEvent,
      widgetTimeline: widgetTimeline,
    );
  }
}

/// Глобальный менеджер открытых MiniApp.
///
/// Хранит список открытых приложений, активное приложение,
/// состояние развёрнутости. Уведомляет подписчиков (MiniAppOverlay)
/// о любых изменениях.
///
/// [apps], [hasApps], [activeApp] — про то, что показано В ОКНЕ
/// Лизы (панель). Открепленные в окна ОС — в [detachedApps], их окнами
/// управляет `MiniAppWindows`.
class MiniAppManager extends ChangeNotifier {
  MiniAppManager._();
  static final MiniAppManager instance = MiniAppManager._();

  /// Скрытый IndexedStack остаётся mounted; видимость отдельно от сессии.
  bool isInteractiveVisible(MiniAppInstance app) =>
      app.sessionCurrent &&
      _apps.contains(app) &&
      (app.detached ? app.interactiveState.visible : _activeAppId == app.appId);

  @override
  void notifyListeners() {
    for (final app in _apps.where((app) => !app.detached)) {
      app.interactiveState.setVisible(_activeAppId == app.appId);
    }
    if (!hasApps) panelFilled.value = false;
    if (!(activeApp?.isPageLike ?? false)) chatListExpanded.value = false;
    super.notifyListeners();
  }

  final List<MiniAppInstance> _apps = [];
  String? _activeAppId;

  /// Ширина боковой панели на широком окне. ValueNotifier, а не поле с
  /// notifyListeners: при перетаскивании границы перестраивается только
  /// геометрия, а не весь overlay со всеми WebView.
  final panelWidth = ValueNotifier<double>(kMiniAppDefaultPanelWidth);

  /// Панель растянута на всё окно, кроме колонки пространств: бегунок
  /// утянули за середину окна. Живёт, пока открыта хоть одна панель.
  final panelFilled = ValueNotifier<bool>(false);

  /// Тянут границу боковой панели. На это время WebView прячется: нативный
  /// вид (WKWebView на macOS) лежит поверх Flutter и забирает отпускание
  /// кнопки мыши — Flutter его не видит, и граница залипает.
  final panelResizing = ValueNotifier<bool>(false);

  /// Список чатов свёрнут до аватарок, пока открыта HTML-страница; владелец
  /// развернул его вручную — true до закрытия страницы (тогда сбрасывается).
  final chatListExpanded = ValueNotifier<bool>(false);

  /// Список чатов можно свернуть: его публикует ChatList (открыт чат, нет
  /// поиска и пространства). Только тогда страница сворачивает список.
  final chatListCompactable = ValueNotifier<bool>(false);
  Object? _compactableOwner;

  void publishChatListCompactable(Object owner, bool value) {
    _compactableOwner = owner;
    chatListCompactable.value = value;
  }

  /// Снять признак, если его выставлял именно [owner]: новый ChatList мог уже
  /// опубликовать своё значение в том же кадре.
  void releaseChatListCompactable(Object owner) {
    if (!identical(_compactableOwner, owner)) return;
    _compactableOwner = null;
    chatListCompactable.value = false;
  }

  void expandChatList() => chatListExpanded.value = true;
  void collapseChatList() => chatListExpanded.value = false;

  /// Открыть HTML-страницу из события [event] по тапу на карточку в ленте.
  /// По умолчанию — отдельным окном ОС (заявка Надежды 10.11: «не справа»);
  /// [allowDetach] = false (пин-код, нет окон) — панелью в окне Лизы.
  void openPage(
    Event event, {
    required String title,
    required bool allowDetach,
  }) => open(
    appUrl: event.eventId,
    appId: kFluidPageAppId,
    appName: title,
    room: event.room,
    allowDetach: allowDetach,
    kind: MiniAppKind.html,
    pageEvent: event,
  );

  /// Отдельные окна ОС поддержаны (macOS/Windows, выставляет `main`): mini App
  /// по умолчанию открывается окном, в шапке панели есть «Открепить».
  bool windowsSupported = false;

  /// Последний выбор человека «Прикрепить/Открепить» по appId (true — окно
  /// ОС). Переживает закрытие крестиком и перезапуск (LABA-3259): без него
  /// каждое новое открытие снова шло окном. Только для [MiniAppKind.miniApp]
  /// и только по кнопке: запасная панель при сбое окна — не выбор человека.
  final Map<String, bool> _placement = {};
  SharedPreferences? _placementStore;

  /// Подхватить сохранённые выборы (вызывает `main` при старте).
  void loadPlacement(SharedPreferences store) {
    _placementStore = store;
    _placement.clear();
    final raw = store.getString(kMiniAppPlacementKey);
    if (raw == null) return;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return;
      decoded.forEach((key, value) {
        if (key is String && value is bool) _placement[key] = value;
      });
    } catch (e) {
      Logs().w('[MiniAppManager] битый $kMiniAppPlacementKey: $e');
    }
  }

  @visibleForTesting
  bool? placementOf(String appId) => _placement[appId];

  void _rememberPlacement(MiniAppInstance app, {required bool detached}) {
    if (app.kind != MiniAppKind.miniApp) return;
    if (_placement[app.appId] == detached) return;
    _placement[app.appId] = detached;
    _placementStore
        ?.setString(kMiniAppPlacementKey, jsonEncode(_placement))
        .catchError((Object e) {
          Logs().w('[MiniAppManager] не сохранён выбор окна: $e');
          return false;
        });
  }

  final _focusRequests = StreamController<String>.broadcast();

  /// appId уже открепленного app, который открыли снова: его окно надо поднять.
  Stream<String> get windowFocusRequests => _focusRequests.stream;

  // Капсулы убирают upload из адреса после первого открытия. Повторный
  // выбор команды в той же сессии не должен сбрасывать выбранные файлы.
  final _capsuleUploadRequests = StreamController<MiniAppInstance>.broadcast();
  Stream<MiniAppInstance> get capsuleUploadRequests =>
      _capsuleUploadRequests.stream;

  Iterable<MiniAppInstance> get _docked => _apps.where((a) => !a.detached);

  List<MiniAppInstance> get apps => List.unmodifiable(_docked);
  List<MiniAppInstance> get detachedApps =>
      List.unmodifiable(_apps.where((a) => a.detached));
  bool get hasApps => _docked.isNotEmpty;
  int get appCount => _docked.length;

  String? get activeAppId => _activeAppId;

  MiniAppInstance? get activeApp {
    if (_activeAppId == null) return null;
    return _docked.where((a) => a.appId == _activeAppId).firstOrNull;
  }

  /// Открывает miniApp. Если уже открыт — переключает на него и разворачивает
  /// (открепленный — поднимает его окно).
  ///
  /// [allowDetach] = false — только панелью (включён пин-код: окно ОС вне
  /// экрана блокировки).
  void open({
    required String appUrl,
    required String appId,
    required String appName,
    required Room room,
    String appType = 'first_party',
    String appStartPath = '',
    String startParam = '',
    String? botMxid,
    String? joinRequestQueryId,
    bool allowDetach = true,
    MiniAppKind kind = MiniAppKind.miniApp,
    Event? pageEvent,
    Event? widgetEvent,
    Timeline? widgetTimeline,
  }) {
    final index = _apps.indexWhere((a) => a.appId == appId);
    if (index >= 0) {
      final existing = _apps[index];
      // Страница и развёрнутый виджет выбирают место на каждом клике: окно,
      // открытое до пин-кода, после его включения уходит в панель, и наоборот.
      // mini App остаётся, где его оставили (открепил/прикрепил руками).
      final detached = kind == MiniAppKind.miniApp
          ? existing.detached
          : windowsSupported && allowDetach;
      if ((appStartPath.isNotEmpty && appStartPath != existing.appStartPath) ||
          startParam != existing.startParam ||
          botMxid != existing.botMxid ||
          joinRequestQueryId != existing.joinRequestQueryId ||
          !existing.sessionCurrent ||
          appType != existing.appType ||
          !identical(room.client, existing.room.client) ||
          room.id != existing.room.id ||
          appUrl != existing.appUrl ||
          kind != existing.kind ||
          widgetEvent?.eventId != existing.widgetEvent?.eventId ||
          detached != existing.detached) {
        existing.interactiveState.invalidate();
        _apps[index] = MiniAppInstance(
          appUrl: appUrl,
          appId: appId,
          appName: appName,
          room: room,
          appType: appType,
          appStartPath: appStartPath.isEmpty
              ? existing.appStartPath
              : appStartPath,
          startParam: startParam,
          botMxid: botMxid,
          joinRequestQueryId: joinRequestQueryId,
          generation: existing.generation + 1,
          detached: detached,
          kind: kind,
          pageEvent: pageEvent,
          widgetEvent: widgetEvent,
          widgetTimeline: widgetTimeline,
        );
      } else if (appId == capsulesMiniAppId &&
          appType == 'first_party' &&
          kind == MiniAppKind.miniApp &&
          appStartPath == capsuleUploadPath) {
        _capsuleUploadRequests.add(existing);
      }
      if (detached) {
        _focusRequests.add(appId);
      } else {
        _activeAppId = appId;
      }
      _pickDockedActive();
      notifyListeners();
      return;
    }

    // mini App открывается там, где человек оставил его в прошлый раз;
    // страница и виджет — всегда окном, если окна доступны.
    final detached =
        windowsSupported &&
        allowDetach &&
        (kind != MiniAppKind.miniApp || (_placement[appId] ?? true));
    _apps.add(
      MiniAppInstance(
        appUrl: appUrl,
        appId: appId,
        appName: appName,
        room: room,
        appType: appType,
        appStartPath: appStartPath,
        startParam: startParam,
        botMxid: botMxid,
        joinRequestQueryId: joinRequestQueryId,
        detached: detached,
        kind: kind,
        pageEvent: pageEvent,
        widgetEvent: widgetEvent,
        widgetTimeline: widgetTimeline,
      ),
    );
    if (!detached) _activeAppId = appId;
    notifyListeners();
  }

  /// Открыть развёрнутый виджет из сообщения [event] — тот же живой виджет,
  /// но на весь экран. [allowDetach] = true (окна поддержаны и пин-код не
  /// включён) — отдельным окном ОС, как мини-апп и страница; иначе панелью.
  void openWidget(
    Event event, {
    Timeline? timeline,
    required String title,
    bool allowDetach = true,
  }) => open(
    appUrl: event.eventId,
    appId: kWidgetExpandedAppId,
    appName: title,
    room: event.room,
    allowDetach: allowDetach,
    kind: MiniAppKind.widget,
    widgetEvent: event,
    widgetTimeline: timeline,
  );

  /// Открепить app из панели в отдельное окно ОС. [startPath] — страница, на
  /// которой он сейчас (окно откроется на ней же). [byUser] — нажата кнопка:
  /// выбор запоминается для следующих открытий.
  void detach(String appId, {String? startPath, bool byUser = false}) {
    final index = _apps.indexWhere((a) => a.appId == appId && !a.detached);
    if (index < 0) return;
    if (byUser) _rememberPlacement(_apps[index], detached: true);
    _apps[index] = _apps[index].moved(appStartPath: startPath, detached: true);
    _pickDockedActive();
    notifyListeners();
  }

  /// Вернуть app из окна ОС панелью в окно Лизы. [byUser] — нажата кнопка
  /// «Прикрепить к Лизе» (запомнить); без него — запасная панель при сбое окна.
  void attach(String appId, {String? startPath, bool byUser = false}) {
    final index = _apps.indexWhere((a) => a.appId == appId && a.detached);
    if (index < 0) return;
    if (byUser) _rememberPlacement(_apps[index], detached: false);
    _apps[index] = _apps[index].moved(appStartPath: startPath, detached: false);
    _activeAppId = appId;
    notifyListeners();
  }

  /// Активный в панели ушёл (закрыт/откреплён) — активным становится последний
  /// оставшийся в панели.
  void _pickDockedActive() {
    if (activeApp != null) return;
    _activeAppId = _docked.lastOrNull?.appId;
  }

  /// Закрывает конкретный miniApp.
  void close(String appId) {
    for (final app in _apps.where((a) => a.appId == appId)) {
      app.interactiveState.invalidate();
    }
    _apps.removeWhere((a) => a.appId == appId);
    _pickDockedActive();
    notifyListeners();
  }

  /// Закрывает miniApp, открытые от имени [client] (выход из аккаунта).
  void closeForClient(Client client) {
    if (!_apps.any((a) => a.room.client == client)) return;
    for (final app in _apps.where((a) => a.room.client == client).toList()) {
      close(app.appId);
    }
  }

  /// Закрывает все miniApp.
  void closeAll() {
    for (final app in _apps) {
      app.interactiveState.invalidate();
    }
    _apps.clear();
    _activeAppId = null;
    notifyListeners();
  }

  /// Переключается на следующий miniApp (для свайпа между ними).
  void switchToNext() {
    final docked = _docked.toList();
    if (docked.length <= 1) return;
    final idx = docked.indexWhere((a) => a.appId == _activeAppId);
    _activeAppId = docked[(idx + 1) % docked.length].appId;
    notifyListeners();
  }
}

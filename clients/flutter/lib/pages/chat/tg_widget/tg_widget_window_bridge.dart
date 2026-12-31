import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'package:matrix/matrix.dart';
import 'package:url_launcher/url_launcher_string.dart';

import 'package:liza/config/app_config.dart';
import 'package:liza/config/setting_keys.dart';
import 'package:liza/utils/clipboard_safe.dart';
import 'package:liza/pages/chat/tg_widget/tg_widget_api.dart';
import 'package:liza/pages/chat/tg_widget/tg_widget_bubble.dart';
import 'package:liza/pages/chat/tg_widget/tg_widget_engine.dart';
import 'package:liza/pages/chat/tg_widget/tg_widget_model.dart';
import 'package:liza/pages/chat/tg_widget/tg_widget_prepare.dart';
import 'package:liza/pages/chat/tg_widget/tg_widget_runtime.dart';
import 'package:liza/pages/chat/tg_widget/tg_widget_session.dart';
import 'package:liza/pages/chat/tg_widget/tg_widget_theme.dart';
import 'package:liza/utils/client_download_content_extension.dart';
import 'package:liza/utils/platform_infos.dart';
import 'package:liza/utils/url_launcher.dart';
import 'package:liza/widgets/liza_app.dart';

/// Сессия виджета, открытого отдельным окном ОС, живёт в ГЛАВНОМ движке:
/// там есть Matrix-клиент, ключи, Web Storage и канал запросов боту. Окно
/// получает только документ и гоняет его в своём WebView.
///
/// Мост — это [TgWidgetSessionDelegate] без `BuildContext`: всё, что пузырю
/// нужно было от виджетного дерева (тост, снакбар, лента), здесь либо не
/// нужно, либо делается через глобальный навигатор Лизы.
class WidgetWindowBridge implements TgWidgetSessionDelegate {
  final Event event;
  final Timeline? timeline;
  final ThemeData theme;

  /// Отправить сообщение в WebView окна (`widgetSend`).
  final Future<void> Function(String json) onSend;

  /// Открыть ссылку из виджета. По умолчанию — через UrlLauncher Лизы.
  final void Function(Uri url)? openLinkHandler;

  /// Открыть чат с ботом. По умолчанию — через UrlLauncher Лизы.
  final void Function(String botMxid)? openBotChatHandler;

  WidgetWindowBridge({
    required this.event,
    required this.timeline,
    required this.theme,
    required this.onSend,
    this.openLinkHandler,
    this.openBotChatHandler,
  });

  TgWidgetSession? _session;
  TgWidgetBlock? _block;
  TgWidgetPrepared? _prepared;
  String? _document;
  StreamSubscription<SyncUpdate>? _sync;
  void Function()? _unwatch;

  /// Документ для окна. `null` — виджет в окне показывать нельзя (не тот
  /// виджет, подпись не сошлась, не проверен бот, не нажато «Запустить»):
  /// хост оставляет его в панели, как раньше.
  Future<String?> document() async {
    final cached = _document;
    if (cached != null) return cached;
    final block = resolveTgWidgetState(event, timeline);
    if (block == null) return null;
    final prepared = await prepareTgWidget(
      block: block,
      event: event,
      api: _api,
      verifier: TgWidgetBubble.verifier,
      isPreview: false,
    );
    if (prepared == null || !prepared.started) return null;
    if (!prepared.verifiedBot && TgWidgetEngines.liveOnlyForVerified) return null;
    _block = block;
    _prepared = prepared;
    final session = TgWidgetSession(
      ctx: TgWidgetSessionContext(
        block: block,
        trust: prepared.trust,
        chatType: prepared.chatType,
        isPreview: false,
        verifiedBot: prepared.verifiedBot,
        roomId: event.room.id,
        eventId: event.eventId,
        storageKey: tgWidgetStorageKeyFor(_client, event),
        viewer: prepared.viewer,
        mxcServers: tgWidgetMxcServers(_client, block.botId),
        expanded: true,
      ),
      delegate: this,
      api: _api,
      openId: TgWidgetOpenIdCache.forClient(_client),
      theme: TgWidgetTheme.of(
        theme,
        outgoing: false,
        fontSize: AppConfig.messageFontSize * AppSettings.fontSizeFactor.value,
      ),
      inset: const TgWidgetInset(),
      active: true,
      localStorage: prepared.localStorage,
    );
    _session = session;
    // Правки chat_data/public_data приходят m.replace в таймлайн: в ленте
    // пузырь перестраивает родитель, окно живёт само — будим его здесь.
    _sync = _client.onSync.stream.listen((update) {
      if (update.rooms?.join?.containsKey(event.room.id) ?? false) _refresh();
    });
    return _document = session.buildDocument(
      transport: TgWidgetEngines.isWeb ? 'web' : 'native',
      parentOrigin: kIsWeb ? Uri.base.origin : null,
    );
  }

  /// Движок окна создан: теперь сессии есть куда слать сообщения.
  void attachEngine(TgWidgetEngineHandle handle) {
    _session?.attach(handle);
    if (_prepared != null) unawaited(_session?.setActive(true));
  }

  void handleRaw(String raw) => _session?.handleRaw(raw);

  /// Шов для стражей: подписка на `onSync` живёт ровно до [dispose].
  @visibleForTesting
  bool get debugHasSyncSubscription => _sync != null;

  /// Шов для стражей: перечитать состояние из таймлайна (обычно это делает
  /// `onSync`), не дожидаясь настоящего sync-цикла.
  @visibleForTesting
  void debugRefresh() => _refresh();


  void pointer(PointerEvent event) => _session?.onPointer(event);

  void stage(String stage) => _session?.onEngineStage(stage);

  void _refresh() {
    final next = resolveTgWidgetState(event, timeline);
    final block = _block;
    if (next == null || block == null) return;
    _block = next;
    unawaited(
      _session?.setState(
        chatData: next.chatData,
        publicData: next.publicData,
      ),
    );
  }

  Client get _client => event.room.client;

  TgWidgetApi get _api => TgWidgetApi.forBase(tgWidgetApiBase(_client));

  void dispose() {
    _unwatch?.call();
    _unwatch = null;
    unawaited(_sync?.cancel());
    _sync = null;
    _session?.dispose();
    _session = null;
    _document = null;
    _prepared = null;
  }

  // ---------------- TgWidgetSessionDelegate ----------------

  /// Высота виджета в окне не используется: окно прокручивает документ.
  @override
  void onWidgetSize(double contentHeight) {}

  @override
  void onWidgetReady() {}

  @override
  void onWidgetStopped(TgWidgetStopReason reason) {
    Logs().w('[TgWidget] окно: виджет остановлен ($reason)');
  }

  @override
  void onResizeAnchor(String edge) {}

  @override
  void onWatchPublicData(bool on) {
    _unwatch?.call();
    _unwatch = null;
    if (!on) return;
    final block = _block;
    if (block == null) return;
    _unwatch = TgSharedWidgetPoller.instance.watch(_api, block.widgetId, (data) {
      final current = _block;
      if (current == null) return;
      _block = current.withState(chatData: current.chatData, publicData: data);
      unawaited(
        _session?.setState(
          chatData: current.chatData,
          publicData: data,
        ),
      );
    });
  }

  @override
  void openLink(Uri url) {
    final handler = openLinkHandler;
    if (handler != null) {
      handler(url);
      return;
    }
    final context = _navigatorContext;
    if (context != null) {
      UrlLauncher(context, url.toString()).launchUrl();
      return;
    }
    unawaited(
      launchUrlString(url.toString(), mode: LaunchMode.externalApplication),
    );
  }

  @override
  void openBotChat(String botMxid) {
    final handler = openBotChatHandler;
    if (handler != null) {
      handler(botMxid);
      return;
    }
    final context = _navigatorContext;
    if (context != null) {
      UrlLauncher(context, botMxid).launchUrl();
      return;
    }
    unawaited(launchUrlString('https://matrix.to/#/$botMxid'));
  }

  @override
  void copyText(String text) => unawaited(copyTextToClipboard(text));

  @override
  void haptic(String kind, String? style) {
    if (!PlatformInfos.isMobile) return;
    switch (kind) {
      case 'impact':
        switch (style) {
          case 'light' || 'soft':
            unawaited(HapticFeedback.lightImpact());
          case 'heavy' || 'rigid':
            unawaited(HapticFeedback.heavyImpact());
          default:
            unawaited(HapticFeedback.mediumImpact());
        }
      case 'notification':
        unawaited(HapticFeedback.vibrate());
      case 'selection':
        unawaited(HapticFeedback.selectionClick());
    }
  }

  @override
  Future<({Uint8List bytes, String mime})?> resolveMxc(Uri mxc) async {
    try {
      final bytes = await _client.downloadMxcCached(mxc);
      final mime = sniffImageMime(bytes);
      return mime == null ? null : (bytes: bytes, mime: mime);
    } catch (e) {
      Logs().v('[TgWidget] окно, mxc: ${e.runtimeType}');
      return null;
    }
  }

  BuildContext? get _navigatorContext {
    try {
      return LizaApp.router.routerDelegate.navigatorKey.currentContext;
    } catch (_) {
      return null;
    }
  }
}

/// Рукоятка движка, который физически живёт в другом окне: сессия в главном
/// движке «пишет» через RPC, а не в свой WebView.
class RemoteWidgetEngineHandle implements TgWidgetEngineHandle {
  final Future<void> Function(String json) onSend;

  const RemoteWidgetEngineHandle(this.onSend);

  @override
  Future<void> send(String json) => onSend(json);

  /// Постер снимает только лента; окну он не нужен.
  @override
  Future<Uint8List?> snapshot() async => null;
}

/// Касание, пересланное окном, обратно в событие Flutter. `null` — мусор из
/// канала: гейт тапа такое не должен считать касанием.
PointerEvent? tgWidgetPointerFrom(Map<String, Object?> payload) {
  final pointer = payload['pointer'];
  if (pointer is! int) return null;
  final x = payload['x'];
  final y = payload['y'];
  if (x is! num || y is! num) return null;
  final position = Offset(x.toDouble(), y.toDouble());
  switch (payload['kind']) {
    case 'down':
      final buttons = payload['buttons'];
      return PointerDownEvent(
        pointer: pointer,
        position: position,
        buttons: buttons is int ? buttons : kPrimaryMouseButton,
      );
    case 'move':
      return PointerMoveEvent(pointer: pointer, position: position);
    case 'up':
      return PointerUpEvent(pointer: pointer, position: position);
    case 'cancel':
      return PointerCancelEvent(pointer: pointer);
  }
  return null;
}

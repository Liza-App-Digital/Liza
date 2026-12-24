import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:matrix/matrix.dart';

import 'package:liza/config/app_config.dart';
import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat/mini_app_manager.dart';
import 'package:liza/pages/chat/tg_widget/tg_widget_api.dart';
import 'package:liza/pages/chat/tg_widget/tg_widget_bubble.dart';
import 'package:liza/pages/chat/tg_widget/tg_widget_engine.dart';
import 'package:liza/pages/chat/tg_widget/tg_widget_model.dart';
import 'package:liza/pages/chat/tg_widget/tg_widget_shim.dart';
import 'package:liza/pages/chat/tg_widget/tg_widget_theme.dart';
import 'package:liza/utils/fluid_page.dart';
import 'package:liza/utils/fluid_page_export.dart';
import 'package:liza/utils/matrix_sdk_extensions/event_extension.dart';
import 'package:liza/utils/platform_infos.dart';
import 'package:liza/widgets/app_toast.dart';

/// Ширина превью: фиксированная — пузырь держит ширину по содержимому
/// (`IntrinsicWidth`), «сколько дадут» он не умеет.
const double kFluidPagePreviewWidth = 340;

/// Превью v1-страниц, уже разобранных в этой сессии: лента перестраивает
/// карточки при прокрутке, качать и разбирать HTML каждый раз незачем.
final Map<String, Future<FluidPagePreview>> _previewCache = {};
const int _previewCacheMax = 32;

/// Зависшая загрузка не должна держать заглушку вечно: по таймауту карточка
/// показывает название и значок, страница по-прежнему открывается тапом.
const Duration _previewTimeout = Duration(seconds: 30);

/// Страница с фото весит сотни КБ: base64 и regex по ней на UI-изоляте дают
/// рывок ленты при появлении карточки. Мелкие документы разбираем на месте.
const int _parseInIsolateFrom = 64 * 1024;

Future<FluidPagePreview> _parsePreview(String html) =>
    html.length < _parseInIsolateFrom
    ? Future.value(parseFluidPagePreview(html))
    : compute(parseFluidPagePreview, html);

String _previewKey(Event event) => '${event.eventId}:${fluidPageSha256(event)}';

Future<FluidPagePreview> _previewFor(Event event) {
  final key = _previewKey(event);
  final cached = _previewCache.remove(key);
  if (cached != null) return _previewCache[key] = cached;
  if (_previewCache.length >= _previewCacheMax) {
    _previewCache.remove(_previewCache.keys.first);
  }
  final loader = FluidPageCard.debugLoadHtml ?? loadFluidPageHtml;
  final future = loader(event)
      .then(_parsePreview)
      .timeout(_previewTimeout)
      .catchError((Object e) {
        Logs().w('FluidPageCard: превью не собрано: $e');
        _previewCache.remove(key);
        return FluidPagePreview.empty;
      });
  return _previewCache[key] = future;
}

/// Виджет-превью HTML-страницы в ленте чата.
///
/// - Для `com.liza.page` v2: файл `full_html` в ленте НЕ скачивается вовсе.
///   Если есть подписанный `preview.html` от проверенного бота — рендерится
///   офлайн-превью профиля 1 с нативным перехватом тапа по всей карточке;
///   иначе — нативная карточка с `title` и `summary`.
/// - Для v1: прежняя сетка фото + заголовок + абзац.
/// Тап открывает страницу в отдельном окне ОС / панели мини-аппа.
class FluidPageCard extends StatefulWidget {
  final Event event;
  final Color textColor;

  const FluidPageCard({
    required this.event,
    required this.textColor,
    super.key,
  });

  /// Подмена загрузки HTML v1 в widget-тестах.
  @visibleForTesting
  static Future<String> Function(Event event)? debugLoadHtml;

  /// Подмена проверки подписи и проверенности бота для v2 `preview.html` в тестах.
  @visibleForTesting
  static Future<bool> Function(Event event, FluidPageV2Block block)?
  debugVerifyV2Preview;

  @visibleForTesting
  static void debugClearCache() => _previewCache.clear();

  @override
  State<FluidPageCard> createState() => _FluidPageCardState();
}

class _FluidPageCardState extends State<FluidPageCard> {
  FluidPageV2Block? _v2;
  Future<FluidPagePreview>? _v1Preview;
  bool _v2PreviewTrusted = false;
  int _verifySeq = 0;

  /// Linux: встроенного WebView нет — карточка открывает проверенный файл
  /// внешним приложением (если не запрещено `protect_content`).
  bool get _canEmbed => !PlatformInfos.isLinux;

  String get _title {
    final title = fluidPageTitle(widget.event);
    return title.isEmpty ? L10n.of(context).fluidPageOpen : title;
  }

  @override
  void initState() {
    super.initState();
    _initSource();
  }

  @override
  void didUpdateWidget(FluidPageCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_previewKey(oldWidget.event) != _previewKey(widget.event)) {
      _initSource();
    }
  }

  void _initSource() {
    _v2 = FluidPageV2Block.fromEvent(widget.event);
    _v2PreviewTrusted = false;
    if (_v2 != null) {
      // Для v2 полный файл в ленте не качаем никогда.
      _v1Preview = null;
      if (_v2!.hasPreview && TgWidgetEngines.supported) {
        unawaited(_verifyV2(_v2!));
      }
      return;
    }
    _v1Preview = _previewFor(widget.event);
  }

  Future<void> _verifyV2(FluidPageV2Block block) async {
    final seq = ++_verifySeq;
    var ok = false;
    try {
      final custom = FluidPageCard.debugVerifyV2Preview;
      if (custom != null) {
        ok = await custom(widget.event, block);
      } else {
        final api = TgWidgetApi.forBase(
          tgWidgetApiBase(widget.event.room.client),
        );
        final keys = await api.widgetKeys(needKid: block.kid);
        final sigValid = verifyFluidPageV2Trust(
          block: block,
          eventSender: widget.event.senderId,
          eventRoomId: widget.event.room.id,
          keys: keys,
          verifier: TgWidgetBubble.verifier,
        );
        ok = sigValid && await api.botVerified(block.botId);
      }
    } catch (e) {
      Logs().w('FluidPageCard: проверка v2 превью не удалась: $e');
      ok = false;
    }
    if (!mounted || seq != _verifySeq) return;
    if (ok != _v2PreviewTrusted) {
      setState(() => _v2PreviewTrusted = ok);
    }
  }

  void _open() {
    if (!_canEmbed) {
      if (fluidPageProtectContent(widget.event)) {
        showAppToast(
          context,
          L10n.of(context).fluidPageProtected,
          tone: AppToastTone.info,
        );
        return;
      }
      if (_v2 != null) {
        unawaited(
          openFluidPageInBrowser(widget.event).catchError((Object e) {
            Logs().w('FluidPageCard: внешнее открытие не удалось: $e');
            return false;
          }),
        );
      } else {
        widget.event.openFile(context);
      }
      return;
    }
    MiniAppManager.instance.openPage(
      widget.event,
      title: _title,
      allowDetach: miniAppDetachAllowed(context),
    );
  }

  @override
  Widget build(BuildContext context) {
    final screenW = MediaQuery.sizeOf(context).width;
    final v2 = _v2;
    final desiredWidth = v2 != null && v2.hasPreview && v2.previewWidth > 0
        ? v2.previewWidth.toDouble().clamp(
            TgWidgetSize.minWidth,
            _FluidPageV2PreviewBubbleState._maxPreviewWidth,
          )
        : kFluidPagePreviewWidth;
    final width = math.min(
      desiredWidth,
      math.max(280.0, screenW * 0.75).clamp(0.0, screenW),
    );
    if (v2 != null) {
      if (v2.hasPreview && _v2PreviewTrusted && TgWidgetEngines.supported) {
        return SizedBox(
          width: width,
          child: _FluidPageV2PreviewBubble(
            key: ValueKey('fluid-page-v2-preview-${widget.event.eventId}'),
            block: v2,
            width: width,
            onTap: _open,
          ),
        );
      }
      return SizedBox(
        width: width,
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            key: const ValueKey('fluid-page-card'),
            onTap: _open,
            child: _Caption(
              title: _title,
              summary: v2.summary ?? '',
              textColor: widget.textColor,
              showIcon: true,
            ),
          ),
        ),
      );
    }

    return SizedBox(
      width: width,
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          key: const ValueKey('fluid-page-card'),
          onTap: _open,
          child: FutureBuilder<FluidPagePreview>(
            future: _v1Preview,
            builder: (context, snapshot) {
              final preview = snapshot.data;
              final loading = snapshot.connectionState != ConnectionState.done;
              return Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (loading)
                    _PreviewPlaceholder(
                      height: width * 0.56,
                      color: widget.textColor,
                    )
                  else if (preview!.images.isNotEmpty)
                    _PreviewGrid(images: preview.images, width: width),
                  _Caption(
                    title: _title,
                    summary: preview?.summary ?? '',
                    textColor: widget.textColor,
                    showIcon: preview == null || preview.images.isEmpty,
                  ),
                ],
              );
            },
          ),
        ),
      ),
    );
  }
}

/// Строго офлайн, неинтерактивная превью-карточка `com.liza.page` v2:
/// исполняется в песочнице профиля 1 (`tgWidgetCsp`, `tgWidgetBannedTags`),
/// тап по любой точке перехватывается нативно и открывает полную страницу.
class _FluidPageV2PreviewBubble extends StatefulWidget {
  final FluidPageV2Block block;
  final double width;
  final VoidCallback onTap;

  const _FluidPageV2PreviewBubble({
    required this.block,
    required this.width,
    required this.onTap,
    super.key,
  });

  @override
  State<_FluidPageV2PreviewBubble> createState() =>
      _FluidPageV2PreviewBubbleState();
}

class _FluidPageV2PreviewBubbleState extends State<_FluidPageV2PreviewBubble> {
  static const double _defaultHeight = 180;
  static const double _maxPreviewWidth = 420;
  static const double _maxPreviewHeight = 320;
  static const double _cornerReserve = 40;
  late double _height;
  String? _document;
  String? _lastScheme;

  static double _clampPreviewHeight(num h) =>
      h.toDouble().clamp(TgWidgetSize.minHeight, _maxPreviewHeight).toDouble();

  @override
  void initState() {
    super.initState();
    _height = widget.block.previewHeight > 0
        ? _clampPreviewHeight(widget.block.previewHeight)
        : _defaultHeight;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final theme = Theme.of(context);
    final scheme = theme.brightness == Brightness.dark ? 'dark' : 'light';
    if (_document != null && _lastScheme == scheme) return;
    _lastScheme = scheme;
    final widgetTheme = TgWidgetTheme.of(
      theme,
      outgoing: false,
      fontSize: theme.textTheme.bodyMedium?.fontSize ?? 14,
    );
    const inset = TgWidgetInset(cornerRight: _cornerReserve);
    final config = <String, Object?>{
      'secret': 'page-preview-${widget.block.pageId}',
      'transport': TgWidgetEngines.isWeb ? 'web' : 'native',
      'banned': tgWidgetBannedTags.toList(),
      'colorScheme': widgetTheme.colorScheme,
      'themeParams': widgetTheme.themeParams,
      'css': {...widgetTheme.cssVars, ...inset.cssVars},
      'inset': inset.toJson(),
      'isActive': true,
      'isPreview': true,
      'isForward': false,
      'chatType': 'private',
      'queriesAllowed': false,
      'backgroundAllowed': false,
      'isShared': false,
      'quota': 4096,
      'maxNodes': 1500,
      'heartbeatMs': 5000,
      'maxTaskMs': 250,
      'liza': const <String>[],
    };
    _document = buildTgWidgetDocument(
      widgetHtml: widget.block.previewHtml!,
      config: config,
      colorScheme: widgetTheme.colorScheme,
      expanded: false,
    );
  }

  void _onMessage(String raw) {
    if (!mounted) return;
    try {
      final parsed = jsonDecode(raw);
      if (parsed is Map && parsed['t'] == 'size' && parsed['h'] is num) {
        final next = _clampPreviewHeight(parsed['h'] as num);
        if ((next - _height).abs() >= 1) {
          setState(() => _height = next);
        }
      }
    } catch (_) {}
  }

  @override
  Widget build(BuildContext context) {
    final doc = _document;
    if (doc == null) return const SizedBox.shrink();
    final engine = TgWidgetEngines.builder(
      TgWidgetEngineConfig(
        document: doc,
        onMessage: _onMessage,
        onCreated: (_) {},
        onStage: (_) {},
        onPointer: (_) {},
        onActivation: widget.onTap,
        onUnexpectedNavigation: () {},
        scrollable: false,
        interactive: false,
      ),
    );
    return SizedBox(
      width: widget.width,
      height: _height,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(AppConfig.borderRadius),
        child: Stack(
          fit: StackFit.expand,
          children: [
            AbsorbPointer(child: engine),
            Positioned.fill(
              child: MouseRegion(
                cursor: SystemMouseCursors.click,
                child: Material(
                  color: Colors.transparent,
                  child: InkWell(
                    key: const ValueKey('fluid-page-v2-preview-tap'),
                    onTap: widget.onTap,
                  ),
                ),
              ),
            ),
            Positioned(
              top: 8,
              right: 8,
              child: IgnorePointer(
                child: Tooltip(
                  message: L10n.of(context).fluidPageOpen,
                  child: Container(
                    key: const ValueKey('fluid-page-open-icon'),
                    padding: const EdgeInsets.all(6),
                    decoration: BoxDecoration(
                      color: Colors.black.withAlpha(140),
                      shape: BoxShape.circle,
                    ),
                    child: const Icon(
                      Icons.open_in_new,
                      size: 18,
                      color: Colors.white,
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Пока HTML v1 качается — серая плашка высотой будущей сетки.
class _PreviewPlaceholder extends StatelessWidget {
  final double height;
  final Color color;

  const _PreviewPlaceholder({required this.height, required this.color});

  @override
  Widget build(BuildContext context) => Container(
    key: const ValueKey('fluid-page-preview-loading'),
    height: height,
    color: color.withAlpha(20),
    alignment: Alignment.center,
    child: SizedBox.square(
      dimension: 20,
      child: CircularProgressIndicator(strokeWidth: 2, color: color),
    ),
  );
}

/// Сетка фото v1-страницы: 1 — одно широкое, 2 — рядом, 3 — большое слева и два
/// справа, 4 — 2×2. В углу — значок «открыть в отдельном окне».
class _PreviewGrid extends StatelessWidget {
  final List<FluidPageImage> images;
  final double width;

  const _PreviewGrid({required this.images, required this.width});

  static const double _gap = 2;

  Widget _tile(BuildContext context, int i) => SizedBox.expand(
    key: ValueKey('fluid-page-preview-image-$i'),
    child: Image.memory(
      images[i].bytes,
      fit: BoxFit.cover,
      cacheWidth: (width * MediaQuery.devicePixelRatioOf(context)).round(),
      semanticLabel: images[i].alt.isEmpty ? null : images[i].alt,
      gaplessPlayback: true,
      errorBuilder: (context, _, _) => const ColoredBox(color: Colors.black12),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final height = width * (images.length == 1 ? 0.6 : 0.56);
    Widget column(List<int> idx) => Column(
      spacing: _gap,
      children: [for (final i in idx) Expanded(child: _tile(context, i))],
    );
    final grid = switch (images.length) {
      1 => _tile(context, 0),
      2 => Row(
        spacing: _gap,
        children: [
          Expanded(child: _tile(context, 0)),
          Expanded(child: _tile(context, 1)),
        ],
      ),
      3 => Row(
        spacing: _gap,
        children: [
          Expanded(flex: 2, child: _tile(context, 0)),
          Expanded(child: column([1, 2])),
        ],
      ),
      _ => Row(
        spacing: _gap,
        children: [
          Expanded(child: column([0, 2])),
          Expanded(child: column([1, 3])),
        ],
      ),
    };
    return SizedBox(
      key: const ValueKey('fluid-page-preview-grid'),
      height: height,
      child: Stack(
        fit: StackFit.expand,
        children: [
          grid,
          Positioned(
            top: 8,
            right: 8,
            child: Tooltip(
              message: L10n.of(context).fluidPageOpen,
              child: Container(
                key: const ValueKey('fluid-page-open-icon'),
                padding: const EdgeInsets.all(6),
                decoration: BoxDecoration(
                  color: Colors.black.withAlpha(140),
                  shape: BoxShape.circle,
                ),
                child: const Icon(
                  Icons.open_in_new,
                  size: 18,
                  color: Colors.white,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Название и краткое описание карточки. Без фото значок «открыть» стоит здесь.
class _Caption extends StatelessWidget {
  final String title;
  final String summary;
  final Color textColor;
  final bool showIcon;

  const _Caption({
    required this.title,
    required this.summary,
    required this.textColor,
    required this.showIcon,
  });

  @override
  Widget build(BuildContext context) {
    final text = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      spacing: 4,
      children: [
        Text(
          title,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(color: textColor, fontWeight: FontWeight.w600),
        ),
        if (summary.isNotEmpty)
          Text(
            summary,
            key: const ValueKey('fluid-page-preview-summary'),
            maxLines: 3,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(color: textColor.withAlpha(190), fontSize: 13),
          ),
      ],
    );
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 10),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 12,
        children: [
          Expanded(child: text),
          if (showIcon)
            Tooltip(
              message: L10n.of(context).fluidPageOpen,
              child: Icon(
                Icons.open_in_new,
                key: const ValueKey('fluid-page-open-icon'),
                size: 20,
                color: textColor.withAlpha(190),
              ),
            ),
        ],
      ),
    );
  }
}

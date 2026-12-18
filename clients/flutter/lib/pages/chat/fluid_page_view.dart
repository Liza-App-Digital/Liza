import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:matrix/matrix.dart';
import 'package:url_launcher/url_launcher.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat/events/fluid_page_web_frame.dart';
import 'package:liza/utils/fluid_page.dart';

/// Документ страницы из события: скачать (в E2EE — расшифровать), сверить
/// sha256 и размер; для v1 (`static`) обернуть в строгий CSP, для v2 (`browser`)
/// вернуть исходный проверенный HTML без урезания скриптов и форм.
Future<String> loadFluidPageDocument(Event event) async =>
    fluidPageDocumentForEvent(event, await loadFluidPageHtml(event));

/// HTML-страница — ответ бота или навыка («жидкий интерфейс» v1 / v2).
///
/// Намеренно НЕ получает JS-мостов Лизы (`window.Liza`, widget-шимов,
/// `initData`) и изолирована от хранилища и сессии приложения.
/// - `FluidPagePolicy.static` (v1): JS выключен, любая внешняя навигация отменена.
/// - `FluidPagePolicy.browser` (v2): полная браузерная свобода (JS, формы, медиа,
///   внешние HTTPS-ресурсы) в изолированном WebView / непрозрачном iframe;
///   внешние переходы верхнего уровня уходят в системный браузер.
class FluidPageView extends StatefulWidget {
  /// Какая страница показана. Сменился — документ грузится заново, а ответ на
  /// прежний запрос отбрасывается (окно ОС одно, в него приходит следующая).
  final String pageKey;
  final Future<String> Function() loadDocument;
  final FluidPagePolicy policy;

  const FluidPageView({
    required this.pageKey,
    required this.loadDocument,
    this.policy = FluidPagePolicy.static,
    super.key,
  });

  /// Подмена WebView в widget-тестах: он там не поднимается. Получает
  /// готовый документ.
  @visibleForTesting
  static Widget Function(BuildContext context, String document)?
  debugWebViewBuilder;

  @override
  State<FluidPageView> createState() => _FluidPageViewState();
}

class _FluidPageViewState extends State<FluidPageView> {
  String? _document;
  Object? _error;
  int _request = 0;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(FluidPageView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.pageKey == widget.pageKey &&
        oldWidget.policy == widget.policy) {
      return;
    }
    _document = null;
    _error = null;
    _load();
  }

  void _retry() {
    setState(() => _error = null);
    _load();
  }

  Future<void> _load() async {
    final request = ++_request;
    try {
      final document = await widget.loadDocument();
      if (!mounted || request != _request) return;
      setState(() => _document = document);
    } catch (e) {
      Logs().w('FluidPageView: $e');
      if (!mounted || request != _request) return;
      setState(() => _error = e);
    }
  }

  Future<NavigationActionPolicy> _onNavigate(NavigationAction action) async {
    final raw = action.request.url?.toString();
    if (fluidPageNavigationAllowed(raw, policy: widget.policy)) {
      return NavigationActionPolicy.ALLOW;
    }
    if (widget.policy == FluidPagePolicy.browser &&
        action.isForMainFrame &&
        raw != null) {
      final uri = Uri.tryParse(raw);
      if (uri != null && (uri.scheme == 'https' || uri.scheme == 'http')) {
        await launchUrl(uri, mode: LaunchMode.externalApplication);
      }
    }
    return NavigationActionPolicy.CANCEL;
  }

  @override
  Widget build(BuildContext context) {
    if (_error != null) {
      final l10n = L10n.of(context);
      return Center(
        key: const ValueKey('fluid-page-error'),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          spacing: 12,
          children: [
            Text(l10n.fluidPageUnavailable),
            TextButton(
              key: const ValueKey('fluid-page-retry'),
              onPressed: _retry,
              child: Text(l10n.retry),
            ),
          ],
        ),
      );
    }
    final document = _document;
    if (document == null) {
      return const Center(
        key: ValueKey('fluid-page-loading'),
        child: CircularProgressIndicator.adaptive(),
      );
    }
    final debugBuilder = FluidPageView.debugWebViewBuilder;
    if (debugBuilder != null) return debugBuilder(context, document);
    if (kIsWeb) {
      // Web: sandbox без allow-same-origin — непрозрачный origin, доступа к
      // токенам Matrix и хранилищу Лизы нет.
      return ColoredBox(
        color: Colors.white,
        child: fluidPageWebFrame(
          fluidPageLinksInNewTab(document),
          policy: widget.policy,
        ),
      );
    }
    return ColoredBox(
      color: Colors.white,
      child: InAppWebView(
        // Новый документ — новый WebView: initialData читается один раз.
        key: ValueKey(
          'fluid-page-webview-${widget.pageKey}-${widget.policy.name}',
        ),
        initialData: InAppWebViewInitialData(
          data: document,
          baseUrl: WebUri('about:blank'),
        ),
        initialSettings: fluidPageWebViewSettings(policy: widget.policy),
        // Первая загрузка initialData идёт как about:blank — её пропускаем;
        // в режиме browser внешние клики уходят в системный браузер.
        shouldOverrideUrlLoading: (controller, action) => _onNavigate(action),
        onCreateWindow: (controller, action) async {
          if (widget.policy == FluidPagePolicy.browser) {
            final uri = Uri.tryParse(action.request.url?.toString() ?? '');
            if (uri != null &&
                (uri.scheme == 'https' || uri.scheme == 'http')) {
              await launchUrl(uri, mode: LaunchMode.externalApplication);
            }
          }
          return false;
        },
      ),
    );
  }
}

/// Пропускаем загрузку самого документа (`about:blank`, а в режиме `browser`
/// также якорные ссылки внутри него).
@visibleForTesting
bool fluidPageNavigationAllowed(
  String? url, {
  FluidPagePolicy policy = FluidPagePolicy.static,
}) {
  if (url == 'about:blank') return true;
  if (policy == FluidPagePolicy.browser &&
      url != null &&
      url.startsWith('about:blank#')) {
    return true;
  }
  return false;
}

@visibleForTesting
InAppWebViewSettings fluidPageWebViewSettings({
  FluidPagePolicy policy = FluidPagePolicy.static,
}) {
  final isBrowser = policy == FluidPagePolicy.browser;
  return InAppWebViewSettings(
    javaScriptEnabled: isBrowser,
    javaScriptCanOpenWindowsAutomatically: false,
    supportMultipleWindows: isBrowser,
    incognito: isBrowser,
    allowFileAccess: false,
    allowFileAccessFromFileURLs: false,
    allowUniversalAccessFromFileURLs: false,
    allowContentAccess: false,
    geolocationEnabled: false,
    saveFormData: false,
    cacheEnabled: isBrowser,
    clearCache: !isBrowser,
    transparentBackground: false,
  );
}

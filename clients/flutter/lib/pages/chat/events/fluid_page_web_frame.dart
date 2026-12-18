import 'package:flutter/widgets.dart';

import 'package:liza/pages/chat/events/fluid_page_web_frame_stub.dart'
    if (dart.library.js_interop) 'package:liza/pages/chat/events/fluid_page_web_frame_web.dart';
import 'package:liza/utils/fluid_page.dart';

/// Атрибут `sandbox` для `<iframe>` на Web.
///
/// `allow-same-origin` намеренно НИКОГДА не выдаётся: непрозрачный origin
/// закрывает странице доступ к токенам Matrix и хранилищу Лизы.
String fluidPageWebSandbox(FluidPagePolicy policy) =>
    policy == FluidPagePolicy.browser
    ? 'allow-scripts allow-forms allow-popups allow-popups-to-escape-sandbox'
    : 'allow-popups allow-popups-to-escape-sandbox';

/// Страница Лизы на Web: изолированный `<iframe sandbox>` с готовым документом.
/// Вне Web — пусто: там страницу открывает WebView мини-аппа.
Widget fluidPageWebFrame(
  String document, {
  FluidPagePolicy policy = FluidPagePolicy.static,
}) => buildFluidPageWebFrame(document, sandbox: fluidPageWebSandbox(policy));

/// Ссылки страницы — в новой вкладке: внутри песочницы переход увёл бы сам
/// iframe на чужой сайт (а тот обычно не даёт встраивать себя). Первый атрибут
/// в теге главнее, поэтому наш `target` перекрывает модельный.
String fluidPageLinksInNewTab(String html) => html.replaceAllMapped(
  RegExp(r'<a(\s)', caseSensitive: false),
  (m) => '<a target="_blank" rel="noopener noreferrer"${m[1]}',
);

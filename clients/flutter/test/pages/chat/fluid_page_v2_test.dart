import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat/events/fluid_page_card.dart';
import 'package:liza/pages/chat/events/fluid_page_web_frame.dart';
import 'package:liza/pages/chat/fluid_page_view.dart';
import 'package:liza/pages/chat/mini_app_manager.dart';
import 'package:liza/pages/chat/mini_app_window.dart';
import 'package:liza/pages/chat/tg_widget/tg_widget_engine.dart';
import 'package:liza/pages/chat/tg_widget/tg_widget_trust.dart';
import 'package:liza/utils/fluid_page.dart';

import '../../utils/test_client.dart';

class _FakeVerifier implements TgWidgetSignatureVerifier {
  final bool result;
  String? lastMessage;

  _FakeVerifier(this.result);

  @override
  bool verify({
    required String publicKey,
    required String message,
    required String signature,
  }) {
    lastMessage = message;
    return result && publicKey == 'pub-k1' && signature == 'sig-ok';
  }
}

void main() {
  late Client client;
  late Room room;
  const fullHtml =
      '<!doctype html><html><head><style>:root{--a:#5b3df5}</style></head>'
      '<body><h1>Лендинг</h1><form><input name="email"></form>'
      '<script>window.x=1</script></body></html>';
  const previewHtml = '<div><strong>Лендинг</strong></div>';
  final fullBytes = Uint8List.fromList(utf8.encode(fullHtml));
  final fullSha = sha256.convert(fullBytes).toString();

  setUpAll(() async {
    client = await prepareTestClient(loggedIn: true);
    room = Room(id: '!chat:example.invalid', client: client);
  });

  tearDown(() {
    FluidPageCard.debugClearCache();
    FluidPageCard.debugLoadHtml = null;
    FluidPageCard.debugVerifyV2Preview = null;
    FluidPageView.debugWebViewBuilder = null;
    TgWidgetEngines.debugBuilder = null;
    TgWidgetEngines.debugSupported = null;
    MiniAppManager.instance.closeAll();
  });

  Event v2Event({
    String id = r'$p2',
    String sender = '@bot:example.invalid',
    String? preview = previewHtml,
    bool protectContent = false,
    String policy = 'browser',
    String? summary = 'Краткое описание лендинга',
    String? sha,
    String sig = 'sig-ok',
  }) => Event.fromJson({
    'type': 'm.room.message',
    'event_id': id,
    'sender': sender,
    'origin_server_ts': DateTime.now().millisecondsSinceEpoch,
    'room_id': room.id,
    'content': {
      'msgtype': 'm.file',
      'body': 'Лендинг Лизы',
      'filename': 'landing.html',
      'info': {'mimetype': 'text/html', 'size': fullBytes.length},
      'url': 'mxc://example.invalid/full1',
      'com.liza.page': {
        'v': 2,
        'page_id': '1001',
        'bot_id': sender,
        'sender': sender,
        'room_id': room.id,
        'title': 'Лендинг Лизы',
        if (summary != null) 'summary': summary,
        'protect_content': protectContent,
        'full': {
          'sha256': sha ?? fullSha,
          'size': fullBytes.length,
          'mimetype': 'text/html',
          'policy': policy,
        },
        if (preview != null)
          'preview': {'html': preview, 'width': 360, 'height': 220},
        'kid': 'k1',
        'sig': sig,
      },
    },
  }, room);

  Widget wrap(Widget child) => MaterialApp(
    locale: const Locale('ru'),
    localizationsDelegates: L10n.localizationsDelegates,
    supportedLocales: L10n.supportedLocales,
    home: Scaffold(body: Center(child: child)),
  );

  group('FluidPageV2Block & trust verification (2.1)', () {
    test('парсинг v2, канонический payload и проверка Ed25519', () {
      final ev = v2Event();
      expect(isFluidPageEvent(ev), isTrue);
      expect(fluidPageSha256(ev), fullSha);
      expect(fluidPagePolicy(ev), FluidPagePolicy.browser);
      expect(fluidPageProtectContent(ev), isFalse);
      expect(fluidPageSummary(ev), 'Краткое описание лендинга');

      final block = FluidPageV2Block.fromEvent(ev)!;
      final verifier = _FakeVerifier(true);
      expect(
        verifyFluidPageV2Trust(
          block: block,
          eventSender: ev.senderId,
          eventRoomId: room.id,
          keys: const {'k1': 'pub-k1'},
          verifier: verifier,
        ),
        isTrue,
      );
      // Ключи в каноническом JSON идут строго по алфавиту (совпадает с Python).
      final decoded = Map<String, Object?>.from(
        jsonDecode(verifier.lastMessage!) as Map,
      );
      expect(decoded.keys.toList(), [
        'bot_id',
        'full_policy',
        'full_sha256',
        'full_size',
        'page_id',
        'preview_height',
        'preview_sha256',
        'preview_width',
        'protect_content',
        'room_id',
        'sender',
        'v',
      ]);

      // Чужой отправитель или чужая комната не проходят проверку.
      expect(
        verifyFluidPageV2Trust(
          block: block,
          eventSender: '@evil:example.invalid',
          eventRoomId: room.id,
          keys: const {'k1': 'pub-k1'},
          verifier: verifier,
        ),
        isFalse,
      );
      expect(
        verifyFluidPageV2Trust(
          block: block,
          eventSender: ev.senderId,
          eventRoomId: '!other:example.invalid',
          keys: const {'k1': 'pub-k1'},
          verifier: verifier,
        ),
        isFalse,
      );
    });

    test('loadFluidPageBytes допускает до 5 MiB для v2 и режет неверный sha256', () async {
      final ev = v2Event();
      final bytes = await loadFluidPageBytes(
        ev,
        download: (_) async => fullBytes,
      );
      expect(bytes, fullBytes);

      await expectLater(
        loadFluidPageBytes(
          ev,
          download: (_) async => Uint8List(kFluidPageV2MaxBytes + 1),
        ),
        throwsA(
          isA<FluidPageException>().having((e) => e.reason, 'reason', 'too-large'),
        ),
      );

      await expectLater(
        loadFluidPageBytes(
          ev,
          download: (_) async => Uint8List.fromList(utf8.encode('tampered')),
        ),
        throwsA(
          isA<FluidPageException>().having(
            (e) => e.reason,
            'reason',
            'sha256-mismatch',
          ),
        ),
      );
    });
  });

  group('FluidPageCard v2 (2.2)', () {
    testWidgets('v2 без preview_html рендерит нативную карточку без скачивания', (
      tester,
    ) async {
      var downloads = 0;
      FluidPageCard.debugLoadHtml = (_) async {
        downloads++;
        return fullHtml;
      };
      final ev = v2Event(preview: null);
      await tester.pumpWidget(
        wrap(FluidPageCard(event: ev, textColor: Colors.black)),
      );
      await tester.pumpAndSettle();

      expect(downloads, 0);
      expect(find.text('Лендинг Лизы'), findsOneWidget);
      expect(find.text('Краткое описание лендинга'), findsOneWidget);
      expect(find.byKey(const ValueKey('fluid-page-open-icon')), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('fluid-page-card')));
      await tester.pump();
      expect(MiniAppManager.instance.activeApp?.kind, MiniAppKind.html);
      expect(MiniAppManager.instance.activeApp?.pageEvent?.eventId, ev.eventId);
    });

    testWidgets('v2 с проверенным preview_html рендерит офлайн-превью и открывает по тапу', (
      tester,
    ) async {
      var downloads = 0;
      FluidPageCard.debugLoadHtml = (_) async {
        downloads++;
        return fullHtml;
      };
      FluidPageCard.debugVerifyV2Preview = (_, _) async => true;
      TgWidgetEngines.debugSupported = true;
      String? renderedDoc;
      void Function(String)? sendFromShim;
      TgWidgetEngineConfig? capturedConfig;
      TgWidgetEngines.debugBuilder = (config) {
        capturedConfig = config;
        renderedDoc = config.document;
        sendFromShim = config.onMessage;
        return const ColoredBox(
          key: ValueKey('fake-preview-engine'),
          color: Colors.purple,
        );
      };

      final ev = v2Event();
      await tester.pumpWidget(
        wrap(FluidPageCard(event: ev, textColor: Colors.black)),
      );
      await tester.pumpAndSettle();

      expect(downloads, 0);
      expect(find.byKey(const ValueKey('fake-preview-engine')), findsOneWidget);
      expect(capturedConfig?.interactive, isFalse);
      expect(renderedDoc, contains("default-src 'none'"));
      expect(renderedDoc, contains('Лендинг'));

      // Автоподстройка высоты по сообщению шима и потолок 320 px, чтобы превью влезало в экран.
      sendFromShim!(jsonEncode({'t': 'size', 'h': 260}));
      await tester.pump();
      expect(
        tester.getSize(find.byKey(const ValueKey('fluid-page-v2-preview-tap'))).height,
        260,
      );
      sendFromShim!(jsonEncode({'t': 'size', 'h': 580}));
      await tester.pump();
      expect(
        tester.getSize(find.byKey(const ValueKey('fluid-page-v2-preview-tap'))).height,
        320,
      );

      await tester.tap(find.byKey(const ValueKey('fluid-page-v2-preview-tap')));
      await tester.pump();
      expect(MiniAppManager.instance.activeApp?.kind, MiniAppKind.html);
      expect(MiniAppManager.instance.activeApp?.pageEvent?.eventId, ev.eventId);

      // Запасной хостовый сигнал активации iframe на Web тоже открывает полную страницу.
      MiniAppManager.instance.closeAll();
      capturedConfig!.onActivation();
      await tester.pump();
      expect(MiniAppManager.instance.activeApp?.kind, MiniAppKind.html);
    });

    testWidgets('v2 с непроверенной подписью откатывается в нативную карточку', (
      tester,
    ) async {
      FluidPageCard.debugVerifyV2Preview = (_, _) async => false;
      TgWidgetEngines.debugSupported = true;
      var engineBuilt = false;
      TgWidgetEngines.debugBuilder = (_) {
        engineBuilt = true;
        return const SizedBox.shrink();
      };

      await tester.pumpWidget(
        wrap(FluidPageCard(event: v2Event(), textColor: Colors.black)),
      );
      await tester.pumpAndSettle();

      expect(engineBuilt, isFalse);
      expect(find.byKey(const ValueKey('fluid-page-card')), findsOneWidget);
      expect(find.text('Лендинг Лизы'), findsOneWidget);
    });
  });

  group('FluidPageView v2 policy, Web sandbox & native chrome (2.3, 2.4)', () {
    test('Web sandbox для browser включает scripts/forms без allow-same-origin', () {
      final browserSandbox = fluidPageWebSandbox(FluidPagePolicy.browser);
      expect(browserSandbox, contains('allow-scripts'));
      expect(browserSandbox, contains('allow-forms'));
      expect(browserSandbox, contains('allow-popups'));
      expect(browserSandbox, isNot(contains('allow-same-origin')));

      final staticSandbox = fluidPageWebSandbox(FluidPagePolicy.static);
      expect(staticSandbox, isNot(contains('allow-scripts')));
      expect(staticSandbox, isNot(contains('allow-same-origin')));
    });

    test('WebView настройки browser включают JS/incognito и закрывают локальные файлы', () {
      final s = fluidPageWebViewSettings(policy: FluidPagePolicy.browser);
      expect(s.javaScriptEnabled, isTrue);
      expect(s.incognito, isTrue);
      expect(s.allowFileAccess, isFalse);
      expect(s.allowFileAccessFromFileURLs, isFalse);
      expect(s.allowUniversalAccessFromFileURLs, isFalse);
      expect(s.allowContentAccess, isFalse);
      expect(
        fluidPageNavigationAllowed('about:blank#pricing', policy: FluidPagePolicy.browser),
        isTrue,
      );
      expect(
        fluidPageNavigationAllowed('https://example.com', policy: FluidPagePolicy.browser),
        isFalse,
      );
    });

    test('fluidPageDocumentForEvent сохраняет исходный HTML для browser и оборачивает CSP для static', () {
      final browserDoc = fluidPageDocumentForEvent(v2Event(policy: 'browser'), fullHtml);
      expect(browserDoc, fullHtml);

      final staticDoc = fluidPageDocumentForEvent(v2Event(policy: 'static'), fullHtml);
      expect(staticDoc, contains('Content-Security-Policy'));
    });

    testWidgets('MiniAppWindowHeader показывает автора, скрывает кнопки экспорта и переносит protect_content', (
      tester,
    ) async {
      await tester.pumpWidget(
        wrap(
          MiniAppWindowHeader(
            title: 'Лендинг Лизы',
            subtitle: 'Лиза',
            attachTooltip: 'Прикрепить',
            closeTooltip: 'Закрыть',
            onClose: () {},
            onDragStart: () {},
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('fluid-page-author')), findsOneWidget);
      expect(find.byKey(const ValueKey('fluid-page-download')), findsNothing);
      expect(find.byKey(const ValueKey('fluid-page-open-browser')), findsNothing);

      // При protect_content конфиг окна переносит флаг и не отдаёт колбэки.
      MiniAppManager.instance.windowsSupported = true;
      MiniAppManager.instance.openPage(
        v2Event(protectContent: true),
        title: 'Защищённый',
        allowDetach: true,
      );
      final cfg = MiniAppWindowConfig.of(
        MiniAppManager.instance.detachedApps.single,
        null,
      );
      expect(cfg.pagePolicy, FluidPagePolicy.browser);
      expect(cfg.pageProtectContent, isTrue);
      final roundTrip = MiniAppWindowConfig.fromJson(
        Map<String, Object?>.from(jsonDecode(jsonEncode(cfg.toJson())) as Map),
      );
      expect(roundTrip.pagePolicy, FluidPagePolicy.browser);
      expect(roundTrip.pageProtectContent, isTrue);
      MiniAppManager.instance.windowsSupported = false;
    });
  });

  group('Совместимость подписи page_signed_bytes и адаптивный рендер (390px / 1280px)', () {
    // Контрольный вектор канонической подписи, полученный из liza-bot-api /sendPage.
    const siteBuilderFullHtml =
        '<!doctype html>\n'
        '<html lang="ru">\n'
        '<head>\n'
        '  <meta charset="utf-8">\n'
        '  <meta name="viewport" content="width=device-width,initial-scale=1">\n'
        '  <meta name="description" content="Лендинг тарифа Про с :root градиентами и формой заявки.">\n'
        '  <title>Тариф «Про» — Продамус</title>\n'
        '  <style>\n'
        '    :root {\n'
        '      --accent: #5b3df5;\n'
        '      --grad: linear-gradient(135deg, #5b3df5 0%, #00d4ff 100%);\n'
        '    }\n'
        '    body { margin: 0; font-family: system-ui, sans-serif; background: #0f1021; color: #fff; }\n'
        '    .hero { padding: 32px 20px; background: var(--grad); }\n'
        '    @media (max-width: 390px) { .hero { padding: 20px 14px; } }\n'
        '  </style>\n'
        '</head>\n'
        '<body>\n'
        '  <section class="hero">\n'
        '    <h1>Тариф «Про» — 2 990 ₽/мес</h1>\n'
        '    <p>Онлайн-оплата, чеки 54-ФЗ и встроенная аналитика.</p>\n'
        '    <form action="https://pay.prodamus.ru/apply" method="post">\n'
        '      <input type="email" name="email" placeholder="you@company.ru" required>\n'
        '      <button type="submit">Подключить</button>\n'
        '    </form>\n'
        '  </section>\n'
        '  <script>document.querySelector(\'form\').dataset.ready = \'1\';</script>\n'
        '</body>\n'
        '</html>';

    const siteBuilderPreviewHtml =
        '<!doctype html>\n'
        '<html><head><style>\n'
        'body{margin:0;padding:16px;background:linear-gradient(135deg,#5b3df5,#341f97);color:#fff;font-family:system-ui,sans-serif}\n'
        'h1{margin:0 0 6px;font-size:18px}p{margin:0;font-size:13px;opacity:.92}\n'
        '</style></head><body><h1>Тариф «Про»</h1><p>2 990 ₽/мес • оплата и чеки 54-ФЗ</p></body></html>';

    const pythonCanonicalWithPreviewB64 =
        'eyJib3RfaWQiOiJAbGl6YTpib3RzLmxpemEucnUiLCJmdWxsX3BvbGljeSI6ImJyb3dzZXIiLCJmdWxsX3NoYTI1NiI6ImEyMmNhNWVlNzg4MDE3OWMzZTQyMWFhMDhkYzAyMjdmNjhhZDM1YzU2NzdiN2RiZGMxMDQzNTg4NDAwMzgzM2IiLCJmdWxsX3NpemUiOjExODIsInBhZ2VfaWQiOiI4MTc3NDkzODMwMjgzMDM4ODU3IiwicHJldmlld19oZWlnaHQiOjAsInByZXZpZXdfc2hhMjU2IjoiZmRjYjU4MTM0YmQwNGExNmUyOGE3YjM4Y2FmODdjZGZkZjQ0NjEwNmQ3ODk5MDJmNGVkMTUzYWQzZjcyYmM5MiIsInByZXZpZXdfd2lkdGgiOjAsInByb3RlY3RfY29udGVudCI6ZmFsc2UsInJvb21faWQiOiIhdGFza19lMmU6bGl6YS5ydSIsInNlbmRlciI6IkBsaXphOmJvdHMubGl6YS5ydSIsInYiOjJ9';

    const pythonCanonicalNoPreviewB64 =
        'eyJib3RfaWQiOiJAbGl6YTpib3RzLmxpemEucnUiLCJmdWxsX3BvbGljeSI6ImJyb3dzZXIiLCJmdWxsX3NoYTI1NiI6ImEyMmNhNWVlNzg4MDE3OWMzZTQyMWFhMDhkYzAyMjdmNjhhZDM1YzU2NzdiN2RiZGMxMDQzNTg4NDAwMzgzM2IiLCJmdWxsX3NpemUiOjExODIsInBhZ2VfaWQiOiI3OTM3ODk2NTk4NzAzMzU2NzgxIiwicHJldmlld19oZWlnaHQiOjAsInByZXZpZXdfc2hhMjU2IjoiIiwicHJldmlld193aWR0aCI6MCwicHJvdGVjdF9jb250ZW50IjpmYWxzZSwicm9vbV9pZCI6IiFkbV9lMmU6bGl6YS5ydSIsInNlbmRlciI6IkBsaXphOmJvdHMubGl6YS5ydSIsInYiOjJ9';

    test('Dart signedPayload совпадает байт-в-байт с Python page_signed_bytes (с preview и без)', () {
      final evWithPreview = Event.fromJson({
        'type': 'm.room.message',
        'event_id': r'$e2e_a',
        'sender': '@liza:bots.liza.ru',
        'origin_server_ts': DateTime.now().millisecondsSinceEpoch,
        'room_id': '!task_e2e:liza.ru',
        'content': {
          'msgtype': 'm.file',
          'body': 'Тариф «Про» — Продамус',
          'filename': 'page.html',
          'info': {'mimetype': 'text/html', 'size': 1182},
          'url': 'mxc://liza.ru/page_1',
          'com.liza.page': {
            'v': 2,
            'page_id': '8177493830283038857',
            'bot_id': '@liza:bots.liza.ru',
            'sender': '@liza:bots.liza.ru',
            'room_id': '!task_e2e:liza.ru',
            'title': 'Тариф «Про» — Продамус',
            'summary': 'Лендинг тарифа Про с :root градиентами и формой заявки.',
            'protect_content': false,
            'full': {
              'sha256': 'a22ca5ee7880179c3e421aa08dc0227f68ad35c5677b7dbdc10435884003833b',
              'size': 1182,
              'mimetype': 'text/html',
              'policy': 'browser',
            },
            'preview': {'html': siteBuilderPreviewHtml, 'width': 0, 'height': 0},
            'kid': 'e2e-k1',
            'sig': '6sbZNxlT6PRklsUa+qhEMmfM1KBofXRy2E2SvA7wKkrX9YcRsHd8bLkrPrZz81aOOxmvX8VCgj4GQmOzJoOYCQ',
          },
        },
      }, room);
      final withPreview = FluidPageV2Block.fromEvent(evWithPreview);
      expect(withPreview, isNotNull);
      expect(
        base64Encode(utf8.encode(withPreview!.signedPayload())),
        pythonCanonicalWithPreviewB64,
      );

      final evWithoutPreview = Event.fromJson({
        'type': 'm.room.message',
        'event_id': r'$e2e_c2',
        'sender': '@liza:bots.liza.ru',
        'origin_server_ts': DateTime.now().millisecondsSinceEpoch,
        'room_id': '!dm_e2e:liza.ru',
        'content': {
          'msgtype': 'm.file',
          'body': 'Тариф «Про» — Продамус',
          'filename': 'page.html',
          'info': {'mimetype': 'text/html', 'size': 1182},
          'url': 'mxc://liza.ru/page_4',
          'com.liza.page': {
            'v': 2,
            'page_id': '7937896598703356781',
            'bot_id': '@liza:bots.liza.ru',
            'sender': '@liza:bots.liza.ru',
            'room_id': '!dm_e2e:liza.ru',
            'title': 'Тариф «Про» — Продамус',
            'summary': 'Лендинг тарифа Про с :root градиентами и формой заявки.',
            'protect_content': false,
            'full': {
              'sha256': 'a22ca5ee7880179c3e421aa08dc0227f68ad35c5677b7dbdc10435884003833b',
              'size': 1182,
              'mimetype': 'text/html',
              'policy': 'browser',
            },
            'kid': 'e2e-k1',
            'sig': '7od0JzKlFp0HE+9T4cinRwDpfSGI/PDeQm68SDyy0kQqpiMrOpKeTKjQaHdMMve5u1NmAvych03AsZRGdFZ/DA',
          },
        },
      }, room);
      final withoutPreview = FluidPageV2Block.fromEvent(evWithoutPreview);
      expect(withoutPreview, isNotNull);
      expect(
        base64Encode(utf8.encode(withoutPreview!.signedPayload())),
        pythonCanonicalNoPreviewB64,
      );

      // SHA-256 полного HTML site-builder (с :root, градиентами, form) совпадает с выданным Bot API.
      final siteFullBytes = Uint8List.fromList(utf8.encode(siteBuilderFullHtml));
      expect(siteFullBytes.length, 1182);
      expect(
        sha256.convert(siteFullBytes).toString(),
        withPreview.fullSha256,
      );
    });

    testWidgets('site-builder превью рендерится без overflow на desktop и 390px mobile и сохраняет full_html', (
      tester,
    ) async {
      FluidPageCard.debugVerifyV2Preview = (_, _) async => true;
      TgWidgetEngines.debugSupported = true;
      TgWidgetEngines.debugBuilder = (_) => Container(
            key: const ValueKey('e2e-preview-box'),
            color: const Color(0xFF5B3DF5),
          );

      final siteFullBytes = Uint8List.fromList(utf8.encode(siteBuilderFullHtml));
      final ev = v2Event(
        id: r'$e2e_sb',
        summary: 'Лендинг тарифа Про с :root градиентами и формой заявки.',
        preview: siteBuilderPreviewHtml,
        policy: 'browser',
        sha: sha256.convert(siteFullBytes).toString(),
      );

      // Mobile 390 px viewport
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      var downloads = 0;
      FluidPageCard.debugLoadHtml = (_) async {
        downloads++;
        return siteBuilderFullHtml;
      };

      await tester.pumpWidget(
        wrap(
          Align(
            alignment: Alignment.topLeft,
            child: FluidPageCard(event: ev, textColor: Colors.black),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(downloads, 0);
      expect(find.byKey(const ValueKey('e2e-preview-box')), findsOneWidget);

      // Desktop 1280 px viewport
      tester.view.physicalSize = const Size(1280, 800);
      await tester.pumpAndSettle();
      expect(downloads, 0);
      expect(find.byKey(const ValueKey('e2e-preview-box')), findsOneWidget);

      // Ленивая загрузка + SHA-256 проверка для нативного скачивания .html сохраняет исходник целиком.
      final verifiedBytes = await loadFluidPageBytes(
        ev,
        download: (_) async {
          downloads++;
          return siteFullBytes;
        },
      );
      expect(downloads, 1);
      final decoded = utf8.decode(verifiedBytes);
      expect(decoded, siteBuilderFullHtml);
      expect(decoded, contains('--grad: linear-gradient'));
      expect(decoded, contains('<form action="https://pay.prodamus.ru/apply"'));
    });
  });
}

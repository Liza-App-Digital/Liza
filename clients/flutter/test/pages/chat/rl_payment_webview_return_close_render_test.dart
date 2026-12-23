// ignore_for_file: depend_on_referenced_packages
// ledger:RL-payment-webview-return-close
// guard.render:real-widget — настоящий ExternalLinkWebView поверх экрана;
// подменена только платформа flutter_inappwebview.
import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_inappwebview_platform_interface/flutter_inappwebview_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:liza/pages/chat/external_link_web_view.dart';

/// Колбэки навигации последнего построенного webview — ими «ходит» страница.
PlatformInAppWebViewWidgetCreationParams? _webView;

class _FakePlatform extends InAppWebViewPlatform {
  @override
  PlatformInAppWebViewWidget createPlatformInAppWebViewWidget(
    PlatformInAppWebViewWidgetCreationParams params,
  ) => _FakeWebViewWidget(params);
}

class _FakeWebViewWidget extends PlatformInAppWebViewWidget {
  _FakeWebViewWidget(super.params) : super.implementation();

  @override
  Widget build(BuildContext context) {
    _webView = params;
    return const Center(child: Text('страница в webview'));
  }

  @override
  T controllerFromPlatform<T>(PlatformInAppWebViewController controller) =>
      params.controllerFromPlatform!(controller) as T;

  @override
  void dispose() {}
}

class _FakeController extends PlatformInAppWebViewController {
  _FakeController()
    : super.implementation(
        const PlatformInAppWebViewControllerCreationParams(id: 1),
      );
}

const _chat = 'Чат с ботом';
const _root = 'Список чатов';
const _form = 'https://mariconsult.payform.ru/?order_id=1';

Future<NavigationActionPolicy?> _navigate(String url) async {
  final params = _webView!;
  final controller = params.controllerFromPlatform!(_FakeController());
  return await params.shouldOverrideUrlLoading!(
    controller,
    NavigationAction(
      request: URLRequest(url: WebUri(url)),
      isForMainFrame: true,
    ),
  );
}

/// Корень → экран чата → webview: второй лишний pop был бы виден как уход из чата.
Future<void> _openFromChat(
  WidgetTester tester, {
  bool closeOnPaymentReturn = true,
}) async {
  _webView = null;
  await tester.pumpWidget(const SizedBox());
  await tester.pumpWidget(
    MaterialApp(
      home: Builder(
        builder: (context) => TextButton(
          onPressed: () => Navigator.of(context).push(
            MaterialPageRoute<void>(
              builder: (_) => Scaffold(
                body: Builder(
                  builder: (context) => TextButton(
                    onPressed: () => ExternalLinkWebView.open(
                      context: context,
                      url: _form,
                      closeOnPaymentReturn: closeOnPaymentReturn,
                    ),
                    child: const Text(_chat),
                  ),
                ),
              ),
            ),
          ),
          child: const Text(_root),
        ),
      ),
    ),
  );
  await tester.tap(find.text(_root));
  await tester.pumpAndSettle();
  await tester.tap(find.text(_chat));
  await tester.pumpAndSettle();
  expect(find.text('страница в webview'), findsOneWidget);
}

void _expectClosed(String url) {
  expect(
    find.byType(ExternalLinkWebView),
    findsNothing,
    reason: 'окно оплаты обязано закрыться: $url',
  );
  expect(find.text(_chat), findsOneWidget, reason: 'виден прежний чат: $url');
}

void _expectOpen(String url) {
  expect(
    find.text('страница в webview'),
    findsOneWidget,
    reason: 'окно оплаты НЕ должно закрываться: $url',
  );
  expect(find.text(_chat), findsNothing, reason: url);
}

Future<void> _closesOn(WidgetTester tester, List<String> urls) async {
  for (final url in urls) {
    await _openFromChat(tester);
    final policy = await _navigate(url);
    await tester.pumpAndSettle();
    expect(
      policy,
      NavigationActionPolicy.CANCEL,
      reason: 'SPA магазина («Liza Wall») грузиться не должна: $url',
    );
    _expectClosed(url);
  }
}

Future<void> _staysOn(
  WidgetTester tester,
  List<String> urls, {
  NavigationActionPolicy policy = NavigationActionPolicy.ALLOW,
}) async {
  await _openFromChat(tester);
  for (final url in urls) {
    expect(await _navigate(url), policy, reason: url);
    await tester.pumpAndSettle();
    _expectOpen(url);
  }
}

const _hosts = ['store.liza.laba.prodamus.tech', 'store.app.tech.liza.ru'];

void main() {
  setUpAll(() => InAppWebViewPlatform.instance = _FakePlatform());

  testWidgets(
    'возврат urlSuccess закрывает окно — AC:RL-payment-webview-return-close/1',
    (tester) async {
      await _closesOn(tester, [
        'https://store.app.tech.liza.ru/payment/success',
        'https://store.app.tech.liza.ru/payment/success?order=7#done',
      ]);
    },
  );

  testWidgets(
    'отмена urlReturn закрывает окно — AC:RL-payment-webview-return-close/2',
    (tester) async {
      await _closesOn(tester, [
        'https://store.app.tech.liza.ru/payment/return',
      ]);
    },
  );

  testWidgets('форма, 3DS и корень магазина остаются в окне — '
      'AC:RL-payment-webview-return-close/3', (tester) async {
    await _staysOn(tester, [
      _form,
      'https://3ds.bank.example/acs',
      'https://store.app.tech.liza.ru/',
    ]);
  });

  testWidgets('тот же путь на чужом хосте окно не закрывает — '
      'AC:RL-payment-webview-return-close/5', (tester) async {
    await _staysOn(tester, [
      'https://evil.com/payment/success',
      'https://payform.ru/payment/return',
      'https://evil-liza.prodamus.tech/payment/success',
    ]);
  });

  testWidgets('оба хоста стора × оба пути × все хвосты закрывают — '
      'AC:RL-payment-webview-return-close/6', (tester) async {
    await _closesOn(tester, [
      for (final host in _hosts)
        for (final path in ['/payment/success', '/payment/return'])
          for (final tail in ['', '/', '?x=1', '#payment_result=ok'])
            'https://$host$path$tail',
    ]);
  });

  testWidgets('соседи по зоне и http не закрывают окно — '
      'AC:RL-payment-webview-return-close/7', (tester) async {
    await _staysOn(tester, [
      for (final host in [
        'x.store.app.tech.liza.ru',
        'x.apps.liza.laba.prodamus.tech',
        'dev.liza.laba.prodamus.tech',
        'auth.tech.liza.ru',
        'tech.liza.ru',
        'store.app.tech.liza.ru.evil.com',
        'store.liza.laba.prodamus.tech.evil.com',
      ])
        'https://$host/payment/success',
    ]);
    // http режется целиком: страница не грузится, но окно остаётся.
    await _staysOn(tester, [
      for (final host in _hosts) 'http://$host/payment/success',
    ], policy: NavigationActionPolicy.CANCEL);
  });

  testWidgets('похожие пути на хостах стора окно не закрывают — '
      'AC:RL-payment-webview-return-close/8', (tester) async {
    await _staysOn(tester, [
      for (final host in _hosts)
        for (final path in [
          '/payment',
          '/payment/',
          '/payment/successX',
          '/payment/success/extra',
          '/api/payment/webhook',
        ])
          'https://$host$path',
    ]);
  });

  testWidgets('двойной редирект возврата не выкидывает из чата', (
    tester,
  ) async {
    await _openFromChat(tester);
    final url = 'https://${_hosts.last}/payment/success';
    await _navigate(url);
    await _navigate(url);
    await tester.pumpAndSettle();
    _expectClosed(url);
  });

  testWidgets('без closeOnPaymentReturn окно на возврате остаётся', (
    tester,
  ) async {
    await _openFromChat(tester, closeOnPaymentReturn: false);
    final url = 'https://${_hosts.last}/payment/success';
    expect(await _navigate(url), NavigationActionPolicy.ALLOW);
    await tester.pumpAndSettle();
    _expectOpen(url);
  });
}

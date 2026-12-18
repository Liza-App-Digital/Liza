import 'dart:async';
import 'dart:convert';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:pf2_recurrent_flutter/pf2_recurrent_flutter.dart';
import 'package:qr_flutter/qr_flutter.dart';

import 'snapshot_fixture.dart';

void main() {
  Future<CheckoutController> mount(
      WidgetTester tester,
      Future<http.Response> Function(http.Request) handler,
      Widget Function(CheckoutController) widget) async {
    final api = MerchantCheckoutClient(
        baseUri: Uri.parse('https://merchant.test'),
        accessToken: () async => 'session',
        client: MockClient(handler));
    final controller =
        CheckoutController(api: api, orderRef: orderRef, maxPollAttempts: 0);
    addTearDown(api.close);
    addTearDown(controller.dispose);
    await controller.refresh();
    await tester
        .pumpWidget(MaterialApp(home: Scaffold(body: widget(controller))));
    return controller;
  }

  http.Response response(Map<String, Object?> order) =>
      http.Response(jsonEncode(order), 200);

  testWidgets(
      'charge explicitly confirms the current amount and rejects double taps',
      (tester) async {
    final charge = Completer<http.Response>();
    var sends = 0;
    final controller = await mount(tester, (req) async {
      if (req.method == 'GET') return response(snapshot(binding: 'active'));
      sends++;
      return charge.future;
    }, (c) => Pf2ChargeButton(controller: c));
    final pay = find.text('Списать 123,45 ₽');
    await tester.tap(pay);
    await tester.pumpAndSettle();
    expect(find.text('Списать 123,45 ₽ с привязанного счёта?'), findsOneWidget);
    await tester.tap(find.text('Отмена'));
    await tester.pumpAndSettle();
    expect(sends, 0);
    final payPoint = tester.getCenter(pay);
    await tester.tapAt(payPoint);
    await tester.tapAt(payPoint);
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);
    await tester.tap(find.text('Подтвердить'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    expect(tester.widget<FilledButton>(find.byType(FilledButton)).onPressed,
        isNull);
    expect(sends, 1);
    charge.complete(response(snapshot(binding: 'active', charge: 'failed')));
    await tester.pumpAndSettle();
    expect(controller.snapshot?.chargeStatus, ChargeStatus.failed);
    expect(controller.canCharge, isFalse);
  });

  testWidgets('a changed price invalidates an open confirmation',
      (tester) async {
    var amount = 12345;
    final requests = <String>[];
    final controller = await mount(tester, (req) async {
      requests.add(req.method);
      return response(snapshot(binding: 'active')..['amountMinor'] = amount);
    }, (c) => Pf2ChargeButton(controller: c));
    await tester.tap(find.text('Списать 123,45 ₽'));
    await tester.pumpAndSettle();
    amount = 200;
    await controller.refresh();
    await tester.tap(find.text('Подтвердить'));
    await tester.pumpAndSettle();
    expect(requests, ['GET', 'GET']);
    expect(find.text('Списать 2,00 ₽'), findsOneWidget);
  });

  testWidgets(
      'revoke keeps pending charge readable and disables further charges',
      (tester) async {
    var revoked = false;
    final requests = <String>[];
    final controller = await mount(tester, (req) async {
      requests.add('${req.method} ${req.url.path}');
      if (req.method == 'POST') revoked = true;
      return response(
          snapshot(binding: revoked ? 'revoked' : 'active', charge: 'pending'));
    },
        (c) => Column(children: [
              Pf2RevokeBindingButton(controller: c),
              Pf2CheckoutStatus(controller: c),
              Pf2RefreshButton(controller: c)
            ]));
    await tester.tap(find.text('Отвязать счёт'));
    await tester.pumpAndSettle();
    expect(requests, ['GET /checkout/$orderRef']);
    await tester.tap(find.text('Отвязать'));
    await tester.pumpAndSettle();
    expect(find.text('Привязка СБП · Отозвана'), findsOneWidget);
    expect(find.text('Оплата · В обработке'), findsOneWidget);
    expect(controller.canCharge, isFalse);
    await tester.tap(find.text('Проверить статус'));
    await tester.pumpAndSettle();
    expect(requests, [
      'GET /checkout/$orderRef',
      'POST /checkout/$orderRef/revoke',
      'GET /checkout/$orderRef'
    ]);
  });

  testWidgets(
      'bank selection uses only the universal URL even if Sber returns a deep link',
      (tester) async {
    const deepLink = 'sberpay://invoicing/v2?example=1';
    final opened = <String>[];
    var linkAvailable = false;
    final controller = await mount(tester, (req) async {
      final order =
          snapshot(binding: 'pending', url: linkAvailable ? bankUrl : null);
      order['bindingDeepLink'] = deepLink;
      return response(order);
    },
        (c) => Column(children: [
              Pf2CheckoutStatus(controller: c),
              Pf2BindingQr(controller: c),
              Pf2RefreshButton(controller: c),
              Pf2OpenBankButton(
                  controller: c,
                  openBankUrl: (uri) async {
                    opened.add(uri.toString());
                    return false;
                  })
            ]));
    expect(find.byType(QrImageView), findsNothing);
    expect(controller.bankUrl, isNull);
    expect(find.textContaining('Ссылка банка пока недоступна'), findsOneWidget);
    linkAvailable = true;
    await tester.tap(find.text('Проверить статус'));
    await tester.pumpAndSettle();
    expect(controller.qrUrl, Uri.parse(bankUrl));
    await tester.tap(find.text('Выбрать банк'));
    await tester.pumpAndSettle();
    expect(opened, [bankUrl]);
    expect(find.textContaining('Не удалось открыть список банков'),
        findsOneWidget);
    expect(controller.snapshot?.bindingStatus, BindingStatus.pending);
    expect(controller.canCharge, isFalse);
  });
  testWidgets('a rejected bank selection keeps the mobile retry free of QR',
      (tester) async {
    const id = 'AR50803R2RH0LJ2A9RTU038L6NT5RU1M';
    final order = snapshot(binding: 'pending', url: 'https://sub.nspk.ru/$id')
      ..['bindingBankOptions'] = [
        {'name': 'Demo Bank', 'url': 'bank100000000111://sub.nspk.ru/$id'},
      ];
    await mount(
        tester,
        (_) async => response(order),
        (c) =>
            Pf2OpenBankButton(controller: c, openBankUrl: (_) async => false));
    await tester.tap(find.text('Выбрать банк'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Demo Bank'));
    await tester.pumpAndSettle();
    expect(
        find.textContaining('Не удалось открыть приложение'), findsOneWidget);
    expect(find.textContaining('QR'), findsNothing);
    expect(find.byType(Pf2BindingQr), findsNothing);
  },
      variant: const TargetPlatformVariant(
          {TargetPlatform.android, TargetPlatform.iOS}));

  testWidgets('a saved binding intent can be recovered once on request',
      (tester) async {
    final calls = <String>[];
    final api = MerchantCheckoutClient(
      baseUri: Uri.parse('https://merchant.test'),
      accessToken: () async => 'session',
      client: MockClient((request) async {
        calls.add(request.method);
        if (request.method == 'POST') return http.Response('', 503);
        return response(snapshot(binding: 'unknown', actions: ['binding']));
      }),
    );
    addTearDown(api.close);
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(body: Pf2CheckoutView(api: api, orderRef: orderRef))));
    await tester.pumpAndSettle();
    final recover = find.text('Добавить счёт СБП');
    expect(calls, ['GET']);
    await tester.tap(recover);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Закрыть'));
    await tester.pumpAndSettle();
    await tester.tap(recover);
    await tester.pumpAndSettle();
    expect(calls, ['GET', 'POST', 'GET', 'GET']);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}

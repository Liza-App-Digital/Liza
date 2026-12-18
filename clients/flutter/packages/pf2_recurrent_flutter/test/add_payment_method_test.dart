import 'dart:convert';

import 'package:flutter/foundation.dart';
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:pf2_recurrent_flutter/pf2_recurrent_flutter.dart';
import 'package:qr_flutter/qr_flutter.dart';

import 'snapshot_fixture.dart';

void main() {
  const link = 'https://bank.test/binding';
  late MerchantCheckoutClient client;
  late List<String> requests;
  late bool pending;

  setUp(() {
    requests = [];
    pending = false;
    client = MerchantCheckoutClient(
      baseUri: Uri.parse('https://merchant.test'),
      accessToken: () async => 'session',
      client: MockClient((request) async {
        requests.add('${request.method} ${request.url.path}');
        if (request.method == 'POST') pending = true;
        return http.Response(
          jsonEncode(snapshot(
            binding: pending ? 'pending' : null,
            url: pending ? link : null,
          )),
          200,
        );
      }),
    );
  });
  tearDown(() => client.close());

  Future<void> open(WidgetTester tester) async {
    await tester.tap(find.text('Добавить способ'));
    await tester.pumpAndSettle();
  }

  testWidgets('отмена выбора не создаёт привязку', (tester) async {
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Pf2AddPaymentMethodButton(api: client, orderRef: orderRef),
      ),
    ));
    await open(tester);
    expect(find.byType(AlertDialog), findsOneWidget);
    expect(find.text('Добавить способ оплаты'), findsOneWidget);
    expect(find.text('Счёт СБП'), findsOneWidget);
    expect(find.text('Банковская карта'), findsOneWidget);
    await tester.tap(find.byIcon(Icons.close));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(requests, isEmpty);
  }, variant: const TargetPlatformVariant({TargetPlatform.macOS}));

  testWidgets('СБП открывает QR и при повторе продолжает попытку',
      (tester) async {
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Pf2AddPaymentMethodButton(api: client, orderRef: orderRef),
      ),
    ));
    for (var i = 0; i < 2; i++) {
      await open(tester);
      await tester.tap(find.text('Счёт СБП'));
      await tester.pumpAndSettle();
      expect(find.text('Добавить способ оплаты'), findsNothing);
      expect(find.byType(QrImageView), findsOneWidget);
      await tester.tap(find.text('Закрыть'));
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
    }
    const path = '/checkout/$orderRef/binding-attempt/sbp';
    expect(requests, ['GET $path', 'POST $path', 'GET $path']);
  }, variant: const TargetPlatformVariant({TargetPlatform.macOS}));

  testWidgets('preferQr selects the binding layout across platforms',
      (tester) async {
    final desktopDialog = defaultTargetPlatform == TargetPlatform.android;
    final opened = <Uri>[];
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Pf2AddPaymentMethodButton(
          api: client,
          orderRef: orderRef,
          preferQr: desktopDialog,
          openBankUrl: (url) async {
            opened.add(url);
            return true;
          },
        ),
      ),
    ));
    await open(tester);
    await tester.tap(find.text('Счёт СБП'));
    await tester.pumpAndSettle();
    expect(opened, isEmpty);
    if (desktopDialog) {
      expect(find.byType(AlertDialog), findsOneWidget);
      expect(find.byType(Pf2BindingQr), findsOneWidget);
    } else {
      expect(find.byType(BottomSheet), findsOneWidget);
      expect(find.text('Выбрать банк'), findsOneWidget);
      expect(find.textContaining('QR'), findsNothing);
      expect(find.byType(Pf2BindingQr), findsNothing);
    }
    await tester.tap(find.text('Закрыть'));
    await tester.pumpAndSettle();
  },
      variant: const TargetPlatformVariant(
          {TargetPlatform.android, TargetPlatform.macOS}));

  testWidgets('публичный вызов открывает привязку карты по выбранному типу',
      (tester) async {
    final opened = <Uri>[];
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Builder(builder: (context) {
          return TextButton(
            onPressed: () => showPf2AddPaymentMethodDialog(
              context,
              api: client,
              orderRef: orderRef,
              methods: const {SavedPaymentMethodType.card},
              openBankUrl: (uri) async {
                opened.add(uri);
                return true;
              },
            ),
            child: const Text('Добавить способ'),
          );
        }),
      ),
    ));
    await open(tester);
    expect(find.byType(BottomSheet), findsOneWidget);
    expect(find.text('Счёт СБП'), findsNothing);
    await tester.tap(find.text('Банковская карта'));
    await tester.pumpAndSettle();
    expect(find.text('Добавить способ оплаты'), findsNothing);
    expect(find.byType(QrImageView), findsNothing);
    await tester.tap(find.text('Открыть форму'));
    expect(opened, [Uri.parse(link)]);
    const path = '/checkout/$orderRef/binding-attempt/card';
    expect(requests, ['GET $path', 'POST $path']);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Закрыть'));
    await tester.pumpAndSettle();
  },
      variant:
          const TargetPlatformVariant({TargetPlatform.android, TargetPlatform.iOS}));
}

import 'dart:convert';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:pf2_recurrent_flutter/pf2_recurrent_flutter.dart';

import '../example/checkout_block.dart';
import '../example/individual_button.dart';
import 'snapshot_fixture.dart';

void main() {
  testWidgets(
      'standalone example reads first and delivers the link to the host',
      (tester) async {
    final requests = <http.Request>[];
    final api = MerchantCheckoutClient(
      baseUri: Uri.parse('http://127.0.0.1:8765'),
      allowInsecureLocalhost: true,
      accessToken: () async => 'demo-customer-token',
      client: MockClient((request) async {
        requests.add(request);
        final order = request.method == 'POST'
            ? snapshot(binding: 'pending', url: bankUrl)
            : snapshot();
        return http.Response(jsonEncode(order), 200);
      }),
    );
    addTearDown(api.close);
    final states = <CheckoutSnapshot>[];
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: IndividualBindingExample(
                api: api, orderRef: orderRef, onOrder: states.add))));
    await tester.pumpAndSettle();
    expect(requests.map((r) => r.method), ['GET']);
    await tester.tap(find.text('Добавить счёт СБП'));
    await tester.pumpAndSettle();
    expect(requests.map((r) => '${r.method} ${r.url.path}'),
        ['GET /checkout/$orderRef', 'POST /checkout/$orderRef/binding']);
    expect(requests.map((r) => r.headers['Authorization']),
        everyElement('Bearer demo-customer-token'));
    expect(states.last.bindingUrl, Uri.parse(bankUrl));
    expect(find.byType(BottomSheet), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
      'checkout block example restores the specified order after restart',
      (tester) async {
    final calls = <String>[];
    var serverCharge = 'pending';
    final api = MerchantCheckoutClient(
      baseUri: Uri.parse('https://merchant.test'),
      accessToken: () async => 'test-session',
      client: MockClient((request) async {
        calls.add('${request.method} ${request.url.path}');
        return http.Response(
            jsonEncode(snapshot(binding: 'active', charge: serverCharge)), 200);
      }),
    );
    addTearDown(api.close);
    Widget screen() => MaterialApp(
        home: Scaffold(
            body: CheckoutBlockExample(api: api, savedOrderRef: orderRef)));
    await tester.pumpWidget(screen());
    await tester.pumpAndSettle();
    expect(find.text('Оплата · В обработке'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    serverCharge = 'succeeded';
    await tester.pumpWidget(screen());
    await tester.pumpAndSettle();
    expect(find.text('Оплачено'), findsOneWidget);
    expect(calls, ['GET /checkout/$orderRef', 'GET /checkout/$orderRef']);
  });
}

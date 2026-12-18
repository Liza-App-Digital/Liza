import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:pf2_recurrent_flutter/pf2_recurrent_flutter.dart';

import 'snapshot_fixture.dart';

void main() {
  test('stage bank options use an explicit trusted subscription host', () {
    const stage = 'sub-stage.example.test';
    const qr = 'AR50803R2RH0LJ2A9RTU038L6NT5RU1M';
    final data = snapshot(binding: 'pending', url: 'https://$stage/$qr?type=03')
      ..['bindingBankOptions'] = [
        {'name': 'Demo', 'url': 'bank100000000273://$stage/$qr?type=03'},
        {
          'name': 'Wrong host',
          'url': 'bank100000000273://sub.nspk.ru/$qr?type=03'
        },
      ];
    expect(CheckoutSnapshot.fromJson(data).bindingBankOptions, isEmpty);
    final configured =
        CheckoutSnapshot.fromJson(data, nspkSubscriptionHosts: {stage});
    expect(configured.hasNspkBindingUrl, isTrue);
    expect(configured.bindingBankOptions.single.name, 'Demo');
  });

  test('closing the adapter leaves the shared HTTP client open', () async {
    final transport = _SharedClient();
    addTearDown(transport.close);
    final client = MerchantCheckoutClient(
      baseUri: Uri.parse('https://merchant.test'),
      accessToken: () async => 'session',
      client: transport,
    );
    client.close();
    expect(transport.closed, isFalse);
    expect((await client.getCheckout(orderRef)).orderRef, orderRef);
  });

  test('uses the merchant routes and retrieves the app token per request',
      () async {
    final requests = <http.Request>[];
    var tokens = 0;
    const ref = 'ab/заказ 1?#';
    final api = MerchantCheckoutClient(
      baseUri: Uri.parse('https://merchant.test/mobile/v1/'),
      accessToken: () async => 'session-${++tokens}',
      client: MockClient((request) async {
        requests.add(request);
        return http.Response.bytes(
            utf8.encode(jsonEncode(snapshot(ref: ref))), 200);
      }),
    );
    addTearDown(api.close);

    await api.getCheckout(ref);
    await api.createBinding(ref);
    await api.charge(ref);
    await api.revokeBinding(ref);

    expect(requests.map((r) => r.method), ['GET', 'POST', 'POST', 'POST']);
    expect(requests.map((r) => r.url.pathSegments), [
      ['mobile', 'v1', 'checkout', ref],
      ['mobile', 'v1', 'checkout', ref, 'binding'],
      ['mobile', 'v1', 'checkout', ref, 'charge'],
      ['mobile', 'v1', 'checkout', ref, 'revoke'],
    ]);
    expect(requests.map((r) => r.headers['authorization']), [
      'Bearer session-1',
      'Bearer session-2',
      'Bearer session-3',
      'Bearer session-4',
    ]);
    expect(requests.every((r) => r.bodyBytes.isEmpty), isTrue);
  });

  test('requires HTTPS except explicitly configured emulator addresses', () {
    MerchantCheckoutClient client(String uri, {bool allowLocal = false}) =>
        MerchantCheckoutClient(
          baseUri: Uri.parse(uri),
          accessToken: () async => 'session',
          allowInsecureLocalhost: allowLocal,
          client: MockClient((_) async => http.Response('', 200)),
        );

    expect(() => client('http://127.0.0.1:8000'), throwsArgumentError);
    expect(() => client('http://192.168.0.50', allowLocal: true),
        throwsArgumentError);
    expect(
        () => client('https://user:secret@merchant.test'), throwsArgumentError);
    expect(() => client('https://merchant.test/api?x=1'), throwsArgumentError);
    for (final uri in ['localhost', '127.0.0.1', '[::1]', '10.0.2.2']) {
      client('http://$uri:8000', allowLocal: true).close();
    }
  });

  test('rejects redirects and suppresses response details in exceptions',
      () async {
    final api = MerchantCheckoutClient(
      baseUri: Uri.parse('https://merchant.test'),
      accessToken: () async => 'session',
      client: MockClient((request) async {
        expect(request.followRedirects, isFalse);
        return http.Response('private-data', 302, headers: {
          'location': 'https://other.test',
        });
      }),
    );
    addTearDown(api.close);
    try {
      await api.charge(orderRef);
      fail('Redirect must fail');
    } on MerchantCheckoutException catch (error) {
      expect(error.statusCode, 302);
      expect(error.toString(), isNot(contains('private-data')));
    }
  });

  test('requires all fields and verifies the returned order reference',
      () async {
    final responses = [
      snapshot(ref: 'other-order'),
      snapshot()..remove('chargeStatus'),
      snapshot()..remove('allowedActions'),
      snapshot()..['amountMinor'] = 0,
      snapshot()..['currency'] = 'USD',
    ];
    final api = MerchantCheckoutClient(
      baseUri: Uri.parse('https://merchant.test'),
      accessToken: () async => 'session',
      client: MockClient(
          (_) async => http.Response(jsonEncode(responses.removeAt(0)), 200)),
    );
    addTearDown(api.close);
    final responseCount = responses.length;
    for (var i = 0; i < responseCount; i++) {
      await expectLater(
          api.getCheckout(orderRef), throwsA(isA<MerchantCheckoutException>()));
    }
  });

  test('distinguishes unknown statuses from absent operations', () async {
    final api = MerchantCheckoutClient(
      baseUri: Uri.parse('https://merchant.test'),
      accessToken: () async => 'session',
      client: MockClient((_) async => http.Response(
          jsonEncode(snapshot(binding: 'new_binding', charge: 'new_charge')),
          200)),
    );
    addTearDown(api.close);

    final result = await api.getCheckout(orderRef);
    expect(result.bindingStatus, BindingStatus.unknown);
    expect(result.chargeStatus, ChargeStatus.unknown);
  });

  test('suppresses unsafe bank links', () async {
    final urls = [
      'javascript:alert(1)',
      'http://127.0.0.1/bank',
      'https://user@fake.test/bank',
      '//fake.test/bank',
      'https://bank.test/pay?operation=1',
    ];
    final api = MerchantCheckoutClient(
      baseUri: Uri.parse('https://merchant.test'),
      accessToken: () async => 'session',
      client: MockClient((_) async => http.Response(
          jsonEncode(snapshot(binding: 'pending', url: urls.removeAt(0))),
          200)),
    );
    addTearDown(api.close);

    for (var i = 0; i < 4; i++) {
      expect((await api.getCheckout(orderRef)).bindingUrl, isNull);
    }
    expect((await api.getCheckout(orderRef)).bindingUrl,
        Uri.parse('https://bank.test/pay?operation=1'));
  });
  test(
      'allows HTTP bank links only on the explicitly configured simulator origin',
      () async {
    const origin = 'http://127.0.0.1:8765';
    final urls = [
      '$origin/demo-bank/test',
      'http://localhost:8765/demo-bank/test',
      'http://127.0.0.1:8766/demo-bank/test',
      'http://different.test/demo-bank/test',
    ];
    final api = MerchantCheckoutClient(
        baseUri: Uri.parse(origin),
        allowInsecureLocalhost: true,
        accessToken: () async => 'session',
        client: MockClient((_) async => http.Response(
            jsonEncode(snapshot(binding: 'pending', url: urls.removeAt(0))),
            200)));
    addTearDown(api.close);
    expect((await api.getCheckout(orderRef)).bindingUrl?.origin, origin);
    while (urls.isNotEmpty) {
      expect((await api.getCheckout(orderRef)).bindingUrl, isNull);
    }
  });
}

class _SharedClient extends MockClient {
  _SharedClient()
      : super((_) async => http.Response(jsonEncode(snapshot()), 200));
  bool closed = false;
  @override
  void close() {
    closed = true;
    super.close();
  }
}

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:pf2_recurrent_flutter/pf2_recurrent_flutter.dart';

void main() {
  final address = Platform.environment['PF2_SIGNED_CHECKOUT_TEST_ORIGIN'];
  test('Flutter binds, charges, reads and revokes through the merchant backend',
      () async {
    final baseUri = Uri.parse(address!);
    expect(baseUri.scheme, 'http');
    expect(baseUri.host, '127.0.0.1');

    final api = MerchantCheckoutClient(
      baseUri: baseUri,
      accessToken: () async => 'demo-customer-token',
      allowInsecureLocalhost: true,
    );
    addTearDown(api.close);

    const order = 'demo-001';
    expect(await api.getSavedPaymentMethods(), isEmpty);
    final binding = await api.createBinding(order);
    expect(binding.bindingStatus, BindingStatus.pending);
    expect(binding.paymentMethodDisplay, isNull);
    expect(await api.getSavedPaymentMethods(), isEmpty);
    final confirmUri = binding.bindingUrl!;
    expect(confirmUri.origin, baseUri.origin);
    expect(confirmUri.path, startsWith('/demo-bank/'));
    expect((await http.post(confirmUri)).statusCode, 200);

    final active = await api.getCheckout(order);
    expect(active.bindingStatus, BindingStatus.active);
    expect(active.paymentMethodDisplay?.label, 'СБП Демо Банк, •••• 98-83');
    final saved = await api.getSavedPaymentMethods();
    expect(saved.single.display.label, 'СБП Демо Банк, •••• 98-83');
    expect(active.amountMinor, 1000);

    final accepted = await api.charge(order);
    expect(accepted.orderRef, order);
    expect(accepted.chargeStatus, ChargeStatus.pending);
    final paid = await api.getCheckout(order);
    expect(paid.orderRef, order);
    expect(paid.chargeStatus, ChargeStatus.succeeded);

    final revoked = await api.revokeBinding('demo-002');
    expect(revoked.bindingStatus, BindingStatus.revoked);
    expect(revoked.paymentMethodDisplay, isNull);
    expect(await api.getSavedPaymentMethods(), isEmpty);
    final afterRevoke = await api.getCheckout(order);
    expect(afterRevoke.bindingStatus, BindingStatus.revoked);
    expect(afterRevoke.chargeStatus, ChargeStatus.succeeded);
  },
      skip: address == null
          ? 'Start the loopback checkout example on a fresh database'
          : false);
}

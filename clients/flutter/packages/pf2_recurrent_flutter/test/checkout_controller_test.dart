import 'dart:async';
import 'dart:convert';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:pf2_recurrent_flutter/pf2_recurrent_flutter.dart';

import 'snapshot_fixture.dart';

void main() {
  MerchantCheckoutClient mockApi(
      Future<http.Response> Function(http.Request) handler) {
    final api = MerchantCheckoutClient(
      baseUri: Uri.parse('https://merchant.test'),
      accessToken: () async => 'session',
      client: MockClient(handler),
    );
    addTearDown(api.close);
    return api;
  }

  CheckoutController controller(
    Future<http.Response> Function(http.Request) handler, {
    int maxPollAttempts = 0,
  }) {
    final control = CheckoutController(
      api: mockApi(handler),
      orderRef: orderRef,
      maxPollAttempts: maxPollAttempts,
    );
    addTearDown(control.dispose);
    return control;
  }

  http.Response response(Map<String, Object?> data) =>
      http.Response(jsonEncode(data), 200);

  testWidgets('binding slows after 60 polls, stops at 240 and reads on resume',
      (tester) async {
    final requests = <String>[];
    var status = 'pending';
    final api = mockApi((request) async {
      requests.add(request.method);
      return response(snapshot(binding: status, url: bankUrl));
    });
    final control =
        CheckoutController(api: api, orderRef: orderRef, bindingOnly: true);
    try {
      await control.refresh();
      await tester.pump(const Duration(milliseconds: 1499));
      expect(requests.length, 1);
      await tester.pump(const Duration(milliseconds: 1));
      expect(requests.length, 2);
      await tester.pump(const Duration(milliseconds: 1500 * 59));
      expect(requests.length, 61);
      await tester.pump(const Duration(milliseconds: 2999));
      expect(requests.length, 61);
      await tester.pump(const Duration(milliseconds: 1));
      expect(requests.length, 62);
      await tester.pump(const Duration(seconds: 3 * 179));
      expect(requests.length, 241);
      expect(control.pollExhausted, isTrue);
      await tester.pump(const Duration(seconds: 3));
      expect(requests.length, 241);
      control.didChangeAppLifecycleState(AppLifecycleState.inactive);
      status = 'active';
      control.didChangeAppLifecycleState(AppLifecycleState.resumed);
      await tester.pump();
      expect(requests.length, 242);
      expect(control.snapshot?.bindingStatus, BindingStatus.active);
      await tester.pump(const Duration(seconds: 3));
      expect(requests.length, 242);
      expect(requests, everyElement('GET'));
    } finally {
      control.dispose();
    }
  });

  testWidgets('binding respects an explicit polling interval after 60 reads',
      (tester) async {
    var reads = 0;
    final api = mockApi((_) async {
      reads++;
      return response(snapshot(binding: 'pending', url: bankUrl));
    });
    final control = CheckoutController(
      api: api,
      orderRef: orderRef,
      bindingOnly: true,
      pollInterval: const Duration(milliseconds: 10),
      maxPollAttempts: 64,
    );
    try {
      await control.refresh();
      await tester.pump(const Duration(milliseconds: 640));
      expect(reads, 65);
      expect(control.pollExhausted, isTrue);
    } finally {
      control.dispose();
    }
  });

  testWidgets(
      'closing a binding-only dialog stops an in-flight poll from rescheduling',
      (tester) async {
    var reads = 0;
    final poll = Completer<http.Response>();
    final api = mockApi((_) async {
      reads++;
      if (reads == 2) return poll.future;
      return response(snapshot(binding: 'pending', url: bankUrl));
    });
    final control =
        CheckoutController(api: api, orderRef: orderRef, bindingOnly: true);
    try {
      final close = control.watchBindingDialog();
      await control.refresh();
      await tester.pump(const Duration(milliseconds: 1500));
      expect(control.polling, isTrue);
      close();
      poll.complete(response(snapshot(binding: 'pending', url: bankUrl)));
      await tester.pump(const Duration(seconds: 5));
      expect(reads, 2);
      final closeAgain = control.watchBindingDialog();
      await control.refresh();
      await tester.pump(const Duration(milliseconds: 1500));
      expect(reads, 4);
      closeAgain();
    } finally {
      control.dispose();
    }
  });

  testWidgets(
      'an expiring QR stops automatic checks but allows a final refresh',
      (tester) async {
    var reads = 0;
    final expiresAt = DateTime.now().toUtc().add(const Duration(seconds: 1));
    final api = mockApi((_) async {
      reads++;
      return response(snapshot(binding: reads == 1 ? 'pending' : 'expired')
        ..['bindingExpiresAt'] = expiresAt.toIso8601String());
    });
    final control =
        CheckoutController(api: api, orderRef: orderRef, bindingOnly: true);
    try {
      await control.refresh();
      await tester.pump(const Duration(seconds: 3));
      expect(reads, 1);
      await control.refresh();
      expect(control.snapshot?.bindingStatus, BindingStatus.expired);
    } finally {
      control.dispose();
    }
  });

  test('serializes checkout commands and refuses to charge a paid order',
      () async {
    final chargeResponse = Completer<http.Response>();
    var chargeCalls = 0;
    final control = controller((r) async {
      if (r.method == 'GET') return response(snapshot(binding: 'active'));
      expect(r.url.path, '/checkout/$orderRef/charge');
      chargeCalls++;
      return chargeResponse.future;
    });

    await control.refresh();
    expect(control.canCharge, isTrue);
    final first = control.charge();
    expect(control.canCharge, isFalse);
    await control.charge();
    await control.revokeBinding();
    chargeResponse
        .complete(response(snapshot(binding: 'active', charge: 'succeeded')));
    await first;

    expect(control.canCharge, isFalse);
    expect(control.canRevokeBinding, isTrue);
    await control.refresh();
    await control.charge();
    expect(chargeCalls, 1);
  });

  test('recovers a lost charge response through GET', () async {
    final calls = <String>[];
    var charged = false;
    final control = controller((r) async {
      calls.add(r.method);
      if (r.method == 'POST') {
        charged = true;
        throw http.ClientException('lost response');
      }
      return response(
          snapshot(binding: 'active', charge: charged ? 'succeeded' : null));
    });

    await control.refresh();
    await control.charge();

    expect(calls, ['GET', 'POST', 'GET']);
    expect(control.snapshot?.chargeStatus, ChargeStatus.succeeded);
    expect(control.unconfirmedAction, isNull);
    expect(control.canCharge, isFalse);
  });

  test('keeps an unconfirmed action locked until GET succeeds', () async {
    final calls = <String>[];
    var reads = 0;
    final control = controller((r) async {
      calls.add(r.method);
      if (r.method == 'POST' || ++reads == 2) {
        return http.Response('', 503);
      }
      return response(snapshot(binding: 'active'));
    });

    await control.refresh();
    await control.charge();
    expect(control.canCharge, isFalse);
    expect(control.canRevokeBinding, isFalse);
    await control.charge();
    expect(calls, ['GET', 'POST', 'GET']);

    await control.refresh();
    expect(control.unconfirmedAction, CheckoutAction.charge);
    expect(control.canCharge, isTrue);
    expect(control.canRevokeBinding, isFalse);
    expect(calls, ['GET', 'POST', 'GET', 'GET']);

    await control.charge();
    expect(calls, ['GET', 'POST', 'GET', 'GET', 'POST', 'GET']);
  });

  test('unknown binding or charge states disable write actions', () async {
    final control = controller((_) async =>
        response(snapshot(binding: 'active', charge: 'unexpected')));

    await control.refresh();

    expect(control.canCreateBinding, isFalse);
    expect(control.canCharge, isFalse);
    expect(control.canRevokeBinding, isFalse);
  });

  test('pending binding can be revoked without opening the bank', () async {
    final calls = <String>[];
    final control = controller((r) async {
      calls.add(r.url.path);
      return r.method == 'GET'
          ? response(snapshot(binding: 'pending', url: bankUrl))
          : response(snapshot(binding: 'revoked'));
    });

    await control.refresh();
    expect(control.bankUrl, Uri.parse(bankUrl));
    expect(control.canCharge, isFalse);
    expect(control.canRevokeBinding, isTrue);
    await control.revokeBinding();

    expect(calls, ['/checkout/$orderRef', '/checkout/$orderRef/revoke']);
    expect(control.bankUrl, isNull);
    expect(control.snapshot?.bindingStatus, BindingStatus.revoked);
    expect(control.canCreateBinding, isFalse);
  });
}

import 'dart:async';
import 'dart:convert';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:pf2_recurrent_flutter/pf2_recurrent_flutter.dart';

import 'snapshot_fixture.dart';

void main() {
  test('reads do not submit an allowed recovery; at most one explicit repeat',
      () async {
    final calls = <String>[];
    var serverActions = ['charge'];
    final api = MerchantCheckoutClient(
        baseUri: Uri.parse('https://merchant.test'),
        accessToken: () async => 'session',
        client: MockClient((request) async {
          calls.add(request.method);
          if (request.method == 'POST') return http.Response('', 503);
          return http.Response(
              jsonEncode(snapshot(
                  binding: 'active',
                  charge: 'unknown',
                  actions: serverActions)),
              200);
        }));
    final controller =
        CheckoutController(api: api, orderRef: orderRef, maxPollAttempts: 0);
    addTearDown(api.close);
    addTearDown(controller.dispose);
    await controller.refresh();
    await controller.refresh();
    expect(controller.isChargeRecovery, isTrue);
    expect(controller.canCharge, isTrue);
    expect(calls, ['GET', 'GET']);
    await controller.charge();
    expect(calls, ['GET', 'GET', 'POST', 'GET']);
    expect(controller.canCharge, isFalse);
    await controller.charge();
    await controller.refresh();
    expect(controller.canCharge, isFalse);
    serverActions = [];
    await controller.refresh();
    await controller.charge();
    expect(calls.where((m) => m == 'POST'), hasLength(1));
  });

  test(
      'server permissions restrict commands; conflicting final signals require review',
      () async {
    var state = snapshot(binding: 'active', actions: []);
    final api = MerchantCheckoutClient(
        baseUri: Uri.parse('https://merchant.test'),
        accessToken: () async => 'session',
        client: MockClient(
            (request) async => http.Response(jsonEncode(state), 200)));
    final controller =
        CheckoutController(api: api, orderRef: orderRef, maxPollAttempts: 0);
    addTearDown(api.close);
    addTearDown(controller.dispose);
    await controller.refresh();
    expect(controller.canCharge, isFalse);
    expect(controller.canRevokeBinding, isFalse);
    for (final status in ['succeeded', 'failed', 'pending']) {
      state = snapshot(
          binding: 'active', charge: status, actions: ['charge', 'revoke']);
      await controller.refresh();
      expect(controller.canCharge, isFalse);
    }
    expect(controller.snapshot?.chargeStatus, ChargeStatus.conflict);
    expect(controller.canRevokeBinding, isFalse);
  });

  testWidgets('no background reads; resume during a GET rechecks once',
      (tester) async {
    final pending = Completer<http.Response>();
    var reads = 0;
    final api = MerchantCheckoutClient(
        baseUri: Uri.parse('https://merchant.test'),
        accessToken: () async => 'session',
        client: MockClient((request) async {
          reads++;
          if (reads == 2) return pending.future;
          return http.Response(jsonEncode(snapshot(binding: 'pending')), 200);
        }));
    final controller = CheckoutController(
        api: api,
        orderRef: orderRef,
        pollInterval: const Duration(seconds: 1),
        maxPollAttempts: 1);
    addTearDown(api.close);
    addTearDown(controller.dispose);
    await controller.refresh();
    controller.didChangeAppLifecycleState(AppLifecycleState.paused);
    await tester.pump(const Duration(seconds: 20));
    expect(reads, 1);
    controller.didChangeAppLifecycleState(AppLifecycleState.resumed);
    await tester.pump();
    expect(reads, 2);
    controller.didChangeAppLifecycleState(AppLifecycleState.inactive);
    controller.didChangeAppLifecycleState(AppLifecycleState.resumed);
    pending
        .complete(http.Response(jsonEncode(snapshot(binding: 'pending')), 200));
    await tester.pump();
    expect(reads, 3);
    await tester.pump(const Duration(seconds: 1));
    expect(reads, 4);
    await tester.pump(const Duration(seconds: 20));
    expect(reads, 4);
    await controller.refresh();
    expect(reads, 5);
    controller.didChangeAppLifecycleState(AppLifecycleState.paused);
  });
}

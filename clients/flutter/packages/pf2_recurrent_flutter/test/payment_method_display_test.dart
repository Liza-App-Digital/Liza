// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pf2_recurrent_flutter/pf2_recurrent_flutter.dart';

import 'snapshot_fixture.dart';

void main() {
  test('bank member IDs resolve to a twelve-digit asset name', () {
    for (final id in [' bank100000000273 ', '100000000273', ' 100000000273 ']) {
      expect(PaymentMethodDisplay.sbp(bankMemberId: id).bankMemberId,
          '100000000273');
      expect(PaymentMethodDisplay.card(bankMemberId: id).bankMemberId,
          '100000000273');
    }
    for (final id in [
      null,
      '',
      'мусор',
      'bank123',
      '1000000002730',
      '../100000000273',
      '100000000273.webp'
    ]) {
      expect(PaymentMethodDisplay.sbp(bankMemberId: id).bankMemberId, isNull);
    }
  });

  test('Ozon display uses the Russian bank name', () {
    final display = PaymentMethodDisplay.tryFromJson({
      'paymentMethod': 'sbp',
      'bankName': 'Озон Банк (Ozon)',
    })!;
    expect(display.bankName, 'Озон Банк');
    expect(display.label, 'СБП Озон Банк');
  });

  test('only a boolean true marks a saved method as default', () {
    final record = <String, Object?>{
      'bindingId': 'acc-1',
      'bindingStatus': 'active',
      'paymentMethodDisplay': {'paymentMethod': 'sbp'},
    };
    expect(SavedPaymentMethod.tryFromJson(record)!.isDefault, isFalse);
    for (final value in [false, null, 'true', 1, true]) {
      expect(
          SavedPaymentMethod.tryFromJson({...record, 'isDefault': value})!
              .isDefault,
          value == true);
    }
    expect(
        SavedPaymentMethod(
                bindingId: 'acc-1',
                status: 'active',
                display: PaymentMethodDisplay.sbp())
            .isDefault,
        isFalse);
  });

  test('missing masks and malformed digits do not produce fake endings', () {
    final method = PaymentMethodDisplay.tryFromJson({
      'paymentMethod': 'sbp',
      'bankName': 'Озон Банк',
      'last4': '+79991239883',
      'label': 'Счёт СБП · 7',
    })!;
    expect(method.label, 'СБП Озон Банк');
    expect(method.maskHint, isNull);
  });

  test('checkout discards metadata for unfinished or expired attempts', () {
    for (final state in ['pending', 'expired', 'revoked']) {
      final order = CheckoutSnapshot.fromJson(snapshot(binding: state)
        ..['paymentMethodDisplay'] = {
          'paymentMethod': 'sbp',
          'last4': '9883',
        });
      expect(order.paymentMethodDisplay, isNull);
    }
  });

  testWidgets('a card row formats the issuer and mask on a narrow screen',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(340, 640));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final card = PaymentMethodDisplay.tryFromJson({
      'paymentMethod': 'card',
      'bankName': 'Сбербанк',
      'last4': '4213',
    })!;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: Pf2SavedPaymentMethodTile(display: card)),
    ));
    expect(find.text('Карта Сбербанк, •••• 4213'), findsOneWidget);
    expect(find.text('Окончание номера телефона'), findsNothing);
    expect(PaymentMethodDisplay.card(last4: '4213').label, 'Карта, •••• 4213');
    expect(tester.takeException(), isNull);
  });

  testWidgets('the account list selects only a confirmed payment method',
      (tester) async {
    SavedPaymentMethod? selected;
    final methods = [
      for (final status in ['active', 'pending', 'expired', 'revoked', 'new'])
        SavedPaymentMethod(
          bindingId: 'fixture-$status',
          status: status,
          isDefault: true,
          display: PaymentMethodDisplay.sbp(
            bankMemberId: 'bank100000000273',
            bankName: status == 'active' ? '100000000273' : 'Банк $status',
            last4: status == 'active' ? '9883' : null,
          ),
        ),
    ];
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
          body: Pf2SavedPaymentMethods(
        methods: methods,
        onSelect: (method) => selected = method,
      )),
    ));
    expect(find.byType(Pf2SavedPaymentMethodTile), findsOneWidget);
    expect(find.text('Основной'), findsOneWidget);
    expect(
        tester.widget<Image>(find.byType(Image)).image,
        const AssetImage('assets/banks/100000000273.webp',
            package: 'pf2_recurrent_flutter'));
    expect(find.textContaining('100000000273'), findsNothing);
    await tester.tap(find.text('Счёт СБП, •••• 98-83'));
    expect(selected?.bindingId, 'fixture-active');
  });

  testWidgets('a standalone tile accepts a custom default badge label',
      (tester) async {
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: Pf2SavedPaymentMethodTile(
                display: PaymentMethodDisplay.card(),
                isDefault: true,
                defaultLabel: 'Default'))));
    expect(find.text('Default'), findsOneWidget);
  });
}

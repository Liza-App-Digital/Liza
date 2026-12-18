// Оплата заказа бота сохранённым счётом СБП (LABA-3192).
//
// ledger:RL-sbp-checkout-order
// Критерии — спека 2026-12-08-laba3192-sbp-saved-methods-checkout-design.md.
// Тесты рендерят РЕАЛЬНЫЙ лист SbpCheckoutSheet поверх подменённого API;
// «одно списание» на стороне банка доказывают тесты miniapp-store на симуляторе.
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pf2_recurrent_flutter/pf2_recurrent_flutter.dart' as pf2;

import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat/events/bot_invoice_content.dart';
import 'package:liza/pages/chat/events/sbp_checkout_sheet.dart';
import 'package:liza/pages/settings_email/sbp_methods.dart';

const _qrc = 'BS1A0000000000000000000000000017';
const _subscription = 'https://sub.nspk.ru/$_qrc?type=03';
const _sber = SbpBankOption(
  'Сбербанк',
  'bank100000000111://sub.nspk.ru/$_qrc?type=03',
);
const _vtb = SbpBankOption(
  'Банк ВТБ',
  'https://online.vneshtbank.ru/i/subscriptionSbp/$_qrc?type=03',
);

const _active1 = SbpMethod(
  bindingId: 'b-1',
  state: 'active',
  bank: '100000000111',
  mask: '+7 ••• ••• 11 11',
  chargeable: true,
);
const _active2 = SbpMethod(
  bindingId: 'b-2',
  state: 'active',
  bank: '100000000004',
  mask: '+7 ••• ••• 22 22',
  chargeable: true,
);

SbpOrder _order(String state, {String? binding}) => SbpOrder(
  orderRef: 'ord-1',
  state: state,
  amountMinor: 150000,
  currency: 'RUB',
  title: 'Консультация',
  bindingId: binding,
  paid: state == 'paid',
  needsStatusCheck: const {
    'unknown',
    'conflict',
    'pending',
    'accepted',
    'sending',
  }.contains(state),
);

class _FakeApi extends SbpMethodsApi {
  _FakeApi(this.methods)
    : super(baseUrl: 'auth.example', token: 'token', serverName: 'srv');

  List<SbpMethod> methods;
  SbpOrder order = _order('open');
  final List<String> charges = [];
  final List<String> chargeOrders = [];
  int getOrderCalls = 0;

  /// Ответ на списание: состояние заказа или код ошибки.
  FutureOr<SbpOrder> Function(String binding)? onCharge;

  /// Что вернёт проверка заказа после списания.
  SbpOrder? orderAfterCheck;

  int attachCalls = 0;

  /// Если задан — проверка заказа ждёт его (медленный банк).
  Completer<void>? orderGate;

  @override
  Future<List<SbpMethod>> list({bool refresh = false}) async => methods;

  @override
  Future<SbpAttachResult> attach(String attachKey) async {
    attachCalls += 1;
    const pending = SbpMethod(bindingId: 'b-new', state: 'pending');
    methods = [...methods, pending];
    return const SbpAttachResult(pending, _subscription, null, null, {
      'ios': [_sber],
      'android': [_vtb],
    });
  }

  @override
  Future<SbpOrder> getOrder(String orderRef) async {
    getOrderCalls += 1;
    final gate = orderGate;
    if (gate != null) await gate.future;
    if (orderAfterCheck != null && charges.isNotEmpty) {
      order = orderAfterCheck!;
    }
    return order;
  }

  @override
  Future<SbpOrder> charge(String orderRef, String bindingId) async {
    charges.add(bindingId);
    chargeOrders.add(orderRef);
    final handler = onCharge;
    if (handler != null) return order = await handler(bindingId);
    return order = _order('paid', binding: bindingId);
  }
}

Future<void> _pump(
  WidgetTester tester,
  _FakeApi api, {
  Future<bool> Function(String)? openLink,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      locale: const Locale('ru'),
      localizationsDelegates: L10n.localizationsDelegates,
      supportedLocales: L10n.supportedLocales,
      home: Scaffold(
        body: SingleChildScrollView(
          child: SbpCheckoutSheet(
            api: api,
            orderRef: 'ord-1',
            formatAmount: botInvoiceFormatAmount,
            openLink: openLink ?? (_) async => true,
          ),
        ),
      ),
    ),
  );
  await tester.pump();
  await tester.pumpAndSettle();
}

Finder get _payButton =>
    find.widgetWithText(FilledButton, 'Оплатить 1500.00 ₽');

void main() {
  setUp(SbpAttachAttempt.resetAll);

  for (final preferred in [null, 'inactive', 'b-1']) {
    testWidgets('Основной счёт в чекауте, счёт заказа $preferred', (
      tester,
    ) async {
      final api = _FakeApi([
        _active1,
        SbpMethod.fromJson({
          'binding_id': 'b-2',
          'state': 'active',
          'chargeable': true,
          'is_default': true,
          'bank': '100000000004',
        }),
        const SbpMethod(bindingId: 'inactive', state: 'pending'),
      ])..order = _order('open', binding: preferred);
      await _pump(tester, api);
      final row = find.widgetWithText(ListTile, 'Основной');
      expect(row, findsOneWidget);
      final logo = tester.widget<Image>(
        find.descendant(of: row, matching: find.byType(Image)),
      );
      expect(
        (logo.image as AssetImage).keyName,
        'packages/pf2_recurrent_flutter/assets/banks/100000000004.webp',
      );
      await tester.tap(_payButton);
      await tester.pumpAndSettle();
      expect(api.charges, [preferred == 'b-1' ? 'b-1' : 'b-2']);
    });
  }

  group('AC:RL-sbp-checkout-order/5 карточка pf2_sbp', () {
    test('разбирается по order_ref и помечается как СБП', () {
      final data = BotInvoiceData.parse({
        'msgtype': 'com.liza.invoice',
        'provider': 'pf2_sbp',
        'order_ref': 'ord-1',
        'title': 'Консультация',
        'total_minor': 150000,
      });
      expect(data, isNotNull);
      expect(data!.isSbp, isTrue);
      expect(data.invoiceRef, 'ord-1');
    });

    test(
      'AC:RL-bot-invoice-checkout/12 карточка Prodamus с invoice_ref идёт прежним путём',
      () {
        final data = BotInvoiceData.parse({'invoice_ref': 'inv-1'});
        expect(data, isNotNull);
        expect(data!.isSbp, isFalse);
        expect(data.invoiceRef, 'inv-1');
      },
    );

    test('pf2_sbp без order_ref не рисуется карточкой', () {
      expect(BotInvoiceData.parse({'provider': 'pf2_sbp'}), isNull);
    });
  });

  testWidgets(
    'AC:RL-sbp-checkout-order/15 счета без маски: подпись по времени привязки, не UUID',
    (tester) async {
      final api = _FakeApi([
        SbpMethod(
          bindingId: 'ec451df7-2371-49b3-aef8-00152d8ddaaa',
          state: 'active',
          chargeable: true,
          activatedAt: DateTime(2026, 12, 8, 17, 29),
        ),
        const SbpMethod(
          bindingId: '240225ab-ee1e-4969-9a2d-91e87ac65d9f',
          state: 'active',
          chargeable: true,
        ),
      ]);
      await _pump(tester, api);
      expect(find.text('Счёт СБП от 08.12.2026 17:29'), findsOneWidget);
      expect(find.text('Счёт СБП'), findsOneWidget);
      expect(find.text('Окончание номера телефона недоступно'), findsNothing);
      expect(find.textContaining('ec451df7'), findsNothing);
      expect(find.textContaining('240225ab'), findsNothing);
    },
  );

  testWidgets(
    'AC:RL-sbp-checkout-order/15 два счёта в одну минуту различимы (секунды)',
    (tester) async {
      final api = _FakeApi([
        SbpMethod(
          bindingId: 'b-a',
          state: 'active',
          chargeable: true,
          activatedAt: DateTime(2026, 12, 8, 17, 35, 4),
        ),
        SbpMethod(
          bindingId: 'b-b',
          state: 'active',
          chargeable: true,
          activatedAt: DateTime(2026, 12, 8, 17, 35, 41),
        ),
      ]);
      await _pump(tester, api);
      expect(find.text('Счёт СБП от 08.12.2026 17:35:04'), findsOneWidget);
      expect(find.text('Счёт СБП от 08.12.2026 17:35:41'), findsOneWidget);
      expect(find.text('Счёт СБП от 08.12.2026 17:35'), findsNothing);
    },
  );

  testWidgets(
    'AC:RL-sbp-checkout-order/5 лист показывает сумму сервера и платит',
    (tester) async {
      final api = _FakeApi([_active1]);
      await _pump(tester, api);
      expect(find.text('1500.00 ₽'), findsOneWidget);
      expect(find.text('Счёт СБП +7 ••• ••• 11 11'), findsOneWidget);

      await tester.tap(_payButton);
      await tester.pumpAndSettle();
      expect(api.charges, ['b-1']);
      expect(find.text('Оплачено'), findsOneWidget);
    },
  );

  testWidgets(
    'AC:RL-sbp-checkout-order/6 нет счёта: привязка из заказа и оплата того же заказа',
    (tester) async {
      const abandoned = SbpMethod(bindingId: 'old-attempt', state: 'pending');
      final api = _FakeApi([abandoned]);
      await _pump(tester, api);
      expect(find.textContaining('Привяжите счёт СБП'), findsOneWidget);
      expect(tester.widget<FilledButton>(_payButton).onPressed, isNull);

      await tester.tap(find.text('Добавить счёт СБП'));
      await tester.pumpAndSettle();
      api.methods = const [
        abandoned,
        SbpMethod(
          bindingId: 'b-new',
          state: 'active',
          bank: '100000000008',
          mask: '+7 ••• ••• 33 33',
          chargeable: true,
        ),
      ];
      await tester.pump(const Duration(milliseconds: 1500));
      await tester.pumpAndSettle();
      expect(find.text('Счёт привязан'), findsOneWidget);
      await tester.tap(find.text('Готово'));
      await tester.pumpAndSettle();

      expect(find.text('Счёт СБП +7 ••• ••• 33 33'), findsOneWidget);
      expect(api.charges, isEmpty);
      await tester.tap(_payButton);
      await tester.pumpAndSettle();
      expect(api.charges, ['b-new']);
      expect(api.chargeOrders, ['ord-1']);
      expect(find.text('Оплачено'), findsOneWidget);
    },
  );

  Future<List<String>> openBinding(WidgetTester tester) async {
    final opened = <String>[];
    await _pump(
      tester,
      _FakeApi(const []),
      openLink: (url) async {
        opened.add(url);
        return true;
      },
    );
    await tester.tap(find.text('Добавить счёт СБП'));
    await tester.pumpAndSettle();
    return opened;
  }

  Future<void> closeBinding(WidgetTester tester) async {
    final close = find.widgetWithText(TextButton, 'Закрыть');
    await tester.ensureVisible(close);
    await tester.tap(close);
    await tester.pumpAndSettle();
    expect(_payButton, findsOneWidget);
  }

  for (final (platform, bank, otherBank, memberId) in [
    (TargetPlatform.android, _vtb, _sber, '100000000005'),
    (TargetPlatform.iOS, _sber, _vtb, '100000000111'),
  ]) {
    testWidgets(
      'Привязка из заказа на ${platform.name} открывает ссылку выбранного банка',
      (tester) async {
        final opened = await openBinding(tester);
        final search = find.widgetWithText(TextField, 'Найти банк');
        final row = find.widgetWithText(ListTile, bank.name);
        expect(opened, isEmpty);
        expect(search, findsOneWidget);
        expect(find.text(otherBank.name), findsNothing);
        expect(find.byType(pf2.Pf2BindingQr), findsNothing);
        expect(find.text('Показать QR-код'), findsNothing);
        final logo = tester.widget<Image>(
          find.descendant(of: row, matching: find.byType(Image)),
        );
        expect(
          (logo.image as AssetImage).keyName,
          'packages/pf2_recurrent_flutter/assets/banks/$memberId.webp',
        );

        await tester.enterText(search, otherBank.name);
        await tester.pump();
        expect(row, findsNothing);
        expect(find.text('Банк не найден'), findsOneWidget);
        await tester.enterText(search, bank.name);
        await tester.pump();
        expect(opened, isEmpty);
        await tester.tap(row);
        await tester.pumpAndSettle();
        expect(opened, [bank.url]);
        await closeBinding(tester);
      },
      variant: TargetPlatformVariant.only(platform),
    );
  }

  testWidgets(
    'Привязка из заказа на ПК показывает QR страницы выбора банка',
    (tester) async {
      final opened = await openBinding(tester);
      final qr = tester.widget<pf2.Pf2BindingQr>(find.byType(pf2.Pf2BindingQr));
      const chooser =
          'https://pf2-bind.lebedev.exp.laba.prodamus.tech/binding-demo/sbp/$_qrc?type=03';
      expect(qr.controller.qrPayload, chooser);
      expect(qr.controller.bankUrl, Uri.parse(chooser));
      expect(opened, isEmpty);
      expect(find.text('Найти банк'), findsNothing);
      await closeBinding(tester);
    },
    variant: const TargetPlatformVariant({
      TargetPlatform.macOS,
      TargetPlatform.windows,
      TargetPlatform.linux,
    }),
  );

  testWidgets(
    'AC:RL-sbp-checkout-order/7 два счёта: выбор, списание с выбранного',
    (tester) async {
      final api = _FakeApi([_active1, _active2]);
      await _pump(tester, api);
      expect(find.text('Счёт для оплаты'), findsOneWidget);
      expect(find.byType(pf2.Pf2SavedPaymentMethodTile), findsNWidgets(2));

      await tester.tap(find.text('Счёт СБП +7 ••• ••• 22 22'));
      await tester.pumpAndSettle();
      await tester.tap(_payButton);
      await tester.pumpAndSettle();
      expect(api.charges, ['b-2']);
    },
  );

  testWidgets(
    'AC:RL-sbp-checkout-order/8 двойной тап: кнопка выключена, списание одно',
    (tester) async {
      final api = _FakeApi([_active1]);
      final gate = Completer<SbpOrder>();
      api.onCharge = (_) => gate.future;
      await _pump(tester, api);

      await tester.tap(_payButton);
      await tester.pump();
      // Пока запрос идёт, текст кнопки заменён индикатором и она выключена.
      final busy = tester.widget<FilledButton>(find.byType(FilledButton).last);
      expect(busy.onPressed, isNull);
      await tester.tap(find.byType(FilledButton).last);
      await tester.pump();
      expect(api.charges.length, 1);

      gate.complete(_order('paid', binding: 'b-1'));
      await tester.pumpAndSettle();
      expect(find.text('Оплачено'), findsOneWidget);
    },
  );

  testWidgets(
    'AC:RL-sbp-checkout-order/9 отказ банка — отказ, повтор разрешён',
    (tester) async {
      final api = _FakeApi([_active1]);
      var attempt = 0;
      api.onCharge = (binding) {
        attempt += 1;
        return attempt == 1
            ? _order('failed', binding: binding)
            : _order('paid', binding: binding);
      };
      await _pump(tester, api);

      await tester.tap(_payButton);
      await tester.pumpAndSettle();
      expect(find.textContaining('Банк отклонил оплату'), findsOneWidget);
      expect(tester.widget<FilledButton>(_payButton).onPressed, isNotNull);

      await tester.tap(_payButton);
      await tester.pumpAndSettle();
      expect(api.charges.length, 2);
      expect(find.text('Оплачено'), findsOneWidget);
    },
  );

  for (final code in [
    'payment_unknown',
    'payment_in_flight',
    'network_error',
  ]) {
    testWidgets(
      'AC:RL-sbp-checkout-order/9 $code — «Проверяем оплату», не отказ и не новое списание',
      (tester) async {
        final api = _FakeApi([_active1])
          ..onCharge = ((_) => throw SbpMethodsException(code))
          ..orderAfterCheck = _order('paid', binding: 'b-1');
        await _pump(tester, api);

        await tester.tap(_payButton);
        await tester.pumpAndSettle();
        expect(find.text('Проверяем оплату…'), findsOneWidget);
        expect(find.textContaining('отклонил'), findsNothing);
        expect(_payButton, findsNothing);

        await tester.pump(const Duration(seconds: 3));
        await tester.pumpAndSettle();
        expect(find.text('Оплачено'), findsOneWidget);
        expect(api.charges.length, 1);
      },
    );
  }

  testWidgets(
    'AC:RL-sbp-checkout-order/9 открыли заказ с неизвестным исходом — сразу проверка',
    (tester) async {
      final api = _FakeApi([_active1])
        ..order = _order('unknown', binding: 'b-1');
      await _pump(tester, api);
      expect(find.text('Проверяем оплату…'), findsOneWidget);
      expect(_payButton, findsNothing);
      api.order = _order('paid', binding: 'b-1');
      await tester.pump(const Duration(seconds: 3));
      await tester.pumpAndSettle();
      expect(find.text('Оплачено'), findsOneWidget);
      expect(api.charges, isEmpty);
    },
  );

  testWidgets('AC:RL-sbp-checkout-order/9 неактивный счёт — понятный текст', (
    tester,
  ) async {
    final api = _FakeApi([_active1])
      ..onCharge = ((_) =>
          throw const SbpMethodsException('binding_not_active'));
    await _pump(tester, api);
    await tester.tap(_payButton);
    await tester.pumpAndSettle();
    expect(find.textContaining('счёт сейчас недоступен'), findsOneWidget);
  });

  testWidgets(
    'AC:RL-sbp-checkout-order/11 оплаченный заказ не платится снова',
    (tester) async {
      final api = _FakeApi([_active1])..order = _order('paid', binding: 'b-1');
      await _pump(tester, api);
      expect(find.text('Оплачено'), findsOneWidget);
      expect(_payButton, findsNothing);
    },
  );

  testWidgets(
    'AC:RL-sbp-checkout-order/9 проверки не накладываются: медленный ответ банка не плодит запросов',
    (tester) async {
      final api = _FakeApi([_active1])
        ..order = _order('unknown', binding: 'b-1');
      await _pump(tester, api);
      final before = api.getOrderCalls;
      api.orderGate = Completer<void>();
      await tester.pump(const Duration(seconds: 3));
      await tester.pump(const Duration(seconds: 3));
      await tester.pump(const Duration(seconds: 3));
      expect(
        api.getOrderCalls,
        before + 1,
        reason: 'пока проверка в полёте, новые тики её не дублируют',
      );
      api.order = _order('paid', binding: 'b-1');
      api.orderGate!.complete();
      await tester.pumpAndSettle();
      expect(find.text('Оплачено'), findsOneWidget);
    },
  );

  testWidgets(
    'AC:RL-sbp-checkout-order/9 проверка не бесконечна: после потолка — «Проверить»',
    (tester) async {
      final api = _FakeApi([_active1])
        ..order = _order('unknown', binding: 'b-1');
      await _pump(tester, api);
      expect(find.text('Проверить'), findsNothing);
      for (var i = 0; i < SbpCheckoutSheet.maxPolls; i++) {
        await tester.pump(SbpCheckoutSheet.pollInterval);
      }
      await tester.pumpAndSettle();
      final calls = api.getOrderCalls;
      await tester.pump(const Duration(seconds: 30));
      expect(api.getOrderCalls, calls, reason: 'опрос остановлен');
      expect(find.text('Проверить'), findsOneWidget);

      api.order = _order('paid', binding: 'b-1');
      await tester.tap(find.text('Проверить'));
      await tester.pumpAndSettle();
      expect(find.text('Оплачено'), findsOneWidget);
    },
  );
}

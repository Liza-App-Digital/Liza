import 'dart:convert';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:pf2_recurrent_flutter/pf2_recurrent_flutter.dart';

import 'snapshot_fixture.dart';

void main() {
  final sbp = SavedPaymentMethod(
    bindingId: 'sbp-1',
    status: 'active',
    isDefault: true,
    display: PaymentMethodDisplay.sbp(
      bankName: 'Озон Банк (Ozon)',
      bankMemberId: 'bank100000000273',
      last4: '9883',
    ),
  );
  final card = SavedPaymentMethod(
    bindingId: 'card-2',
    status: 'active',
    display:
        PaymentMethodDisplay.card(issuerName: 'Другой банк', last4: '1234'),
  );
  final pending = SavedPaymentMethod(
    bindingId: 'pending-3',
    status: 'pending',
    isDefault: true,
    display: PaymentMethodDisplay.sbp(),
  );
  late MerchantCheckoutClient client;
  late List<String> requests;
  setUp(() {
    requests = [];
    client = MerchantCheckoutClient(
      baseUri: Uri.parse('https://merchant.test'),
      accessToken: () async => 'session',
      client: MockClient((request) async {
        requests.add('${request.method} ${request.url.path}');
        final created = request.method == 'POST';
        return http.Response(
            jsonEncode(snapshot(
              binding: created ? 'pending' : null,
              url: created ? bankUrl : null,
            )),
            200);
      }),
    );
  });
  tearDown(() => client.close());

  Future<void> showPanel(
    WidgetTester tester, {
    List<SavedPaymentMethod> methods = const [],
    ValueChanged<SavedPaymentMethod>? onSetDefault,
    ValueChanged<SavedPaymentMethod>? onRemove,
    VoidCallback? onRefresh,
    String? error,
    bool loading = false,
    bool english = false,
    Map<SavedPaymentMethodType, String> unavailableTypes = const {},
  }) =>
      tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: SingleChildScrollView(
                child: Pf2PaymentMethodsPanel(
          api: client,
          orderRef: orderRef,
          methods: methods,
          enabledTypes: const {SavedPaymentMethodType.sbp},
          unavailableTypes: unavailableTypes,
          onSetDefault: onSetDefault,
          onRemove: onRemove,
          onRefresh: onRefresh,
          error: error,
          loading: loading,
          strings: Pf2CheckoutStrings(
            addPaymentMethod: 'Добавить способ оплаты',
            englishBinding: english,
          ),
        ))),
      ));

  testWidgets('пустой список предлагает добавить способ', (tester) async {
    await showPanel(tester);
    expect(find.text('Нет сохранённых способов'), findsOneWidget);
    expect(find.text('Добавить способ оплаты'), findsOneWidget);
    expect(find.text('Основной'), findsNothing);
    expect(requests, isEmpty);
  });

  testWidgets('активный счёт показывает банк, логотип и окончание телефона',
      (tester) async {
    await showPanel(tester, methods: [sbp]);
    expect(find.text('Озон Банк'), findsOneWidget);
    expect(find.text('Счёт СБП · Тел. •••• 98-83'), findsOneWidget);
    expect(
        tester.widget<Image>(find.byType(Image)).image,
        const AssetImage('assets/banks/100000000273.webp',
            package: 'pf2_recurrent_flutter'));
    expect(find.text('Основной'), findsOneWidget);
  });

  for (final width in [320.0, 579.0, 580.0, 1000.0]) {
    testWidgets('ширина $width — кнопка добавления и смена основного способа',
        (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = Size(width, 880);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final selected = <SavedPaymentMethod>[];
      await showPanel(tester,
          methods: [sbp, pending, card],
          onSetDefault: selected.add,
          onRemove: (_) {});
      expect(find.byType(ListTile), findsNWidgets(2));
      expect(find.text('Ждёт подтверждения банка'), findsNothing);
      final heading = tester.getRect(find.text('Способы оплаты'));
      final add = tester.getRect(find.byType(Pf2AddPaymentMethodButton));
      expect(heading.width,
          width < 580 ? width - 32 : (width > 720 ? 720 : width) - 40);
      expect(add.left, heading.left);
      if (width < 580) {
        expect(add.right, heading.right);
      } else {
        expect(add.right, lessThan(heading.right));
      }
      final sbpRow = find.widgetWithText(ListTile, 'Озон Банк');
      final cardRow = find.widgetWithText(ListTile, 'Другой банк');
      expect(find.descendant(of: sbpRow, matching: find.text('Основной')),
          findsOneWidget);
      final action = find.text('Сделать основным');
      expect(action, findsOneWidget);
      expect(find.descendant(of: cardRow, matching: action), findsOneWidget);
      await tester.tap(action);
      expect(selected, [card]);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets(
      'Default и Set as default учитывают язык, загрузку и отсутствие обработчика',
      (tester) async {
    final selected = <SavedPaymentMethod>[];
    await showPanel(tester,
        methods: [sbp, card],
        english: true,
        onSetDefault: selected.add,
        loading: true);
    expect(find.text('Default'), findsOneWidget);
    final action = find.widgetWithText(TextButton, 'Set as default');
    expect(tester.widget<TextButton>(action).onPressed, isNull);
    await tester.tap(action);
    expect(selected, isEmpty);
    await showPanel(tester, methods: [card], english: true);
    expect(action, findsNothing);
  });

  testWidgets('только pending — пустой список до подтверждения банка',
      (tester) async {
    await showPanel(tester, methods: [pending], onRefresh: () {});
    expect(find.byType(ListTile), findsNothing);
    expect(find.text('Нет сохранённых способов'), findsOneWidget);
    expect(find.text('Добавить способ оплаты'), findsOneWidget);
    expect(find.text('Проверить'), findsNothing);

    final confirmed = SavedPaymentMethod(
      bindingId: pending.bindingId,
      status: 'active',
      display: sbp.display,
    );
    await showPanel(tester, methods: [confirmed]);
    expect(find.widgetWithText(ListTile, 'Озон Банк'), findsOneWidget);
    expect(find.text('Нет сохранённых способов'), findsNothing);
  },
      variant: const TargetPlatformVariant(
          {TargetPlatform.android, TargetPlatform.macOS}));

  testWidgets('после ошибки можно повторить загрузку', (tester) async {
    var refreshed = 0;
    await showPanel(tester,
        methods: [pending], error: 'Нет связи', onRefresh: () => refreshed++);
    expect(find.text('Нет связи'), findsOneWidget);
    expect(find.text('Нет сохранённых способов'), findsNothing);
    await tester.tap(find.text('Повторить'));
    expect(refreshed, 1);
  });

  testWidgets('при загрузке списка с pending виден индикатор', (tester) async {
    await showPanel(tester, methods: [pending], loading: true);
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
    expect(find.byType(ListTile), findsNothing);
    expect(find.text('Нет сохранённых способов'), findsNothing);
  });

  testWidgets('отвязка требует подтверждения для выбранной карты',
      (tester) async {
    final removed = <SavedPaymentMethod>[];
    await showPanel(tester, methods: [card], onRemove: removed.add);
    for (final answer in ['Оставить', 'Отвязать']) {
      await tester.tap(find.byTooltip('Отвязать'));
      await tester.pumpAndSettle();
      final dialog = find.byType(AlertDialog);
      expect(find.descendant(of: dialog, matching: find.textContaining('1234')),
          findsOneWidget);
      expect(removed, isEmpty);
      await tester
          .tap(find.descendant(of: dialog, matching: find.text(answer)));
      await tester.pumpAndSettle();
      expect(dialog, findsNothing);
    }
    expect(removed, [card]);
  });

  testWidgets(
      'недоступная карта оставляет выбор открытым, СБП начинает привязку',
      (tester) async {
    await showPanel(tester, unavailableTypes: const {
      SavedPaymentMethodType.card: 'Пока недоступно',
    });
    await tester.tap(find.text('Добавить способ оплаты'));
    await tester.pumpAndSettle();
    expect(find.text('Пока недоступно'), findsOneWidget);
    await tester.tap(find.text('Банковская карта'));
    await tester.pumpAndSettle();
    expect(requests, isEmpty);
    await tester.tap(find.text('Счёт СБП'));
    await tester.pumpAndSettle();
    const path = '/checkout/$orderRef/binding-attempt/sbp';
    expect(requests, ['GET $path', 'POST $path']);
    await tester.tap(find.text('Закрыть'));
    await tester.pumpAndSettle();
  },
      variant: const TargetPlatformVariant(
          {TargetPlatform.android, TargetPlatform.macOS}));
}

// Счета СБП на экране «Ваш ID»: состояния раздела, привязка, отзыв.
//
// ledger:RL-sbp-account-bindings
// Критерии приёмки (запрос владельца, сессия 2026-11-24): «на экране настроек
// "Ваш ID" пользователь может привязать к своему кабинету 1 или несколько счетов
// СБП». Тесты рендерят РЕАЛЬНЫЙ виджет SbpMethodsSection.
//
// ledger:RL-sbp-checkout-order
// LABA-3192: опрос привязки, повторное открытие и истечение срока ссылки.
// LABA-3217: на Android и iOS доступен поиск банка, на компьютере — QR подписки.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:pf2_recurrent_flutter/pf2_recurrent_flutter.dart' as pf2;

import 'package:liza/l10n/l10n.dart';
import 'package:liza/l10n/l10n_en.dart';
import 'package:liza/pages/settings_email/sbp_methods.dart';
import 'package:liza/pages/settings_email/sbp_sdk_adapter.dart';

const _keys = <String>[
  'settingsSbpTitle',
  'settingsSbpEmpty',
  'settingsSbpAttach',
  'settingsSbpCheck',
  'settingsSbpPending',
  'settingsSbpPendingHint',
  'settingsSbpActive',
  'settingsSbpRevoked',
  'settingsSbpExpired',
  'settingsSbpDetach',
  'settingsSbpDetachConfirm',
  'settingsSbpError',
  'settingsSbpNoContact',
  'settingsSbpLimit',
  'settingsSbpUnavailable',
  'settingsSbpLinkFailed',
  'sbpAttachTitle',
  'sbpAttachScanHint',
  'sbpAttachBankHint',
  'sbpAttachWaiting',
  'sbpAttachBound',
  'sbpAttachDone',
  'sbpAttachExpired',
  'sbpAttachNewLink',
  'sbpAttachOpenLink',
  'sbpAttachOpenBank',
  'sbpCheckoutTitle',
  'sbpCheckoutPay',
  'sbpCheckoutChooseMethod',
  'sbpCheckoutAddMethod',
  'sbpCheckoutNoMethods',
  'sbpCheckoutPaid',
  'sbpCheckoutDeclined',
  'sbpCheckoutChecking',
  'sbpCheckoutMethodUnavailable',
  'sbpCheckoutOrderNotFound',
  'sbpCheckoutNotLinked',
  'sbpCheckoutConflict',
  'sbpMethodBankLast4',
  'sbpMethodBankMask',
  'sbpMethodBank',
  'sbpAttachChooseBank',
  'sbpAttachSearchBank',
  'sbpAttachBankNotFound',
  'sbpAttachBankAppMissing',
];

const _ios = TargetPlatformVariant({TargetPlatform.iOS});
const _desktop = TargetPlatformVariant({TargetPlatform.macOS});

const _qrc = 'BS1A0000000000000000000000000017';
const _nspk = 'https://sub.nspk.ru/$_qrc?type=03';
const _chooser =
    'https://pf2-bind.lebedev.exp.laba.prodamus.tech/binding-demo/sbp/$_qrc';
const _sberLink = 'bank100000000111://sub.nspk.ru/$_qrc?type=03';
const _tbankLink =
    'https://www.tbank-online.com/mybank/payments/qr-sub/$_qrc?type=03';
const _vtbLink = 'https://online.vneshtbank.ru/i/subscriptionSbp/$_qrc?type=03';
const _androidBanks = [
  SbpBankOption('Сбербанк', _sberLink),
  SbpBankOption('Альфа-Банк', 'https://alfabank.ru/$_qrc?type=03'),
];

/// Справочник как его отдаёт сервер: Сбер — схемой, крупные банки — https.
List<SbpBankOption> _banks() => [
  const SbpBankOption('Сбербанк', _sberLink),
  const SbpBankOption('Т-Банк', _tbankLink),
  const SbpBankOption('Банк ВТБ', _vtbLink),
  const SbpBankOption(
    'Ёлка-Банк',
    'bank100000000999://sub.nspk.ru/$_qrc?type=03',
  ),
  for (var i = 0; i < 6; i++)
    SbpBankOption('Банк $i', 'bank10000000010$i://sub.nspk.ru/$_qrc?type=03'),
];

SbpAttachResult _withBanks({String? deepLink}) => SbpAttachResult(
  const SbpMethod(bindingId: 'b-new', state: 'pending'),
  _nspk,
  null,
  deepLink,
  {'android': _androidBanks, 'ios': _banks()},
);

class _FakeApi extends SbpMethodsApi {
  _FakeApi(this.methods)
    : super(baseUrl: 'auth.example', token: 'token', serverName: 'srv');

  List<SbpMethod> methods;
  String? failCode;
  int attachFailures = 0;
  final List<String> attachKeys = [];
  int listCalls = 0;
  int detachCalls = 0;
  bool refreshSeen = false;
  SbpAttachResult? attachResult;
  DateTime? expiresAt;

  /// Банк подтверждает привязку на N-м чтении списка после неё (0 — никогда).
  int activateAfter = 0;

  /// Сервер с SDK 0.3.0 отдаёт у активного счёта название банка и last4.
  bool activateWithName = false;
  String? _attachedBindingId;
  int _listsSinceAttach = 0;

  @override
  Future<List<SbpMethod>> list({bool refresh = false}) async {
    listCalls += 1;
    refreshSeen = refreshSeen || refresh;
    final code = failCode;
    if (code != null) throw SbpMethodsException(code);
    if (refresh && _attachedBindingId != null) _listsSinceAttach += 1;
    if (activateAfter > 0 && _listsSinceAttach >= activateAfter) {
      methods = [
        for (final m in methods)
          m.bindingId == _attachedBindingId && m.isPending
              ? SbpMethod(
                  bindingId: m.bindingId,
                  state: 'active',
                  bank: '100000000111',
                  mask: '+7 ••• ••• 24 24',
                  bankName: activateWithName ? 'Сбербанк' : null,
                  last4: activateWithName ? '2424' : null,
                  chargeable: true,
                )
              : m,
      ];
    }
    return methods;
  }

  @override
  Future<SbpAttachResult> attach(String attachKey) async {
    attachKeys.add(attachKey);
    if (attachFailures > 0) {
      attachFailures -= 1;
      throw const SbpMethodsException('network_error');
    }
    // Как сервер: тот же ключ — та же привязка и та же ссылка, новый — новые.
    final index = attachKeys.toSet().toList().indexOf(attachKey);
    final suffix = index == 0 ? '' : '-$index';
    final result =
        attachResult ??
        SbpAttachResult(
          SbpMethod(bindingId: 'b-new$suffix', state: 'pending'),
          'https://bank.example/pay$suffix',
          expiresAt,
        );
    if (!methods.any((m) => m.bindingId == result.method!.bindingId)) {
      methods = [...methods, result.method!];
    }
    _listsSinceAttach = 0;
    _attachedBindingId = result.method?.bindingId;
    return result;
  }

  @override
  Future<void> detach(String bindingId) async {
    detachCalls += 1;
    methods = methods.where((m) => m.bindingId != bindingId).toList();
  }
}

class _EnglishL10nDelegate extends LocalizationsDelegate<L10n> {
  const _EnglishL10nDelegate();

  @override
  bool isSupported(Locale locale) => locale.languageCode == 'en';

  @override
  Future<L10n> load(Locale locale) => SynchronousFuture(L10nEn());

  @override
  bool shouldReload(_EnglishL10nDelegate old) => false;
}

Future<void> _pump(
  WidgetTester tester,
  SbpMethodsApi api, {
  Future<bool> Function(String)? openLink,
  ThemeData? theme,
  Locale locale = const Locale('ru'),
}) async {
  await tester.pumpWidget(
    MaterialApp(
      theme: theme,
      locale: locale,
      localizationsDelegates: [
        if (locale.languageCode == 'en') const _EnglishL10nDelegate(),
        ...L10n.localizationsDelegates,
      ],
      supportedLocales: L10n.supportedLocales,
      home: Scaffold(
        body: ListView(
          children: [
            SbpMethodsSection(
              baseUrl: 'auth.example',
              token: 'token',
              serverName: 'srv',
              api: api,
              openLink: openLink ?? (_) async => true,
            ),
          ],
        ),
      ),
    ),
  );
  // initState запускает загрузку; pumpAndSettle дожидается, пока флаг
  // загрузки снимется и индикатор исчезнет (иначе он анимирован бесконечно).
  await tester.pump();
  await tester.pumpAndSettle();
}

Future<void> _closeDialog(WidgetTester tester) async {
  final close = find.widgetWithText(TextButton, 'Закрыть');
  await tester.ensureVisible(close);
  await tester.tap(close);
  await tester.pumpAndSettle();
}

Future<void> _openBinding(WidgetTester tester) async {
  await tester.tap(find.byType(pf2.Pf2AddPaymentMethodButton));
  await tester.pumpAndSettle();
  await tester.tap(find.text('Счёт СБП').last);
  await tester.pumpAndSettle();
}

Future<List<String>> _openWithBanks(
  WidgetTester tester,
  _FakeApi api, {
  bool Function(String url)? opens,
}) async {
  final opened = <String>[];
  await _pump(
    tester,
    api,
    openLink: (url) async {
      opened.add(url);
      return opens?.call(url) ?? true;
    },
  );
  await _openBinding(tester);
  return opened;
}

void main() {
  setUp(SbpAttachAttempt.resetAll);

  group('Ссылка выбора банка для QR привязки', () {
    const subscription = 'https://sub.nspk.ru/$_qrc';

    test('сохраняет идентификатор и исходную строку параметров', () {
      for (final suffix in [
        '',
        '?ref=phone',
        '?type=03&tag=a%2Bb&tag=b+c&type=03&flag&return=%2Fx%3Fy%3D1',
      ]) {
        expect(
          sbpQrChooserUri(Uri.parse('$subscription$suffix')).toString(),
          '$_chooser$suffix',
        );
      }
    });

    test('возвращает исходный URI для остальных ссылок', () {
      expect(sbpQrChooserUri(null), isNull);
      for (final link in [
        'http://sub.nspk.ru/$_qrc',
        'https://sub.nspk.ru.example/$_qrc',
        'https://sub.nspk.ru/AS1',
        '${subscription}X',
        '$subscription/',
        'https://sub.nspk.ru/-${_qrc.substring(1)}',
        '$subscription?type=',
        '$subscription?type=02&type=03',
        '$subscription?type=03&type=02',
      ]) {
        final uri = Uri.parse(link);
        expect(sbpQrChooserUri(uri), uri, reason: link);
      }
    });
  });

  for (final width in [360.0, 1024.0]) {
    testWidgets('Основной счёт и недоступная карта при ширине $width', (
      tester,
    ) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = Size(width, 900);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      var selected = 'a';
      final writes = <String>[];
      var refreshes = 0;
      final api = SbpMethodsApi(
        baseUrl: 'auth.example',
        token: 'token',
        serverName: 'srv',
        client: MockClient((request) async {
          if (request.method == 'POST') {
            expect(request.url.path, '/api/account/payment-methods/default');
            expect(request.headers['Authorization'], 'Bearer token');
            expect(jsonDecode(request.body), {
              'server_name': 'srv',
              'binding_id': 'b',
            });
            writes.add(request.body);
            selected = 'b';
            return http.Response('{}', 200);
          }
          if (request.url.queryParameters['refresh'] == '1') refreshes++;
          return http.Response(
            jsonEncode({
              'methods': [
                for (final id in ['a', 'b'])
                  {
                    'binding_id': id,
                    'state': 'active',
                    'chargeable': true,
                    'bank_name': 'Bank $id',
                    'bank': '100000000111',
                    'last4': '2424',
                    'is_default': id == selected,
                  },
              ],
            }),
            200,
          );
        }),
      );
      addTearDown(api.close);
      await _pump(tester, api);
      Finder row(String bank) => find.widgetWithText(ListTile, bank);
      Finder badge(String bank) =>
          find.descendant(of: row(bank), matching: find.text('Основной'));
      expect(badge('Bank a'), findsOneWidget);
      final buttonWidth = tester
          .getSize(find.byType(pf2.Pf2AddPaymentMethodButton))
          .width;
      final contentWidth = tester.getSize(row('Bank a')).width;
      expect(
        buttonWidth,
        width == 360 ? equals(contentWidth) : lessThan(contentWidth),
      );
      final logo = tester.widget<Image>(
        find.descendant(of: row('Bank a'), matching: find.byType(Image)),
      );
      expect(
        (logo.image as AssetImage).keyName,
        'packages/pf2_recurrent_flutter/assets/banks/100000000111.webp',
      );
      final bytes = await tester.runAsync(
        () => rootBundle.load((logo.image as AssetImage).keyName),
      );
      expect(bytes!.lengthInBytes, greaterThan(0));
      await tester.tap(
        find.descendant(
          of: row('Bank b'),
          matching: find.text('Сделать основным'),
        ),
      );
      await tester.pumpAndSettle();
      expect(writes, hasLength(1));
      expect(refreshes, 1);
      expect(badge('Bank b'), findsOneWidget);
      expect(badge('Bank a'), findsNothing);
      await tester.tap(find.text('Добавить способ оплаты'));
      await tester.pumpAndSettle();
      expect(find.text('Счёт СБП').hitTestable(), findsOneWidget);
      expect(find.text('Пока недоступно'), findsOneWidget);
      await tester.tap(find.text('Банковская карта'));
      await tester.pumpAndSettle();
      expect(find.text('Пока недоступно'), findsOneWidget);
      expect(writes, hasLength(1));
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('AC:RL-sbp-account-bindings/1 привязку открывает кнопка SDK', (
    tester,
  ) async {
    final api = _FakeApi(const []);
    await _pump(tester, api);
    final add = find.byType(pf2.Pf2AddPaymentMethodButton);
    expect(add, findsOneWidget);
    await tester.tap(add);
    await tester.pumpAndSettle();
    expect(find.text('Добавить способ оплаты').hitTestable(), findsOneWidget);
    expect(api.attachKeys, isEmpty);
  });

  testWidgets('SDK preserves the English account flow', (tester) async {
    final api = _FakeApi(const []);
    await _pump(tester, api, locale: const Locale('en'));
    expect(find.byType(pf2.Pf2PaymentMethodsPanel), findsOneWidget);
    expect(find.text('Add payment method'), findsOneWidget);
    await tester.tap(find.byType(pf2.Pf2AddPaymentMethodButton));
    await tester.pumpAndSettle();
    expect(find.text('Add a payment method'), findsOneWidget);
    expect(find.text('Bank card'), findsOneWidget);
    expect(find.text('Temporarily unavailable'), findsOneWidget);
    await tester.tap(find.text('SBP account'));
    await tester.pumpAndSettle();
    expect(
      find.text('Scan the QR code to confirm with your bank.'),
      findsOneWidget,
    );
    await tester.tap(find.widgetWithText(TextButton, 'Close'));
    await tester.pumpAndSettle();
  }, variant: _desktop);

  testWidgets(
    'AC:RL-sbp-account-bindings/1 пустой список предлагает привязать счёт',
    (tester) async {
      final api = _FakeApi(const []);
      await _pump(tester, api);
      expect(find.text('Способы оплаты'), findsOneWidget);
      expect(find.text('Нет сохранённых способов'), findsOneWidget);
      expect(find.text('Добавить способ оплаты'), findsOneWidget);
    },
  );

  testWidgets(
    'AC:RL-sbp-checkout-order/15 кабинет: счёт без маски не пустой строкой',
    (tester) async {
      final api = _FakeApi([
        SbpMethod(
          bindingId: 'ec451df7-2371-49b3-aef8-00152d8ddaaa',
          state: 'active',
          chargeable: true,
          activatedAt: DateTime(2026, 12, 8, 17, 29),
        ),
      ]);
      await _pump(tester, api);
      expect(find.text('Счёт СБП от 08.12.2026 17:29'), findsOneWidget);
      expect(find.textContaining('ec451df7'), findsNothing);
    },
  );

  testWidgets(
    'AC:RL-sbp-checkout-order/15 кабинет: два счёта в одну минуту различимы',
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
    },
  );

  testWidgets('AC:RL-sbp-account-bindings/2 активный счёт: маска, состояние', (
    tester,
  ) async {
    final api = _FakeApi(const [
      SbpMethod(
        bindingId: 'b-1',
        state: 'active',
        bank: '100000000111',
        mask: '+7 ••• ••• 24 24',
        chargeable: true,
      ),
    ]);
    await _pump(tester, api);
    expect(find.text('Счёт СБП +7 ••• ••• 24 24'), findsOneWidget);
    // Код участника СБП — не название банка, человеку его не показываем.
    expect(find.textContaining('100000000111'), findsNothing);
    expect(find.text('Сделать основным'), findsOneWidget);
    expect(find.byIcon(Icons.link_off), findsOneWidget);
  });

  testWidgets(
    'AC:RL-sbp-account-bindings/2 из ответа сервера видны только активные счета',
    (tester) async {
      final api = SbpMethodsApi(
        baseUrl: 'auth.example',
        token: 'token',
        serverName: 'srv',
        client: MockClient(
          (_) async => http.Response(
            jsonEncode({
              'methods': [
                {
                  'binding_id': 'ozon',
                  'state': 'active',
                  'chargeable': true,
                  'bank_name': 'Озон Банк',
                  'last4': '9883',
                },
                {'binding_id': 'active', 'state': 'active', 'chargeable': true},
                {'binding_id': 'expired', 'state': 'expired'},
                {'binding_id': 'old', 'state': 'pending'},
                {'binding_id': 'latest', 'state': 'pending'},
              ],
            }),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          ),
        ),
      );
      addTearDown(api.close);

      await _pump(tester, api);

      expect(find.byType(ListTile), findsNWidgets(2));
      expect(find.text('Озон Банк'), findsOneWidget);
      expect(find.text('Счёт СБП · Тел. •••• 98-83'), findsOneWidget);
      expect(find.text('Счёт СБП'), findsOneWidget);
      expect(find.text('Окончание номера телефона недоступно'), findsNothing);
      expect(find.text('Ждёт подтверждения банка'), findsNothing);
      expect(find.text('Ссылка истекла'), findsNothing);
    },
    variant: const TargetPlatformVariant({
      TargetPlatform.android,
      TargetPlatform.iOS,
      TargetPlatform.macOS,
    }),
  );

  testWidgets(
    'AC:RL-sbp-account-bindings/2 при одних pending можно добавить первый счёт',
    (tester) async {
      final api = _FakeApi(const [
        SbpMethod(bindingId: 'b-1', state: 'pending', bank: '100000000111'),
      ]);
      await _pump(tester, api);
      expect(find.text('Нет сохранённых способов'), findsOneWidget);
      expect(find.byType(ListTile), findsNothing);
      await _openBinding(tester);
      expect(api.attachKeys, hasLength(1));
      await _closeDialog(tester);
      expect(find.text('Нет сохранённых способов'), findsOneWidget);
      expect(find.byType(ListTile), findsNothing);
    },
  );

  testWidgets(
    'AC:RL-sbp-account-bindings/3 AC:RL-sbp-checkout-order/4 отзыв только после подтверждения',
    (tester) async {
      final api = _FakeApi(const [
        SbpMethod(
          bindingId: 'b-1',
          state: 'active',
          bank: '100000000111',
          mask: '+7 ••• ••• 24 24',
          chargeable: true,
        ),
      ]);
      await _pump(tester, api);

      await tester.tap(find.byIcon(Icons.link_off));
      await tester.pumpAndSettle();
      expect(
        find.text(
          'Счёт СБП +7 ••• ••• 24 24 будет удален и больше не будет доступен для оплаты.',
        ),
        findsOneWidget,
      );

      await tester.tap(find.widgetWithText(TextButton, 'Оставить'));
      await tester.pumpAndSettle();
      expect(api.detachCalls, 0);

      await tester.tap(find.byIcon(Icons.link_off));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'Отвязать'));
      await tester.pumpAndSettle();
      expect(api.detachCalls, 1);
      expect(find.byType(AlertDialog), findsNothing);
      expect(api.refreshSeen, isTrue);
      expect(find.text('Счёт СБП +7 ••• ••• 24 24'), findsNothing);
    },
  );

  testWidgets('AC:RL-sbp-account-bindings/4 ошибка сервиса — текстом', (
    tester,
  ) async {
    final api = _FakeApi(const [])..failCode = 'payments_unavailable';
    await _pump(tester, api);
    expect(find.textContaining('Сервис оплаты недоступен'), findsOneWidget);
    expect(find.text('Повторить'), findsOneWidget);
  });

  testWidgets(
    'AC:RL-sbp-account-bindings/4 AC:RL-sbp-checkout-order/1 Android открывает выбранный банк из своего справочника',
    (tester) async {
      final api = _FakeApi(const [])..attachResult = _withBanks();
      final opened = await _openWithBanks(tester, api);
      final search = find.widgetWithText(TextField, 'Найти банк');
      expect(opened, isEmpty);
      expect(search, findsOneWidget);
      expect(find.text('Сбербанк'), findsOneWidget);
      expect(find.text('Т-Банк'), findsNothing);
      expect(find.text('Показать QR-код'), findsNothing);
      expect(find.byType(pf2.Pf2BindingQr), findsNothing);

      await tester.enterText(search, 'альфа');
      await tester.pump();
      expect(find.text('Сбербанк'), findsNothing);
      final bank = find.widgetWithText(ListTile, 'Альфа-Банк');
      final logo = tester.widget<Image>(
        find.descendant(of: bank, matching: find.byType(Image)),
      );
      expect(
        (logo.image as AssetImage).keyName,
        'packages/pf2_recurrent_flutter/assets/banks/100000000008.webp',
      );
      expect(opened, isEmpty);
      await tester.tap(bank);
      await tester.pumpAndSettle();
      expect(opened, [_androidBanks.last.url]);
      await _closeDialog(tester);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );

  testWidgets(
    'AC:RL-sbp-checkout-order/1 AC:RL-sbp-checkout-order/28 на компьютере QR ведёт на страницу выбора банка',
    (tester) async {
      final api = _FakeApi(const [])..attachResult = _withBanks();
      String? opened;
      await _pump(
        tester,
        api,
        theme: ThemeData.dark(),
        openLink: (url) async {
          opened = url;
          return true;
        },
      );
      await _openBinding(tester);
      final qr = tester.widget<pf2.Pf2BindingQr>(find.byType(pf2.Pf2BindingQr));
      expect(qr.controller.qrPayload, '$_chooser?type=03');
      expect(find.text('Найти банк'), findsNothing);
      expect(
        find.text('Отсканируйте QR-код и подтвердите привязку в банке.'),
        findsOneWidget,
      );
      expect(opened, isNull);

      await tester.tap(find.text('Открыть страницу банка'));
      await tester.pumpAndSettle();
      expect(opened, '$_chooser?type=03');
      await _closeDialog(tester);
    },
    variant: const TargetPlatformVariant({
      TargetPlatform.macOS,
      TargetPlatform.windows,
      TargetPlatform.linux,
    }),
  );

  testWidgets(
    'AC:RL-sbp-checkout-order/2 пока окно открыто, идёт опрос; active → «Счёт привязан»',
    (tester) async {
      final api = _FakeApi(const [
        SbpMethod(bindingId: 'earlier', state: 'active', chargeable: true),
        SbpMethod(bindingId: 'abandoned', state: 'pending'),
      ])..activateAfter = 22;
      await _pump(tester, api);
      await _openBinding(tester);
      expect(find.text('Счёт привязан'), findsNothing);
      expect(find.byType(pf2.Pf2BindingQr), findsOneWidget);

      final before = api.listCalls;
      // Банк подтверждает только открытую попытку, позже прежнего лимита в 30 с.
      for (var poll = 1; poll < 22; poll++) {
        await tester.pump(const Duration(milliseconds: 1500));
        expect(api.listCalls, before + poll);
        expect(find.text('Счёт привязан'), findsNothing);
      }

      await tester.pump(const Duration(milliseconds: 1500));
      await tester.pumpAndSettle();
      expect(find.text('Счёт привязан'), findsOneWidget);

      // Привязан — опрос остановлен.
      final settled = api.listCalls;
      await tester.pump(const Duration(seconds: 10));
      expect(api.listCalls, settled);

      await tester.tap(find.text('Готово'));
      await tester.pumpAndSettle();
      expect(find.text('Счёт СБП +7 ••• ••• 24 24'), findsOneWidget);
    },
    variant: _desktop,
  );

  testWidgets(
    'AC:RL-sbp-account-bindings/7 AC:RL-sbp-checkout-order/3 повторное открытие в пределах срока — тот же ключ и QR',
    (tester) async {
      final api = _FakeApi(const [])
        ..expiresAt = DateTime.now().add(const Duration(minutes: 30));
      final opened = <String>[];
      await _pump(
        tester,
        api,
        openLink: (url) async {
          opened.add(url);
          return true;
        },
      );
      for (var i = 0; i < 2; i++) {
        await _openBinding(tester);
        expect(find.byType(pf2.Pf2BindingQr), findsOneWidget);
        await tester.tap(find.text('Открыть страницу банка'));
        await tester.pumpAndSettle();
        await _closeDialog(tester);
      }
      expect(
        api.attachKeys.length,
        1,
        reason: 'ссылка открывается без повторного POST',
      );
      expect(opened, [
        'https://bank.example/pay',
        'https://bank.example/pay',
      ], reason: 'в пределах срока QR и ссылка те же');
    },
    variant: _desktop,
  );

  testWidgets(
    'AC:RL-sbp-account-bindings/7 повтор после сбоя идёт с тем же ключом',
    (tester) async {
      final api = _FakeApi(const [])..attachFailures = 1;
      await _pump(tester, api);
      await _openBinding(tester);
      await tester.tap(find.widgetWithText(FilledButton, 'Попробовать снова'));
      await tester.pumpAndSettle();
      expect(api.attachKeys.length, 2);
      expect(
        api.attachKeys[0],
        api.attachKeys[1],
        reason: 'повтор после сбоя обязан нести тот же ключ операции',
      );
      expect(find.byType(pf2.Pf2BindingQr), findsOneWidget);
      await _closeDialog(tester);
    },
    variant: _desktop,
  );

  testWidgets(
    'AC:RL-sbp-checkout-order/3 после истечения срока — «Новая ссылка» с новым ключом',
    (tester) async {
      // Срок короче запаса в 30 с: ссылка считается истёкшей при первом опросе.
      final api = _FakeApi(const [])
        ..expiresAt = DateTime.now().add(const Duration(seconds: 10));
      await _pump(tester, api);
      await _openBinding(tester);
      await tester.pump(const Duration(seconds: 3));
      await tester.pumpAndSettle();
      expect(
        find.textContaining('Срок действия QR-кода истёк'),
        findsOneWidget,
      );

      api.expiresAt = DateTime.now().add(const Duration(minutes: 30));
      await tester.tap(find.text('Получить новую ссылку'));
      await tester.pumpAndSettle();
      expect(api.attachKeys.length, 2);
      expect(api.attachKeys[1], isNot(api.attachKeys[0]));
      expect(find.byType(pf2.Pf2BindingQr), findsOneWidget);
      await _closeDialog(tester);
    },
    variant: _desktop,
  );

  testWidgets(
    'AC:RL-sbp-account-bindings/6 выключенный модуль не рисует раздел',
    (tester) async {
      final api = _FakeApi(const [])..failCode = 'payments_disabled';
      await _pump(tester, api);
      expect(find.text('Способы оплаты'), findsNothing);
      expect(find.text('Добавить способ оплаты'), findsNothing);
    },
  );

  test(
    'AC:RL-sbp-account-bindings/5 AC:RL-sbp-checkout-order/13 ключи есть в en и ru',
    () {
      // Ловушка проекта: без ключа в ru Flutter молча подставит английский.
      for (final file in ['lib/l10n/intl_en.arb', 'lib/l10n/intl_ru.arb']) {
        final arb = jsonDecode(File(file).readAsStringSync()) as Map;
        for (final key in _keys) {
          expect(arb.containsKey(key), isTrue, reason: 'нет $key в $file');
        }
      }
    },
  );

  test(
    'AC:RL-sbp-checkout-order/3 попытка привязки — своя у каждого аккаунта',
    () {
      SbpMethodsApi api(String token) => SbpMethodsApi(
        baseUrl: 'auth.example',
        token: token,
        serverName: 'srv',
      );
      final a = SbpAttachAttempt.of(api('token-a').attemptScope);
      final b = SbpAttachAttempt.of(api('token-b').attemptScope);
      expect(
        a.key,
        isNot(b.key),
        reason: 'два аккаунта одного сервера не делят ключ и ссылку',
      );
      expect(SbpAttachAttempt.of(api('token-a').attemptScope).key, a.key);
    },
  );

  test(
    'AC:RL-sbp-checkout-order/21 attach разбирает обе ссылки шлюза: QR и прямую в банк',
    () async {
      final api = SbpMethodsApi(
        baseUrl: 'auth.example',
        token: 't',
        serverName: 'srv',
        client: MockClient(
          (_) async => http.Response(
            jsonEncode({
              'method': {
                'binding_id': 'b1',
                'state': 'pending',
                'link_payload': 'https://sub.nspk.ru/AS1',
                'link_deep_link': 'sberpay://invoicing/v2?bankInvoiceId=1',
                'expires_at': '2026-12-09T13:00:00Z',
              },
            }),
            200,
          ),
        ),
      );
      final result = await api.attach('k');
      expect(result.link, 'https://sub.nspk.ru/AS1');
      expect(result.deepLink, 'sberpay://invoicing/v2?bankInvoiceId=1');
      expect(result.method?.bindingId, 'b1');
    },
  );

  testWidgets(
    'AC:RL-sbp-checkout-order/21 AC:RL-sbp-checkout-order/24 без мобильного справочника ссылка открывается по нажатию',
    (tester) async {
      final api = _FakeApi(const [])
        ..attachResult = const SbpAttachResult(
          SbpMethod(bindingId: 'b-new', state: 'pending'),
          _nspk,
          null,
          'sberpay://invoicing/v2?bankInvoiceId=1',
        );
      final opened = await _openWithBanks(tester, api);
      expect(opened, isEmpty);
      expect(find.text('Найти банк'), findsNothing);
      expect(find.byType(pf2.Pf2BindingQr), findsNothing);
      expect(find.text('Показать QR-код'), findsNothing);
      await tester.tap(find.text('Выбрать банк'));
      await tester.pumpAndSettle();
      expect(opened, [_nspk]);
      await _closeDialog(tester);
    },
    variant: const TargetPlatformVariant({
      TargetPlatform.android,
      TargetPlatform.iOS,
    }),
  );

  testWidgets(
    'AC:RL-sbp-checkout-order/21 на компьютере QR подписки без кнопки выбора банка',
    (tester) async {
      final api = _FakeApi(const [])
        ..attachResult = const SbpAttachResult(
          SbpMethod(bindingId: 'b-new', state: 'pending'),
          'https://sub.nspk.ru/AS1',
          null,
          'sberpay://invoicing/v2?bankInvoiceId=1',
        );
      final opened = <String>[];
      await _pump(
        tester,
        api,
        openLink: (url) async {
          opened.add(url);
          return true;
        },
      );
      await _openBinding(tester);
      final qr = tester.widget<pf2.Pf2BindingQr>(find.byType(pf2.Pf2BindingQr));
      expect(qr.controller.qrPayload, 'https://sub.nspk.ru/AS1');
      expect(opened, isEmpty);
      expect(find.text('Открыть страницу банка'), findsNothing);
      expect(find.textContaining('в приложении своего банка'), findsOneWidget);
      expect(find.text('Выбрать банк'), findsNothing);
      await _closeDialog(tester);
    },
    variant: _desktop,
  );

  testWidgets(
    'AC:RL-sbp-checkout-order/22 AC:RL-sbp-checkout-order/23 iOS: список банков, сам никуда не уходит, тап открывает ссылку ровно этого банка',
    (tester) async {
      final api = _FakeApi(const [])..attachResult = _withBanks();
      final opened = await _openWithBanks(tester, api);
      expect(opened, isEmpty, reason: 'при выборе банка авто-перехода нет');
      final search = find.widgetWithText(TextField, 'Найти банк');
      expect(search, findsOneWidget);
      expect(find.byType(pf2.Pf2BindingQr), findsNothing);
      expect(find.text('Открыть банк'), findsNothing);
      expect(find.text('Показать QR-код'), findsNothing);

      expect(find.text('Альфа-Банк'), findsNothing);
      for (final (bank, memberId) in [
        ('Т-Банк', '100000000004'),
        ('Банк ВТБ', '100000000005'),
        ('Сбербанк', '100000000111'),
      ]) {
        await tester.enterText(search, bank);
        await tester.pumpAndSettle();
        final row = find.widgetWithText(ListTile, bank);
        final logo = tester.widget<Image>(
          find.descendant(of: row, matching: find.byType(Image)),
        );
        expect(
          (logo.image as AssetImage).keyName,
          'packages/pf2_recurrent_flutter/assets/banks/$memberId.webp',
        );
        await tester.tap(row);
        await tester.pump();
      }
      expect(opened, [_tbankLink, _vtbLink, _sberLink]);
      await _closeDialog(tester);
    },
    variant: _ios,
  );

  testWidgets(
    'AC:RL-sbp-checkout-order/22 Сбербанк открывается по выбранной ссылке из справочника',
    (tester) async {
      const deep = 'sberpay://invoicing/v2?bankInvoiceId=1';
      final api = _FakeApi(const [])..attachResult = _withBanks(deepLink: deep);
      final opened = await _openWithBanks(tester, api);
      expect(opened, isEmpty);
      await tester.tap(find.text('Сбербанк'));
      await tester.pump();
      await tester.tap(find.text('Т-Банк'));
      await tester.pump();
      expect(opened, [_sberLink, _tbankLink]);
      await _closeDialog(tester);
    },
    variant: _ios,
  );

  testWidgets(
    'AC:RL-sbp-checkout-order/25 приложение банка не открылось — ошибка и выбор другого банка без QR',
    (tester) async {
      final api = _FakeApi(const [])..attachResult = _withBanks();
      final opened = await _openWithBanks(
        tester,
        api,
        opens: (url) => url != _tbankLink,
      );
      final search = find.widgetWithText(TextField, 'Найти банк');
      await tester.enterText(search, 'Т-Банк');
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(ListTile, 'Т-Банк'));
      await tester.pumpAndSettle();
      expect(opened, [_tbankLink]);
      expect(
        find.textContaining('Не удалось открыть приложение'),
        findsOneWidget,
      );
      expect(find.byType(pf2.Pf2BindingQr), findsNothing);
      expect(find.text('Показать QR-код'), findsNothing);
      expect(find.widgetWithText(TextField, 'Найти банк'), findsOneWidget);

      // Другой банк открылся — ошибка уходит.
      await tester.enterText(search, 'ВТБ');
      await tester.pumpAndSettle();
      await tester.tap(find.text('Банк ВТБ'));
      await tester.pumpAndSettle();
      expect(opened, [_tbankLink, _vtbLink]);
      expect(
        find.textContaining('Не удалось открыть приложение'),
        findsNothing,
      );
      expect(find.byType(pf2.Pf2BindingQr), findsNothing);
      await _closeDialog(tester);
    },
    variant: _ios,
  );

  testWidgets(
    'AC:RL-sbp-checkout-order/22 двойной тап по банку открывает его один раз',
    (tester) async {
      final api = _FakeApi(const [])..attachResult = _withBanks();
      final opened = <String>[];
      final gate = Completer<bool>();
      await _pump(
        tester,
        api,
        openLink: (url) {
          opened.add(url);
          return gate.future;
        },
      );
      await _openBinding(tester);
      await tester.tap(find.text('Т-Банк'));
      await tester.pump();
      await tester.tap(find.text('Т-Банк'));
      await tester.pump();
      gate.complete(true);
      await tester.pumpAndSettle();
      expect(opened, [_tbankLink]);
      await _closeDialog(tester);
    },
    variant: _ios,
  );

  testWidgets(
    'AC:RL-sbp-checkout-order/26 поиск банка: регистр и ё не важны, пустой результат — «Банк не найден»',
    (tester) async {
      final api = _FakeApi(const [])..attachResult = _withBanks();
      await _openWithBanks(tester, api);
      final search = find.widgetWithText(TextField, 'Найти банк');
      expect(search, findsOneWidget, reason: 'можно найти банк по названию');

      await tester.enterText(search, 'втб');
      await tester.pump();
      expect(find.text('Банк ВТБ'), findsOneWidget);
      expect(find.text('Сбербанк'), findsNothing);

      await tester.enterText(search, 'ЕЛКА');
      await tester.pump();
      expect(find.text('Ёлка-Банк'), findsOneWidget);

      await tester.enterText(search, 'нет такого');
      await tester.pump();
      expect(find.text('Банк не найден'), findsOneWidget);
      await _closeDialog(tester);
    },
    variant: _ios,
  );

  testWidgets(
    'AC:RL-sbp-checkout-order/22 список берётся по платформе: iOS — свой справочник',
    (tester) async {
      final api = _FakeApi(const [])..attachResult = _withBanks();
      final opened = await _openWithBanks(tester, api);
      final first = tester.widget<ListTile>(find.byType(ListTile).first);
      expect(
        (first.title as Text).data,
        'Сбербанк',
        reason: 'порядок iOS-списка',
      );
      await tester.tap(find.byType(ListTile).first);
      await tester.pump();
      expect(opened, [_sberLink]);
      await _closeDialog(tester);
    },
    variant: _ios,
  );

  testWidgets(
    'AC:RL-sbp-checkout-order/27 окно «Счёт привязан» и кабинет показывают один банк и окончание телефона',
    (tester) async {
      final api = _FakeApi(const [])
        ..attachResult = _withBanks()
        ..activateAfter = 1
        ..activateWithName = true;
      await _openWithBanks(tester, api);
      await tester.pump(const Duration(seconds: 3));
      await tester.pumpAndSettle();
      expect(find.text('Счёт привязан'), findsOneWidget);
      expect(find.text('СБП Сбербанк, •••• 24-24'), findsOneWidget);
      expect(find.textContaining('100000000111'), findsNothing);
      await tester.tap(find.text('Готово'));
      await tester.pumpAndSettle();
      expect(find.text('Сбербанк'), findsOneWidget);
      expect(find.text('Счёт СБП · Тел. •••• 24-24'), findsOneWidget);
    },
  );

  test(
    'AC:RL-sbp-checkout-order/27 подпись счёта: банк, last4 и запасные варианты',
    () async {
      final l10n = await L10n.delegate.load(const Locale('ru'));
      String label(SbpMethod m) => sbpMethodLabel(l10n, m);
      const id = 'b';
      expect(
        label(
          const SbpMethod(
            bindingId: id,
            state: 'active',
            bankName: 'Т-Банк',
            last4: '1234',
            mask: '+7******1234',
          ),
        ),
        'СБП Т-Банк, •••• 12-34',
      );
      expect(
        label(
          const SbpMethod(
            bindingId: id,
            state: 'active',
            bankName: 'Т-Банк',
            mask: '***-**-12',
          ),
        ),
        'СБП Т-Банк, ***-**-12',
      );
      expect(
        label(
          const SbpMethod(bindingId: id, state: 'active', bankName: 'Т-Банк'),
        ),
        'СБП Т-Банк',
      );
      expect(
        label(const SbpMethod(bindingId: id, state: 'active', last4: '2424')),
        'Счёт СБП •••• 24-24',
      );
      expect(
        label(
          const SbpMethod(
            bindingId: id,
            state: 'active',
            bank: '100000000111',
            mask: '+7 ••• 24',
          ),
        ),
        'Счёт СБП +7 ••• 24',
        reason: 'старый сервер без bank_name — прежняя подпись',
      );
      expect(
        label(
          const SbpMethod(
            bindingId: id,
            state: 'active',
            bankName: 'Т-Банк',
            last4: '12a4',
            mask: 'm',
          ),
        ),
        'СБП Т-Банк, m',
      );
    },
  );

  test(
    'AC:RL-sbp-checkout-order/29 attach берёт bank_options, ссылки вне allowlist отбрасывает',
    () async {
      final api = SbpMethodsApi(
        baseUrl: 'auth.example',
        token: 't',
        serverName: 'srv',
        client: MockClient(
          (_) async => http.Response.bytes(
            utf8.encode(
              jsonEncode({
                'method': {
                  'binding_id': 'b1',
                  'state': 'pending',
                  'link_payload': _nspk,
                  'bank_name': null,
                  'bank_options': {
                    'android': [
                      {'name': 'Сбербанк', 'url': _sberLink},
                      {'name': 'Т-Банк', 'url': _tbankLink},
                      {'name': 'Злой', 'url': 'javascript:alert(1)'},
                      {
                        'name': 'Логин',
                        'url': 'https://u:p@evil.example/$_qrc',
                      },
                      {
                        'name': 'Порт',
                        'url': 'https://evil.example:8443/$_qrc',
                      },
                      {
                        'name': 'Чужая схема',
                        'url': 'bank100000000111://evil.example/$_qrc',
                      },
                      {
                        'name': 'intent',
                        'url': 'intent://sub.nspk.ru/$_qrc#Intent;end',
                      },
                      {'name': 'Пробел', 'url': 'https://a.example/ $_qrc'},
                      {'name': '', 'url': _vtbLink},
                      'мусор',
                    ],
                    'ios': 'не список',
                  },
                },
              }),
            ),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          ),
        ),
      );
      final result = await api.attach('k');
      expect(result.bankOptions.keys, ['android']);
      expect(
        [for (final o in result.bankOptions['android']!) o.name],
        ['Сбербанк', 'Т-Банк'],
      );
      // Старый ответ без поля — пустой выбор, прежнее поведение (AC-24).
      final old = SbpMethodsApi(
        baseUrl: 'auth.example',
        token: 't',
        serverName: 'srv',
        client: MockClient(
          (_) async => http.Response(
            jsonEncode({
              'method': {
                'binding_id': 'b1',
                'state': 'pending',
                'link_payload': _nspk,
              },
            }),
            200,
          ),
        ),
      );
      expect((await old.attach('k')).bankOptions, isEmpty);
    },
  );

  test(
    'AC:RL-sbp-checkout-order/24 повтор без списка не стирает уже полученный',
    () {
      final attempt = SbpAttachAttempt.of('scope-x');
      attempt.remember(_withBanks());
      attempt.remember(const SbpAttachResult(null, _nspk));
      expect(attempt.bankOptions['android'], _androidBanks);
    },
  );

  test(
    'AC:RL-sbp-checkout-order/24 новая ссылка без списка сбрасывает список прежней попытки',
    () {
      final attempt = SbpAttachAttempt.of('scope-y');
      attempt.remember(_withBanks());
      attempt.remember(
        const SbpAttachResult(
          null,
          'https://sub.nspk.ru/BS2B0000000000000000000000000099',
        ),
      );
      expect(attempt.bankOptions, isEmpty);
    },
  );

  testWidgets(
    'AC:RL-sbp-checkout-order/29 банки со ссылкой на чужой qrcId не показываются',
    (tester) async {
      final api = _FakeApi(const [])
        ..attachResult = SbpAttachResult(
          const SbpMethod(bindingId: 'b-new', state: 'pending'),
          _nspk,
          null,
          null,
          {
            'ios': [
              const SbpBankOption('Т-Банк', _tbankLink),
              const SbpBankOption(
                'Подмена',
                'https://www.tbank-online.com/qr-sub/BS9Z0000000000000000000000000000',
              ),
            ],
          },
        );
      await _openWithBanks(tester, api);
      expect(find.text('Т-Банк'), findsOneWidget);
      expect(find.text('Подмена'), findsNothing);
      await _closeDialog(tester);
    },
    variant: _ios,
  );
}

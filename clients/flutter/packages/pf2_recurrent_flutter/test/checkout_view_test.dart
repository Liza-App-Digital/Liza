import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:pf2_recurrent_flutter/pf2_recurrent_flutter.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:url_launcher_platform_interface/url_launcher_platform_interface.dart';

import 'snapshot_fixture.dart';

void main() {
  const encodedPayload = 'https://bank.test/confirm?reference=%7EFoo%2fBar';

  testWidgets(
      'bank search without a direct link resumes the same order on mobile',
      (tester) async {
    const qrId = 'AR50803R2RH0LJ2A9RTU038L6NT5RU1M';
    const subscription = 'https://sub.nspk.ru/$qrId?type=03';
    const ozon = 'https://bank.test/binding/$qrId?type=03';
    final methods = <String>[];
    final platforms = <String?>[];
    final opened = <Uri>[];
    var binding = <String, Object?>{};
    var installed = false;
    final api = MerchantCheckoutClient(
      baseUri: Uri.parse('https://merchant.test'),
      accessToken: () async => 'session',
      client: MockClient((request) async {
        platforms.add(request.headers['X-PF2-Platform']);
        methods.add('${request.method} ${request.url.path}');
        if (request.method == 'POST') {
          binding = snapshot(binding: 'pending', url: subscription)
            ..['bindingDeepLink'] = 'sberpay://invoicing/v2?fixture=1'
            ..['bindingBankOptions'] = [
              {'name': 'Озон Банк', 'url': ozon},
              {
                'name': 'Сбербанк',
                'url': 'bank100000000111://sub.nspk.ru/$qrId?type=03',
              },
              {'name': 'Общая ссылка', 'url': subscription},
            ];
        }
        return http.Response.bytes(
          utf8.encode(jsonEncode(binding.isEmpty ? snapshot() : binding)),
          200,
        );
      }),
    );
    addTearDown(api.close);
    final controller = _BankOptionsOnlyController(api: api, orderRef: orderRef);
    addTearDown(controller.dispose);

    await tester.binding.setSurfaceSize(const Size(350, 750));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Pf2CheckoutView(
          controller: controller,
          openBankUrl: (uri) async {
            opened.add(uri);
            return installed;
          },
        ),
      ),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Добавить счёт СБП'));
    await tester.pumpAndSettle();
    expect(find.byType(BottomSheet), findsOneWidget);
    expect(find.byType(AlertDialog), findsNothing);
    expect(find.byType(QrImageView), findsNothing);
    expect(opened, isEmpty);

    expect(find.byType(Pf2BindingQr), findsNothing);
    expect(find.textContaining('QR'), findsNothing);
    final close = find.byTooltip('Закрыть');
    expect(close.hitTestable(), findsOneWidget);
    await tester.tap(close);
    await tester.pumpAndSettle();
    expect(find.byType(BottomSheet), findsNothing);
    await tester.tap(find.text('Добавить счёт СБП'));
    await tester.pumpAndSettle();
    expect(find.text('Сбербанк'), findsOneWidget);
    expect(
        find.image(const AssetImage('assets/banks/100000000273.webp',
            package: 'pf2_recurrent_flutter')),
        findsOneWidget);
    final divider = find.descendant(
        of: find.byType(BottomSheet), matching: find.byType(Divider));
    expect(
        tester.getBottomLeft(divider).dy + 12,
        lessThanOrEqualTo(
            tester.getTopLeft(find.widgetWithText(TextButton, 'Закрыть')).dy));
    await tester.enterText(find.byType(TextField), 'озон');
    await tester.pumpAndSettle();
    expect(find.text('Сбербанк'), findsNothing);
    expect(find.text('Общая ссылка'), findsNothing);
    await tester.tap(find.text('Озон Банк'));
    await tester.pumpAndSettle();
    expect(opened, [Uri.parse(ozon)]);
    expect(
        find.textContaining('Не удалось открыть приложение'), findsOneWidget);
    expect(find.byType(Pf2BindingQr), findsNothing);
    expect(find.textContaining('QR'), findsNothing);

    installed = true;
    await tester.tap(find.text('Озон Банк'));
    await tester.pumpAndSettle();
    expect(opened, [Uri.parse(ozon), Uri.parse(ozon)]);
    expect(find.byType(QrImageView), findsNothing);

    binding = snapshot(binding: 'active')
      ..['paymentMethodDisplay'] = {
        'paymentMethod': 'sbp',
        'bankName': 'Озон Банк',
        'last4': '9883',
        'label': 'Счёт СБП · 1',
      };
    final AppLifecycleState? original = tester.binding.lifecycleState;
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pump();
    final requestsBeforeResume = methods.length;
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    await tester.pumpAndSettle();

    expect(methods.take(2), [
      'GET /checkout/$orderRef',
      'POST /checkout/$orderRef/binding',
    ]);
    expect(methods.skip(2), everyElement('GET /checkout/$orderRef'));
    expect(methods.skip(requestsBeforeResume), ['GET /checkout/$orderRef']);
    expect(platforms, everyElement(defaultTargetPlatform.name.toLowerCase()));
    expect(find.text('Счёт привязан'), findsOneWidget);
    expect(find.byType(QrImageView), findsNothing);
    await tester.tap(find.text('Готово'));
    await tester.pumpAndSettle();
    expect(find.text('СБП Озон Банк, •••• 98-83'), findsOneWidget);
    expect(find.text('Окончание номера телефона'), findsOneWidget);
    expect(find.text('Счёт СБП · 1'), findsNothing);
    expect(find.text('Оплатить 123,45 ₽'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    if (original != null) {
      tester.binding.handleAppLifecycleStateChanged(original);
    }
  },
      variant: const TargetPlatformVariant(
          {TargetPlatform.android, TargetPlatform.iOS}));

  testWidgets(
      'adding an SBP account offers bank search before launching externally',
      (tester) async {
    const id = 'AR50803R2RH0LJ2A9RTU038L6NT5RU1M';
    const direct = 'https://sub.nspk.ru/$id?type=03';
    const ozon = 'bank100000000273://sub.nspk.ru/$id?type=03';
    const banks = [
      {
        'name': 'Озон Банк',
        'url': ozon,
        'logoUrl': 'https://logos.test/ozon.png',
      },
      {
        'name': 'Сбербанк',
        'url': 'https://sber.test/$id',
        'logoUrl': 'https://logos.test/logo100000000111.png',
      },
      {'name': 'Банк 100000000004', 'url': 'https://bank.test/$id'},
    ];
    String? currentUrl;
    final launcher = _RecordingLauncher();
    final original = UrlLauncherPlatform.instance;
    UrlLauncherPlatform.instance = launcher;
    addTearDown(() => UrlLauncherPlatform.instance = original);
    final api = MerchantCheckoutClient(
      baseUri: Uri.parse('https://merchant.test'),
      accessToken: () async => 'session',
      client: MockClient((request) async {
        final binding = snapshot(binding: 'pending', url: currentUrl);
        if (request.headers['X-PF2-Platform'] ==
            defaultTargetPlatform.name.toLowerCase()) {
          binding['bindingBankOptions'] = banks;
        }
        return http.Response.bytes(utf8.encode(jsonEncode(binding)), 200);
      }),
    );
    addTearDown(api.close);
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
          body: Pf2AddPaymentMethodButton(api: api, orderRef: orderRef)),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Добавить способ'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Счёт СБП'));
    await tester.pumpAndSettle();
    expect(launcher.urls, isEmpty);

    currentUrl = direct;
    await tester.pump(const Duration(seconds: 3));
    await tester.pumpAndSettle();
    expect(launcher.urls, isEmpty);
    expect(find.byType(BottomSheet), findsOneWidget);
    expect(find.text('Найти банк'), findsOneWidget);
    expect(find.text('Выбрать банк'), findsNothing);
    expect(find.text('Открыть банк'), findsNothing);
    expect(find.textContaining('QR'), findsNothing);
    expect(find.byType(Pf2BindingQr), findsNothing);
    for (final entry in {
      'Озон Банк': '100000000273',
      'Сбербанк': '100000000111',
      'Банк 100000000004': '100000000004',
    }.entries) {
      expect(
          find.descendant(
            of: find.widgetWithText(ListTile, entry.key),
            matching: find.image(AssetImage('assets/banks/${entry.value}.webp',
                package: 'pf2_recurrent_flutter')),
          ),
          findsOneWidget);
    }
    await tester.enterText(find.byType(TextField), 'озон');
    await tester.pumpAndSettle();
    expect(find.text('Сбербанк'), findsNothing);
    expect(launcher.urls, isEmpty);

    await tester.tap(find.text('Озон Банк'));
    await tester.pumpAndSettle();
    expect(launcher.urls, [ozon]);
    expect(
        find.textContaining('Не удалось открыть приложение'), findsOneWidget);
    expect(find.byType(Pf2BindingQr), findsNothing);
    expect(find.textContaining('QR'), findsNothing);
    launcher.available = true;
    await tester.tap(find.text('Озон Банк'));
    await tester.pumpAndSettle();
    expect(launcher.urls, [ozon, ozon]);
    expect(
        launcher.modes, everyElement(PreferredLaunchMode.externalApplication));
    expect(find.textContaining('Не удалось открыть'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  },
      variant: const TargetPlatformVariant(
          {TargetPlatform.android, TargetPlatform.iOS}));

  testWidgets('mobile offers the direct link when the bank list is empty',
      (tester) async {
    const direct = 'https://sub.nspk.ru/AR50803R2RH0LJ2A9RTU038L6NT5RU1M';
    final launcher = _RecordingLauncher();
    final original = UrlLauncherPlatform.instance;
    UrlLauncherPlatform.instance = launcher;
    addTearDown(() => UrlLauncherPlatform.instance = original);
    final api = MerchantCheckoutClient(
      baseUri: Uri.parse('https://merchant.test'),
      accessToken: () async => 'session',
      client: MockClient((_) async => http.Response(
          jsonEncode(snapshot(binding: 'pending', url: direct)), 200)),
    );
    addTearDown(api.close);
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: Pf2CheckoutView(api: api, orderRef: orderRef)),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Добавить счёт СБП'));
    await tester.pumpAndSettle();
    expect(launcher.urls, isEmpty);
    expect(find.byType(TextField), findsNothing);
    await tester.tap(find.text('Выбрать банк'));
    await tester.pumpAndSettle();
    expect(launcher.urls, [direct]);
    if (defaultTargetPlatform == TargetPlatform.android) {
      expect(launcher.modes, [PreferredLaunchMode.externalApplication]);
    }
    expect(find.textContaining('Не удалось открыть'), findsOneWidget);
    expect(find.textContaining('QR'), findsNothing);
    expect(find.byType(Pf2BindingQr), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  },
      variant: const TargetPlatformVariant(
          {TargetPlatform.android, TargetPlatform.iOS}));

  testWidgets('a desktop NSPK link without bank options stays a scannable QR',
      (tester) async {
    final api = MerchantCheckoutClient(
      baseUri: Uri.parse('https://merchant.test'),
      accessToken: () async => 'session',
      client: MockClient((request) async => http.Response(
          jsonEncode(snapshot(
            binding: 'pending',
            url: 'https://sub.nspk.ru/AR50803R2RH0LJ2A9RTU038L6NT5RU1M',
          )),
          200)),
    );
    addTearDown(api.close);
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: Pf2CheckoutView(api: api, orderRef: orderRef)),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Добавить счёт СБП'));
    await tester.pumpAndSettle();
    expect(find.text('Выбрать банк'), findsNothing);
    expect(find.text('Открыть страницу банка'), findsNothing);
    expect(find.byType(Pf2BindingQr), findsOneWidget);
    expect(find.byType(QrImageView), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  }, variant: const TargetPlatformVariant({TargetPlatform.macOS}));

  testWidgets('a merchant limit has a dedicated message and no automatic retry',
      (tester) async {
    final requests = <String>[];
    final api = MerchantCheckoutClient(
      baseUri: Uri.parse('https://merchant.test'),
      accessToken: () async => 'session',
      client: MockClient((request) async {
        requests.add(request.method);
        return request.method == 'POST'
            ? http.Response('{"code":"bindings_limit"}', 409)
            : http.Response(jsonEncode(snapshot()), 200);
      }),
    );
    addTearDown(api.close);
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: Pf2CheckoutView(api: api, orderRef: orderRef)),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Добавить счёт СБП'));
    await tester.pumpAndSettle();
    expect(find.text('Достигнут лимит счетов'), findsOneWidget);
    expect(find.text('Проверить статус'), findsNothing);
    expect(requests, ['GET', 'POST']);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final brightness in Brightness.values) {
    testWidgets('desktop QR stays in place during a poll ($brightness)',
        (tester) async {
      await tester.binding.setSurfaceSize(const Size(1100, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final pendingRead = Completer<void>();
      var delayPoll = false;
      final binding = snapshot(binding: 'pending', url: bankUrl)
        ..['bindingExpiresAt'] = DateTime.now()
            .toUtc()
            .add(const Duration(minutes: 5))
            .toIso8601String();
      final api = MerchantCheckoutClient(
        baseUri: Uri.parse('https://merchant.test'),
        accessToken: () async => 'session',
        client: MockClient((request) async {
          if (delayPoll) await pendingRead.future;
          return http.Response(jsonEncode(binding), 200);
        }),
      );
      addTearDown(api.close);
      await tester.pumpWidget(MaterialApp(
          theme: ThemeData(brightness: brightness),
          home: Scaffold(body: Pf2CheckoutView(api: api, orderRef: orderRef))));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Добавить счёт СБП'));
      await tester.pumpAndSettle();
      final qr = find.byType(QrImageView);
      final header = find.byWidget(
          tester.widget<AlertDialog>(find.byType(AlertDialog)).title!);
      final close = find.byTooltip('Закрыть');
      expect(find.descendant(of: header, matching: close), findsOneWidget);
      final heading =
          find.descendant(of: header, matching: find.text('Добавить счёт СБП'));
      expect(find.descendant(of: close, matching: find.byIcon(Icons.close)),
          findsOneWidget);
      expect(tester.getRect(heading).right,
          lessThanOrEqualTo(tester.getRect(close).left));
      final footer = find.descendant(
          of: find.byType(AlertDialog),
          matching: find.text('Проверить статус'));
      expect(tester.getSize(qr), const Size.square(200));
      final card = find.ancestor(
          of: qr,
          matching: find.byWidgetPredicate((w) =>
              w is DecoratedBox &&
              w.decoration is BoxDecoration &&
              (w.decoration as BoxDecoration).borderRadius ==
                  BorderRadius.circular(16)));
      final decoration =
          tester.widget<DecoratedBox>(card).decoration as BoxDecoration;
      expect(decoration.color, Colors.white);
      expect(
          decoration.border,
          Border.all(
              color: Theme.of(tester.element(qr)).colorScheme.outlineVariant));
      expect(tester.getRect(qr).left - tester.getRect(card).left,
          greaterThanOrEqualTo(16));
      expect(
          tester.getRect(card).top, greaterThan(tester.getRect(close).bottom));
      final timer = find.textContaining('QR действует ещё');
      final clock = tester.widget<Icon>(find.byIcon(Icons.schedule));
      expect(clock.size, 16);
      expect(clock.color,
          Theme.of(tester.element(qr)).colorScheme.onSurfaceVariant);
      expect(tester.widget<Text>(timer).data,
          matches(r'^QR действует ещё [0-9]{2}:[0-5][0-9]$'));
      expect(tester.getRect(timer).top - tester.getRect(card).bottom,
          greaterThanOrEqualTo(12));
      final surface = find.descendant(
          of: find.byType(Dialog),
          matching: find.byWidgetPredicate(
              (w) => w is Material && w.type == MaterialType.card));
      final bounds = tester.getRect(surface);
      expect(bounds.width, lessThanOrEqualTo(420));
      final buttonBounds = tester.getRect(footer);
      delayPoll = true;
      await tester.pump(const Duration(milliseconds: 1500));
      expect(
          tester
              .widget<OutlinedButton>(find.ancestor(
                  of: footer, matching: find.byType(OutlinedButton)))
              .onPressed,
          isNull);
      expect(tester.getRect(surface), bounds);
      expect(tester.getRect(footer), buttonBounds);
      pendingRead.complete();
      await tester.pump();
      await tester.tap(close);
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
    }, variant: const TargetPlatformVariant({TargetPlatform.macOS}));
  }

  testWidgets('desktop preserves the QR and opens the current bank page',
      (tester) async {
    const renewedPayload = 'https://bank.test/confirm?reference=second';
    var binding = snapshot(binding: 'pending', url: encodedPayload);
    final opened = <Uri>[];
    final commands = <String>[];
    final api = MerchantCheckoutClient(
      baseUri: Uri.parse('https://merchant.test'),
      accessToken: () async => 'session',
      client: MockClient((request) async {
        if (request.method == 'POST') {
          commands.add(request.url.path);
          binding = snapshot(binding: 'pending', url: renewedPayload);
        }
        return http.Response(jsonEncode(binding), 200);
      }),
    );
    addTearDown(api.close);
    await tester.binding.setSurfaceSize(const Size(440, 760));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(MaterialApp(
      theme: ThemeData.dark(),
      home: Scaffold(
        body: Pf2CheckoutView(
          api: api,
          orderRef: orderRef,
          openBankUrl: (url) async {
            opened.add(url);
            return true;
          },
        ),
      ),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Добавить счёт СБП'));
    await tester.pumpAndSettle();
    final qr = find.byType(QrImageView);
    expect(tester.widget<QrImageView>(qr).backgroundColor, Colors.white);
    expect(
        tester.widget<QrImageView>(qr).padding.left, greaterThanOrEqualTo(25));
    final painted = tester.widget<CustomPaint>(
        find.descendant(of: qr, matching: find.byType(CustomPaint)));
    final actual = TestRecordingCanvas();
    painted.painter!.paint(actual, const Size.square(126));
    final reference = TestRecordingCanvas();
    QrPainter(data: encodedPayload, version: QrVersions.auto, gapless: true)
        .paint(reference, const Size.square(126));
    expect(actual.invocations.map((i) => i.toString()),
        reference.invocations.map((i) => i.toString()));
    expect(find.text('Выбрать банк'), findsNothing);

    final openBank = find.text('Открыть страницу банка');
    await tester.tap(openBank);
    await tester.pumpAndSettle();
    expect(opened, [Uri.parse(encodedPayload)]);
    expect(qr, findsOneWidget);

    await tester.tap(find.text('Закрыть'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Добавить счёт СБП'));
    await tester.pumpAndSettle();
    await tester.tap(openBank);
    await tester.pumpAndSettle();
    expect(opened, List.filled(2, Uri.parse(encodedPayload)));
    expect(commands, isEmpty);

    binding = snapshot(binding: 'expired', actions: ['binding']);
    await tester.tap(find.text('Проверить статус'));
    await tester.pumpAndSettle();
    expect(openBank, findsNothing);
    await tester.tap(find.text('Получить новую ссылку'));
    await tester.pumpAndSettle();
    await tester.tap(openBank);
    await tester.pumpAndSettle();
    expect(opened.last, Uri.parse(renewedPayload));

    binding = snapshot(binding: 'active');
    await tester.pump(const Duration(seconds: 3));
    await tester.pumpAndSettle();
    expect(find.text('Счёт привязан'), findsOneWidget);
    expect(openBank, findsNothing);
    expect(commands, ['/checkout/$orderRef/binding']);
    await tester.pumpWidget(const SizedBox.shrink());
  }, variant: const TargetPlatformVariant({TargetPlatform.macOS}));

  testWidgets(
      'reopening the Android sheet resumes the attempt and waits for a tap',
      (tester) async {
    final commands = <String>[];
    final opened = <Uri>[];
    final bindingResponse = Completer<void>();
    String? binding;
    String? charge;
    final api = MerchantCheckoutClient(
      baseUri: Uri.parse('https://merchant.test'),
      accessToken: () async => 'session',
      client: MockClient((request) async {
        if (request.method == 'POST') {
          commands.add(request.url.pathSegments.last);
          switch (request.url.pathSegments.last) {
            case 'binding':
              await bindingResponse.future;
              binding = 'pending';
              break;
            case 'charge':
              charge = 'pending';
              break;
          }
        }
        return http.Response(
            jsonEncode(snapshot(
                binding: binding,
                charge: charge,
                url: binding == 'pending' ? bankUrl : null)),
            200);
      }),
    );
    addTearDown(api.close);
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
          body: Pf2CheckoutView(
        api: api,
        orderRef: orderRef,
        openBankUrl: (url) async {
          opened.add(url);
          return true;
        },
      )),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Добавить счёт СБП'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    expect(find.text('Готовим ссылку для банка…'), findsOneWidget);
    await tester.tap(find.text('Закрыть'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    bindingResponse.complete();
    await tester.pumpAndSettle();
    expect(opened, isEmpty);
    expect(find.byType(QrImageView), findsNothing);
    expect(find.textContaining('подтверждения'), findsNothing);
    expect(find.text('Проверить статус'), findsNothing);
    expect(find.byType(Pf2SavedPaymentMethodTile), findsNothing);

    await tester.tap(find.text('Добавить счёт СБП'));
    await tester.pumpAndSettle();
    expect(opened, isEmpty);
    await tester.tap(find.text('Выбрать банк'));
    await tester.pumpAndSettle();
    expect(opened, [Uri.parse(bankUrl)]);
    expect(commands, ['binding']);
    await tester.tap(find.text('Закрыть'));
    await tester.pumpAndSettle();

    binding = 'active';
    await tester.pump(const Duration(seconds: 3));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(find.text('Счёт СБП'), findsOneWidget);
    expect(commands, ['binding']);

    await tester.tap(find.text('Оплатить 123,45 ₽'));
    await tester.pumpAndSettle();
    expect(commands, ['binding', 'charge']);
    expect(find.byType(AlertDialog), findsNothing);
    expect(find.text('Оплата · В обработке'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  }, variant: const TargetPlatformVariant({TargetPlatform.android}));

  testWidgets('polling stops after the configured number of pending reads',
      (tester) async {
    final methods = <String>[];
    final api = MerchantCheckoutClient(
      baseUri: Uri.parse('https://merchant.test'),
      accessToken: () async => 'session',
      client: MockClient((request) async {
        methods.add(request.method);
        return http.Response(
          jsonEncode(snapshot(binding: 'active', charge: 'pending')),
          200,
        );
      }),
    );
    final controller = CheckoutController(
      api: api,
      orderRef: orderRef,
      pollInterval: const Duration(seconds: 1),
      maxPollAttempts: 2,
    );
    addTearDown(api.close);
    addTearDown(controller.dispose);

    await controller.refresh();
    expect(methods, ['GET']);
    expect(controller.snapshot?.chargeStatus, ChargeStatus.pending,
        reason: controller.message);
    await tester.pump(const Duration(seconds: 1));
    expect(methods, ['GET', 'GET']);
    await tester.pump(const Duration(seconds: 1));
    expect(methods, ['GET', 'GET', 'GET']);
    await tester.pump(const Duration(seconds: 10));
    expect(methods, ['GET', 'GET', 'GET']);
    expect(controller.canCharge, isFalse);
  });

  testWidgets(
      'initial loading hides status refresh until a failed read completes',
      (tester) async {
    final pending = Completer<http.Response>();
    final api = MerchantCheckoutClient(
      baseUri: Uri.parse('https://merchant.test'),
      accessToken: () async => 'session',
      client: MockClient((_) => pending.future),
    );
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(body: Pf2CheckoutView(api: api, orderRef: orderRef))));
    await tester.pump();
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    expect(find.text('Проверить статус'), findsNothing);

    pending.complete(http.Response('', 503));
    await tester.pumpAndSettle();
    expect(find.text('Проверить статус'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final status in [null, 'expired', 'failed', 'revoked']) {
    testWidgets('refresh error is recoverable with cached binding $status',
        (tester) async {
      var healthy = true;
      final api = MerchantCheckoutClient(
        baseUri: Uri.parse('https://merchant.test'),
        accessToken: () async => 'session',
        client: MockClient((request) async {
          expect(request.method, 'GET');
          return healthy
              ? http.Response(
                  jsonEncode(snapshot(binding: status, actions: ['binding'])),
                  200)
              : http.Response('service debug data', 503);
        }),
      );
      final controller = CheckoutController(api: api, orderRef: orderRef);
      addTearDown(controller.dispose);
      await tester.pumpWidget(MaterialApp(
          home: Scaffold(body: Pf2CheckoutView(controller: controller))));
      await tester.pumpAndSettle();
      healthy = false;
      await controller.refresh();
      await tester.pumpAndSettle();
      expect(find.textContaining('Не удалось связаться'), findsOneWidget);
      expect(find.textContaining('503'), findsNothing);
      expect(
          tester
              .widget<FilledButton>(
                  find.widgetWithText(FilledButton, 'Добавить счёт СБП'))
              .onPressed,
          isNull);
      healthy = true;
      await tester.tap(find.text('Проверить статус'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Не удалось связаться'), findsNothing);
      expect(controller.canCreateBinding, isTrue);
      await tester.pumpWidget(const SizedBox.shrink());
      await controller.refresh();
      expect(controller.fresh, isTrue);
    });
  }

  testWidgets('confirmed refusal requires current amount, then a fresh attempt',
      (tester) async {
    var current = snapshot(
        binding: 'active', charge: 'failed', actions: ['charge', 'revoke'])
      ..['chargeAttempt'] = 1
      ..['chargeFailureReason'] = 'Недостаточно средств.';
    var postCount = 0;
    var paidCount = 0;
    final api = MerchantCheckoutClient(
      baseUri: Uri.parse('https://merchant.test'),
      accessToken: () async => 'session',
      client: MockClient((request) async {
        if (request.method == 'POST') {
          postCount++;
          expect(request.body, isEmpty);
          expect(request.headers['X-PF2-Retry-Attempt'], '1');
          current = snapshot(binding: 'active', charge: 'pending')
            ..['chargeAttempt'] = 2;
        }
        return http.Response.bytes(utf8.encode(jsonEncode(current)), 200);
      }),
    );
    final controller = CheckoutController(api: api, orderRef: orderRef);
    addTearDown(controller.dispose);
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: Pf2CheckoutView(
      controller: controller,
      onPaid: (_) => paidCount++,
    ))));
    await tester.pumpAndSettle();
    expect(find.text('Недостаточно средств.'), findsOneWidget);
    await tester.tap(find.text('Попробовать снова · 123,45 ₽'));
    await tester.pumpAndSettle();
    expect(
        find.textContaining('123,45 ₽ с привязанного счёта'), findsOneWidget);
    expect(postCount, 0);
    await tester.tap(find.text('Подтвердить'));
    await tester.pumpAndSettle();
    expect(postCount, 1);
    expect(controller.snapshot!.chargeStatus, ChargeStatus.pending);
    expect(find.text('Попробовать снова · 123,45 ₽'), findsNothing);
    current = snapshot(binding: 'active', charge: 'succeeded')
      ..['chargeAttempt'] = 2;
    await controller.refresh();
    await tester.pumpAndSettle();
    expect(find.text('Оплачено'), findsOneWidget);
    expect(find.text('Способ оплаты'), findsNothing);
    expect(find.byType(Pf2RevokeBindingButton), findsNothing);
    await controller.refresh();
    await tester.pumpAndSettle();
    expect(paidCount, 1);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('expired QR can be replaced from the same dialog',
      (tester) async {
    var status = 'pending';
    var url = 'https://bank.test/first';
    var posts = 0;
    final api = MerchantCheckoutClient(
      baseUri: Uri.parse('https://merchant.test'),
      accessToken: () async => 'session',
      client: MockClient((request) async {
        if (request.method == 'POST') {
          posts++;
          status = 'pending';
          url = 'https://bank.test/new';
        }
        return http.Response(
            jsonEncode(snapshot(
                binding: status,
                url: status == 'pending' ? url : null,
                actions: status == 'expired' ? ['binding'] : [])),
            200);
      }),
    );
    final controller = CheckoutController(api: api, orderRef: orderRef);
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: Pf2CheckoutView(
      controller: controller,
    ))));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Добавить счёт СБП'));
    await tester.pumpAndSettle();
    expect(find.byType(QrImageView), findsOneWidget);
    expect(controller.qrPayload, url);
    status = 'expired';
    await tester.tap(find.text('Проверить статус'));
    await tester.pumpAndSettle();
    expect(posts, 0);
    await tester.tap(find.text('Получить новую ссылку'));
    await tester.pumpAndSettle();
    expect(posts, 1);
    expect(find.byType(QrImageView), findsOneWidget);
    expect(controller.qrPayload, url);
    await tester.pumpWidget(const SizedBox.shrink());
    controller.dispose();
  }, variant: const TargetPlatformVariant({TargetPlatform.macOS}));

  testWidgets('selecting a saved method updates the order before charging',
      (tester) async {
    final api = _SelectableMethods();
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: Pf2CheckoutView(
      api: api,
      orderRef: orderRef,
    ))));
    await tester.pumpAndSettle();
    expect(find.text('СБП Демо Банк, •••• 12-34'), findsOneWidget);
    expect(find.text('СБП Другой Банк, •••• 56-78'), findsOneWidget);
    expect(find.text('Окончание номера телефона'), findsNWidgets(2));
    await tester.tap(find.text('СБП Другой Банк, •••• 56-78'));
    await tester.pumpAndSettle();
    expect(api.selected, 'second');
    expect(api.charged, isNull);
    await tester.tap(find.text('Оплатить 123,45 ₽'));
    await tester.pumpAndSettle();
    expect(api.charged, 'second');
    await tester.pumpWidget(const SizedBox.shrink());
  });
}

class _BankOptionsOnlyController extends CheckoutController {
  _BankOptionsOnlyController({required super.api, required super.orderRef});

  @override
  Uri? get bankUrl => null;
}

class _RecordingLauncher extends UrlLauncherPlatform {
  final urls = <String>[];
  final modes = <PreferredLaunchMode>[];
  bool available = false;

  @override
  Null get linkDelegate => null;

  @override
  Future<bool> supportsMode(PreferredLaunchMode mode) async => true;

  @override
  Future<bool> launchUrl(String url, LaunchOptions options) async {
    urls.add(url);
    modes.add(options.mode);
    return available;
  }
}

class _SelectableMethods implements CheckoutApi, SelectPaymentMethodApi {
  String selected = 'first';
  String? charged;

  @override
  Future<CheckoutSnapshot> getCheckout(String ref) async =>
      CheckoutSnapshot.fromJson(snapshot(
          ref: ref,
          binding: 'active',
          charge: charged != null ? 'succeeded' : null)
        ..['selectedBindingId'] = selected
        ..['savedPaymentMethods'] = [
          {
            'bindingId': 'first',
            'bindingStatus': 'active',
            'paymentMethodDisplay': {
              'paymentMethod': 'sbp',
              'bankName': 'Демо Банк',
              'last4': '1234',
            }
          },
          {
            'bindingId': 'second',
            'bindingStatus': 'active',
            'paymentMethodDisplay': {
              'paymentMethod': 'sbp',
              'bankName': 'Другой Банк',
              'last4': '5678',
            }
          },
        ]);

  @override
  Future<CheckoutSnapshot> selectPaymentMethod(String ref, String bindingId) {
    selected = bindingId;
    return getCheckout(ref);
  }

  @override
  Future<CheckoutSnapshot> charge(String ref) {
    charged = selected;
    return getCheckout(ref);
  }

  @override
  Future<CheckoutSnapshot> createBinding(String ref) =>
      throw UnimplementedError();
  @override
  Future<CheckoutSnapshot> revokeBinding(String ref) =>
      throw UnimplementedError();
}

// ledger:RL-foodcourt-demo-payment
//
// Клиентская половина: настоящий XlButtonsContent рисует карточку заказа
// @bo_food кнопками, «Оплатить» открывает форму Prodamus внутри мессенджера.

// ignore_for_file: depend_on_referenced_packages

import 'package:flutter/material.dart';
import 'package:flutter_inappwebview_platform_interface/flutter_inappwebview_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:provider/provider.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat/events/xl_buttons_content.dart';
import 'package:liza/pages/chat/external_link_web_view.dart';
import 'package:liza/widgets/matrix.dart';

import '../../utils/registered_bot_test_transport.dart';
import '../../utils/test_client.dart';

const _payform = 'https://mariconsult.payform.ru/pay/abc123';

class _FakeWebViewPlatform extends InAppWebViewPlatform
    with MockPlatformInterfaceMixin {
  @override
  PlatformInAppWebViewWidget createPlatformInAppWebViewWidget(
    PlatformInAppWebViewWidgetCreationParams params,
  ) => _FakeWebViewWidget(params);
}

class _FakeWebViewWidget extends PlatformInAppWebViewWidget
    with MockPlatformInterfaceMixin {
  _FakeWebViewWidget(super.params) : super.implementation();

  @override
  Widget build(BuildContext context) => const SizedBox.shrink();

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

void main() {
  setUp(() {
    installRegisteredBotTestTransport();
    InAppWebViewPlatform.instance = _FakeWebViewPlatform();
  });
  tearDown(resetRegisteredBotTestTransport);

  Future<void> pumpCard(
    WidgetTester tester, {
    required String sender,
    required String body,
    required List<Map<String, Object?>> buttons,
  }) async {
    late final Client client;
    await tester.runAsync(() async {
      client = await prepareTestClient(loggedIn: true);
    });
    addTearDown(client.dispose);
    FakeMatrixApi.calledEndpoints.clear();
    final room = Room(id: '!1234:fakeServer.notExisting', client: client);
    client.rooms.add(room);
    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('ru'),
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        home: Provider<MatrixState>.value(
          value: MatrixState(),
          child: Scaffold(
            body: XlButtonsContent(
              event: Event(
                type: EventTypes.Message,
                eventId: '\$order',
                senderId: sender,
                originServerTs: DateTime(2026, 8, 13),
                room: room,
                content: {
                  'msgtype': 'm.text',
                  'body': body,
                  'com.liza.xl_buttons': buttons,
                  'com.liza.xl_text_html': body,
                },
              ),
              textColor: Colors.black,
              linkColor: Colors.blue,
            ),
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump(const Duration(milliseconds: 500));
  }

  const checkout = {'index': 'bofood_checkout', 'title': 'Оформить'};
  const pay = {'index': 'pay', 'title': 'Оплатить', 'url': _payform};

  testWidgets(
    'AC:RL-foodcourt-demo-payment/4 — карточка заказа @bo_food: текст и '
    'кнопка «Оформить», тап шлёт её код в чат',
    (tester) async {
      await pumpCard(
        tester,
        sender: '@bo_food:bots.liza.ru',
        body: 'Ваш заказ: 2 ₽',
        buttons: [checkout],
      );

      expect(find.textContaining('Ваш заказ'), findsOneWidget);
      final button = find.widgetWithText(OutlinedButton, 'Оформить');
      expect(button, findsOneWidget);

      await tester.runAsync(() async {
        await tester.tap(button);
        await Future<void>.delayed(const Duration(milliseconds: 300));
        await tester.pump();
      });
      final sent = FakeMatrixApi.calledEndpoints.entries
          .where((e) => e.key.contains('/send/m.room.message/'))
          .expand((e) => e.value)
          .join();
      expect(sent, contains('bofood_checkout'));
      expect(find.byType(ExternalLinkWebView), findsNothing);
    },
  );

  testWidgets(
    'AC:RL-foodcourt-demo-payment/4 — та же карточка от не-бота: только текст, '
    'кнопок нет',
    (tester) async {
      await pumpCard(
        tester,
        sender: '@human:bots.liza.ru',
        body: 'Ваш заказ: 2 ₽',
        buttons: [checkout],
      );

      expect(find.textContaining('Ваш заказ'), findsOneWidget);
      expect(find.byType(OutlinedButton), findsNothing);
      expect(find.text('Оформить'), findsNothing);
    },
  );

  testWidgets(
    'AC:RL-foodcourt-demo-payment/5 — тап «Оплатить» открывает payform внутри '
    'мессенджера',
    (tester) async {
      await pumpCard(
        tester,
        sender: '@bo_food:bots.liza.ru',
        body: 'Счёт готов',
        buttons: [pay],
      );

      await tester.tap(find.widgetWithText(OutlinedButton, 'Оплатить'));
      for (var i = 0; i < 4; i++) {
        await tester.pump(const Duration(milliseconds: 300));
      }

      final webView = tester.widget<ExternalLinkWebView>(
        find.byType(ExternalLinkWebView),
      );
      expect(webView.url, _payform);
    },
  );
}

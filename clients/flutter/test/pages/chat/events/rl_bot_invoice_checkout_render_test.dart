// ledger:RL-bot-invoice-checkout
//
// Тап «Оформить» на прод-карточке BotInvoiceContent: лист телефона и адрес
// bot-checkout. Состав и гейт роли `ai` — в bot_invoice_content_test.dart.

// ignore_for_file: depend_on_referenced_packages

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:matrix/matrix.dart';
import 'package:provider/provider.dart';

import 'package:liza/config/app_config.dart';
import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat/events/bot_invoice_content.dart';
import 'package:liza/utils/user_role_service.dart';
import 'package:liza/widgets/app_toast.dart';
import 'package:liza/widgets/matrix.dart' as liza_matrix;

import '../../../utils/test_client.dart';

class _State extends liza_matrix.MatrixState {
  _State(this._client, this._roles);
  final Client _client;
  final UserRoleService _roles;
  @override
  Client get client => _client;
  @override
  UserRoleService get userRoleService => _roles;
}

const _bot = '@foodcourt:bots.liza.ru';

void main() {
  late Client client;

  setUp(() async {
    client = await prepareTestClient(loggedIn: true);
  });

  tearDown(() async {
    await client.dispose(closeDatabase: true);
  });

  Future<void> pumpCard(
    WidgetTester tester,
    String roomId,
    List<Map<String, Object?>> items,
    int total,
  ) async {
    final roles = UserRoleService(() => client)
      ..applyToDeviceEvent(_bot, {'code': 'ai', 'label': 'ИИ'});
    final event = Event(
      type: EventTypes.Message,
      content: {
        'msgtype': BotInvoiceContent.msgType,
        'body': 'Заказ',
        'invoice_ref': 'ref-1',
        'title': 'Заказ из бота',
        'currency': 'RUB',
        'total_minor': total,
        'items': items,
      },
      eventId: '\$inv',
      senderId: _bot,
      originServerTs: DateTime(2026, 12, 22),
      room: Room(id: roomId, client: client),
    );
    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('ru'),
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        home: Provider<liza_matrix.MatrixState>.value(
          value: _State(client, roles),
          child: Scaffold(
            body: BotInvoiceContent(event: event, textColor: Colors.black),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  const one = [
    {'label': 'Бургер', 'amount': 20000, 'quantity': 1},
  ];
  const many = [
    {'label': 'Бургер', 'amount': 20000, 'quantity': 1},
    {'label': 'Кола', 'amount': 5000, 'quantity': 2},
    {'label': 'Соус', 'amount': 1000, 'quantity': 3},
  ];

  for (final (name, items, total, sum) in [
    ('1 позиция', one, 20000, '200.00 ₽'),
    ('N позиций', many, 33000, '330.00 ₽'),
  ]) {
    testWidgets(
      'AC:RL-bot-invoice-checkout/1 — тап «Оформить» открывает лист телефона '
      '($name)',
      (tester) async {
        await pumpCard(tester, '!r:bots.liza.ru', items, total);
        expect(find.byType(BottomSheet), findsNothing);

        await tester.tap(find.widgetWithText(FilledButton, 'Оформить'));
        await tester.pumpAndSettle();

        final sheet = find.byType(BottomSheet);
        expect(sheet, findsOneWidget);
        expect(
          find.descendant(of: sheet, matching: find.byType(TextField)),
          findsOneWidget,
        );
        expect(
          find.descendant(of: sheet, matching: find.text(sum)),
          findsOneWidget,
        );
        expect(find.byType(AlertDialog), findsNothing);
      },
    );
  }

  testWidgets(
    'AC:RL-bot-invoice-checkout/5 — checkout уходит на Bot API хоумсервера '
    'комнаты; отказ виден снекбаром',
    (tester) async {
      for (final host in ['liza.local', 'synapse.liza.laba.prodamus.tech']) {
        final urls = <Uri>[];
        await http.runWithClient(
          () async {
            await pumpCard(tester, '!r:$host', one, 20000);
            await tester.tap(find.widgetWithText(FilledButton, 'Оформить'));
            await tester.pumpAndSettle();
            await tester.enterText(find.byType(TextField), '+7 900 123-45-67');
            await tester.tap(
              find.descendant(
                of: find.byType(BottomSheet),
                matching: find.byType(FilledButton),
              ),
            );
            await tester.pumpAndSettle();
          },
          () => MockClient((request) async {
            urls.add(request.url);
            return http.Response('{}', 500);
          }),
        );
        expect(urls, [
          Uri.parse(
            AppConfig.lizaBotApiBaseForHomeserver(host),
          ).resolve('/bot-checkout'),
        ], reason: host);
        expect(find.byType(AppToastPill), findsOneWidget, reason: host);
        dismissActiveAppToast();
        await tester.pumpWidget(const SizedBox.shrink());
      }
    },
  );
}

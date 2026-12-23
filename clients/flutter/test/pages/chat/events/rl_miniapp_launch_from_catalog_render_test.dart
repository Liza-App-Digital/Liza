// ledger:RL-miniapp-launch-from-catalog
//
// Настоящая launch-карточка: человек жмёт её кнопку — и открывается адрес из
// каталога, а не тот, что прислал отправитель.

// ignore_for_file: depend_on_referenced_packages

import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:matrix/matrix.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat/events/mini_app_launch_content.dart';
import 'package:liza/pages/chat/mini_app_manager.dart';

import '../../../utils/test_client.dart';

const _catalogUrl = 'https://catalog.example/shop';
const _foreignUrl = 'https://evil.example/shop';

void main() {
  late Client client;
  late Room room;
  late L10n ru;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    ru = await L10n.delegate.load(const Locale('ru'));
  });

  setUp(() async {
    client = await prepareTestClient(loggedIn: true);
    client.backgroundSync = false;
    room = Room(id: '!shop:example.invalid', client: client);
  });

  tearDown(() async {
    MiniAppManager.instance.closeAll();
    await Future<void>.delayed(const Duration(milliseconds: 100));
    await client.dispose(closeDatabase: true);
  });

  /// Рисует карточку, жмёт «Открыть» и отдаёт каталогу ответ [status].
  Future<void> tapCard(
    WidgetTester tester, {
    required String appId,
    required String appUrl,
    int status = 200,
  }) async {
    final event = Event(
      type: EventTypes.Message,
      eventId: '\$card',
      senderId: '@stranger:example.invalid',
      originServerTs: DateTime(2026, 10, 30),
      room: room,
      content: {
        'msgtype': MiniAppLaunchContent.msgType,
        'body': 'Магазин',
        'app_id': appId,
        'app_name': 'Магазин',
        'app_url': appUrl,
        'app_type': 'first_party',
      },
    );
    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('ru'),
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        home: Scaffold(
          body: MiniAppLaunchContent(event: event, textColor: Colors.black),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump(const Duration(milliseconds: 500));

    final server = MockClient(
      (request) async => request.url.path.endsWith('/miniapp/v1/apps')
          ? http.Response.bytes(
              utf8.encode(
                jsonEncode({
                  'apps': {
                    'shop': {
                      'name': 'Магазин',
                      'url': _catalogUrl,
                      'type': 'first_party',
                    },
                  },
                }),
              ),
              status,
              headers: {'content-type': 'application/json; charset=utf-8'},
            )
          : http.Response('{}', 200),
    );
    await http.runWithClient(() async {
      await tester.tap(find.byType(FilledButton));
      for (var i = 0; i < 4; i++) {
        await tester.pump(const Duration(milliseconds: 200));
      }
    }, () => server);
  }

  List<(String, String)> opened() => [
    for (final app in MiniAppManager.instance.apps) (app.appUrl, app.appType),
  ];

  // Первым: каталог кешируется на 5 минут на весь процесс.
  testWidgets(
    'AC:RL-miniapp-launch-from-catalog/3 — каталог не загрузился: сообщение об '
    'ошибке, приложение не открыто',
    (tester) async {
      await tapCard(tester, appId: 'shop', appUrl: _foreignUrl, status: 500);
      expect(find.text(ru.miniAppLoadFailed), findsOneWidget);
      expect(opened(), isEmpty);
    },
  );

  testWidgets(
    'AC:RL-miniapp-launch-from-catalog/1 — карточка с чужим app_url открывает '
    'адрес каталога',
    (tester) async {
      await tapCard(tester, appId: 'shop', appUrl: _foreignUrl);
      expect(opened(), [(_catalogUrl, 'first_party')]);
    },
  );

  testWidgets(
    'AC:RL-miniapp-launch-from-catalog/2 — приложение вне каталога открывается '
    'только как стороннее',
    (tester) async {
      await tapCard(tester, appId: 'own-app', appUrl: _foreignUrl);
      expect(opened(), [(_foreignUrl, 'third_party')]);
    },
  );

  testWidgets(
    'AC:RL-miniapp-launch-from-catalog/3 — не-https адрес: кнопка неактивна',
    (tester) async {
      await tapCard(tester, appId: 'own-app', appUrl: 'http://evil.example');
      expect(
        tester.widget<FilledButton>(find.byType(FilledButton)).onPressed,
        isNull,
      );
      expect(opened(), isEmpty);
    },
  );
}

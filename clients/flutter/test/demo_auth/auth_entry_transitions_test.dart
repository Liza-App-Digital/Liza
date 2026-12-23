import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:matrix/matrix.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/demo_auth/demo_auth_flow.dart';
import 'package:liza/pages/demo_auth/demo_auth_service.dart';
import 'package:liza/pages/homeserver_picker/homeserver_picker.dart';
import 'package:liza/pages/homeserver_picker/login_entry_actions.dart';
import 'package:liza/utils/phone_country.dart';
import 'package:liza/utils/phone_country_resolver.dart';
import 'package:liza/widgets/layouts/login_scaffold.dart';
import 'package:liza/widgets/matrix.dart';

class _DelayedCountryResolver implements PhoneCountryResolver {
  final completer = Completer<PhoneCountry?>();

  @override
  Future<PhoneCountry?> resolveByIp() => completer.future;
}

class _FakeMatrixState extends Fake implements MatrixState {
  _FakeMatrixState(this.widget);

  @override
  final Matrix widget;

  @override
  String toString({DiagnosticLevel minLevel = DiagnosticLevel.info}) =>
      'FakeMatrixState';
}

class _LoggedInFakeClient extends Fake implements Client {
  @override
  bool isLogged() => true;
}

void main() {
  Widget wrap(Widget child) => MaterialApp(
    localizationsDelegates: L10n.localizationsDelegates,
    supportedLocales: L10n.supportedLocales,
    locale: const Locale('ru'),
    home: Scaffold(body: child),
  );

  group('Валидация длины по стране на первом экране', () {
    testWidgets('мусорные номера с чужой длиной не уходят на запрос кода', (
      tester,
    ) async {
      var submitted = 0;
      await tester.pumpWidget(
        wrap(
          LoginEntryActions(
            isLoading: false,
            onRegister: () {},
            onSignIn: () {},
            onSubmitPhone: (_) => submitted++,
            initialCountry: kDefaultPhoneCountry,
          ),
        ),
      );
      await tester.pumpAndSettle();

      for (final bad in const [
        '+232342342323423',
        '+621234567892738',
        '+79991234567890',
        '+7999123456',
      ]) {
        await tester.enterText(find.byType(TextField), bad);
        await tester.pumpAndSettle();
        await tester.tap(find.byType(ElevatedButton));
        await tester.pumpAndSettle();

        expect(submitted, 0, reason: '$bad не должен уходить на сервер');
        expect(
          find.text('Введите корректный номер телефона'),
          findsOneWidget,
          reason: bad,
        );
      }
    });
  });

  group('Честное ожидание SMS, «Изменить номер» и защита от двойного повтора', () {
    testWidgets(
      'экран ожидания честно говорит о запросе СМС и предлагает «Изменить номер»',
      (tester) async {
        final service = DemoAuthService(
          client: MockClient(
            (_) async => http.Response(
              jsonEncode({
                'ticket': 't1',
                'channel': 'phone',
                'masked_destination': '+7 (999) ***-**-67',
                'resend_available_in': 60,
              }),
              200,
            ),
          ),
        );

        await tester.pumpWidget(
          MaterialApp(
            localizationsDelegates: L10n.localizationsDelegates,
            supportedLocales: L10n.supportedLocales,
            locale: const Locale('ru'),
            home: DemoAuthFlow(phone: '+79991234567', service: service),
          ),
        );
        for (var i = 0; i < 6; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }

        expect(find.textContaining('Запросили СМС с кодом'), findsOneWidget);
        expect(find.textContaining('Мы отправили СМС'), findsNothing);
        expect(find.text('Изменить номер'), findsOneWidget);
      },
    );

    testWidgets(
      'двойной запрос «Отправить ещё раз» в конце таймера шлёт ровно один запрос',
      (tester) async {
        var calls = 0;
        final secondResponse = Completer<http.Response>();
        final service = DemoAuthService(
          client: MockClient((request) async {
            calls++;
            if (calls == 1) {
              return http.Response(
                jsonEncode({
                  'ticket': 't1',
                  'channel': 'phone',
                  'masked_destination': '+7 (999) ***-**-67',
                  'resend_available_in': 0,
                }),
                200,
              );
            }
            return secondResponse.future;
          }),
        );

        await tester.pumpWidget(
          MaterialApp(
            localizationsDelegates: L10n.localizationsDelegates,
            supportedLocales: L10n.supportedLocales,
            locale: const Locale('ru'),
            home: DemoAuthFlow(phone: '+79991234567', service: service),
          ),
        );
        for (var i = 0; i < 6; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }
        expect(calls, 1);

        final controller = tester.state<DemoAuthFlowController>(
          find.byType(DemoAuthFlow),
        );
        // Два одновременных вызова повтора до прихода первого ответа.
        final first = controller.resendSms();
        final second = controller.resendSms();
        await tester.pump();

        expect(calls, 2, reason: 'второй повтор во время загрузки игнорируется');

        secondResponse.complete(
          http.Response(
            jsonEncode({
              'ticket': 't1',
              'channel': 'phone',
              'masked_destination': '+7 (999) ***-**-67',
              'resend_available_in': 60,
            }),
            200,
          ),
        );
        await Future.wait([first, second]);
        await tester.pump();
      },
    );
  });

  group('Возврат, сохранение ввода, поздний ответ и отмена добавления аккаунта', () {
    testWidgets(
      'возврат «Изменить номер» сохраняет введённый номер и отсекает поздний ответ',
      (tester) async {
        final pendingStart = Completer<http.Response>();
        var startCalls = 0;
        final service = DemoAuthService(
          client: MockClient((_) {
            startCalls++;
            return pendingStart.future;
          }),
        );

        final router = GoRouter(
          initialLocation: '/home',
          routes: [
            GoRoute(
              path: '/home',
              builder: (context, state) {
                final seed = LoginEntrySeed.fromExtra(state.extra);
                return Scaffold(
                  body: LoginEntryActions(
                    isLoading: false,
                    onRegister: () {},
                    onSignIn: () {},
                    initialCountry: kDefaultPhoneCountry,
                    initialPhone: seed?.phone,
                    initialPhoneError: seed?.phoneError,
                    onSubmitPhone: (phone) =>
                        openPhoneAuth(context, phone, addMultiAccount: false),
                  ),
                );
              },
            ),
            GoRoute(
              path: '/auth/phone',
              builder: (_, state) => DemoAuthFlow(
                phone: state.extra as String? ?? '',
                service: service,
              ),
            ),
          ],
        );

        await tester.pumpWidget(
          MaterialApp.router(
            routerConfig: router,
            localizationsDelegates: L10n.localizationsDelegates,
            supportedLocales: L10n.supportedLocales,
            locale: const Locale('ru'),
          ),
        );
        await tester.pumpAndSettle();

        await tester.enterText(find.byType(TextField), '+7 999 123-45-67');
        await tester.pumpAndSettle();
        await tester.tap(find.byType(ElevatedButton));
        for (var i = 0; i < 4; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }

        expect(startCalls, 1);
        expect(find.byType(DemoAuthFlow), findsOneWidget);

        // Прерываем до получения ответа от сервера.
        final controller = tester.state<DemoAuthFlowController>(
          find.byType(DemoAuthFlow),
        );
        controller.back();
        await tester.pumpAndSettle();

        // Вернулись на ввод телефона, номер сохранён, повторного SMS нет.
        expect(find.byType(LoginEntryActions), findsOneWidget);
        final field = tester.widget<TextField>(find.byType(TextField));
        expect(
          field.controller!.text.replaceAll(RegExp(r'\D'), ''),
          '79991234567',
        );
        expect(startCalls, 1);

        // Поздний ответ по старому запросу не меняет текущий экран и не падает.
        pendingStart.complete(
          http.Response(
            jsonEncode({
              'ticket': 'stale',
              'channel': 'phone',
              'masked_destination': '+7 (999) ***-**-67',
            }),
            200,
          ),
        );
        await tester.pumpAndSettle();
        expect(find.byType(LoginEntryActions), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets('GeoIP не перезатирает восстановленный номер телефона', (
      tester,
    ) async {
      final resolver = _DelayedCountryResolver();
      await tester.pumpWidget(
        wrap(
          LoginEntryActions(
            isLoading: false,
            onRegister: () {},
            onSignIn: () {},
            onSubmitPhone: (_) {},
            initialCountry: kDefaultPhoneCountry,
            initialPhone: '+4930901820',
            countryResolver: resolver,
          ),
        ),
      );
      await tester.pumpAndSettle();

      resolver.completer.complete(kDefaultPhoneCountry);
      await tester.pumpAndSettle();

      final field = tester.widget<TextField>(find.byType(TextField));
      expect(field.controller!.text.replaceAll(RegExp(r'\D'), ''), '4930901820');
    });

    test('sanitizeAddAccountReturnPath принимает только безопасные /rooms-пути', () {
      expect(sanitizeAddAccountReturnPath('/rooms'), '/rooms');
      expect(
        sanitizeAddAccountReturnPath('/rooms/!abc:liza.ru'),
        '/rooms/!abc:liza.ru',
      );
      expect(sanitizeAddAccountReturnPath('/rooms/settings/addaccount'), isNull);
      expect(
        sanitizeAddAccountReturnPath('/rooms/settings/addaccount/phone'),
        isNull,
      );
      expect(sanitizeAddAccountReturnPath('/home'), isNull);
      expect(sanitizeAddAccountReturnPath('https://evil.example'), isNull);
      expect(sanitizeAddAccountReturnPath(''), isNull);
      expect(sanitizeAddAccountReturnPath(null), isNull);
    });

    testWidgets(
      'отмена «Добавить аккаунт» возвращает в исходный чат, сохраняя сеанс',
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        final store = await SharedPreferences.getInstance();
        final matrix = _FakeMatrixState(Matrix(clients: const [], store: store));

        final router = GoRouter(
          initialLocation: '/rooms/settings/addaccount?from=%2Frooms%2F!chat%3Aliza.ru',
          routes: [
            GoRoute(
              path: '/rooms',
              builder: (_, _) => const Scaffold(body: Text('rooms-root')),
              routes: [
                GoRoute(
                  path: ':roomid',
                  builder: (_, state) =>
                      Scaffold(body: Text('chat:${state.pathParameters['roomid']}')),
                ),
                GoRoute(
                  path: 'settings/addaccount',
                  builder: (_, state) => HomeserverPicker(
                    addMultiAccount: true,
                    returnTo: state.uri.queryParameters['from'],
                  ),
                ),
              ],
            ),
          ],
        );

        await tester.pumpWidget(
          Provider<MatrixState>.value(
            value: matrix,
            child: MaterialApp.router(
              routerConfig: router,
              localizationsDelegates: L10n.localizationsDelegates,
              supportedLocales: L10n.supportedLocales,
              locale: const Locale('ru'),
            ),
          ),
        );
        for (var i = 0; i < 6; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }

        expect(find.byType(BackButton), findsOneWidget);
        await tester.tap(find.byType(BackButton));
        await tester.pumpAndSettle();

        expect(find.text('chat:!chat:liza.ru'), findsOneWidget);
      },
    );

    testWidgets(
      'отказ сервера invalid_phone на старте возвращает на экран ввода с номером и ошибкой под полем',
      (tester) async {
        final service = DemoAuthService(
          client: MockClient(
            (_) async => http.Response(
              jsonEncode({'error': 'invalid_phone'}),
              400,
            ),
          ),
        );

        final router = GoRouter(
          initialLocation: '/home',
          routes: [
            GoRoute(
              path: '/home',
              builder: (context, state) {
                final seed = LoginEntrySeed.fromExtra(state.extra);
                return Scaffold(
                  body: LoginEntryActions(
                    isLoading: false,
                    onRegister: () {},
                    onSignIn: () {},
                    initialCountry: kDefaultPhoneCountry,
                    initialPhone: seed?.phone,
                    initialPhoneError: seed?.phoneError,
                    onSubmitPhone: (phone) =>
                        openPhoneAuth(context, phone, addMultiAccount: false),
                  ),
                );
              },
            ),
            GoRoute(
              path: '/auth/phone',
              builder: (_, state) => DemoAuthFlow(
                phone: state.extra as String? ?? '',
                service: service,
              ),
            ),
          ],
        );

        await tester.pumpWidget(
          MaterialApp.router(
            routerConfig: router,
            localizationsDelegates: L10n.localizationsDelegates,
            supportedLocales: L10n.supportedLocales,
            locale: const Locale('ru'),
          ),
        );
        await tester.pumpAndSettle();

        await tester.enterText(find.byType(TextField), '+7 999 123-45-67');
        await tester.pumpAndSettle();
        await tester.tap(find.byType(ElevatedButton));
        await tester.pumpAndSettle();

        // Вернулись на первый экран: номер сохранён, ошибка сразу под полем.
        expect(find.byType(LoginEntryActions), findsOneWidget);
        expect(find.byType(DemoAuthFlow), findsNothing);
        expect(
          find.text('Введите корректный номер телефона'),
          findsOneWidget,
        );
        final field = tester.widget<TextField>(find.byType(TextField));
        expect(
          field.controller!.text.replaceAll(RegExp(r'\D'), ''),
          '79991234567',
        );

        // Редактирование номера сразу снимает ошибку.
        await tester.enterText(find.byType(TextField), '+7 999 123-45-68');
        await tester.pumpAndSettle();
        expect(find.text('Введите корректный номер телефона'), findsNothing);
      },
    );

    testWidgets(
      'сбой провайдера otp_send_failed оставляет на экране ошибки с заголовком и кнопкой «Повторить»',
      (tester) async {
        var calls = 0;
        final service = DemoAuthService(
          client: MockClient((_) async {
            calls++;
            if (calls == 1) {
              return http.Response(
                jsonEncode({'error': 'otp_send_failed'}),
                502,
              );
            }
            return http.Response(
              jsonEncode({
                'ticket': 't-retry-ok',
                'channel': 'phone',
                'masked_destination': '+7 (999) ***-**-67',
                'resend_available_in': 60,
              }),
              200,
            );
          }),
        );

        await tester.pumpWidget(
          MaterialApp(
            localizationsDelegates: L10n.localizationsDelegates,
            supportedLocales: L10n.supportedLocales,
            locale: const Locale('ru'),
            home: DemoAuthFlow(phone: '+79991234567', service: service),
          ),
        );
        for (var i = 0; i < 6; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }

        expect(calls, 1);
        expect(find.text('Не удалось отправить код'), findsOneWidget);
        expect(find.text('Отправляем код'), findsNothing);
        expect(find.text('Повторить'), findsOneWidget);
        expect(find.text('Изменить номер'), findsOneWidget);
        expect(find.text('Написать в поддержку'), findsOneWidget);

        await tester.tap(find.text('Повторить'));
        for (var i = 0; i < 6; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }
        expect(calls, 2);
        expect(find.textContaining('Запросили СМС с кодом'), findsOneWidget);
      },
    );

    testWidgets(
      'на широком экране «Добавить аккаунт» форма ограничена по ширине и центрирована',
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        final store = await SharedPreferences.getInstance();
        final matrix = _FakeMatrixState(
          Matrix(clients: [_LoggedInFakeClient()], store: store),
        );

        for (final viewport in const [Size(1280, 800), Size(360, 640)]) {
          tester.view.physicalSize = viewport;
          tester.view.devicePixelRatio = 1.0;
          addTearDown(tester.view.reset);

          await tester.pumpWidget(
            Provider<MatrixState>.value(
              value: matrix,
              child: MaterialApp(
                localizationsDelegates: L10n.localizationsDelegates,
                supportedLocales: L10n.supportedLocales,
                locale: const Locale('ru'),
                home: const HomeserverPicker(
                  addMultiAccount: true,
                  returnTo: '/rooms',
                ),
              ),
            ),
          );
          for (var i = 0; i < 6; i++) {
            await tester.pump(const Duration(milliseconds: 50));
          }

          expect(tester.takeException(), isNull, reason: 'viewport=$viewport');
          final fieldRect = tester.getRect(find.byType(TextField));
          final btnRect = tester.getRect(find.byType(ElevatedButton));

          expect(
            fieldRect.width,
            lessThanOrEqualTo(LoginScaffold.maxContentWidth),
            reason: 'поле телефона не растягивается шире 480px ($viewport)',
          );
          expect(
            btnRect.width,
            lessThanOrEqualTo(LoginScaffold.maxContentWidth),
            reason: 'кнопка не растягивается шире 480px ($viewport)',
          );
          expect(
            fieldRect.center.dx,
            moreOrLessEquals(viewport.width / 2, epsilon: 1.0),
            reason: 'форма центрирована по горизонтали ($viewport)',
          );
        }
      },
    );

    testWidgets(
      '429 resend_too_soon на старте показывает обратный отсчёт до «Повторить»',
      (tester) async {
        await tester.runAsync(() => L10n.delegate.load(const Locale('ru')));
        var calls = 0;
        final service = DemoAuthService(
          client: MockClient((_) async {
            calls++;
            if (calls == 1) {
              return http.Response(
                jsonEncode({
                  'error': 'resend_too_soon',
                  'resend_available_in': 3,
                }),
                429,
              );
            }
            return http.Response(
              jsonEncode({
                'ticket': 't-after-cd',
                'channel': 'phone',
                'masked_destination': '+7 (999) ***-**-67',
                'resend_available_in': 60,
              }),
              200,
            );
          }),
        );

        await tester.pumpWidget(
          MaterialApp(
            localizationsDelegates: L10n.localizationsDelegates,
            supportedLocales: L10n.supportedLocales,
            locale: const Locale('ru'),
            home: DemoAuthFlow(phone: '+79991234567', service: service),
          ),
        );
        for (var i = 0; i < 6; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }

        expect(find.text('Отправить повторно через 0:03'), findsOneWidget);
        expect(find.text('Повторить'), findsNothing);

        await tester.pump(const Duration(seconds: 3));
        expect(find.text('Повторить'), findsOneWidget);

        await tester.tap(find.text('Повторить'));
        for (var i = 0; i < 6; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }
        expect(calls, 2);
        expect(find.textContaining('Запросили СМС с кодом'), findsOneWidget);
      },
    );

    testWidgets(
      'otp_attempts_exhausted выключает ячейки и не дублирует кнопку поддержки',
      (tester) async {
        final service = DemoAuthService(
          client: MockClient((req) async {
            if (req.url.path.endsWith('/phone/start')) {
              return http.Response(
                jsonEncode({
                  'ticket': 't1',
                  'channel': 'phone',
                  'masked_destination': '+7 (999) ***-**-67',
                  'resend_available_in': 60,
                }),
                200,
              );
            }
            return http.Response(
              jsonEncode({'error': 'otp_attempts_exhausted'}),
              422,
            );
          }),
        );

        await tester.pumpWidget(
          MaterialApp(
            localizationsDelegates: L10n.localizationsDelegates,
            supportedLocales: L10n.supportedLocales,
            locale: const Locale('ru'),
            home: DemoAuthFlow(phone: '+79991234567', service: service),
          ),
        );
        for (var i = 0; i < 6; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }

        await tester.enterText(find.byType(TextField).first, '123456');
        for (var i = 0; i < 6; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }

        for (final tf in tester.widgetList<TextField>(find.byType(TextField))) {
          expect(tf.enabled, isFalse);
        }
        // Ровно одна кнопка «Написать в поддержку», без дубля.
        expect(find.text('Написать в поддержку'), findsOneWidget);
      },
    );

    testWidgets(
      'сбой /complete после верного кода предлагает «Повторить» и завершает вход',
      (tester) async {
        var completeCalls = 0;
        DemoAuthTokens? authenticated;
        final service = DemoAuthService(
          client: MockClient((req) async {
            if (req.url.path.endsWith('/phone/start')) {
              return http.Response(
                jsonEncode({
                  'ticket': 't1',
                  'channel': 'phone',
                  'masked_destination': '+7 (999) ***-**-67',
                  'resend_available_in': 60,
                }),
                200,
              );
            }
            if (req.url.path.endsWith('/phone/verify')) {
              return http.Response(
                jsonEncode({'status': 'login', 'has_email': false}),
                200,
              );
            }
            completeCalls++;
            if (completeCalls == 1) {
              return http.Response(jsonEncode({'error': 'synapse_error'}), 502);
            }
            return http.Response(
              jsonEncode({
                'login_token': 'tok-ok',
                'server_name': 'user.liza.ru',
                'user_id': '@u:user.liza.ru',
              }),
              200,
            );
          }),
        );

        await tester.pumpWidget(
          MaterialApp(
            localizationsDelegates: L10n.localizationsDelegates,
            supportedLocales: L10n.supportedLocales,
            locale: const Locale('ru'),
            home: DemoAuthFlow(
              phone: '+79991234567',
              service: service,
              onAuthenticated: (t) async => authenticated = t,
            ),
          ),
        );
        for (var i = 0; i < 6; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }

        await tester.enterText(find.byType(TextField).first, '123456');
        for (var i = 0; i < 6; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }
        expect(completeCalls, 1);
        expect(find.text('Повторить'), findsOneWidget);

        await tester.tap(find.text('Повторить'));
        for (var i = 0; i < 6; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }
        expect(completeCalls, 2);
        expect(authenticated?.loginToken, 'tok-ok');
      },
    );

    testWidgets('таймаут DemoAuthService превращается в network_error', (
      tester,
    ) async {
      final never = Completer<http.Response>();
      final service = DemoAuthService(
        client: MockClient((_) => never.future),
        timeout: const Duration(milliseconds: 50),
      );
      await tester.runAsync(() async {
        await expectLater(
          service.startPhone('+79991234567'),
          throwsA(
            isA<DemoAuthException>().having(
              (e) => e.code,
              'code',
              'network_error',
            ),
          ),
        );
      });
    });

    testWidgets(
      'Enter на неполном номере (< 8 цифр) не светит преждевременную ошибку',
      (tester) async {
        var submitted = 0;
        await tester.pumpWidget(
          wrap(
            LoginEntryActions(
              isLoading: false,
              onRegister: () {},
              onSignIn: () {},
              onSubmitPhone: (_) => submitted++,
              initialCountry: kDefaultPhoneCountry,
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.enterText(find.byType(TextField), '+7 999');
        await tester.testTextInput.receiveAction(TextInputAction.done);
        await tester.pumpAndSettle();

        expect(submitted, 0);
        expect(find.text('Введите корректный номер телефона'), findsNothing);
      },
    );
  });
}

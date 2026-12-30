// ledger:RL-chat-invite-target
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart' show Membership;

import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/invitation_selection/invite_target_view.dart';
import 'package:liza/widgets/layouts/max_width_body.dart';

void main() {
  testWidgets('Б4 статус различим и недоступен для повтора в обеих темах', (
    tester,
  ) async {
    await tester.runAsync(() => L10n.delegate.load(const Locale('ru')));
    tester.view.physicalSize = const Size(320, 680);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    for (final brightness in Brightness.values) {
      for (final state in [
        Membership.join,
        Membership.invite,
        Membership.knock,
      ]) {
        await tester.pumpWidget(
          MaterialApp(
            locale: const Locale('ru'),
            localizationsDelegates: L10n.localizationsDelegates,
            supportedLocales: L10n.supportedLocales,
            theme: ThemeData(brightness: brightness),
            home: Scaffold(
              body: MediaQuery(
                data: const MediaQueryData(textScaler: TextScaler.linear(1.7)),
                child: VerifiedInviteeCard(
                  userId: '@maxim:partner.example',
                  displayName: 'Максим',
                  external: true,
                  personal: false,
                  membership: state,
                  onInvite: () => fail('Повторная отправка'),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        final button = tester.widget<FilledButton>(find.byType(FilledButton));
        expect(button.onPressed, isNull);
        const disabled = {WidgetState.disabled};
        final style = button.style!;
        final fg = style.foregroundColor!.resolve(disabled)!;
        final bg = style.backgroundColor!.resolve(disabled)!;
        expect(fg.a, 1);
        final lightness = [fg.computeLuminance(), bg.computeLuminance()]
          ..sort();
        expect(
          (lightness.last + .05) / (lightness.first + .05),
          greaterThanOrEqualTo(4.5),
        );
        expect(tester.takeException(), isNull);
      }
    }
  });

  testWidgets(
    'длинные адреса и кнопки в двух темах [AC:RL-chat-invite-target/8]',
    (tester) async {
      await tester.runAsync(() => L10n.delegate.load(const Locale('ru')));
      final address = '@${'user' * 24}:partner.example';
      final controller = TextEditingController(text: address);
      addTearDown(controller.dispose);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      for (final width in [320.0, 390.0, 1024.0]) {
        tester.view.physicalSize = Size(width, 720);
        for (final brightness in Brightness.values) {
          await tester.pumpWidget(
            MaterialApp(
              locale: const Locale('ru'),
              localizationsDelegates: L10n.localizationsDelegates,
              supportedLocales: L10n.supportedLocales,
              theme: ThemeData(brightness: brightness),
              home: Builder(
                builder: (context) => MediaQuery(
                  data: MediaQuery.of(
                    context,
                  ).copyWith(textScaler: TextScaler.linear(1.7)),
                  child: Scaffold(
                    body: MaxWidthBody(
                      child: Column(
                        children: [
                          InviteSearchHeader(
                            roomName: 'Новый проект ' * 5,
                            companyName: 'Компания' * 12,
                            controller: controller,
                            onChanged: (_) {},
                          ),
                          VerifiedInviteeCard(
                            userId: address,
                            displayName: 'Максим' * 10,
                            accountCompanyName:
                                'Компания сотрудника с длинным именем ' * 5,
                            external: true,
                            personal: false,
                            onInvite: () {},
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull);
          expect(find.text('Компания чата'), findsOneWidget);
          expect(find.text('Внешний пользователь'), findsOneWidget);
          expect(find.text('Компания сотрудника'), findsOneWidget);
          final employeeCompany = find.text(
            'Компания сотрудника с длинным именем ' * 5,
          );
          expect(employeeCompany, findsOneWidget);
          expect(
            find.descendant(
              of: find.byType(CircleAvatar),
              matching: find.text('М'),
            ),
            findsOneWidget,
          );
          expect(find.text('Пригласить в чат'), findsOneWidget);
          final card = find.byType(VerifiedInviteeCard);
          final id = find.descendant(of: card, matching: find.text(address));
          expect(id, findsOneWidget);
          for (final item in [
            id,
            employeeCompany,
            find.byType(FilledButton),
            find.byType(InviteDestination),
          ]) {
            final rect = tester.getRect(item);
            expect(rect.left, greaterThanOrEqualTo(0));
            expect(rect.right, lessThanOrEqualTo(width));
          }
        }
      }
    },
    variant: const TargetPlatformVariant({
      TargetPlatform.android,
      TargetPlatform.iOS,
      TargetPlatform.macOS,
      TargetPlatform.windows,
    }),
  );
}

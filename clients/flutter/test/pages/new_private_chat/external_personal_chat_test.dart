import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';

import 'package:liza/pages/new_private_chat/new_private_chat.dart';
import 'package:liza/utils/federated_user_search_service.dart';

import '../../utils/invite_test_data.dart';
import '../../utils/search_sections_stubs.dart';

const _address = '@maxim:user.liza.ru';
const _sender = '@tester:office.example';
const _path = '/_synapse/client/user_search/v1/direct_target';
const _person = {
  'user_id': _address,
  'display_name': 'Максим',
  'account_type': 'personal',
  'homeserver': 'user.liza.ru',
};

void main() {
  late Client client;

  setUp(() async {
    client = await directoryTestClient('office.example');
  });
  tearDown(() async => client.dispose());

  test('только точный внешний личный адрес допускает отдельный запрос', () {
    expect(externalPersonalAddress(_sender, '  $_address  '), _address);
    expect(externalPersonalAddress(_sender, _address.substring(1)), _address);
    for (final input in [
      'maxim',
      '@maxim',
      'Максим',
      'max im:user.liza.ru',
      '@$_address',
      'maxim:user.liza.r',
      'maxim:elsewhere.example',
      '$_address:8448',
    ]) {
      expect(externalPersonalAddress(_sender, input), isNull, reason: input);
    }
    expect(externalPersonalAddress(null, _address), isNull);
    expect(externalPersonalAddress('@other:user.liza.ru', _address), isNull);
    expect(externalPersonalAddress(_address, _sender), isNull);
  });

  test('подмена адресата, типа или отправителя не создаёт карточку', () async {
    final service = FederatedUserSearchService(client);
    for (final value in [
      {'requester': _sender, 'profile': null},
      {'requester': _address, 'profile': _person},
      for (final change in [
        {'user_id': '@other:user.liza.ru'},
        {'account_type': 'company'},
        {'homeserver': 'elsewhere.example'},
      ])
        {
          'requester': _sender,
          'profile': {..._person, ...change},
        },
    ]) {
      fakeApi(client).api['GET']![_path] = (_) => value;
      expect(await service.directTarget(_address), isEmpty);
    }
  });

  testWidgets(
    'обе формы адреса дают один профиль без запроса каталога',
    (tester) async {
      final lookedUp = <String>[];
      final api = fakeApi(client);
      api.api['GET']![_path] = (dynamic params) {
        lookedUp.add(params['user_id'] as String);
        return {'requester': _sender, 'profile': _person};
      };
      api.api['POST']!['/client/v3/user_directory/search'] = (_) =>
          fail('внешний адрес попал в общий поиск');
      await tester.runAsync(() async {
        await tester.pumpWidget(
          wrapWithMatrix(
            SearchTestMatrixState(client, StubRoleService(client)),
            const NewPrivateChat(),
          ),
        );
        await Future<void>.delayed(const Duration(milliseconds: 50));
        await tester.pump();
        for (final input in [_address, _address.substring(1)]) {
          await tester.enterText(find.byType(TextField), input);
          await Future<void>.delayed(const Duration(milliseconds: 750));
          await tester.pump();
          await Future<void>.delayed(const Duration(milliseconds: 150));
          await tester.pump();
          await tester.pump();
          expect(find.text('Максим'), findsOneWidget);
        }
      });
      expect(lookedUp, [_address, _address]);
    },
    variant: const TargetPlatformVariant(<TargetPlatform>{
      TargetPlatform.android,
      TargetPlatform.iOS,
      TargetPlatform.windows,
      TargetPlatform.macOS,
    }),
  );
}

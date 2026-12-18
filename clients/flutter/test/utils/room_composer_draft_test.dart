// ledger:RL-chat-refinements
// ignore_for_file: depend_on_referenced_packages
import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/utils/composer_draft.dart';
import 'test_client.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late SharedPreferences store;
  late Client client;
  late Room room;
  late RoomComposerDraft draft;
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    store = await SharedPreferences.getInstance();
    client = await prepareTestClient(loggedIn: true);
    room = Room(id: '!work:example.invalid', client: client);
    draft = RoomComposerDraft.forRoom(store, room);
  });
  tearDown(() => client.dispose(closeDatabase: true));

  // AC:RL-chat-refinements/16
  test('Один чат у двух аккаунтов, формат и очистка не пересекаются', () async {
    final api = FakeMatrixApi();
    api.api['POST']!['/client/v3/login'] = (_) => {
      'user_id': '@other:example.invalid',
      'access_token': 'fixture',
      'device_id': 'test',
    };
    final otherClient = await prepareTestClient(
      loggedIn: true,
      httpClient: api,
    );
    addTearDown(() => otherClient.dispose(closeDatabase: true));
    expect(otherClient.userID, isNot(client.userID));
    final otherRoom = Room(id: room.id, client: otherClient);
    final second = RoomComposerDraft.forRoom(store, otherRoom);
    await draft.save(room, 'Первая\nстрока', 'формат');
    expect(second.preview, isNull);
    expect(draft.preview, 'Первая строка');
    await second.save(otherRoom, 'Отдельное сообщение');
    expect(draft.text, 'Первая\nстрока');
    expect(draft.formatting, 'формат');
    await draft.save(room, '');
    expect(draft.text, isNull);
    expect(draft.formatting, isNull);
    expect(second.preview, 'Отдельное сообщение');
  });

  test(
    'Старое значение читается при открытии, подстановка добавляется один раз',
    () async {
      await store.setString('draft_${room.id}', 'Старое');
      await store.setString('draftfmt_${room.id}', 'формат');
      expect(draft.preview, isNull);
      draft.takeInitialText(room);
      expect(draft.text, 'Старое');
      expect(draft.formatting, 'формат');
      await writeComposerDraft(store, room.id, 'Новый запрос');
      draft.takeInitialText(room);
      draft.takeInitialText(room);
      expect(draft.text, 'Старое\n\nНовый запрос');
      expect(draft.formatting, isNull);
      expect(store.getString('draft_${room.id}'), isNull);
    },
  );

  test(
    'Служебное меню и приватный запрос бота в списке не показываются',
    () async {
      for (final value in ['  ', '/', '@bot личное']) {
        await draft.save(room, value);
        expect(draft.preview, isNull);
      }
    },
  );
}

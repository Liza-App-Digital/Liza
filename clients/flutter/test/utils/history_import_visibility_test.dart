import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/config/setting_keys.dart';
import 'package:liza/utils/chat_scroll_geometry.dart';
import 'package:liza/utils/matrix_sdk_extensions/filtered_timeline_extension.dart';
import 'test_client.dart';

void main() {
  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await AppSettings.init(loadWebConfigFile: false);
  });

  test('Старая копия и сообщения группы объединяются по датам', () async {
    final client = await prepareTestClient(loggedIn: true);
    addTearDown(client.dispose);
    final room = Room(id: '!target:example.invalid', client: client);

    Event message(
      String id,
      int day, {
      String? mode,
      String kind = 'event',
      String operation = 'import-test',
    }) => Event(
      eventId: id,
      senderId: '@alice:example.invalid',
      originServerTs: DateTime(2026, 12, day),
      room: room,
      type: EventTypes.Message,
      content: {
        'msgtype': MessageTypes.Text,
        'body': id,
        if (mode != null)
          'ru.liza.history_import': {
            'operation_id': operation,
            'kind': kind,
            'mode': mode,
          },
      },
    );

    final oldCopy = message(r'$oldCopy', 1, mode: 'archive');
    final copy = message(r'$copy', 4, mode: 'archive');
    final marker = message(r'$marker', 10, mode: 'archive', kind: 'marker');
    final events = [
      marker,
      copy,
      oldCopy,
      message(r'$liveLatest', 5),
      message(r'$liveMiddle', 3),
    ];

    expect(
      events
          .filterByVisibleInGui(exceptionEventId: marker.eventId)
          .map((event) => event.eventId),
      [r'$liveLatest', r'$copy', r'$liveMiddle', r'$oldCopy'],
    );
    expect(copy.isVisibleInGui, isTrue);
    expect(marker.isVisibleInGui, isFalse);
    expect(scrollTargetIndex(events, oldCopy.eventId), 3);

    final anotherImport = [
      message(r'$newCopy', 4, mode: 'timeline', operation: 'new-import'),
      message(r'$newOlderCopy', 5, mode: 'timeline', operation: 'new-import'),
      ...events,
    ];
    expect(anotherImport.filterByVisibleInGui().map((event) => event.eventId), [
      r'$liveLatest',
      r'$newCopy',
      r'$newOlderCopy',
      r'$copy',
      r'$liveMiddle',
      r'$oldCopy',
    ]);
    expect([copy, oldCopy].filterByVisibleInGui(), [copy, oldCopy]);
  });
}

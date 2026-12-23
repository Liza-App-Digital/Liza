// ledger:RL-stories-bar-avatar
// Настоящий StoriesBar: аватарка автора берётся из стейта комнаты (member →
// аватар комнаты) без сетевого запроса профиля.

// ignore_for_file: depend_on_referenced_packages

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/stories/stories_bar.dart';
import 'package:liza/utils/stories/frequent_contacts.dart';
import 'package:liza/widgets/avatar.dart';
import 'package:liza/widgets/matrix.dart';

import '../../utils/test_client.dart';

class _Matrix extends MatrixState {
  _Matrix(this._client, this._store);
  final Client _client;
  final SharedPreferences _store;
  @override
  Client get client => _client;
  @override
  SharedPreferences get store => _store;
  @override
  bool isAiUser(String userId) => false;
}

const _author = '@vera:example.invalid';
final _memberAvatar = Uri.parse('mxc://example.invalid/vera');
final _roomAvatar = Uri.parse('mxc://example.invalid/room');

void main() {
  setUp(FrequentContactsCache.instance.reset);

  for (final hasMemberAvatar in [true, false]) {
    testWidgets('тайл автора: аватар участника $hasMemberAvatar, иначе аватар '
        'комнаты', (tester) async {
      late Client client;
      late SharedPreferences prefs;
      final api = FakeMatrixApi();
      await tester.runAsync(() async {
        SharedPreferences.setMockInitialValues({});
        prefs = await SharedPreferences.getInstance();
        client = await prepareTestClient(loggedIn: true, httpClient: api);
        await client.abortSync();
        client.rooms.clear();
        const roomId = '!story:example.invalid';
        final room = Room(id: roomId, client: client);
        client.rooms.add(room);
        void state(String type, String key, Map<String, Object?> content) =>
            room.setState(
              Event(
                eventId: '\$$type',
                senderId: _author,
                originServerTs: DateTime.now(),
                type: type,
                stateKey: key,
                content: content,
                room: room,
              ),
            );
        state(EventTypes.RoomCreate, '', {'com.liza.chat.type': 'stories'});
        state(EventTypes.RoomAvatar, '', {'url': _roomAvatar.toString()});
        state(EventTypes.RoomMember, _author, {
          'membership': 'join',
          'displayname': 'Вера',
          if (hasMemberAvatar) 'avatar_url': _memberAvatar.toString(),
        });
        await client.handleSync(
          SyncUpdate(
            nextBatch: 'story',
            rooms: RoomsUpdate(
              join: {
                roomId: JoinedRoomUpdate(
                  timeline: TimelineUpdate(
                    events: [
                      MatrixEvent(
                        eventId: r'$story',
                        senderId: _author,
                        originServerTs: DateTime.now(),
                        type: EventTypes.Message,
                        content: {
                          'msgtype': 'm.image',
                          'com.liza.story': {
                            'expires_ts':
                                DateTime.now().millisecondsSinceEpoch + 3600000,
                            'overlays': [],
                          },
                        },
                      ),
                    ],
                  ),
                ),
              },
            ),
          ),
        );
        FakeMatrixApi.calledEndpoints.clear();
      });
      await tester.pumpWidget(
        Provider<MatrixState>.value(
          value: _Matrix(client, prefs),
          child: const MaterialApp(
            locale: Locale('ru'),
            localizationsDelegates: L10n.localizationsDelegates,
            supportedLocales: L10n.supportedLocales,
            home: Scaffold(body: StoriesBar()),
          ),
        ),
      );
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 100));
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 30)),
        );
      }
      final tile = find.byKey(
        const ValueKey('storyAuthor:!story:example.invalid'),
      );
      expect(tile, findsOneWidget);
      final avatar = tester.widget<Avatar>(
        find.descendant(of: tile, matching: find.byType(Avatar)),
      );
      expect(avatar.mxContent, hasMemberAvatar ? _memberAvatar : _roomAvatar);
      expect(avatar.name, 'Вера');
      // Профиль автора не запрашивается: на проде он падает и обнулял аватарку.
      expect(
        FakeMatrixApi.calledEndpoints.keys.where(
          (path) => path.contains('/profile/') && path.contains('vera'),
        ),
        isEmpty,
      );
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 70));
      await tester.runAsync(() => client.dispose(closeDatabase: true));
    });
  }
}

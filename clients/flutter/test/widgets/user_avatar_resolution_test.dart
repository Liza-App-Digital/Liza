// ignore_for_file: depend_on_referenced_packages

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:matrix/matrix.dart';
import 'package:provider/provider.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/utils/avatar_stats.dart';
import 'package:liza/utils/reader_profile_resolver.dart';
import 'package:liza/widgets/avatar.dart';
import 'package:liza/widgets/matrix.dart' as liza_matrix;
import 'package:liza/widgets/mxc_image.dart';
import 'package:liza/widgets/reader_avatar.dart';
import 'package:liza/widgets/user_avatar.dart';

import '../utils/test_client.dart';

// Два разных валидных 1x1 PNG: по байтам проверяем, чья именно аватарка
// реально дошла до Image.memory.
final _whitePng = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==',
);
final _redPng = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8DwHwAFBQIAX8jx0gAAAABJRU5ErkJggg==',
);

const _allPlatforms = TargetPlatformVariant({
  TargetPlatform.iOS,
  TargetPlatform.android,
  TargetPlatform.macOS,
  TargetPlatform.windows,
});

String _mxid(String name, [String server = 'example.invalid']) =>
    '@$name:$server';

Uri _mxc(String mediaId, [String server = 'example.invalid']) =>
    Uri.parse('mxc://$server/$mediaId');

class _FakeMatrixState extends liza_matrix.MatrixState {
  _FakeMatrixState(this._client);
  final Client _client;
  @override
  Client get client => _client;
  @override
  bool isAiUser(String userId) => false;
}

class _AvatarApi extends FakeMatrixApi {
  final profileAvatars = <String, String?>{};
  final profileNames = <String, String>{};
  final profileCalls = <String, int>{};
  final thumbnailBytes = <String, Uint8List>{};
  final thumbnailStatus = <String, int>{};
  final thumbnailCalls = <String, int>{};
  var stateMemberWrites = 0;

  int get totalProfileCalls => profileCalls.values.fold(0, (a, b) => a + b);

  @override
  FutureOr<http.Response> mockIntercept(http.Request request) async {
    final segments = request.url.pathSegments;
    if (segments.contains('versions')) {
      return http.Response(
        jsonEncode({
          'versions': ['v1.11'],
        }),
        200,
        headers: {'content-type': 'application/json; charset=utf-8'},
      );
    }
    if (segments.contains('thumbnail')) {
      final mediaId = segments.last;
      thumbnailCalls.update(mediaId, (n) => n + 1, ifAbsent: () => 1);
      final code = thumbnailStatus[mediaId] ?? 200;
      if (code != 200) {
        return http.Response(
          jsonEncode({'errcode': 'M_NOT_FOUND', 'error': 'missing media'}),
          code,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      }
      final bytes = thumbnailBytes[mediaId];
      if (bytes != null) {
        return http.Response.bytes(
          bytes,
          200,
          headers: {'content-type': 'image/png'},
        );
      }
      return http.Response(
        jsonEncode({'errcode': 'M_NOT_FOUND'}),
        404,
        headers: {'content-type': 'application/json; charset=utf-8'},
      );
    }
    if (segments.contains('profile')) {
      final id = Uri.decodeComponent(segments.last);
      profileCalls.update(id, (n) => n + 1, ifAbsent: () => 1);
      if (!profileAvatars.containsKey(id) && !profileNames.containsKey(id)) {
        return http.Response(
          jsonEncode({'errcode': 'M_NOT_FOUND', 'error': 'missing profile'}),
          404,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      }
      return http.Response(
        jsonEncode({
          'displayname': profileNames[id] ?? id,
          if (profileAvatars[id] != null) 'avatar_url': profileAvatars[id],
        }),
        200,
        headers: {'content-type': 'application/json; charset=utf-8'},
      );
    }
    if (request.method == 'PUT' && segments.contains('m.room.member')) {
      stateMemberWrites++;
    }
    final response = await super.mockIntercept(request);
    return http.Response.bytes(
      response.bodyBytes,
      response.statusCode,
      headers: {
        ...response.headers,
        'content-type': 'application/json; charset=utf-8',
      },
    );
  }
}

void main() {
  setUp(() {
    UserAvatar.autoResolveProfiles = true;
    addTearDown(() => UserAvatar.autoResolveProfiles = false);
  });

  Future<void> settle(WidgetTester tester, {int rounds = 8}) async {
    for (var i = 0; i < rounds; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 25)),
      );
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  Future<(Client, _AvatarApi)> createClient(
    WidgetTester tester, {
    String clientName = 'user-avatar-test',
    String homeserver = 'https://fakeserver.notexisting',
    String userId = '@me:example.invalid',
  }) async {
    late Client client;
    late _AvatarApi api;
    await tester.runAsync(() async {
      api = _AvatarApi();
      client = await prepareTestClient(
        loggedIn: true,
        clientName: clientName,
        homeserver: Uri.parse(homeserver),
        userId: userId,
        httpClient: api,
      );
      client.backgroundSync = false;
    });
    addTearDown(() async {
      await tester.runAsync(() async {
        client.backgroundSync = false;
        await client.dispose();
      });
      MxcImage.clearImageCache();
      AvatarStats.instance.takeSnapshot();
    });
    return (client, api);
  }

  Room roomOf(Client client, String id) =>
      Room(id: '!$id:example.invalid', client: client)..partial = false;

  void setMemberState(
    Room room, {
    required String userId,
    required String displayName,
    String? avatarUrl,
    bool includeAvatarKey = true,
  }) {
    room.setState(
      notifyRoomState: false,
      Event(
        type: EventTypes.RoomMember,
        stateKey: userId,
        senderId: userId,
        eventId: '\$member-$userId-${room.id}',
        originServerTs: DateTime.fromMillisecondsSinceEpoch(1),
        room: room,
        content: {
          'membership': 'join',
          'displayname': displayName,
          if (includeAvatarKey) 'avatar_url': avatarUrl,
        },
      ),
    );
  }

  Future<void> pumpApp(
    WidgetTester tester, {
    required Client matrixClient,
    required Widget child,
  }) async {
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('ru'),
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        home: Provider<liza_matrix.MatrixState>.value(
          value: _FakeMatrixState(matrixClient),
          child: Scaffold(body: child),
        ),
      ),
    );
  }

  List<MemoryImage> memoryImagesIn(WidgetTester tester, Finder root) {
    final images = find.descendant(of: root, matching: find.byType(Image));
    return [
      for (final widget in tester.widgetList<Image>(images))
        if (widget.image is MemoryImage) widget.image as MemoryImage,
    ];
  }

  void seedAvatar(Uri mxc, Uint8List bytes, int size) =>
      MxcImage.seedImageCache('avatar-crop-v2:${mxc}_$size', bytes);

  group('validAvatarUri', () {
    test('отбрасывает null, пустую строку, "null" и URI без хоста', () {
      expect(validAvatarUri(null), isNull);
      expect(validAvatarUri(Uri()), isNull);
      expect(validAvatarUri(Uri.parse('')), isNull);
      expect(validAvatarUri(Uri.parse('null')), isNull);
      expect(validAvatarUri(Uri.parse('mxc:///no-host')), isNull);
    });

    test('пропускает валидный mxc:// URI с хостом', () {
      final uri = _mxc('photo-1');
      expect(validAvatarUri(uri), uri);
    });
  });

  group('LizaClient /myroomavatar guard', () {
    test(
      'пустой или не-mxc аргумент отклоняется без записи в room state',
      () async {
        final api = _AvatarApi();
        final client = await prepareTestClient(
          loggedIn: true,
          clientName: 'myroomavatar-guard-test',
          httpClient: api,
        );
        client.backgroundSync = false;
        addTearDown(() => client.dispose());

        final room = roomOf(client, 'guard');
        await expectLater(
          client.parseAndRunCommand(room, '/myroomavatar'),
          throwsA(isA<CommandException>()),
        );
        await expectLater(
          client.parseAndRunCommand(room, '/myroomavatar    '),
          throwsA(isA<CommandException>()),
        );
        await expectLater(
          client.parseAndRunCommand(
            room,
            '/myroomavatar https://example.invalid/a.png',
          ),
          throwsA(isA<CommandException>()),
        );
        expect(api.stateMemberWrites, 0);
      },
    );
  });

  testWidgets(
    'пустой avatar_url: "" в m.room.member — UserAvatar и ReaderAvatar '
    'подтягивают глобальный профиль одним запросом без мутации room state',
    variant: _allPlatforms,
    (tester) async {
      try {
        final (client, api) = await createClient(tester);
        AvatarStats.instance.takeSnapshot();
        final room = roomOf(client, 'empty-avatar-url');
        final userId = _mxid('roman');
        final globalMxc = _mxc('roman-global');
        setMemberState(
          room,
          userId: userId,
          displayName: 'Роман Беляев',
          avatarUrl: '',
        );
        api.profileNames[userId] = 'Роман Беляев';
        api.profileAvatars[userId] = globalMxc.toString();
        seedAvatar(globalMxc, _whitePng, 32);
        seedAvatar(globalMxc, _whitePng, 16);

        final memberUser = room.unsafeGetUserFromMemoryOrFallback(userId);
        await pumpApp(
          tester,
          matrixClient: client,
          child: Row(
            children: [
              UserAvatar(
                key: const Key('sender-avatar'),
                user: memberUser,
                size: 32,
              ),
              ReaderAvatar(
                key: const Key('reader-avatar'),
                user: memberUser,
                size: 16,
              ),
            ],
          ),
        );
        await settle(tester);

        expect(api.profileCalls[userId], 1);
        final senderPhotos = memoryImagesIn(
          tester,
          find.byKey(const Key('sender-avatar')),
        );
        final readerPhotos = memoryImagesIn(
          tester,
          find.byKey(const Key('reader-avatar')),
        );
        expect(senderPhotos, hasLength(1));
        expect(senderPhotos.single.bytes, _whitePng);
        expect(readerPhotos, hasLength(1));
        expect(readerPhotos.single.bytes, _whitePng);
        // Room state не мутируется; GS-A mounted считает только ReaderAvatar.
        expect(
          room.getState(EventTypes.RoomMember, userId)?.content['avatar_url'],
          '',
        );
        expect(AvatarStats.instance.eventCount(AvatarEvent.mounted), 1);
      } finally {
        await tester.pumpWidget(const SizedBox());
        await tester.pump(const Duration(seconds: 1));
      }
    },
  );

  testWidgets(
    'отсутствующий avatar_url в m.room.member — 1 запрос на две комнаты',
    variant: _allPlatforms,
    (tester) async {
      try {
        final (client, api) = await createClient(tester);
        final roomA = roomOf(client, 'missing-a');
        final roomB = roomOf(client, 'missing-b');
        final userId = _mxid('mamutkin');
        final globalMxc = _mxc('mamutkin-global');
        setMemberState(
          roomA,
          userId: userId,
          displayName: 'Роман Мамуткин',
          includeAvatarKey: false,
        );
        setMemberState(
          roomB,
          userId: userId,
          displayName: 'Роман Мамуткин',
          includeAvatarKey: false,
        );
        api.profileNames[userId] = 'Роман Мамуткин';
        api.profileAvatars[userId] = globalMxc.toString();
        seedAvatar(globalMxc, _redPng, 32);

        await pumpApp(
          tester,
          matrixClient: client,
          child: Row(
            children: [
              UserAvatar(
                key: const Key('room-a'),
                user: roomA.unsafeGetUserFromMemoryOrFallback(userId),
                size: 32,
              ),
              UserAvatar(
                key: const Key('room-b'),
                user: roomB.unsafeGetUserFromMemoryOrFallback(userId),
                size: 32,
              ),
            ],
          ),
        );
        await settle(tester);

        expect(api.profileCalls[userId], 1);
        expect(
          memoryImagesIn(tester, find.byKey(const Key('room-a'))).single.bytes,
          _redPng,
        );
        expect(
          memoryImagesIn(tester, find.byKey(const Key('room-b'))).single.bytes,
          _redPng,
        );
      } finally {
        await tester.pumpWidget(const SizedBox());
        await tester.pump(const Duration(seconds: 1));
      }
    },
  );

  testWidgets(
    'валидный mxc:// в m.room.member — 0 запросов профиля и 0 записей AvatarStats',
    variant: _allPlatforms,
    (tester) async {
      try {
        final (client, api) = await createClient(tester);
        AvatarStats.instance.takeSnapshot();
        final room = roomOf(client, 'valid-state');
        final userId = _mxid('anna');
        final stateMxc = _mxc('state-anna');
        setMemberState(
          room,
          userId: userId,
          displayName: 'Анна',
          avatarUrl: stateMxc.toString(),
        );
        seedAvatar(stateMxc, _whitePng, 32);

        await pumpApp(
          tester,
          matrixClient: client,
          child: UserAvatar(
            key: const Key('valid-avatar'),
            user: room.unsafeGetUserFromMemoryOrFallback(userId),
            size: 32,
          ),
        );
        await settle(tester);

        expect(api.totalProfileCalls, 0);
        expect(AvatarStats.instance.eventCount(AvatarEvent.mounted), 0);
        expect(
          memoryImagesIn(
            tester,
            find.byKey(const Key('valid-avatar')),
          ).single.bytes,
          _whitePng,
        );
      } finally {
        await tester.pumpWidget(const SizedBox());
        await tester.pump(const Duration(seconds: 1));
      }
    },
  );

  testWidgets(
    'устаревший 404 mxc:// в m.room.member — быстрый отказ, пересверка профиля '
    'и переключение всех виджетов пользователя на свежий mxc://',
    variant: _allPlatforms,
    (tester) async {
      try {
        final (client, api) = await createClient(tester);
        final room = roomOf(client, 'stale-404');
        final userId = _mxid('daniel');
        final staleMxc = _mxc('stale-404');
        final freshMxc = _mxc('fresh-ok');
        setMemberState(
          room,
          userId: userId,
          displayName: 'Даниэль',
          avatarUrl: staleMxc.toString(),
        );
        api.thumbnailStatus['stale-404'] = 404;
        api.thumbnailBytes['fresh-ok'] = _redPng;
        api.profileNames[userId] = 'Даниэль';
        api.profileAvatars[userId] = freshMxc.toString();

        final user = room.unsafeGetUserFromMemoryOrFallback(userId);
        await pumpApp(
          tester,
          matrixClient: client,
          child: Row(
            children: [
              UserAvatar(key: const Key('msg-1'), user: user, size: 32),
              UserAvatar(key: const Key('msg-2'), user: user, size: 32),
            ],
          ),
        );

        // Первый запрос миниатюры (attempt 0 → 404), затем 1 повтор через 2с
        // (быстрый отказ на 404 вместо 62с ожидания по 5 ретраям).
        await settle(tester, rounds: 8);
        await tester.pump(const Duration(seconds: 3));
        await settle(tester, rounds: 10);

        expect(api.thumbnailCalls['stale-404'], greaterThanOrEqualTo(4));
        expect(api.profileCalls[userId], 1);
        expect(
          ReaderProfileResolver.of(client).isKnownFailedThumb(userId, staleMxc),
          isTrue,
        );
        expect(
          memoryImagesIn(tester, find.byKey(const Key('msg-1'))).single.bytes,
          _redPng,
        );
        expect(
          memoryImagesIn(tester, find.byKey(const Key('msg-2'))).single.bytes,
          _redPng,
        );

        // Следующий виджет в этой же комнате сразу берёт свежий mxc:// без
        // нового 404-запроса миниатюры.
        final staleCallsBefore = api.thumbnailCalls['stale-404'] ?? 0;
        await pumpApp(
          tester,
          matrixClient: client,
          child: UserAvatar(key: const Key('msg-3'), user: user, size: 32),
        );
        await settle(tester, rounds: 4);
        expect(api.thumbnailCalls['stale-404'] ?? 0, staleCallsBefore);
        expect(
          memoryImagesIn(tester, find.byKey(const Key('msg-3'))).single.bytes,
          _redPng,
        );
      } finally {
        await tester.pumpWidget(const SizedBox());
        await tester.pump(const Duration(seconds: 1));
      }
    },
  );

  testWidgets(
    'мультиаккаунт: UserAvatar берёт user.room.client, а не первичный клиент',
    variant: _allPlatforms,
    (tester) async {
      try {
        final (primaryClient, primaryApi) = await createClient(
          tester,
          clientName: 'primary-account',
          homeserver: 'https://primary.notexisting',
          userId: '@me:primary.invalid',
        );
        final (companyClient, companyApi) = await createClient(
          tester,
          clientName: 'company-account',
          homeserver: 'https://company.notexisting',
          userId: '@me:company.invalid',
        );

        final companyRoom = Room(
          id: '!company:company.invalid',
          client: companyClient,
        )..partial = false;
        final colleagueId = _mxid('colleague', 'company.invalid');
        final companyMxc = _mxc('colleague-photo', 'company.invalid');
        setMemberState(
          companyRoom,
          userId: colleagueId,
          displayName: 'Коллега',
          avatarUrl: '',
        );
        companyApi.profileNames[colleagueId] = 'Коллега';
        companyApi.profileAvatars[colleagueId] = companyMxc.toString();
        seedAvatar(companyMxc, _whitePng, 32);

        await pumpApp(
          tester,
          matrixClient: primaryClient,
          child: UserAvatar(
            key: const Key('company-avatar'),
            user: companyRoom.unsafeGetUserFromMemoryOrFallback(colleagueId),
            size: 32,
          ),
        );
        await settle(tester);

        expect(primaryApi.totalProfileCalls, 0);
        expect(companyApi.profileCalls[colleagueId], 1);
        final avatar = tester.widget<Avatar>(find.byType(Avatar));
        expect(avatar.client, same(companyClient));
        expect(
          memoryImagesIn(
            tester,
            find.byKey(const Key('company-avatar')),
          ).single.bytes,
          _whitePng,
        );
      } finally {
        await tester.pumpWidget(const SizedBox());
        await tester.pump(const Duration(seconds: 1));
      }
    },
  );
}

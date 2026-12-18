// Число на иконке при закрытом приложении (LABA-3009, снимок v2) и стражи того,
// что у числа один источник правды.
//
// Общая таблица `tests/fixtures/badge_nse_cases.json` гоняется дважды: здесь —
// Dart-ядро снимка (`AppBadge.snapshotFrom`), в
// `test/native/push_diagnostics/main.swift` — РЕАЛЬНЫЙ `PrimaryBadgeSnapshot` на
// тех же снимках. Расхождение формата между Dart и Swift краснит одну из сторон.
//
// ledger:RL-badge-equals-list
// ledger:RL-etalon-unread-badge

// ignore_for_file: depend_on_referenced_packages

import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';

import 'package:liza/utils/app_badge.dart';
import 'package:liza/utils/background_push.dart';
import 'package:liza/utils/chat_topology.dart';
import 'package:liza/utils/news_audience.dart';
import 'package:liza/utils/news_poll.dart' show newsBotMxids;
import 'package:liza/utils/unread_dot.dart';

import '../../utils/test_client.dart';

const _reasons = {
  'in_rooms',
  'excluded',
  'story',
  'seen',
  'new_room',
  'floor',
  'no_snapshot',
  'legacy',
};

Map<String, Object?> _table() =>
    jsonDecode(
          File('../../tests/fixtures/badge_nse_cases.json').readAsStringSync(),
        )
        as Map<String, Object?>;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('снимок v2: общая таблица кейсов', () {
    final table = _table();
    final cases = (table['cases']! as List).cast<Map<String, Object?>>();

    // AC:RL-badge-equals-list/9
    test('≥10 кейсов, причины NSE = словарь сервера Эталона', () {
      expect(cases.length, greaterThanOrEqualTo(10));
      expect((table['reasons']! as List).toSet(), _reasons);
      final protocol = File(
        '../../servers/liza-bot-api/adapter/etalon_protocol.py',
      ).readAsStringSync();
      for (final reason in _reasons) {
        expect(protocol, contains('"$reason"'), reason: reason);
      }
      for (final c in cases) {
        for (final step in (c['steps']! as List).cast<Map<String, Object?>>()) {
          final reason = step['reason'];
          if (reason != null) expect(_reasons, contains(reason), reason: '$c');
        }
      }
    });

    for (final c in cases) {
      // AC:RL-badge-equals-list/9
      test('Dart строит снимок кейса: ${c['name']}', () {
        final facts = (c['facts']! as List).cast<Map<String, Object?>>().map(
          (f) => BadgeRoomFacts(
            id: f['id']! as String,
            counted: f['counted']! as bool,
            visible: f['visible']! as bool,
            markedOnly: f['markedOnly'] as bool? ?? false,
            seen: (f['seen'] as List?)?.cast<String>() ?? const [],
          ),
        );
        final snapshot = AppBadge.snapshotFrom(facts);
        expect(snapshot, c['snapshot']);
        if (c['legacy'] != true) {
          expect((snapshot['rooms']! as List).length, c['count']);
        }
      });
    }
  });

  group('датчик unread_badge: поля натива', () {
    final now = DateTime.fromMillisecondsSinceEpoch(1000000 * 1000);
    final nowS = now.millisecondsSinceEpoch / 1000;

    // AC:RL-etalon-unread-badge/4
    test('свежий pre_shown и решение NSE уходят полями схемы', () {
      final fields = unreadBadgeNativeFields({
        'pre_shown': 3,
        'pre_at': nowS - 2,
        'last_writer': 'nse',
        'nse_reason': 'new_room',
        'nse_at': nowS - 420.7,
        'nse_capped': true,
        'server_unread': 24,
      }, now: now);
      expect(fields, {
        'pre_shown': 3,
        'last_writer': 'nse',
        'nse_reason': 'new_room',
        'nse_age_s': 420,
        'nse_capped': true,
        'server_unread': 24,
      });
    });

    // AC:RL-etalon-unread-badge/4
    test('старый pre_shown, чужая причина и мусор не уходят', () {
      expect(
        unreadBadgeNativeFields({
          'pre_shown': 3,
          'pre_at': nowS - 3600,
          'nse_reason': 'guess',
          'nse_at': nowS - 5,
          'server_unread': -1,
          'last_writer': 'os',
        }, now: now),
        isEmpty,
      );
      expect(unreadBadgeNativeFields(null, now: now), isEmpty);
    });
  });

  // AC:RL-badge-equals-list/10
  test('писатели числа на иконке — только разрешённые файлы', () {
    final patterns = <RegExp, Set<String>>{
      RegExp(r'FlutterNewBadger\.(setBadge|removeBadge)'): {
        'lib/utils/app_badge.dart',
      },
      RegExp(r'\bnumber: '): {'lib/utils/push_helper.dart'},
      RegExp(r'\.badge *= '): {
        'ios/Notification Service Extension/NotificationService.swift',
        'macos/Runner/AppDelegate.swift',
      },
      RegExp(r'applicationIconBadgeNumber *= |badgeLabel *= |setBadgeCount\('):
          <String>{},
    };
    String relativePath(File file) =>
        file.path.replaceAll(Platform.pathSeparator, '/');
    final files = [
      for (final dir in ['lib', 'ios', 'macos'])
        ...Directory(dir)
            .listSync(recursive: true)
            .whereType<File>()
            .where((f) => f.path.endsWith('.dart') || f.path.endsWith('.swift'))
            .where((f) => !relativePath(f).contains('/Pods/'))
            .where((f) => !relativePath(f).contains('/.symlinks/'))
            .where((f) => !relativePath(f).contains('/ephemeral/')),
    ];
    for (final entry in patterns.entries) {
      final writers = <String>{};
      for (final file in files) {
        final code = file
            .readAsLinesSync()
            .where((l) => !l.trimLeft().startsWith('//'))
            .join('\n');
        if (entry.key.hasMatch(code)) writers.add(relativePath(file));
      }
      expect(writers, entry.value, reason: entry.key.pattern);
    }
  });

  group('предикат и выход', () {
    late Client client;

    setUp(() async {
      client = await prepareTestClient(loggedIn: true);
      client.backgroundSync = false;
      await client.abortSync();
    });

    tearDown(() async {
      await client.dispose(closeDatabase: true);
    });

    // AC:RL-badge-equals-list/11
    test(
      '«только упоминания» + упоминание + хвост Liza News не для устройства: '
      'ни яркой строки, ни числа',
      () {
        const roomId = '!news:example.invalid';
        debugNewsPlatformOverride = 'ios';
        addTearDown(() => debugNewsPlatformOverride = null);
        client.accountData['m.push_rules'] = BasicEvent(
          type: 'm.push_rules',
          content: {
            'global': {
              'room': [
                {
                  'rule_id': roomId,
                  'default': false,
                  'enabled': true,
                  'actions': ['dont_notify'],
                },
              ],
            },
          },
        );
        Room room() {
          final r = Room(id: roomId, client: client)
            ..notificationCount = 2
            ..highlightCount = 1;
          return r;
        }

        Event post(Room r, List<String> platforms) => Event(
          eventId: r'$news-tail',
          senderId: newsBotMxids.first,
          originServerTs: DateTime.fromMillisecondsSinceEpoch(2000),
          type: EventTypes.Message,
          content: {
            'msgtype': 'm.text',
            'body': 'пост',
            newsAudienceKey: {'platforms': platforms},
          },
          room: r,
        );

        final hidden = room();
        hidden.lastEvent = post(hidden, ['android']);
        expect(hidden.pushRuleState, PushRuleState.mentionsOnly); // sanity
        expect(hidden.hasNewsAudienceHiddenTail, isTrue); // sanity
        expect(UnreadDotState.of(hidden).unread, isFalse);
        expect(hidden.countsTowardAppBadge, isFalse);

        // Контроль: тот же пост для этого устройства — упоминание светится и
        // считается (режим выбран ради упоминаний).
        final shown = room();
        shown.lastEvent = post(shown, ['ios']);
        expect(UnreadDotState.of(shown).unread, isTrue);
        expect(shown.countsTowardAppBadge, isTrue);
      },
    );

    // AC:RL-badge-equals-list/12
    test('выход последнего аккаунта снимает число с иконки', () async {
      final calls = <String>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(const MethodChannel('flutter_new_badger'), (
            call,
          ) async {
            calls.add(call.method);
            return null;
          });
      addTearDown(
        () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(
              const MethodChannel('flutter_new_badger'),
              null,
            ),
      );
      await AppBadge.clearWithoutAccounts();
      expect(calls, ['removeBadge']);
      if (Platform.isIOS || Platform.isMacOS || Platform.isAndroid) {
        calls.clear();
        await BackgroundPush.forTest(<Client>[]).updateBadgeCount();
        expect(calls, ['removeBadge']);
      }
    });
  });
}

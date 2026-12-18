import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:liza/utils/release_channel.dart';
import 'package:liza/utils/update_policy.dart';
import 'package:liza/utils/version_gate_service.dart';

void main() {
  VersionGateService build(http.Client client, {required int currentBuild, String? platformKey}) =>
      VersionGateService(
        httpClient: client,
        baseUrl: 'https://vg.test',
        platformKeyOverride: platformKey,
        currentBuildOverride: currentBuild,
      );

  test('needsUpdate when client build is lower', () async {
    final client = MockClient((req) async => http.Response(
          jsonEncode({'platform': 'ios', 'build': 3700, 'version': '2.5.0', 'update_url': 'https://u'}),
          200,
        ));
    final result = await build(client, currentBuild: 3643, platformKey: 'ios').check();
    expect(result.needsUpdate, isTrue);
    expect(result.updateUrl, 'https://u');
    expect(result.latestVersion, '2.5.0');
  });

  test('no update when client build equal or higher', () async {
    final client = MockClient((req) async => http.Response(
          jsonEncode({'platform': 'ios', 'build': 3643, 'version': '2.4.0', 'update_url': 'https://u'}),
          200,
        ));
    final result = await build(client, currentBuild: 3643, platformKey: 'ios').check();
    expect(result.needsUpdate, isFalse);
  });

  test('fail-open on non-200', () async {
    final client = MockClient((req) async => http.Response('err', 500));
    final result = await build(client, currentBuild: 1, platformKey: 'ios').check();
    expect(result.needsUpdate, isFalse);
  });

  test('fail-open on network error', () async {
    final client = MockClient((req) async => throw Exception('boom'));
    final result = await build(client, currentBuild: 1, platformKey: 'ios').check();
    expect(result.needsUpdate, isFalse);
  });

  test('skips unsupported platform', () async {
    var called = false;
    final client = MockClient((req) async {
      called = true;
      return http.Response('{}', 200);
    });
    final result = await build(client, currentBuild: 1, platformKey: null).check();
    expect(result.needsUpdate, isFalse);
    expect(called, isFalse);
  });

  test('fail-open when build is not a number', () async {
    final client = MockClient((req) async => http.Response(
          jsonEncode({'platform': 'ios', 'build': 'oops', 'version': '2.5.0', 'update_url': 'https://u'}),
          200,
        ));
    final result = await build(client, currentBuild: 1, platformKey: 'ios').check();
    expect(result.needsUpdate, isFalse);
  });

  test('handles build as double', () async {
    final client = MockClient((req) async => http.Response(
          jsonEncode({'platform': 'ios', 'build': 3700.0, 'version': '2.5.0', 'update_url': 'https://u'}),
          200,
        ));
    final result = await build(client, currentBuild: 3643, platformKey: 'ios').check();
    expect(result.needsUpdate, isTrue);
  });

  // ledger:RL-update-channel-aware
  // AC:RL-update-channel-aware/1
  // AC:RL-update-channel-aware/2
  // AC:RL-update-channel-aware/3
  group('канал установки', () {
    const tfUrl = 'itms-beta://tf';
    const storeUrl = 'https://apps.apple.com/ru/app/liza/id1';

    VersionGateService svc(
      http.Client client, {
      required ReleaseChannel channel,
      String platform = 'ios',
      int currentBuild = 3817,
      String currentVersion = '2.4.0',
    }) => VersionGateService(
      httpClient: client,
      baseUrl: 'https://vg.test',
      platformKeyOverride: platform,
      currentBuildOverride: currentBuild,
      packageNameOverride: 'ru.prodamus.liza',
      channelOverride: channel,
      currentVersionOverride: currentVersion,
    );

    // Сервер как он есть сейчас: channel не знает, всегда отдаёт TestFlight-строку.
    MockClient oldServer(List<Uri> seen) => MockClient((req) async {
      seen.add(req.url);
      return http.Response(
        jsonEncode({
          'platform': 'ios',
          'build': 3832,
          'version': '2.4.1',
          'update_url': tfUrl,
        }),
        200,
      );
    });

    for (final platform in ['ios', 'macos']) {
      test(
        '$platform TestFlight: build < latest → плашка, запрос с channel=testflight',
        () async {
          final seen = <Uri>[];
          final r = await svc(
            oldServer(seen),
            channel: ReleaseChannel.testflight,
            platform: platform,
          ).check();
          expect(r.needsUpdate, isTrue);
          expect(r.updateUrl, tfUrl);
          expect(seen.single.queryParameters['channel'], 'testflight');
        },
      );

      test(
        '$platform канал не определён: прежнее поведение, channel не шлётся',
        () async {
          final seen = <Uri>[];
          final r = await svc(
            oldServer(seen),
            channel: ReleaseChannel.unknown,
            platform: platform,
          ).check();
          expect(r.needsUpdate, isTrue);
          expect(seen.single.queryParameters.containsKey('channel'), isFalse);
        },
      );

      test(
        '$platform App Store при ещё не обновлённом сервере (отдаёт TestFlight-ссылку) → плашки нет',
        () async {
          final seen = <Uri>[];
          // Старый сервер отдаёт 2.4.1 + itms-beta: клиент магазина не должен вести человека в TestFlight.
          final r = await svc(
            oldServer(seen),
            channel: ReleaseChannel.appstore,
            platform: platform,
          ).check();
          expect(seen.single.queryParameters['channel'], 'appstore');
          expect(
            r.needsUpdate,
            isFalse,
            reason: 'человек из магазина не ведётся в TestFlight',
          );
          expect(r.updateUrl, isNull);
        },
      );

      test(
        '$platform App Store: версия магазина не новее → плашки нет',
        () async {
          final client = MockClient(
            (_) async => http.Response(
              jsonEncode({
                'platform': platform,
                'build': 0,
                'version': '2.4.0',
                'update_url': storeUrl,
              }),
              200,
            ),
          );
          final r = await svc(
            client,
            channel: ReleaseChannel.appstore,
            platform: platform,
          ).check();
          expect(r.needsUpdate, isFalse);
        },
      );

      test(
        '$platform App Store: вышла новая версия → плашка со ссылкой магазина',
        () async {
          final client = MockClient(
            (_) async => http.Response(
              jsonEncode({
                'platform': platform,
                'build': 0,
                'version': '2.4.1',
                'update_url': storeUrl,
              }),
              200,
            ),
          );
          final r = await svc(
            client,
            channel: ReleaseChannel.appstore,
            platform: platform,
          ).check();
          expect(r.needsUpdate, isTrue);
          expect(r.updateUrl, storeUrl);
          expect(r.latestVersion, '2.4.1');
        },
      );
    }

    test('App Store: нет версии магазина (404) → плашки нет', () async {
      final client = MockClient(
        (_) async => http.Response('no store version', 404),
      );
      final r = await svc(client, channel: ReleaseChannel.appstore).check();
      expect(r.needsUpdate, isFalse);
    });

    test(
      'App Store: сборка в TestFlight больше, но версия магазина та же → плашки нет',
      () async {
        final client = MockClient(
          (_) async => http.Response(
            jsonEncode({
              'platform': 'ios',
              'build': 0,
              'version': '2.4.0',
              'update_url': storeUrl,
            }),
            200,
          ),
        );
        final r = await svc(
          client,
          channel: ReleaseChannel.appstore,
          currentBuild: 3817,
        ).check();
        expect(r.needsUpdate, isFalse);
      },
    );

    test(
      'App Store: нет update_url или версия не разбирается → плашки нет',
      () async {
        for (final body in [
          {'platform': 'ios', 'build': 0, 'version': '2.4.1'},
          {
            'platform': 'ios',
            'build': 0,
            'version': 'abc',
            'update_url': storeUrl,
          },
        ]) {
          final client = MockClient(
            (_) async => http.Response(jsonEncode(body), 200),
          );
          final r = await svc(client, channel: ReleaseChannel.appstore).check();
          expect(r.needsUpdate, isFalse, reason: '$body');
        }
      },
    );

    test('Android/Windows: канал не определяется и не шлётся', () async {
      for (final platform in ['android', 'windows']) {
        final seen = <Uri>[];
        final r = await svc(
          oldServer(seen),
          channel: ReleaseChannel.appstore,
          platform: platform,
        ).check();
        expect(seen.single.queryParameters.containsKey('channel'), isFalse);
        expect(r.needsUpdate, isTrue);
      }
    });

    // AC:RL-update-channel-aware/4
    test(
      'policy: App Store → этап none, даже если сервер вернул hard; dm_encryption сохраняется',
      () async {
        final seen = <Uri>[];
        final client = MockClient((req) async {
          seen.add(req.url);
          return http.Response(
            jsonEncode({
              'stage': 'hard',
              'deadline_at': '2026-12-20T00:00:00Z',
              'update_url': tfUrl,
              'dm_encryption': true,
            }),
            200,
          );
        });
        final r = await svc(
          client,
          channel: ReleaseChannel.appstore,
        ).fetchPolicy();
        expect(seen.single.queryParameters['channel'], 'appstore');
        expect(r!.policy!.stage, UpdateStage.none);
        expect(r.policy!.dmEncryption, isTrue);
      },
    );

    test('policy: TestFlight → этап как пришёл', () async {
      final client = MockClient(
        (_) async => http.Response(
          jsonEncode({'stage': 'soft', 'update_url': tfUrl}),
          200,
        ),
      );
      final r = await svc(
        client,
        channel: ReleaseChannel.testflight,
      ).fetchPolicy();
      expect(r!.policy!.stage, UpdateStage.soft);
    });
  });

  group('compareMarketingVersions', () {
    test('порядок', () {
      expect(compareMarketingVersions('2.4.1', '2.4.0'), greaterThan(0));
      expect(compareMarketingVersions('2.4.0', '2.4.1'), lessThan(0));
      expect(compareMarketingVersions('2.10.0', '2.9.9'), greaterThan(0));
      expect(compareMarketingVersions('2.4', '2.4.0'), 0);
      expect(compareMarketingVersions('2.4.1+3827', '2.4.1'), 0);
    });

    test('не разобрали → «не новее»', () {
      expect(compareMarketingVersions('abc', '2.4.0'), 0);
      expect(compareMarketingVersions('2.4.0', ''), 0);
    });
  });
}

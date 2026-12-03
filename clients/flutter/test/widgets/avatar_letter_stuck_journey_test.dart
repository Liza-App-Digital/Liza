// ledger:RL-etalon-client-points
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:liza/utils/journey.dart';
import 'package:liza/utils/matrix_sdk_extensions/event_extension.dart';
import 'package:liza/widgets/avatar.dart';
import 'package:liza/widgets/mxc_image.dart';

import '../utils/media_qoe_test_support.dart';

// Точка «Эталона» avatar/letter_stuck: аватарка с mxc окончательно сдалась
// (повторы исчерпаны) — пользователь видит букву вместо фото навсегда.
void main() {
  late RecordingSink sink;

  setUp(() {
    sink = RecordingSink();
    Journey.sink = sink;
    Journey.resetForTest();
    MxcImage.resetAvatarStuckForTest();
  });

  tearDown(() {
    Journey.sink = null;
    Journey.resetForTest();
    MxcImage.resetAvatarStuckForTest();
  });

  List<Map<String, Object>> stuck() => [
    for (final e in sink.finishes)
      if (e['kind'] == 'avatar' && e['outcome'] == 'letter_stuck') e,
  ];

  test('второй отказ того же mxc не пишется', () {
    // AC:RL-etalon-client-points/8
    MxcImage.recordAvatarStuck('mxc://a.org/1', loadMs: 1200);
    MxcImage.recordAvatarStuck('mxc://a.org/1', loadMs: 3000);
    MxcImage.recordAvatarStuck('mxc://a.org/2');
    expect(stuck(), hasLength(2));
    expect(stuck().first['load_ms'], 1200);
    expect(stuck().first['cached'], isFalse);
    expect(stuck().first.containsKey('surface'), isFalse);
  });

  test('потолок avatar на запуск', () {
    // AC:RL-etalon-client-points/8
    for (var i = 0; i < 200; i++) {
      MxcImage.recordAvatarStuck('mxc://a.org/$i');
    }
    expect(stuck(), hasLength(Journey.sessionCaps['avatar']));
  });

  test('удачные показы фото не вытесняют сбои из общего потолка', () {
    // AC:RL-etalon-client-points/8
    for (var i = 0; i < 300; i++) {
      MxcImage.recordAvatarPhoto('mxc://a.org/p$i', loadMs: 100);
    }
    final photos = sink.finishes.where((e) => e['outcome'] == 'photo');
    expect(photos, hasLength(80));
    expect(photos.first['load_ms'], 100);
    MxcImage.recordAvatarPhoto('mxc://a.org/p0');
    for (var i = 0; i < 60; i++) {
      MxcImage.recordAvatarStuck('mxc://a.org/s$i');
    }
    expect(stuck(), hasLength(60));
  });

  test('дедуп-набор ограничен 512: вытесненный mxc пишется снова', () {
    Journey.sink = null;
    for (var i = 0; i < 513; i++) {
      MxcImage.recordAvatarStuck('mxc://a.org/$i');
    }
    Journey.sink = sink;
    MxcImage.recordAvatarStuck('mxc://a.org/0');
    MxcImage.recordAvatarStuck('mxc://a.org/512');
    expect(stuck(), hasLength(1));
  });

  test('http_status из MediaDownloadException, прочие ошибки без него', () {
    MxcImage.recordAvatarStuck(
      'mxc://a.org/404',
      error: const MediaDownloadException(statusCode: 404),
    );
    MxcImage.recordAvatarStuck('mxc://a.org/x', error: StateError('boom'));
    MxcImage.recordAvatarStuck(
      'mxc://a.org/none',
      error: const MediaDownloadException(),
    );
    expect(stuck()[0]['http_status'], 404);
    expect(stuck()[1].containsKey('http_status'), isFalse);
    expect(stuck()[2].containsKey('http_status'), isFalse);
  });

  test('приватность: mxc и host не попадают в поля', () {
    // AC:RL-etalon-client-points/7
    const canary = 'mxc://canary-host.example/CANARYMEDIAID';
    MxcImage.recordAvatarStuck(
      canary,
      loadMs: 10,
      error: const MediaDownloadException(statusCode: 502),
    );
    final dump = stuck().single.values.join('|');
    expect(dump, isNot(contains('CANARYMEDIAID')));
    expect(dump, isNot(contains('canary-host')));
    expect(stuck().single.keys.toSet(), {
      'attempt_id', 'kind', 'outcome', 'ts_ms', 'net', //
      'cached', 'load_ms', 'http_status',
    });
  });

  test('журнал выключен (sink=null) — сбой не бросает', () {
    Journey.sink = null;
    expect(() => MxcImage.recordAvatarStuck('mxc://a.org/1'), returnsNormally);
  });

  testWidgets(
    'Avatar: сдался после повторов → одна запись; без mxc — ни одной',
    (tester) async {
      // Без Matrix-предка _load бросает на каждом повторе — до сдачи.
      Future<void> pump(Widget child) async {
        await tester.pumpWidget(MaterialApp(home: Scaffold(body: child)));
        for (final s in const [3, 5, 9, 17, 31, 31]) {
          await tester.pump(Duration(seconds: s));
        }
      }

      final mxc = Uri.parse('mxc://canary-host.example/CANARYMEDIAID');
      // AC:RL-etalon-client-points/8
      await pump(Avatar(mxContent: mxc, name: 'a', size: 40));
      expect(stuck(), hasLength(1));
      // Тот же mxc в другом размере (иной cacheKey) — дедуп по mxc.
      await pump(Avatar(mxContent: mxc, name: 'a', size: 64));
      expect(stuck(), hasLength(1));
      // Без фото буква — по замыслу, не letter_stuck.
      await pump(const Avatar(name: 'b', size: 40));
      expect(stuck(), hasLength(1));
      // AC:RL-etalon-client-points/7
      expect(stuck().single.values.join('|'), isNot(contains('CANARYMEDIAID')));
    },
  );
}

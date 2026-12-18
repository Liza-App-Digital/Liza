import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:liza/utils/release_channel.dart';

/// Атрибут чека: SEQUENCE { INTEGER 0, INTEGER 1, OCTET STRING { UTF8String } }.
Uint8List _attr(String env) {
  final s = ascii.encode(env);
  return Uint8List.fromList([
    0x30, s.length + 9, //
    0x02, 0x01, 0x00, 0x02, 0x01, 0x01,
    0x04, s.length + 2, 0x0c, s.length, ...s,
  ]);
}

// Обвязка вокруг атрибута: сертификатный мусор, в котором слова Production нет.
Uint8List _receipt(String env) => Uint8List.fromList([
  ...utf8.encode('Apple Worldwide Developer Relations'),
  0x31,
  0x82,
  0x01,
  ..._attr(env),
  ...utf8.encode('2026-12-16T03:19:55Z'),
]);

void main() {
  // ledger:RL-update-channel-aware
  // AC:RL-update-channel-aware/8
  group('чек → канал', () {
    test('Production = App Store', () {
      expect(
        channelFromReceipt(_receipt('Production')),
        ReleaseChannel.appstore,
      );
    });

    test('ProductionSandbox = TestFlight', () {
      expect(
        channelFromReceipt(_receipt('ProductionSandbox')),
        ReleaseChannel.testflight,
      );
    });

    test('Sandbox тоже не App Store', () {
      expect(
        channelFromReceipt(_receipt('Sandbox')),
        ReleaseChannel.testflight,
      );
    });

    test('чек без environment и пустые байты = unknown', () {
      expect(
        channelFromReceipt(Uint8List.fromList(utf8.encode('Production'))),
        ReleaseChannel.unknown,
      );
      expect(channelFromReceipt(Uint8List(0)), ReleaseChannel.unknown);
    });

    test('обрезанный атрибут не падает', () {
      final cut = _attr('Production').sublist(0, 12);
      expect(channelFromReceipt(cut), ReleaseChannel.unknown);
    });

    test('queryValue: у unknown параметра нет', () {
      expect(ReleaseChannel.appstore.queryValue, 'appstore');
      expect(ReleaseChannel.testflight.queryValue, 'testflight');
      expect(ReleaseChannel.unknown.queryValue, isNull);
    });
  });

  group('детектор по файлам бандла', () {
    late Directory tmp;
    setUp(() => tmp = Directory.systemTemp.createTempSync('rc_'));
    tearDown(() => tmp.deleteSync(recursive: true));

    ReleaseChannelDetector ios() => ReleaseChannelDetector(
      executablePath: '${tmp.path}/Runner.app/Runner',
      ios: true,
      macos: false,
    );
    ReleaseChannelDetector mac() => ReleaseChannelDetector(
      executablePath: '${tmp.path}/Liza.app/Contents/MacOS/Liza',
      ios: false,
      macos: true,
    );

    Future<void> put(String rel, List<int> bytes) async {
      final f = File('${tmp.path}/$rel');
      await f.create(recursive: true);
      await f.writeAsBytes(bytes);
    }

    test('iOS: sandboxReceipt = TestFlight', () async {
      await put('Runner.app/StoreKit/sandboxReceipt', [1, 2, 3]);
      expect(await ios().detect(), ReleaseChannel.testflight);
    });

    test('iOS: receipt Production = App Store', () async {
      await put('Runner.app/StoreKit/receipt', _receipt('Production'));
      expect(await ios().detect(), ReleaseChannel.appstore);
    });

    test('iOS: sandboxReceipt главнее receipt', () async {
      await put('Runner.app/StoreKit/sandboxReceipt', [1]);
      await put('Runner.app/StoreKit/receipt', _receipt('Production'));
      expect(await ios().detect(), ReleaseChannel.testflight);
    });

    test('iOS: чека нет = unknown (отладка, симулятор)', () async {
      expect(await ios().detect(), ReleaseChannel.unknown);
    });

    test('macOS: один путь, канал в содержимом', () async {
      await put(
        'Liza.app/Contents/_MASReceipt/receipt',
        _receipt('ProductionSandbox'),
      );
      expect(await mac().detect(), ReleaseChannel.testflight);
      await put(
        'Liza.app/Contents/_MASReceipt/receipt',
        _receipt('Production'),
      );
      expect(
        await ReleaseChannelDetector(
          executablePath: '${tmp.path}/Liza.app/Contents/MacOS/Liza',
          ios: false,
          macos: true,
        ).detect(),
        ReleaseChannel.appstore,
      );
    });

    test('macOS: чека нет = unknown', () async {
      expect(await mac().detect(), ReleaseChannel.unknown);
    });

    // AC:RL-update-channel-aware/7
    test('результат запоминается на жизнь процесса', () async {
      final d = ios();
      expect(await d.detect(), ReleaseChannel.unknown);
      await put('Runner.app/StoreKit/sandboxReceipt', [1]);
      expect(await d.detect(), ReleaseChannel.unknown);
    });

    test('нечитаемый путь не роняет', () async {
      final d = ReleaseChannelDetector(
        executablePath: '',
        ios: true,
        macos: false,
      );
      expect(await d.detect(), ReleaseChannel.unknown);
    });
  });

  // Замер 2026-12-16: на живой TestFlight-Лизе этого Мака environment = ProductionSandbox.
  // На другой машине без установленной Лизы тест молча пропускается.
  test('реальный чек установленной TestFlight-Лизы = TestFlight', () async {
    const app = '/Applications/Liza.app';
    final receipt = File('$app/Contents/_MASReceipt/receipt');
    if (!Platform.isMacOS || !receipt.existsSync()) {
      markTestSkipped('Лиза не установлена в /Applications');
      return;
    }
    final bytes = await receipt.readAsBytes();
    // Установка из App Store тоже валидна — тест ловит поломку разбора, а не канал.
    expect(receiptEnvironment(bytes), anyOf('ProductionSandbox', 'Production'));
  });
}

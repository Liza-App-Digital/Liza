// ledger:RL-app-exit-sensor — чем закончился каждый запуск (LABA-3005).
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import 'package:liza/utils/app_exit/app_exit_boot.dart';
import 'package:liza/utils/app_exit/app_exit_tracker.dart';
import 'package:liza/utils/app_exit/minidump.dart';

const _crash = CrashEvidence(
  code: 0xc0000005,
  module: 'libmpv-2.dll',
  offset: 0x1234,
);

/// Минимальный дамп: список из одного модуля и поток исключения.
Uint8List dump({int address = 0x10001234, String name = r'C:\a\liza.exe'}) {
  final data = ByteData(600);
  void u32(int at, int v) => data.setUint32(at, v, Endian.little);
  void u64(int at, int v) => data.setUint64(at, v, Endian.little);
  u32(0, 0x504d444d);
  u32(8, 2); // потоков
  u32(12, 32); // каталог
  u32(32, 4); // ModuleList
  u32(40, 100);
  u32(44, 6); // Exception
  u32(52, 300);
  u32(100, 1); // модулей
  u64(104, 0x10000000);
  u32(112, 0x100000);
  u32(124, 400); // имя
  u32(308, 0xc0000005);
  u64(324, address);
  u32(400, name.length * 2);
  for (var i = 0; i < name.length; i++) {
    data.setUint16(404 + i * 2, name.codeUnitAt(i), Endian.little);
  }
  return data.buffer.asUint8List();
}

Uint8List envelope(Uint8List minidump) {
  final out = BytesBuilder()
    ..add(utf8.encode('{"event_id":"a"}\n'))
    ..add(utf8.encode('{"type":"event","length":2}\n{}\n'))
    ..add(
      utf8.encode(
        '{"type":"attachment","attachment_type":"event.minidump",'
        '"length":${minidump.length}}\n',
      ),
    )
    ..add(minidump);
  return out.takeBytes();
}

void main() {
  late Directory dir;
  late File file;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('app_exit');
    file = File('${dir.path}/liza_app_exit.json');
  });
  tearDown(() => dir.deleteSync(recursive: true));

  AppExitTracker launch({
    int build = 3831,
    Map<String, CrashEvidence> found = const {},
  }) => AppExitTracker(file)..begin(build: build, found: found);

  List<Map<String, Object?>> drained(AppExitTracker t) {
    final out = <Map<String, Object?>>[];
    t.drain((e) {
      out.add(e);
      return true;
    });
    return out;
  }

  // AC:RL-app-exit-sensor/1
  test('каждый прошлый запуск даёт ровно одну запись', () {
    expect(drained(launch()), isEmpty);
    final second = launch();
    expect(drained(second), hasLength(1));
    expect(drained(second), isEmpty);
  });

  // AC:RL-app-exit-sensor/2
  test('исходы: выход, фон, сбой старта, дамп', () {
    String next(void Function(AppExitTracker) act) {
      final t = launch();
      drained(t);
      act(t);
      return drained(launch()).single['outcome']! as String;
    }

    expect(next((t) => t.clean()), 'clean');
    expect(next((t) => t.foreground(false)), 'unknown_bg');
    expect(next((t) {}), 'unknown_fg');
    expect(next((t) => t.startupFailed()), 'startup_failure');
    // Вернулся на передний план после сигнала выхода — выхода не было.
    expect(
      next((t) {
        t.clean();
        t.foreground(true, resumed: true);
      }),
      'unknown_fg',
    );
  });

  // AC:RL-app-exit-sensor/15
  test('нативное подтверждение меняет итог только прошлого запуска', () {
    launch().foreground(false);
    final t = launch()..confirmCrash();
    expect(drained(t).single['outcome'], 'crash_confirmed');
    // Очередь разобрана — повторное подтверждение ничего не воскрешает.
    t.confirmCrash();
    expect(drained(t), isEmpty);
  });

  // AC:RL-app-exit-sensor/15
  test('обе яблочные платформы отдают crashedLastRun', () {
    for (final path in [
      'ios/Runner/AppDelegate.swift',
      'macos/Runner/MainFlutterWindow.swift',
    ]) {
      final code = File(path).readAsStringSync();
      expect(code, contains('"liza/native_crash"'), reason: path);
      expect(code, contains('SentrySDK.crashedLastRun'), reason: path);
    }
  });

  // AC:RL-app-exit-sensor/10
  test('inactive после сигнала выхода не отменяет выход', () {
    final t = launch()
      ..clean()
      ..foreground(true);
    drained(t);
    expect(drained(launch()).single['outcome'], 'clean');
  });

  // AC:RL-app-exit-sensor/11
  test('дамп без записи прошлого запуска не приписывается этой сборке', () {
    final t = launch(found: {'old.envelope': _crash});
    expect(drained(t), isEmpty);
    expect(t.evidence, isNotNull);
  });

  // AC:RL-app-exit-sensor/12
  test('длительность старта уходит в итог своего запуска', () {
    launch().stage('running');
    final second = launch();
    expect(drained(second).single['boot_ms'], greaterThanOrEqualTo(0));
    expect(drained(launch()).single.containsKey('boot_ms'), isFalse);
  });

  // AC:RL-app-exit-sensor/13
  test('восстановившийся клиент не числится сбоем старта', () {
    final t = launch()
      ..startupFailed()
      ..startupRecovered();
    drained(t);
    expect(drained(launch()).single['outcome'], 'unknown_fg');
  });

  // AC:RL-app-exit-sensor/14
  test('запись идёт через временный файл и не оставляет его', () {
    launch().stage('clients');
    expect(File('${file.path}.tmp').existsSync(), isFalse);
    expect(jsonDecode(file.readAsStringSync()), isA<Map>());
  });

  // AC:RL-app-exit-sensor/3
  test('падение подтверждается только дампом и не считается дважды', () {
    launch(build: 3831).stage('clients');
    final after = launch(build: 3832, found: {'a.envelope': _crash});
    final exit = drained(after).single;
    expect(exit['outcome'], 'crash_confirmed');
    expect(exit['stage'], 'clients');
    expect(exit['exit_build'], 3831);
    expect(exit['module'], 'media');
    expect(after.evidence!.signature, '0xc0000005 libmpv-2.dll+0x1234');

    final again = launch(found: {'a.envelope': _crash});
    expect(again.evidence, isNull);
    expect(drained(again).single['outcome'], 'unknown_fg');
  });

  // AC:RL-app-exit-sensor/4
  test('серия падений до входа накапливается и доходит целиком', () {
    for (var i = 0; i < 4; i++) {
      launch().startupFailed();
    }
    final t = launch();
    t.drain((_) => false); // журнала ещё нет
    expect(drained(launch()), hasLength(5));
  });

  // AC:RL-app-exit-sensor/5
  test('битый файл и мусорные конверты не роняют старт', () {
    file.writeAsStringSync('{не json');
    expect(drained(launch()), isEmpty);
    final full = envelope(dump());
    for (final bytes in [
      Uint8List(0),
      Uint8List.fromList(List.filled(100, 255)),
      full.sublist(0, full.length - 200),
      Uint8List.fromList(utf8.encode('{"a":1}\n{"length":-1}\n')),
      envelope(Uint8List(40)),
    ]) {
      expect(evidenceFromEnvelope(bytes), isNull);
    }
  });

  // AC:RL-app-exit-sensor/6
  test('из дампа берутся код, модуль и смещение, без путей', () {
    final evidence = evidenceFromEnvelope(envelope(dump()))!;
    expect(evidence.code, 0xc0000005);
    expect(evidence.module, 'liza.exe');
    expect(evidence.offset, 0x1234);
    expect(evidence.moduleClass, 'app');

    final run = Directory('${dir.path}/sentry-native/x.run')
      ..createSync(recursive: true);
    File('${run.path}/e.envelope').writeAsBytesSync(envelope(dump()));
    expect(findCrashEnvelopes(['${dir.path}/sentry-native']).keys, [
      'e.envelope',
    ]);
  });
}

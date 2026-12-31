// Регрессионные тесты LABA-3369: x64 minidump-диагностика 0xe06d7363
// (throwMetadataModule + stackCandidates через закрытый allowlist),
// редакция сторонних DLL в 'other', устойчивость к битым дампам,
// закрытый enum экранов и Windows clean-exit PID-маркер.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import 'package:liza/utils/app_exit/app_exit_boot.dart';
import 'package:liza/utils/app_exit/app_exit_tracker.dart';
import 'package:liza/utils/app_exit/minidump.dart';
import 'package:liza/utils/monitoring.dart';

/// Собирает синтетический x64 MINIDUMP с SystemInfo, ModuleList,
/// ExceptionStream (включая NumberParameters/ExceptionInformation и
/// x64 CONTEXT), MemoryList или Memory64List.
Uint8List buildX64Dump({
  required int code,
  required int exceptionAddress,
  required List<({int base, int size, String path})> modules,
  List<int> exceptionInfo = const [],
  List<int> stackWords = const [],
  int processorArch = 9, // AMD64
  bool useMemory64 = false,
  int? ripOverride,
}) {
  const bufSize = 16384;
  final data = ByteData(bufSize);
  void u16(int at, int v) => data.setUint16(at, v, Endian.little);
  void u32(int at, int v) => data.setUint32(at, v, Endian.little);
  void u64(int at, int v) => data.setUint64(at, v, Endian.little);

  // Header
  u32(0, 0x504d444d); // 'MDMP'
  u32(8, 4); // 4 streams
  u32(12, 32); // directory RVA

  const sysInfoRva = 128;
  const exceptionRva = 256;
  const contextRva = 512; // 1232 bytes -> ends at 1744
  const memoryListRva = 2048;
  const stackDataRva = 2200;
  const moduleListRva = 4096;
  var strCursor = 8192;

  // Stream Directory (4 * 12 bytes)
  // 0: SystemInfo (7)
  u32(32, 7);
  u32(36, 56);
  u32(40, sysInfoRva);
  // 1: Exception (6)
  u32(44, 6);
  u32(48, 168);
  u32(52, exceptionRva);
  // 2: ModuleList (4)
  u32(56, 4);
  u32(60, 4 + modules.length * 108);
  u32(64, moduleListRva);
  // 3: MemoryList (5) or Memory64List (9)
  u32(68, useMemory64 ? 9 : 5);
  u32(72, 64);
  u32(76, memoryListRva);

  // SystemInfo
  u16(sysInfoRva, processorArch);

  // ExceptionStream
  u32(exceptionRva, 42); // ThreadId
  u32(exceptionRva + 8, code);
  u64(exceptionRva + 24, exceptionAddress);
  u32(exceptionRva + 32, exceptionInfo.length);
  for (var i = 0; i < exceptionInfo.length && i < 15; i++) {
    u64(exceptionRva + 40 + i * 8, exceptionInfo[i]);
  }
  u32(exceptionRva + 160, 1232); // ThreadContext.DataSize
  u32(exceptionRva + 164, contextRva); // ThreadContext.Rva

  // x64 CONTEXT
  const rsp = 0x000000a000001000;
  u64(contextRva + 152, rsp); // Rsp
  u64(contextRva + 248, ripOverride ?? exceptionAddress); // Rip

  // Stack memory
  final stackByteLen = stackWords.length * 8;
  for (var i = 0; i < stackWords.length; i++) {
    u64(stackDataRva + i * 8, stackWords[i]);
  }
  if (useMemory64) {
    u64(memoryListRva, 1); // NumberOfMemoryRanges
    u64(memoryListRva + 8, stackDataRva); // BaseRva
    u64(memoryListRva + 16, rsp);
    u64(memoryListRva + 24, stackByteLen);
  } else {
    u32(memoryListRva, 1);
    u64(memoryListRva + 4, rsp);
    u32(memoryListRva + 12, stackByteLen);
    u32(memoryListRva + 16, stackDataRva);
  }

  // ModuleList
  u32(moduleListRva, modules.length);
  for (var i = 0; i < modules.length; i++) {
    final m = modules[i];
    final at = moduleListRva + 4 + i * 108;
    u64(at, m.base);
    u32(at + 8, m.size);
    u32(at + 20, strCursor);
    u32(strCursor, m.path.length * 2);
    for (var j = 0; j < m.path.length; j++) {
      u16(strCursor + 4 + j * 2, m.path.codeUnitAt(j));
    }
    strCursor += 4 + m.path.length * 2 + 4;
  }

  return data.buffer.asUint8List();
}

Uint8List wrapEnvelope(Uint8List dump) {
  final out = BytesBuilder()
    ..add(utf8.encode('{"event_id":"win3842"}\n'))
    ..add(
      utf8.encode(
        '{"type":"attachment","attachment_type":"event.minidump",'
        '"length":${dump.length}}\n',
      ),
    )
    ..add(dump);
  return out.takeBytes();
}

void main() {
  group('LABA-3369: разбор x64 0xe06d7363 и закрытый allowlist', () {
    test(
      'извлекает throwMetadataModule и stackCandidates, фильтруя KERNELBASE/vcruntime '
      'и сворачивая сторонние DLL строго в other без имени и смещения',
      () {
        const kernelBase = 0x00007ff900000000;
        const vcruntimeBase = 0x00007ff910000000;
        const webviewBase = 0x00007ff920000000;
        const flutterBase = 0x00007ff930000000;
        const thirdPartyBase = 0x00007ff940000000;
        const lizaBase = 0x00007ff700000000;

        final dump = buildX64Dump(
          code: 0xe06d7363,
          exceptionAddress: kernelBase + 0xc56ca,
          exceptionInfo: [
            0x19930520, // _EH_MAGIC_NUMBER1
            0x11111111, // pExceptionObject
            0x22222222, // pThrowInfo
            webviewBase, // ImageBase модуля-источника throw
          ],
          modules: const [
            (
              base: kernelBase,
              size: 0x200000,
              path: r'C:\Windows\System32\KERNELBASE.dll',
            ),
            (
              base: vcruntimeBase,
              size: 0x40000,
              path: r'C:\Program Files\Liza\vcruntime140.dll',
            ),
            (
              base: webviewBase,
              size: 0x300000,
              path: r'C:\Program Files\Liza\flutter_inappwebview_windows_plugin.dll',
            ),
            (
              base: flutterBase,
              size: 0x500000,
              path: r'C:\Program Files\Liza\flutter_windows.dll',
            ),
            (
              base: thirdPartyBase,
              size: 0x100000,
              path: r'C:\Program Files\KasperskySecretAV\klhkum_user_pii.dll',
            ),
            (
              base: lizaBase,
              size: 0x200000,
              path: r'C:\Users\IvanIvanov\AppData\Local\Liza\liza.exe',
            ),
          ],
          stackWords: [
            0x0000000000000042, // мусор, не адрес модуля
            kernelBase + 0x1234, // системный — отфильтровать
            vcruntimeBase + 0x5678, // CRT — отфильтровать
            webviewBase + 0x1a2b, // известный плагин
            thirdPartyBase + 0x9999, // сторонняя DLL -> 'other' БЕЗ смещения!
            flutterBase + 0x4444, // flutter
            lizaBase + 0x7777, // app
          ],
        );

        final ev = evidenceFromEnvelope(wrapEnvelope(dump))!;
        expect(ev.code, 0xe06d7363);
        expect(ev.module, 'KERNELBASE.dll');
        expect(ev.offset, 0xc56ca);
        expect(ev.signature, '0xe06d7363 KERNELBASE.dll+0xc56ca');
        expect(ev.moduleClass, 'system');
        expect(ev.throwMetadataModule, 'webview');
        expect(ev.stackCandidates, [
          'webview+0x1a2b',
          'other',
          'flutter+0x4444',
          'app+0x7777',
        ]);

        final tags = Monitoring.windowsCrashTags(
          ev,
          lastScreen: 'miniapp',
          stage: 'running',
        );
        expect(tags['win.throw_meta'], 'webview');
        expect(tags['win.stack'], 'webview+0x1a2b,other,flutter+0x4444,app+0x7777');
        expect(tags['win.last_screen'], 'miniapp');
        expect(tags['win.stage'], 'running');
        // Ни одно имя сторонней DLL, путь или имя пользователя не утекло.
        final serialized = jsonEncode(tags);
        expect(serialized, isNot(contains('Kaspersky')));
        expect(serialized, isNot(contains('klhkum')));
        expect(serialized, isNot(contains('IvanIvanov')));
        expect(serialized, isNot(contains('0x9999')));
      },
    );

    test('поддерживает Memory64ListStream и неизвестный модуль в throwMetadata сворачивает в other', () {
      const kernelBase = 0x00007ff900000000;
      const customBase = 0x00007ff950000000;
      const mpvBase = 0x00007ff960000000;

      final dump = buildX64Dump(
        code: 0xe06d7363,
        exceptionAddress: kernelBase + 0x100,
        useMemory64: true,
        exceptionInfo: [0x19930520, 1, 2, customBase],
        modules: const [
          (base: kernelBase, size: 0x10000, path: r'C:\Windows\KERNELBASE.dll'),
          (base: customBase, size: 0x10000, path: r'C:\Vendor\MySecretHook.dll'),
          (base: mpvBase, size: 0x100000, path: r'C:\Liza\libmpv-2.dll'),
        ],
        stackWords: [mpvBase + 0x333],
      );

      final ev = evidenceFromMinidump(dump)!;
      expect(ev.throwMetadataModule, 'other');
      expect(ev.stackCandidates, ['media_kit+0x333']);
    });

    test('не-x64 и усечённые дампы не роняют парсер и безопасно деградируют', () {
      const kernelBase = 0x00007ff900000000;
      final armDump = buildX64Dump(
        code: 0xe06d7363,
        exceptionAddress: kernelBase + 0x55,
        processorArch: 12, // ARM64 — не x64
        exceptionInfo: [0x19930520, 1, 2, kernelBase],
        modules: const [
          (base: kernelBase, size: 0x10000, path: r'C:\Windows\KERNELBASE.dll'),
        ],
        stackWords: [kernelBase + 0x10],
      );
      final ev = evidenceFromMinidump(armDump)!;
      expect(ev.code, 0xe06d7363);
      expect(ev.throwMetadataModule, isNull);
      expect(ev.stackCandidates, isEmpty);

      // Обрезанные посередине стека и полностью мусорные буферы.
      expect(evidenceFromMinidump(armDump.sublist(0, 64)), isNull);
      expect(evidenceFromMinidump(Uint8List(12)), isNull);
    });
  });

  group('LABA-3369: закрытый enum экранов и Windows clean-exit PID маркер', () {
    late Directory dir;
    late File trackerFile;
    late File markerFile;

    setUp(() {
      dir = Directory.systemTemp.createTempSync('laba_3369_exit');
      trackerFile = File('${dir.path}/liza_app_exit.json');
      markerFile = File('${dir.path}/liza_clean_exit.pid');
    });
    tearDown(() => dir.deleteSync(recursive: true));

    test('normalizeScreen никогда не пропускает roomId или PII', () {
      expect(AppExitTracker.normalizeScreen('/rooms'), 'rooms');
      expect(
        AppExitTracker.normalizeScreen('/rooms/!secretRoomId:liza.ru'),
        'chat',
      );
      expect(AppExitTracker.normalizeScreen('/rooms/apps'), 'miniapp');
      expect(AppExitTracker.normalizeScreen('/settings/security'), 'settings');
      expect(AppExitTracker.normalizeScreen('/stories/viewer'), 'stories');
      expect(AppExitTracker.normalizeScreen('/unknown/path'), 'other');
    });

    test('совпавший cleanExitPid фиксирует clean, несовпавший — unknown_fg, дамп всегда важнее', () {
      // 1. Нормальный выход Windows: C++ runner записал PID после CoUninitialize.
      final run1 = AppExitTracker(trackerFile)
        ..begin(build: 3845, currentPid: 4242)
        ..stage('running')
        ..screen('/rooms/!secret:liza.ru');
      run1.drain((_) => true);

      markerFile.writeAsStringSync('4242');
      final consumed = consumeWindowsCleanExitPid(markerFile);
      expect(consumed, 4242);
      expect(markerFile.existsSync(), isFalse);

      final run2 = AppExitTracker(trackerFile)
        ..begin(build: 3845, cleanExitPid: consumed, currentPid: 5555);
      final out2 = <Map<String, Object?>>[];
      run2.drain((e) {
        out2.add(e);
        return true;
      });
      expect(out2.single['outcome'], 'clean');
      // В схему Эталона лишний ключ screen не попадает!
      expect(out2.single.containsKey('screen'), isFalse);
      expect(run2.lastScreen, 'chat');
      expect(run2.lastStage, 'running');

      // 2. Маркер от чужого/старого PID не засчитывается как clean.
      final run3 = AppExitTracker(trackerFile)
        ..begin(build: 3845, cleanExitPid: 9999, currentPid: 6666);
      final out3 = <Map<String, Object?>>[];
      run3.drain((e) {
        out3.add(e);
        return true;
      });
      expect(out3.single['outcome'], 'unknown_fg');

      // 3. При наличии дампа outcome строго crash_confirmed даже при маркере.
      final run4 = AppExitTracker(trackerFile)
        ..begin(
          build: 3845,
          cleanExitPid: 6666,
          currentPid: 7777,
          found: const {
            'c.envelope': CrashEvidence(
              code: 0xe06d7363,
              module: 'KERNELBASE.dll',
              offset: 0xc56ca,
              throwMetadataModule: 'webview',
            ),
          },
        );
      final out4 = <Map<String, Object?>>[];
      run4.drain((e) {
        out4.add(e);
        return true;
      });
      expect(out4.single['outcome'], 'crash_confirmed');
      expect(run4.evidence!.throwMetadataModule, 'webview');
    });
  });
}

import 'dart:convert';
import 'dart:typed_data';

import 'app_exit_tracker.dart';

/// Разбор конверта sentry-native с дампом breakpad: код исключения, модуль,
/// смещение, а для x64 Windows-дампов (LABA-3369) — также нормализованный
/// модуль-источник C++ `throw` (`0xe06d7363`) и до 6 кандидатов со стека
/// через закрытый allowlist [CrashEvidence.normalizeModuleId].
///
/// Содержимое памяти, пути и имена сторонних/неизвестных DLL наружу не уходят.
/// Любой битый вход даёт `null`, исключений наружу нет.
CrashEvidence? evidenceFromEnvelope(Uint8List envelope) {
  try {
    var pos = _lineEnd(envelope, 0) + 1;
    while (pos > 0 && pos < envelope.length) {
      final end = _lineEnd(envelope, pos);
      final header = jsonDecode(utf8.decode(envelope.sublist(pos, end))) as Map;
      final length = header['length'];
      pos = end + 1;
      if (length is! int || length < 0 || pos + length > envelope.length) {
        return null;
      }
      if (header['attachment_type'] == 'event.minidump') {
        return evidenceFromMinidump(
          Uint8List.sublistView(envelope, pos, pos + length),
        );
      }
      pos += length + 1;
    }
  } catch (_) {}
  return null;
}

int _lineEnd(Uint8List data, int from) {
  final i = data.indexOf(10, from);
  return i < 0 ? data.length : i;
}

const _threadListStream = 3;
const _moduleListStream = 4;
const _memoryListStream = 5;
const _exceptionStream = 6;
const _systemInfoStream = 7;
const _memory64ListStream = 9;

const _moduleEntrySize = 108;
const _threadEntrySize = 48;
const _memoryDescriptorSize = 16;
const _processorArchAmd64 = 9;
const _msvcCxxExceptionCode = 0xe06d7363;
const _msvcEhMagicNumber1 = 0x19930520;
const _x64ContextMinSize = 1232;
const _x64ContextRspOffset = 152;
const _x64ContextRipOffset = 248;
const _maxStackScanBytes = 4096;
const _maxStackCandidates = 6;

class _ModuleEntry {
  const _ModuleEntry({
    required this.base,
    required this.size,
    required this.name,
  });
  final int base;
  final int size;
  final String name;

  bool contains(int address) =>
      size > 0 && address >= base && address < base + size;
}

class _MemRegion {
  const _MemRegion({
    required this.start,
    required this.size,
    required this.rva,
  });
  final int start;
  final int size;
  final int rva;
}

class _StreamSlice {
  const _StreamSlice({required this.rva, required this.size});
  final int rva;
  final int size;

  /// Конец потока, ограниченный размером файла.
  int endIn(int fileLength) {
    if (size <= 0) return fileLength;
    final end = rva + size;
    return end < fileLength ? end : fileLength;
  }
}

class _SafeReader {
  _SafeReader(this.bytes) : data = ByteData.sublistView(bytes);
  final Uint8List bytes;
  final ByteData data;

  int get length => bytes.length;

  bool has(int at, int size, {int? limit}) {
    final bound = limit ?? length;
    return at >= 0 && size >= 0 && at <= bound && size <= bound - at;
  }

  int? u16(int at, {int? limit}) =>
      has(at, 2, limit: limit) ? data.getUint16(at, Endian.little) : null;
  int? u32(int at, {int? limit}) =>
      has(at, 4, limit: limit) ? data.getUint32(at, Endian.little) : null;
  int? u64(int at, {int? limit}) =>
      has(at, 8, limit: limit) ? data.getUint64(at, Endian.little) : null;
}

CrashEvidence? evidenceFromMinidump(Uint8List dump) {
  try {
    final r = _SafeReader(dump);
    if (r.u32(0) != 0x504d444d) return null; // 'MDMP'
    final streams = r.u32(8);
    final directory = r.u32(12);
    if (streams == null || directory == null) return null;

    _StreamSlice? threadList;
    _StreamSlice? moduleList;
    _StreamSlice? memoryList;
    _StreamSlice? memory64List;
    _StreamSlice? exception;
    _StreamSlice? systemInfo;

    for (var i = 0; i < streams && i < 256; i++) {
      final entry = directory + i * 12;
      final type = r.u32(entry);
      final dataSize = r.u32(entry + 4);
      final rva = r.u32(entry + 8);
      if (type == null || dataSize == null || rva == null) break;
      final slice = _StreamSlice(rva: rva, size: dataSize);
      switch (type) {
        case _threadListStream:
          threadList = slice;
        case _moduleListStream:
          moduleList = slice;
        case _memoryListStream:
          memoryList = slice;
        case _memory64ListStream:
          memory64List = slice;
        case _exceptionStream:
          exception = slice;
        case _systemInfoStream:
          systemInfo = slice;
      }
    }
    if (exception == null) return null;

    final exEnd = exception.endIn(r.length);
    final threadId = r.u32(exception.rva, limit: exEnd);
    final code = r.u32(exception.rva + 8, limit: exEnd);
    final address = r.u64(exception.rva + 24, limit: exEnd);
    if (code == null || address == null) return null;

    final modules = _readModules(r, moduleList);
    final hit = _findModule(modules, address);
    final module = hit?.name ?? '';
    final offset = hit == null ? 0 : address - hit.base;

    final isX64 =
        systemInfo != null &&
        r.u16(systemInfo.rva, limit: systemInfo.endIn(r.length)) ==
            _processorArchAmd64;

    String? throwMetadataModule;
    var stackCandidates = const <String>[];

    if (isX64 && modules.isNotEmpty) {
      // 1. Для MSVC C++ exception (0xe06d7363) пробуем извлечь ImageBase
      //    модуля-источника throw из ExceptionInformation[3].
      if (code == _msvcCxxExceptionCode) {
        final numParams = r.u32(exception.rva + 32, limit: exEnd) ?? 0;
        final info0 = numParams >= 1
            ? r.u64(exception.rva + 40, limit: exEnd)
            : null;
        final info3 = numParams >= 4
            ? r.u64(exception.rva + 40 + 24, limit: exEnd)
            : null;
        if (info0 == _msvcEhMagicNumber1 && info3 != null && info3 != 0) {
          final throwMod = _findModule(modules, info3);
          if (throwMod != null) {
            throwMetadataModule = CrashEvidence.normalizeModuleId(
              throwMod.name,
            );
          }
        }
      }

      // 2. Консервативное сканирование до 4 КБ стека потока исключения.
      stackCandidates = _extractX64StackCandidates(
        r: r,
        exception: exception,
        exceptionAddress: address,
        threadId: threadId,
        threadList: threadList,
        memoryList: memoryList,
        memory64List: memory64List,
        modules: modules,
      );
    }

    return CrashEvidence(
      code: code,
      module: module,
      offset: offset,
      throwMetadataModule: throwMetadataModule,
      stackCandidates: stackCandidates,
    );
  } catch (_) {
    return null;
  }
}

List<_ModuleEntry> _readModules(_SafeReader r, _StreamSlice? moduleList) {
  if (moduleList == null) return const [];
  final limit = moduleList.endIn(r.length);
  final count = r.u32(moduleList.rva, limit: limit);
  if (count == null) return const [];
  final result = <_ModuleEntry>[];
  for (var i = 0; i < count && i < 2048; i++) {
    final at = moduleList.rva + 4 + i * _moduleEntrySize;
    final base = r.u64(at, limit: limit);
    final size = r.u32(at + 8, limit: limit);
    final nameRva = r.u32(at + 20, limit: limit);
    if (base == null || size == null || nameRva == null) break;
    final nameBytes = r.u32(nameRva);
    if (nameBytes == null || nameBytes > 1024 || !r.has(nameRva + 4, nameBytes)) {
      continue;
    }
    final units = [
      for (var j = 0; j < nameBytes ~/ 2; j++) r.u16(nameRva + 4 + j * 2)!,
    ];
    final name = String.fromCharCodes(units).split(RegExp(r'[\\/]')).last;
    result.add(_ModuleEntry(base: base, size: size, name: name));
  }
  return result;
}

_ModuleEntry? _findModule(List<_ModuleEntry> modules, int address) {
  for (final m in modules) {
    if (m.contains(address)) return m;
  }
  return null;
}

List<String> _extractX64StackCandidates({
  required _SafeReader r,
  required _StreamSlice exception,
  required int exceptionAddress,
  required int? threadId,
  required _StreamSlice? threadList,
  required _StreamSlice? memoryList,
  required _StreamSlice? memory64List,
  required List<_ModuleEntry> modules,
}) {
  final exEnd = exception.endIn(r.length);
  // ThreadContext в MINIDUMP_EXCEPTION_STREAM: +160 DataSize, +164 Rva.
  var ctxSize = r.u32(exception.rva + 160, limit: exEnd) ?? 0;
  var ctxRva = r.u32(exception.rva + 164, limit: exEnd) ?? 0;
  _MemRegion? threadStack;

  if (threadList != null && threadId != null) {
    final tLimit = threadList.endIn(r.length);
    final tCount = r.u32(threadList.rva, limit: tLimit) ?? 0;
    for (var i = 0; i < tCount && i < 256; i++) {
      final at = threadList.rva + 4 + i * _threadEntrySize;
      final tid = r.u32(at, limit: tLimit);
      if (tid == null) break;
      if (tid != threadId) continue;
      // MINIDUMP_THREAD: +24 Stack.StartOfMemoryRange (u64),
      // +32 Stack.Memory.DataSize (u32), +36 Stack.Memory.Rva (u32),
      // +40 ThreadContext.DataSize (u32), +44 ThreadContext.Rva (u32).
      final stStart = r.u64(at + 24, limit: tLimit);
      final stSize = r.u32(at + 32, limit: tLimit);
      final stRva = r.u32(at + 36, limit: tLimit);
      if (stStart != null &&
          stSize != null &&
          stRva != null &&
          stSize > 0 &&
          r.has(stRva, stSize)) {
        threadStack = _MemRegion(start: stStart, size: stSize, rva: stRva);
      }
      if (ctxSize < _x64ContextMinSize || !r.has(ctxRva, _x64ContextMinSize)) {
        ctxSize = r.u32(at + 40, limit: tLimit) ?? 0;
        ctxRva = r.u32(at + 44, limit: tLimit) ?? 0;
      }
      break;
    }
  }

  if (ctxSize < _x64ContextMinSize || !r.has(ctxRva, _x64ContextMinSize)) {
    return const [];
  }
  final rsp = r.u64(ctxRva + _x64ContextRspOffset);
  final rip = r.u64(ctxRva + _x64ContextRipOffset);
  if (rsp == null) return const [];

  final candidates = <String>[];
  final seen = <String>{};

  void consider(int addr) {
    if (candidates.length >= _maxStackCandidates) return;
    final mod = _findModule(modules, addr);
    if (mod == null) return;
    final norm = CrashEvidence.normalizeModuleId(mod.name);
    if (norm == 'none' || norm == 'system_kernel' || norm == 'system_crt') {
      return;
    }
    // Для неизвестных/сторонних DLL — только закрытый маркер 'other' без
    // смещения, чтобы исключить отпечатки стороннего ПО/драйверов.
    final entry = norm == 'other'
        ? 'other'
        : '$norm+0x${(addr - mod.base).toRadixString(16)}';
    if (seen.add(entry)) candidates.add(entry);
  }

  if (rip != null && rip != exceptionAddress) {
    consider(rip);
  }

  final region =
      _findMemoryRegion(r, memoryList, memory64List, rsp) ??
      (threadStack != null &&
              rsp >= threadStack.start &&
              rsp < threadStack.start + threadStack.size
          ? threadStack
          : null);
  if (region == null) return candidates;

  final startOffset = rsp - region.start;
  final available = region.size - startOffset;
  final scanBytes = available < _maxStackScanBytes
      ? available
      : _maxStackScanBytes;
  final qwords = scanBytes ~/ 8;
  final baseRva = region.rva + startOffset;

  for (var i = 0; i < qwords && candidates.length < _maxStackCandidates; i++) {
    final word = r.u64(baseRva + i * 8);
    if (word == null) break;
    consider(word);
  }

  return candidates;
}

_MemRegion? _findMemoryRegion(
  _SafeReader r,
  _StreamSlice? memoryList,
  _StreamSlice? memory64List,
  int address,
) {
  if (memoryList != null) {
    final mLimit = memoryList.endIn(r.length);
    final count = r.u32(memoryList.rva, limit: mLimit) ?? 0;
    for (var i = 0; i < count && i < 4096; i++) {
      final at = memoryList.rva + 4 + i * _memoryDescriptorSize;
      final start = r.u64(at, limit: mLimit);
      final size = r.u32(at + 8, limit: mLimit);
      final rva = r.u32(at + 12, limit: mLimit);
      if (start == null || size == null || rva == null) break;
      if (size > 0 &&
          address >= start &&
          address < start + size &&
          r.has(rva, size)) {
        return _MemRegion(start: start, size: size, rva: rva);
      }
    }
  }
  if (memory64List != null) {
    final mLimit = memory64List.endIn(r.length);
    final count = r.u64(memory64List.rva, limit: mLimit);
    final baseRva = r.u64(memory64List.rva + 8, limit: mLimit);
    if (count != null && baseRva != null) {
      var curRva = baseRva;
      final limit = count < 4096 ? count : 4096;
      for (var i = 0; i < limit; i++) {
        final at = memory64List.rva + 16 + i * 16;
        final start = r.u64(at, limit: mLimit);
        final size = r.u64(at + 8, limit: mLimit);
        if (start == null || size == null) break;
        if (size > 0 &&
            address >= start &&
            address < start + size &&
            r.has(curRva, size)) {
          return _MemRegion(start: start, size: size, rva: curRva);
        }
        curRva += size;
        if (curRva > r.length) break;
      }
    }
  }
  return null;
}

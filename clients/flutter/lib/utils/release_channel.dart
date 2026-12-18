import 'dart:io';

import 'package:flutter/foundation.dart';

/// Откуда установлена нативная Лиза (iOS/macOS): TestFlight или App Store.
///
/// От канала зависит, куда ведёт плашка обновления и какую «новую версию»
/// считать новой: у человека из App Store нет TestFlight, и сборка, которая
/// есть только там, ему недоступна. Карта — howItWoks/lizaUpdates.md.
enum ReleaseChannel {
  testflight,
  appstore,

  /// Определить не удалось (отладочная сборка, нет чека, Web/Android/Windows).
  /// Ведём себя как при TestFlight — прежнее поведение, а не потеря плашки.
  unknown;

  /// Значение для `?channel=`; у [unknown] параметра нет.
  String? get queryValue => switch (this) {
    ReleaseChannel.testflight => 'testflight',
    ReleaseChannel.appstore => 'appstore',
    ReleaseChannel.unknown => null,
  };
}

/// Значение «environment» из чека App Store (PKCS#7, атрибут типа 0):
/// `Production` у установки из магазина, `ProductionSandbox` у TestFlight.
///
/// Полный разбор ASN.1 не нужен: атрибут чека — это
/// `SEQUENCE { INTEGER 0, INTEGER version, OCTET STRING { UTF8String } }`,
/// и его кодировка однозначна. Строки короче 128 байт, длины однобайтные.
@visibleForTesting
String? receiptEnvironment(Uint8List b) {
  for (var i = 0; i + 10 < b.length; i++) {
    if (b[i] != 0x02 || b[i + 1] != 0x01 || b[i + 2] != 0x00) continue;
    if (b[i + 3] != 0x02 || b[i + 4] != 0x01) continue;
    if (b[i + 6] != 0x04 || b[i + 8] != 0x0c) continue;
    final len = b[i + 9];
    if (len == 0 || len >= 0x80 || b[i + 7] != len + 2) continue;
    final start = i + 10;
    if (start + len > b.length) continue;
    return String.fromCharCodes(b.sublist(start, start + len));
  }
  return null;
}

@visibleForTesting
ReleaseChannel channelFromReceipt(Uint8List bytes) {
  final env = receiptEnvironment(bytes);
  if (env == null) return ReleaseChannel.unknown;
  return env == 'Production'
      ? ReleaseChannel.appstore
      : ReleaseChannel.testflight;
}

/// Канал установки, определённый по файлам чека внутри собственного бандла.
///
/// iOS: `StoreKit/sandboxReceipt` — TestFlight; `StoreKit/receipt` — читаем
/// environment. macOS: `Contents/_MASReceipt/receipt` в обоих каналах, различает
/// только environment (замер 2026-12-16: у TestFlight-Лизы там `ProductionSandbox`).
/// Любая неопределённость — [ReleaseChannel.unknown].
class ReleaseChannelDetector {
  ReleaseChannelDetector({String? executablePath, bool? ios, bool? macos})
    : _executable = executablePath,
      _ios = ios,
      _macos = macos;

  final String? _executable;
  final bool? _ios;
  final bool? _macos;

  static final ReleaseChannelDetector instance = ReleaseChannelDetector();
  Future<ReleaseChannel>? _cached;

  /// Канал неизменен за жизнь процесса: определяем один раз. Переустановка из
  /// другого источника перезапускает процесс, и канал определится заново.
  Future<ReleaseChannel> detect() => _cached ??= _detect();

  Future<ReleaseChannel> _detect() async {
    if (kIsWeb) return ReleaseChannel.unknown;
    try {
      final exe = File(_executable ?? Platform.resolvedExecutable);
      if (_ios ?? Platform.isIOS) {
        final storeKit = '${exe.parent.path}/StoreKit';
        if (await File('$storeKit/sandboxReceipt').exists()) {
          return ReleaseChannel.testflight;
        }
        return await _fromReceipt(File('$storeKit/receipt'));
      }
      if (_macos ?? Platform.isMacOS) {
        final contents = exe.parent.parent.path;
        return await _fromReceipt(File('$contents/_MASReceipt/receipt'));
      }
    } catch (_) {}
    return ReleaseChannel.unknown;
  }

  Future<ReleaseChannel> _fromReceipt(File file) async {
    if (!await file.exists()) return ReleaseChannel.unknown;
    return channelFromReceipt(await file.readAsBytes());
  }
}

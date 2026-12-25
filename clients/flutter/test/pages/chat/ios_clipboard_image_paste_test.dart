// ledger:RL-ios-clipboard-image-paste — нативная вставка изображений из буфера
// iOS не теряет картинку из-за слабой ссылки на FlutterMethodChannel.
import 'dart:io';

import 'package:cross_file/cross_file.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:liza/utils/clipboard_paste.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(NativeImagePasteBridge.resetForTest);

  test(
    'AC:RL-ios-clipboard-image-paste/1 — ClipboardImagesPlugin держит сильную '
    'ссылку на channel и имеет fallback на одиночный UIPasteboard.general.image',
    () {
      final swift = File(
        'ios/Runner/ClipboardImagesPlugin.swift',
      ).readAsStringSync();
      // FlutterChannels.mm не удерживает channel внутри setMethodCallHandler:
      // `weak var channel` обнулялся сразу после register(with:), и paste(:)
      // читал UIPasteboard (показывая баннер iOS), но ничего не слал в Dart.
      expect(swift, isNot(contains('weak var channel')));
      expect(swift, contains('private static var channel: FlutterMethodChannel?'));
      expect(swift, contains('UIPasteboard.general.image'));
      expect(swift, contains('jpegData(compressionQuality:'));
    },
  );

  test(
    'AC:RL-ios-clipboard-image-paste/2 — NativeImagePasteBridge передаёт '
    'растры из нативного paste(:) в обработчик чата как XFile image/png',
    () async {
      final received = <List<XFile>>[];
      final token = Object();
      NativeImagePasteBridge.register(
        token,
        (files) async => received.add(files),
        syncNative: false,
      );

      final fakePng = Uint8List.fromList([137, 80, 78, 71, 13, 10, 26, 10]);
      final result = await NativeImagePasteBridge.dispatchMethodCallForTest(
        MethodCall('nativeImagesPasted', [fakePng]),
      );

      expect(result, isTrue);
      expect(received, hasLength(1));
      expect(received.single, hasLength(1));
      expect(received.single.single.mimeType, 'image/png');
      expect(await received.single.single.readAsBytes(), fakePng);
    },
  );
}

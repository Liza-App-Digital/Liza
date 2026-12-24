import 'dart:io';

import 'package:cross_file/cross_file.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/utils/clipboard_paste.dart';
import 'package:liza/utils/markdown_context_builder.dart';

void main() {
  group('buildIosSystemContextMenuItems', () {
    test('убирает «Сканировать текст» (Live Text) и ставит системную вставку первой', () {
      final items = buildIosSystemContextMenuItems(
        defaultItems: const [
          IOSSystemContextMenuItemLiveText(),
          IOSSystemContextMenuItemSelectAll(),
        ],
        customItems: const [],
        hasSelection: false,
        hasImagePaste: true,
      );

      expect(
        items.whereType<IOSSystemContextMenuItemLiveText>(),
        isEmpty,
        reason: '«Сканировать текст» не должен попадать в системное меню iOS',
      );
      expect(items.first, isA<IOSSystemContextMenuItemPaste>());
      expect(items.whereType<IOSSystemContextMenuItemCustom>(), isEmpty);
    });

    test(
      'переносит уже присутствующий Paste на первую позицию при пустом выделении',
      () {
        final items = buildIosSystemContextMenuItems(
          defaultItems: const [
            IOSSystemContextMenuItemLiveText(),
            IOSSystemContextMenuItemSelectAll(),
            IOSSystemContextMenuItemPaste(),
          ],
          customItems: const [],
          hasSelection: false,
          hasImagePaste: true,
        );

        expect(items.whereType<IOSSystemContextMenuItemLiveText>(), isEmpty);
        expect(items.whereType<IOSSystemContextMenuItemPaste>().length, 1);
        expect(items.first, isA<IOSSystemContextMenuItemPaste>());
      },
    );

    test(
      'при выделении текста сохраняет пункты форматирования, но без Live Text',
      () {
        final items = buildIosSystemContextMenuItems(
          defaultItems: const [
            IOSSystemContextMenuItemCut(),
            IOSSystemContextMenuItemCopy(),
            IOSSystemContextMenuItemLiveText(),
          ],
          customItems: [
            ContextMenuButtonItem(label: 'Ссылка', onPressed: () {}),
          ],
          hasSelection: true,
          hasImagePaste: true,
        );

        expect(items.whereType<IOSSystemContextMenuItemLiveText>(), isEmpty);
        expect(items.whereType<IOSSystemContextMenuItemCopy>(), hasLength(1));
        expect(items.whereType<IOSSystemContextMenuItemPaste>(), hasLength(1));
        expect(
          items.whereType<IOSSystemContextMenuItemCustom>().map((e) => e.title),
          ['Ссылка'],
        );
      },
    );

    test('без hasImagePaste не добавляет лишний Paste принудительно', () {
      final items = buildIosSystemContextMenuItems(
        defaultItems: const [
          IOSSystemContextMenuItemLiveText(),
          IOSSystemContextMenuItemSelectAll(),
        ],
        customItems: const [],
        hasSelection: false,
        hasImagePaste: false,
      );

      expect(items.whereType<IOSSystemContextMenuItemLiveText>(), isEmpty);
      expect(items.whereType<IOSSystemContextMenuItemPaste>(), isEmpty);
      expect(items, [const IOSSystemContextMenuItemSelectAll()]);
    });
  });

  group('markdownContextBuilder widget rendering', () {
    testWidgets(
      'на iOS 16+ SystemContextMenu не содержит LiveText и кастомной кнопки «Отправить изображение»',
      variant: TargetPlatformVariant.only(TargetPlatform.iOS),
      (tester) async {
        final controller = TextEditingController();
        addTearDown(controller.dispose);
        SystemContextMenu? builtMenu;

        await tester.pumpWidget(
          MaterialApp(
            locale: const Locale('ru'),
            localizationsDelegates: L10n.localizationsDelegates,
            supportedLocales: L10n.supportedLocales,
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(
                context,
              ).copyWith(supportsShowingSystemContextMenu: true),
              child: child!,
            ),
            home: Scaffold(
              body: TextField(
                controller: controller,
                contextMenuBuilder: (context, editableTextState) {
                  final widget = markdownContextBuilder(
                    context,
                    editableTextState,
                    controller,
                    onPasteImage: () {},
                  );
                  if (widget is SystemContextMenu) {
                    builtMenu = widget;
                  }
                  return widget;
                },
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.byType(TextField));
        await tester.pump();
        final editable = tester.state<EditableTextState>(
          find.byType(EditableText),
        );
        editable.showToolbar();
        await tester.pump();

        expect(builtMenu, isNotNull);
        final items = builtMenu!.items;
        expect(items.whereType<IOSSystemContextMenuItemLiveText>(), isEmpty);
        expect(items.first, isA<IOSSystemContextMenuItemPaste>());
        expect(
          items.whereType<IOSSystemContextMenuItemCustom>(),
          isEmpty,
          reason:
              'На iOS вставка изображений идёт через системный Paste без кастомной кнопки',
        );
      },
    );

    testWidgets(
      'на не-iOS платформах остаётся «Отправить изображение» без LiveText',
      (tester) async {
        final controller = TextEditingController();
        addTearDown(controller.dispose);
        var pasteTapped = false;

        await tester.pumpWidget(
          MaterialApp(
            locale: const Locale('ru'),
            localizationsDelegates: L10n.localizationsDelegates,
            supportedLocales: L10n.supportedLocales,
            home: Scaffold(
              body: TextField(
                controller: controller,
                contextMenuBuilder: (context, editableTextState) =>
                    markdownContextBuilder(
                      context,
                      editableTextState,
                      controller,
                      onPasteImage: () => pasteTapped = true,
                    ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.byType(TextField));
        await tester.pump();
        final editable = tester.state<EditableTextState>(
          find.byType(EditableText),
        );
        editable.showToolbar();
        await tester.pump();

        final sendImageButton = find.text('Отправить изображение');
        expect(sendImageButton, findsOneWidget);
        await tester.tap(sendImageButton);
        await tester.pump();
        expect(pasteTapped, isTrue);
      },
    );
  });

  group('NativeImagePasteBridge', () {
    final channelCalls = <MethodCall>[];

    setUp(() {
      TestWidgetsFlutterBinding.ensureInitialized();
      NativeImagePasteBridge.resetForTest();
      channelCalls.clear();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(NativeImagePasteBridge.channel, (
            call,
          ) async {
            channelCalls.add(call);
            return null;
          });
    });

    tearDown(() {
      NativeImagePasteBridge.resetForTest();
      debugDefaultTargetPlatformOverride = null;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(NativeImagePasteBridge.channel, null);
    });

    test('на iOS синхронизирует флаг и доставляет PNG активному чату', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      final tokenA = Object();
      final tokenB = Object();
      final receivedA = <List<XFile>>[];
      final receivedB = <List<XFile>>[];

      NativeImagePasteBridge.register(tokenA, (files) async {
        receivedA.add(files);
      });
      await Future<void>.delayed(Duration.zero);
      expect(channelCalls.last.method, 'setNativeImagePasteEnabled');
      expect(channelCalls.last.arguments, isTrue);

      NativeImagePasteBridge.register(tokenB, (files) async {
        receivedB.add(files);
      });
      final png1 = Uint8List.fromList([137, 80, 78, 71, 1]);
      final png2 = Uint8List.fromList([137, 80, 78, 71, 2]);
      await NativeImagePasteBridge.dispatchMethodCallForTest(
        MethodCall('nativeImagesPasted', [png1, png2]),
      );

      expect(receivedA, isEmpty);
      expect(receivedB, hasLength(1));
      expect(receivedB.single.map((f) => f.name).toList(), [
        'clipboard_image_1.png',
        'clipboard_image_2.png',
      ]);
      expect(
        receivedB.single.every((f) => f.mimeType == 'image/png'),
        isTrue,
      );

      // После снятия последнего обработчика активным остаётся tokenA.
      NativeImagePasteBridge.unregister(tokenB);
      await Future<void>.delayed(Duration.zero);
      expect(channelCalls.last.arguments, isTrue);

      await NativeImagePasteBridge.dispatchMethodCallForTest(
        MethodCall('nativeImagesPasted', [png1]),
      );
      expect(receivedA, hasLength(1));

      // После снятия всех обработчиков флаг выключается.
      NativeImagePasteBridge.unregister(tokenA);
      await Future<void>.delayed(Duration.zero);
      expect(channelCalls.last.method, 'setNativeImagePasteEnabled');
      expect(channelCalls.last.arguments, isFalse);
    });

    test('ClipboardImagesPlugin.swift перехватывает системный paste для картинок с защитой URL', () {
      final src = File('ios/Runner/ClipboardImagesPlugin.swift')
          .readAsStringSync();
      expect(src, contains('FlutterTextInputView'));
      expect(src, contains('canPerformAction'));
      expect(src, contains('UIPasteboard.general.hasImages'));
      expect(src, contains('nativeImagesPasted'));
      expect(src, contains('setNativeImagePasteEnabled'));
      expect(src, contains('clipboardTextIsHttpUrl'));
    });
  });
}

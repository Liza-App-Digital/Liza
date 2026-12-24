import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/config/setting_keys.dart';
import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat/chat_avatar_dialog.dart';

import '../../utils/test_client.dart';

class _TestAvatarRoom extends Room {
  _TestAvatarRoom({required super.id, required super.client});
  final saved = <MatrixFile>[];

  @override
  Future<String> setAvatar(MatrixFile? file) async {
    saved.add(file!);
    return r'$avatar';
  }
}

// Минимальный валидный 1×1 PNG для проверки серверных вариантов без реальной сети.
final Uint8List _kSamplePng = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGNgYGAAAAAEAAH2FzhVAAAAAElFTkSuQmCC',
);

Widget _app(Widget child) => MaterialApp(
  locale: const Locale('ru'),
  localizationsDelegates: L10n.localizationsDelegates,
  supportedLocales: L10n.supportedLocales,
  home: Scaffold(body: child),
);

void main() {
  late Client client;
  late _TestAvatarRoom room;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await AppSettings.init(loadWebConfigFile: false);
    client = await prepareTestClient(loggedIn: true);
    client.backgroundSync = false;
    room = _TestAvatarRoom(id: '!group-avatar:example.invalid', client: client);
    room.setState(
      Event(
        type: EventTypes.RoomPowerLevels,
        stateKey: '',
        eventId: 'pl',
        originServerTs: DateTime(2026),
        senderId: client.userID!,
        room: room,
        content: {
          'users': {client.userID!: 100},
          'state_default': 50,
        },
      ),
    );
    client.rooms.add(room);
  });

  tearDown(() async {
    await client.dispose(closeDatabase: true);
  });

  test('extractChatContextMessages отбирает содержательные текстовые сообщения без шума, команд и ссылок', () {
    Event makeMsg(String id, String body, {String msgtype = MessageTypes.Text}) =>
        Event(
          type: EventTypes.Message,
          eventId: id,
          originServerTs: DateTime(2026),
          senderId: client.userID!,
          room: room,
          content: {'msgtype': msgtype, 'body': body},
        );
    final extracted = extractChatContextMessages([
      makeMsg('1', '/avatar'),
      makeMsg('2', 'https://web.liza.ru/chat'),
      makeMsg('3', 'ок'),
      makeMsg('4', 'Привет'),
      makeMsg('5', '+'),
      makeMsg('6', 'Обсуждаем релиз бэкенда и API'),
      makeMsg('7', 'Обсуждаем релиз бэкенда и API'),
      makeMsg('8', 'фото', msgtype: MessageTypes.Image),
      makeMsg('9', 'Нужно починить деплой до вечера'),
    ]);
    expect(extracted, [
      'Обсуждаем релиз бэкенда и API',
      'Нужно починить деплой до вечера',
    ]);
  });

  test('Палитра kChatAvatarPalette синхронна с CHAT_AVATAR_PALETTE в liza-memory', () {
    final py = File(
      '../../servers/liza-memory/liza_memory/request_avatar.py',
    ).readAsStringSync();
    final block = RegExp(
      r'CHAT_AVATAR_PALETTE[^=]*=\s*\(([\s\S]*?)\n\)',
    ).firstMatch(py)!.group(1)!;
    final pyHex = RegExp(r'#([0-9A-Fa-f]{6})')
        .allMatches(block)
        .map((m) => '#${m.group(1)!.toUpperCase()}')
        .toList();
    expect(kChatAvatarPalette.map((s) => s.hex).toList(), pyHex);
    expect(kChatAvatarPalette.length, greaterThanOrEqualTo(12));
  });

  test('Локальный контекстный подбор отдаёт приоритет названию, различает темы и не ловит ложные подстроки', () {
    final dev = buildLocalChatAvatarVariants(
      const ChatAvatarContext(
        seed: '!dev:x',
        name: 'Бэкенд и API',
        topic: 'Деплой и код',
        messages: ['Пофиксили баг на сервере'],
      ),
      count: 6,
    );
    final food = buildLocalChatAvatarVariants(
      const ChatAvatarContext(
        seed: '!food:x',
        name: 'Где пообедать',
        topic: 'Кафе рядом',
        messages: ['Закажем пиццу и кофе'],
      ),
      count: 6,
    );
    final travel = buildLocalChatAvatarVariants(
      const ChatAvatarContext(
        seed: '!trip:x',
        name: 'Командировка',
        topic: 'Билеты и перелёт',
        messages: ['Бронируем отель и маршрут'],
      ),
      count: 6,
    );
    // Название «Финансы и бухгалтерия» должно победить бытовые сообщения про обед и созвон.
    final financeWithNoise = buildLocalChatAvatarVariants(
      const ChatAvatarContext(
        seed: '!fin:x',
        name: 'Финансы и бухгалтерия',
        topic: '',
        messages: [
          'Привет, пойдём на обед в кафе и закажем пиццу',
          'Созвон и видео встреча в 15:00',
          'Который раз сказал просто обсудить задачу и авторизацию',
        ],
      ),
      count: 6,
    );
    // Ложные подстроки не должны перевешивать конкретную тему в названии.
    final trapWork = buildLocalChatAvatarVariants(
      const ChatAvatarContext(
        seed: '!trap:x',
        name: 'Разработка модуля',
        topic: '',
        messages: [
          'Привет, который раз прошу обсудить задачу и ответ',
          'Сказал редактор компании в среду поставить авторизацию',
          'Случайно включил тулбар в prod build start',
        ],
      ),
      count: 6,
    );

    expect(dev.first.iconKey, anyOf('code', 'terminal', 'bug'));
    expect(food.first.iconKey, anyOf('food', 'coffee'));
    expect(travel.first.iconKey, anyOf('flight', 'map'));
    expect(financeWithNoise.first.iconKey, anyOf('wallet', 'payments'));
    expect(trapWork.first.iconKey, 'code');

    // Все 6 иконок и все 6 цветов в батче уникальны.
    expect(dev.map((v) => v.iconKey).toSet().length, 6);
    expect(dev.map((v) => v.colorHex).toSet().length, 6);

    // Второй батч с exclude не повторяет ни иконки, ни цвета первого батча.
    final devNext = buildLocalChatAvatarVariants(
      const ChatAvatarContext(
        seed: '!dev:x',
        name: 'Бэкенд и API',
        topic: 'Деплой и код',
      ),
      excludeIcons: dev.map((v) => v.iconKey).toSet(),
      excludeColors: dev.map((v) => v.colorHex).toList(),
      count: 6,
    );
    expect(
      devNext.map((v) => v.iconKey).toSet().intersection(
        dev.map((v) => v.iconKey).toSet(),
      ),
      isEmpty,
    );
    expect(
      devNext.map((v) => v.colorHex).toSet().intersection(
        dev.map((v) => v.colorHex).toSet(),
      ),
      isEmpty,
    );
  });

  testWidgets('Окно ждёт ответ сервера без скачка и подмены временной иконкой', (
    tester,
  ) async {
    room.setState(
      Event(
        type: EventTypes.RoomName,
        stateKey: '',
        eventId: 'nm-wait',
        originServerTs: DateTime(2026),
        senderId: client.userID!,
        room: room,
        content: {'name': 'Финансы команды'},
      ),
    );
    final pending = Completer<List<ChatAvatarVariant>?>();

    await tester.pumpWidget(
      _app(
        Builder(
          builder: (context) => TextButton(
            onPressed: () => showChatAvatarDialog(
              context,
              room,
              suggestVariants: (_, _, {required excludeIcons, required excludeColors, required count}) =>
                  pending.future,
            ),
            child: const Text('Открыть'),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Открыть'));
    await tester.pump();
    await tester.pump();

    final circle = find.descendant(
      of: find.byType(AlertDialog),
      matching: find.byType(ClipOval),
    );
    // Пока идёт запрос — виден спиннер, временная иконка не мелькает, кнопки неактивны.
    expect(find.descendant(of: circle, matching: find.byType(CircularProgressIndicator)), findsOneWidget);
    expect(find.descendant(of: circle, matching: find.byType(Icon)), findsNothing);
    expect(find.descendant(of: circle, matching: find.byType(Image)), findsNothing);
    final applyBtn = tester.widget<FilledButton>(
      find.ancestor(of: find.text('Применить'), matching: find.byType(FilledButton)),
    );
    expect(applyBtn.onPressed, isNull);

    // Сервер ответил — один раз появляется Lucide-иконка без какой-либо подмены.
    pending.complete([
      ChatAvatarVariant.png(
        iconKey: 'wallet',
        backgroundColor: kChatAvatarPalette[0].background,
        pngBytes: _kSamplePng,
        maskBytes: _kSamplePng,
      ),
      ChatAvatarVariant.png(
        iconKey: 'banknote',
        backgroundColor: kChatAvatarPalette[1].background,
        pngBytes: _kSamplePng,
        maskBytes: _kSamplePng,
      ),
    ]);
    await tester.pumpAndSettle();

    expect(find.descendant(of: circle, matching: find.byType(CircularProgressIndicator)), findsNothing);
    expect(find.descendant(of: circle, matching: find.byType(Image)), findsOneWidget);
    final applyBtnReady = tester.widget<FilledButton>(
      find.ancestor(of: find.text('Применить'), matching: find.byType(FilledButton)),
    );
    expect(applyBtnReady.onPressed, isNotNull);
  });

  testWidgets('Выбор цвета из 12-цветной палитры перекрашивает текущую иконку и сохраняется при смене иконки', (
    tester,
  ) async {
    await tester.pumpWidget(
      _app(
        Builder(
          builder: (context) => TextButton(
            onPressed: () => showChatAvatarDialog(
              context,
              room,
              suggestVariants: (_, _, {required excludeIcons, required excludeColors, required count}) async => [
                ChatAvatarVariant.png(
                  iconKey: 'code',
                  backgroundColor: kChatAvatarPalette[0].background,
                  pngBytes: _kSamplePng,
                  maskBytes: _kSamplePng,
                ),
                ChatAvatarVariant.png(
                  iconKey: 'terminal',
                  backgroundColor: kChatAvatarPalette[1].background,
                  pngBytes: _kSamplePng,
                  maskBytes: _kSamplePng,
                ),
              ],
            ),
            child: const Text('Открыть'),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Открыть'));
    await tester.pumpAndSettle();

    final circle = find.descendant(
      of: find.byType(AlertDialog),
      matching: find.byType(ClipOval),
    );
    final targetSwatch = kChatAvatarPalette[2]; // терракотово-коралловый
    await tester.tap(find.byKey(ValueKey('chat-avatar-color-${targetSwatch.hex}')));
    await tester.pumpAndSettle();

    ColoredBox previewBox() => tester.widget<ColoredBox>(
      find.descendant(of: circle, matching: find.byType(ColoredBox)),
    );
    expect(previewBox().color, targetSwatch.background);

    // После ручного выбора цвета кнопка «Другой вариант» меняет иконку, сохраняя выбранный цвет.
    await tester.tap(find.text('Другой вариант'));
    await tester.pumpAndSettle();
    expect(previewBox().color, targetSwatch.background);

    // Применение рендерит реальный 512×512 PNG с выбранным цветом.
    await tester.tap(find.text('Применить'));
    await tester.pump();
    await tester.runAsync(() async {
      for (var i = 0; i < 60 && room.saved.isEmpty; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
        await tester.pump(const Duration(milliseconds: 20));
      }
    });
    await tester.pumpAndSettle();
    expect(room.saved, hasLength(1));
    final bytes = room.saved.single.bytes;
    expect(bytes.take(8), [137, 80, 78, 71, 13, 10, 26, 10]);
    final header = ByteData.sublistView(bytes);
    expect(header.getUint32(16), 512);
    expect(header.getUint32(20), 512);
  });

  testWidgets('Диалог получает контекстные Lucide PNG от сервера, не зацикливается и подгружает следующий батч', (
    tester,
  ) async {
    room.setState(
      Event(
        type: EventTypes.RoomName,
        stateKey: '',
        eventId: 'nm',
        originServerTs: DateTime(2026),
        senderId: client.userID!,
        room: room,
        content: {'name': 'Кофейня и рецепты'},
      ),
    );
    room.setState(
      Event(
        type: EventTypes.RoomTopic,
        stateKey: '',
        eventId: 'tp',
        originServerTs: DateTime(2026),
        senderId: client.userID!,
        room: room,
        content: {'topic': 'Обсуждаем лучший кофе'},
      ),
    );

    final requests = <({List<String> excludeIcons, List<String> excludeColors})>[];
    final batches = [
      [
        ChatAvatarVariant.png(
          iconKey: 'coffee',
          backgroundColor: kChatAvatarPalette[0].background,
          pngBytes: _kSamplePng,
          maskBytes: _kSamplePng,
        ),
        ChatAvatarVariant.png(
          iconKey: 'utensils',
          backgroundColor: kChatAvatarPalette[1].background,
          pngBytes: _kSamplePng,
          maskBytes: _kSamplePng,
        ),
        ChatAvatarVariant.png(
          iconKey: 'croissant',
          backgroundColor: kChatAvatarPalette[2].background,
          pngBytes: _kSamplePng,
          maskBytes: _kSamplePng,
        ),
      ],
      [
        ChatAvatarVariant.png(
          iconKey: 'cake',
          backgroundColor: kChatAvatarPalette[3].background,
          pngBytes: _kSamplePng,
          maskBytes: _kSamplePng,
        ),
        ChatAvatarVariant.png(
          iconKey: 'chef-hat',
          backgroundColor: kChatAvatarPalette[4].background,
          pngBytes: _kSamplePng,
          maskBytes: _kSamplePng,
        ),
      ],
    ];

    await tester.pumpWidget(
      _app(
        Builder(
          builder: (context) => TextButton(
            onPressed: () => showChatAvatarDialog(
              context,
              room,
              suggestVariants: (
                r,
                ctx, {
                required excludeIcons,
                required excludeColors,
                required count,
              }) async {
                expect(ctx.name, 'Кофейня и рецепты');
                expect(ctx.topic, 'Обсуждаем лучший кофе');
                requests.add((
                  excludeIcons: excludeIcons,
                  excludeColors: excludeColors,
                ));
                return requests.length <= batches.length
                    ? batches[requests.length - 1]
                    : const [];
              },
            ),
            child: const Text('Открыть'),
          ),
        ),
      ),
    );

    await tester.pumpAndSettle();
    await tester.tap(find.text('Открыть'));
    await tester.pumpAndSettle();

    // Первый батч загружен: в превью отображается Image.memory от сервера.
    expect(requests.length, 1);
    expect(find.byType(Image), findsOneWidget);

    // Кликаем «Другой вариант» 3 раза → должен подгрузиться второй батч с excludeIcons.
    for (var i = 0; i < 3; i++) {
      await tester.tap(find.text('Другой вариант'));
      await tester.pumpAndSettle();
    }
    expect(requests.length, greaterThanOrEqualTo(2));
    expect(requests[1].excludeIcons, containsAll(['coffee', 'utensils']));

    // Без ручного перекрашивания отправка использует готовый PNG от сервера.
    await tester.tap(find.text('Применить'));
    await tester.pumpAndSettle();
    expect(room.saved, hasLength(1));
    expect(room.saved.single.bytes, _kSamplePng);
  });

  testWidgets('В локальном режиме 4 нажатия «Другой вариант» дают 5 разных иконок и 5 разных цветов', (
    tester,
  ) async {
    await tester.pumpWidget(
      _app(
        Builder(
          builder: (context) => TextButton(
            onPressed: () => showChatAvatarDialog(
              context,
              room,
              suggestVariants: (_, _, {required excludeIcons, required excludeColors, required count}) async => null,
            ),
            child: const Text('Открыть'),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Открыть'));
    await tester.pumpAndSettle();

    final seenIcons = <IconData>{};
    final seenColors = <Color>{};
    final circle = find.descendant(
      of: find.byType(AlertDialog),
      matching: find.byType(ClipOval),
    );
    for (var i = 0; i < 5; i++) {
      final box = tester.widget<ColoredBox>(
        find.descendant(of: circle, matching: find.byType(ColoredBox)),
      );
      final icon = tester.widget<Icon>(
        find.descendant(of: circle, matching: find.byType(Icon)),
      );
      seenIcons.add(icon.icon!);
      seenColors.add(box.color);
      if (i < 4) {
        await tester.tap(find.text('Другой вариант'));
        await tester.pumpAndSettle();
      }
    }
    expect(seenIcons.length, 5);
    expect(seenColors.length, 5);
  });
}

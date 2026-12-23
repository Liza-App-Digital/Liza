// ledger:RL-room-owner-transfer
//
// Меню действий участника на РЕАЛЬНОМ виджете (showMemberActionsPopupMenu) +
// выбор роли (showPermissionChooser) + бейдж роли в строке участника.
// Кейсы ∀ сущность ∈ {группа, канал, подпространство, компания}.
//
// Red-proof: вернуть `maxLevel: user.room.ownPowerLevel` в меню → AC-5
// (админ может назначить администратора) краснеет; убрать пункт transferOwnership → AC-6.
// ignore_for_file: depend_on_referenced_packages

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat_details/participant_list_item.dart';
import 'package:liza/utils/chat_topology.dart';
import 'package:liza/widgets/matrix.dart' as liza_matrix;
import 'package:liza/widgets/member_actions_popup_menu_button.dart';
import 'package:liza/widgets/permission_slider_dialog.dart';

import '../utils/test_client.dart';

class _TestMatrixState extends liza_matrix.MatrixState {
  _TestMatrixState(this._client, this._store);

  final Client _client;
  final SharedPreferences _store;

  @override
  Client get client => _client;

  @override
  SharedPreferences get store => _store;
}

Widget _wrap(Widget child, Client client, SharedPreferences store) =>
    MaterialApp(
      locale: const Locale('ru'),
      localizationsDelegates: L10n.localizationsDelegates,
      supportedLocales: L10n.supportedLocales,
      // Тестовый шрифт Ahem рисует каждый глиф квадратом во весь кегль:
      // «Заблокировать в пространстве» не влезает в 280px меню. Мельче кегль —
      // проверяем состав пунктов, а не вёрстку.
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(
          context,
        ).copyWith(textScaler: const TextScaler.linear(0.4)),
        child: child!,
      ),
      home: Provider<liza_matrix.MatrixState>.value(
        value: _TestMatrixState(client, store),
        child: Scaffold(body: Center(child: child)),
      ),
    );

enum Entity { group, channel, subspace, company }

const owner = '@owner:example.invalid';
const admin2 = '@admin2:example.invalid';
const mod = '@mod:example.invalid';
const parentId = '!parent:example.invalid';

void main() {
  late Client client;
  late SharedPreferences store;
  late String me;

  setUp(() async {
    client = await prepareTestClient(loggedIn: true);
    me = client.userID!;
    SharedPreferences.setMockInitialValues({});
    store = await SharedPreferences.getInstance();
  });

  tearDown(() async {
    await client.dispose(closeDatabase: true);
  });

  Room makeRoom(Entity entity, Map<String, int> users) {
    final room = Room(id: '!${entity.name}:example.invalid', client: client);
    room.setState(
      Event(
        eventId: '\$create',
        senderId: owner,
        originServerTs: DateTime.fromMillisecondsSinceEpoch(1000),
        type: EventTypes.RoomCreate,
        content: {
          if (entity == Entity.channel) 'com.liza.chat.type': 'channel',
          if (entity == Entity.subspace || entity == Entity.company)
            'type': 'm.space',
        },
        room: room,
        stateKey: '',
      ),
    );
    room.setState(
      Event(
        eventId: '\$pl',
        senderId: owner,
        originServerTs: DateTime.fromMillisecondsSinceEpoch(1001),
        type: EventTypes.RoomPowerLevels,
        content: {
          'users': users,
          'users_default': 0,
          'events': {'m.room.power_levels': 99},
        },
        room: room,
        stateKey: '',
      ),
    );
    if (entity == Entity.subspace) {
      // Подпространство = дочернее у другого пространства (isCompanySpace).
      final parent = Room(id: parentId, client: client);
      parent.setState(
        Event(
          eventId: '\$pcreate',
          senderId: owner,
          originServerTs: DateTime.fromMillisecondsSinceEpoch(1000),
          type: EventTypes.RoomCreate,
          content: {'type': 'm.space'},
          room: parent,
          stateKey: '',
        ),
      );
      parent.setState(
        Event(
          eventId: '\$child',
          senderId: owner,
          originServerTs: DateTime.fromMillisecondsSinceEpoch(1002),
          type: EventTypes.SpaceChild,
          content: {
            'via': ['example.invalid'],
          },
          room: parent,
          stateKey: room.id,
        ),
      );
      client.rooms.add(parent);
    }
    return room;
  }

  Future<void> openMenu(WidgetTester tester, User user) async {
    await tester.pumpWidget(
      _wrap(
        Builder(
          builder: (context) => TextButton(
            onPressed: () =>
                showMemberActionsPopupMenu(context: context, user: user),
            child: const Text('open'),
          ),
        ),
        client,
        store,
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
  }

  // Меню рисует Avatar с presence — его таймер обязан истечь до конца теста.
  Future<void> closeAll(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(minutes: 5));
  }

  String kickLabel(Entity e) => switch (e) {
    Entity.group => 'Исключить из чата',
    Entity.channel => 'Исключить из канала',
    Entity.company => 'Исключить из компании',
    Entity.subspace => 'Исключить из пространства',
  };

  // Тип пункта — PopupMenuItem<_MemberActions> (приватный enum), поэтому
  // ищем предка иконки пункта «Права» по предикату.
  bool roleItemEnabled(WidgetTester tester) {
    final item = tester.widget(
      find.ancestor(
        of: find.byIcon(Icons.admin_panel_settings_outlined),
        matching: find.byWidgetPredicate((w) => w is PopupMenuItem),
      ),
    );
    return (item as PopupMenuItem).enabled;
  }

  for (final entity in Entity.values) {
    testWidgets('AC:RL-room-owner-transfer/1 AC:RL-room-owner-transfer/6 '
        '[$entity] владелец на админе: «Права» активны, «Исключить» и '
        '«Передать владение» есть', (tester) async {
      final room = makeRoom(entity, {me: 100, admin2: 99});
      await openMenu(tester, User(admin2, membership: 'join', room: room));
      expect(find.text('Передать владение'), findsOneWidget);
      expect(find.text(kickLabel(entity)), findsOneWidget);
      expect(roleItemEnabled(tester), isTrue);
      // Подзаголовок роли цели.
      expect(find.text('Администратор'), findsOneWidget);
      await closeAll(tester);
    });

    testWidgets('AC:RL-room-owner-transfer/2 [$entity] админ на владельце '
        'и на другом админе: «Права» неактивны, нет «Исключить» и '
        '«Передать владение»', (tester) async {
      final room = makeRoom(entity, {owner: 100, me: 99, admin2: 99});
      for (final target in [owner, admin2]) {
        await openMenu(tester, User(target, membership: 'join', room: room));
        expect(find.text('Передать владение'), findsNothing, reason: target);
        expect(find.text(kickLabel(entity)), findsNothing, reason: target);
        expect(roleItemEnabled(tester), isFalse, reason: target);
        // закрыть меню
        await tester.tapAt(const Offset(5, 5));
        await tester.pumpAndSettle();
      }
      await closeAll(tester);
    });
  }

  // Слово о месте в пункте меню и в подтверждении одно и то же.
  for (final entity in Entity.values) {
    testWidgets('AC:RL-company-settings-wording/3 [$entity] подтверждения '
        'исключения, блокировки и разблокировки', (tester) async {
      final room = makeRoom(entity, {me: 100, mod: 50});
      final word = switch (entity) {
        Entity.group => 'чат',
        Entity.channel => 'канал',
        Entity.company => 'компани',
        Entity.subspace => 'пространств',
      };
      for (final (icon, membership) in [
        (Icons.person_remove_outlined, 'join'),
        (Icons.block_outlined, 'join'),
        (Icons.warning, 'ban'),
      ]) {
        await openMenu(tester, User(mod, membership: membership, room: room));
        await tester.tap(find.byIcon(icon));
        await tester.pumpAndSettle();
        // Текст диалога рисует SelectableLinkify, а не Text.
        final message = tester
            .widgetList<EditableText>(find.byType(EditableText))
            .map((w) => w.controller.text)
            .firstWhere(
              (s) =>
                  s.startsWith('Пользовател') ||
                  s.startsWith('Заблокированные'),
            );
        expect(message, contains(word));
        if (entity != Entity.group) expect(message, isNot(contains('чат')));
        await tester.tap(find.text('Нет'));
        await tester.pumpAndSettle();
      }
      await closeAll(tester);
    });

    testWidgets('AC:RL-company-settings-wording/3 [$entity] метка вышедшего', (
      tester,
    ) async {
      final room = makeRoom(entity, {me: 100});
      await tester.pumpWidget(
        _wrap(
          ParticipantListItem(User(mod, membership: 'leave', room: room)),
          client,
          store,
        ),
      );
      await tester.pumpAndSettle();
      expect(
        find.text(switch (entity) {
          Entity.group => 'Покинуть чат',
          Entity.channel => 'Покинул канал',
          Entity.company => 'Покинул компанию',
          Entity.subspace => 'Покинул пространство',
        }),
        findsOneWidget,
      );
      await closeAll(tester);
    });
  }

  testWidgets('AC:RL-room-owner-transfer/7 подзаголовок «Владелец» у PL 100', (
    tester,
  ) async {
    final room = makeRoom(Entity.group, {owner: 100, me: 99});
    await openMenu(tester, User(owner, membership: 'join', room: room));
    expect(find.text('Владелец'), findsOneWidget);
    await closeAll(tester);
  });

  // AC:RL-chat-audit-december/12
  testWidgets('Удержание и правая кнопка открывают одно меню участника', (
    tester,
  ) async {
    final room = makeRoom(Entity.group, {owner: 100, me: 100, mod: 50});
    await tester.pumpWidget(
      _wrap(
        ParticipantListItem(User(mod, membership: 'join', room: room)),
        client,
        store,
      ),
    );
    await tester.pumpAndSettle();
    final tile = find.byType(ListTile);
    await tester.longPress(tile);
    await tester.pumpAndSettle();
    List<String?> labels() => tester
        .widgetList<Text>(find.byType(Text))
        .map((text) => text.data)
        .toList();
    final held = labels();
    expect(held, contains('Права в чате'));
    expect(held, contains('Передать владение'));
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.text('Права в чате'), findsNothing);
    final mouse = await tester.startGesture(
      tester.getCenter(tile),
      kind: PointerDeviceKind.mouse,
      buttons: kSecondaryButton,
    );
    await mouse.up();
    await tester.pumpAndSettle();
    expect(labels(), held);
    await closeAll(tester);
  });

  // Проводка меню → выбор роли: maxLevel меню = assignableRoleMaxLevel.
  for (final (own, expectAdmin) in const [(99, false), (100, true)]) {
    testWidgets('AC:RL-room-owner-transfer/5 меню «Права» (PL $own) → '
        '«Администратор» ${expectAdmin ? "доступен" : "недоступен"}', (
      tester,
    ) async {
      final room = makeRoom(Entity.group, {owner: 100, me: own, mod: 50});
      await openMenu(tester, User(mod, membership: 'join', room: room));
      await tester.tap(find.text('Права в чате'));
      await tester.pumpAndSettle();
      final tile = tester.widget<ListTile>(
        find.widgetWithText(ListTile, 'Администратор'),
      );
      expect(tile.enabled, expectAdmin);
      expect(tile.onTap != null, expectAdmin);
      // Выбор не делаем: setPower ушёл бы в сеть. Дерево снимает closeAll.
      await closeAll(tester);
    });
  }

  group('AC:RL-room-owner-transfer/5 выбор роли', () {
    Future<List<String>> chooserLabels(
      WidgetTester tester, {
      required int own,
      int current = 0,
    }) async {
      int? picked;
      await tester.pumpWidget(
        _wrap(
          Builder(
            builder: (context) => TextButton(
              onPressed: () async => picked = await showPermissionChooser(
                context,
                currentLevel: current,
                maxLevel: assignableRoleMaxLevel(own),
              ),
              child: const Text('open'),
            ),
          ),
          client,
          store,
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      // AC:RL-chat-audit-december/10
      final tiles = tester.widgetList<ListTile>(find.byType(ListTile)).toList();
      String label(ListTile t) => (t.title! as Text).data!;
      // AC:RL-chat-refinements/10a
      expect(tiles.map(label), ['Администратор', 'Модератор', 'Пользователь']);
      expect(find.text('Владелец'), findsNothing);
      expect(
        find.byIcon(Icons.lock_outline),
        own == 100 ? findsNothing : findsOneWidget,
      );
      final active = tiles.singleWhere((t) => t.selected);
      expect(label(active), current == 50 ? 'Модератор' : 'Пользователь');
      expect(active.onTap, isNull);
      expect(find.text('Текущая роль'), findsOneWidget);
      final labels = tiles.where((t) => t.enabled).map(label).toList();
      if (labels.contains('Администратор')) {
        await tester.tap(find.text('Администратор'));
        await tester.pumpAndSettle();
        expect(picked, isNull);
        await tester.tap(find.text('Сохранить'));
        await tester.pumpAndSettle();
        expect(picked, adminPowerLevel, reason: '«Администратор» = 99');
      } else {
        await tester.tap(find.text(labels.first));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Сохранить'));
        await tester.pumpAndSettle();
      }
      expect(find.byType(Dialog), findsNothing);
      return labels;
    }

    // AC:RL-chat-audit-december/11
    testWidgets('Отмена, Escape, крестик и клик снаружи возвращают null', (
      tester,
    ) async {
      final results = <int?>[];
      await tester.pumpWidget(
        _wrap(
          Builder(
            builder: (context) => TextButton(
              onPressed: () async => results.add(
                await showPermissionChooser(context, currentLevel: 50),
              ),
              child: const Text('open'),
            ),
          ),
          client,
          store,
        ),
      );
      await tester.pumpAndSettle();
      for (final close in [
        () => tester.tap(find.text('Отмена')),
        () => tester.sendKeyEvent(LogicalKeyboardKey.escape),
        () => tester.tap(find.byIcon(Icons.close)),
        () => tester.tapAt(const Offset(2, 2)),
        () => tester.binding.handlePopRoute(),
      ]) {
        await tester.tap(find.text('open'));
        await tester.pumpAndSettle();
        expect(
          find.textContaining(RegExp('esc', caseSensitive: false)),
          findsNothing,
        );
        expect(
          tester
              .widget<ListTile>(find.widgetWithText(ListTile, 'Модератор'))
              .selected,
          isTrue,
        );
        expect(
          tester
              .widget<FilledButton>(
                find.widgetWithText(FilledButton, 'Сохранить'),
              )
              .onPressed,
          isNull,
        );
        await tester.tap(find.text('Пользователь'));
        await tester.pumpAndSettle();
        expect(
          tester
              .widget<FilledButton>(
                find.widgetWithText(FilledButton, 'Сохранить'),
              )
              .onPressed,
          isNotNull,
        );
        await close();
        await tester.pumpAndSettle();
        expect(find.byType(Dialog), findsNothing);
      }
      expect(results, [null, null, null, null, null]);
    });

    testWidgets(
      'До сохранения роль прежняя, ошибка допускает повтор, двойной клик пишет один раз',
      (tester) async {
        final results = <int?>[];
        final writes = <int>[];
        await tester.pumpWidget(
          _wrap(
            Builder(
              builder: (context) => TextButton(
                onPressed: () async => results.add(
                  await showPermissionChooser(
                    context,
                    currentLevel: 0,
                    powerLevels: const {
                      'invite': 70,
                      'kick': 50,
                      'state_default': 99,
                      'ban': 99,
                      'redact': 99,
                      'events': {EventTypes.RoomTopic: 20},
                    },
                    onSave: (power) async {
                      writes.add(power);
                      await Future<void>.delayed(
                        const Duration(milliseconds: 200),
                      );
                      if (writes.length == 1) {
                        return Future<void>.error('Отказ сервера');
                      }
                    },
                  ),
                ),
                child: const Text('open'),
              ),
            ),
            client,
            store,
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('open'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Модератор'));
        await tester.pumpAndSettle();
        expect(find.text('Появятся права'), findsNothing);
        expect(find.textContaining('Изменить описание чата'), findsNothing);
        await tester.tap(find.byTooltip('Права роли «Модератор»'));
        await tester.pumpAndSettle();
        expect(find.textContaining('Появятся права'), findsOneWidget);
        expect(find.textContaining('Изменить описание чата'), findsOneWidget);
        expect(find.textContaining('Приглашать'), findsNothing);
        await tester.tap(find.byTooltip('Назад'));
        await tester.pumpAndSettle();
        expect(writes, isEmpty);
        final save = find.text('Сохранить');
        await tester.tap(save);
        await tester.tap(save);
        await tester.pumpAndSettle();
        expect(writes, [50]);
        expect(results, isEmpty);
        expect(find.text('Текущая роль'), findsOneWidget);
        expect(find.textContaining('Отказ сервера'), findsOneWidget);
        await tester.tap(save);
        await tester.pumpAndSettle();
        expect(results, [50]);
        expect(writes, [50, 50]);
      },
    );

    // AC:RL-chat-refinements/10b
    testWidgets('Справка растёт по высоте и сохраняет выбор и размер списка', (
      tester,
    ) async {
      const tall = Size(340, 840);
      await tester.binding.setSurfaceSize(tall);
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final writes = <int>[];
      await tester.pumpWidget(
        _wrap(
          Builder(
            builder: (context) => TextButton(
              onPressed: () => showPermissionChooser(
                context,
                powerLevels: const {
                  'events': {EventTypes.HistoryVisibility: 100},
                },
                onSave: (level) async => writes.add(level),
              ),
              child: const Text('выбрать'),
            ),
          ),
          client,
          store,
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('выбрать'));
      await tester.pumpAndSettle();
      final save = find.widgetWithText(FilledButton, 'Сохранить');
      final dialog = find
          .descendant(of: find.byType(Dialog), matching: find.byType(Material))
          .first;
      final box = tester.getRect(dialog);
      final button = tester.getRect(save);
      // AC:RL-chat-refinements/10c
      expect(find.text('Владелец'), findsNothing);
      expect(find.textContaining('Доступно сейчас'), findsNothing);
      expect(find.byIcon(Icons.chevron_right), findsNothing);
      expect(find.byIcon(Icons.info_outline), findsNWidgets(3));
      expect(find.byTooltip('Права роли «Владелец»'), findsNothing);
      await tester.tap(find.byTooltip('Права роли «Пользователь»'));
      await tester.pumpAndSettle();
      expect(find.text('Отправить сообщения'), findsOneWidget);
      expect(find.text('Закреплять сообщения'), findsNothing);
      expect(find.textContaining('Доступно сейчас'), findsOneWidget);
      final help = find.ancestor(
        of: find.text('Отправить сообщения'),
        matching: find.byType(Scrollbar),
      );
      expect(
        tester.widget<Scrollbar>(help).controller!.position.maxScrollExtent,
        0,
      );
      expect(tester.getRect(dialog), box);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(tester.widget<FilledButton>(save).onPressed, isNull);
      for (final role in ['Администратор', 'Пользователь', 'Модератор']) {
        await tester.tap(find.text(role));
        await tester.pumpAndSettle();
        expect(tester.getRect(dialog), box);
        expect(tester.getRect(save), button);
        expect(find.text('Закреплять сообщения'), findsNothing);
        expect(find.text('Снять роль может только владелец'), findsNothing);
        expect(find.textContaining('Появятся права'), findsNothing);
        expect(find.textContaining('Исчезнут права'), findsNothing);
        expect(find.textContaining('Доступно сейчас'), findsNothing);
        expect(find.byIcon(Icons.chevron_right), findsNothing);
      }
      await tester.tap(find.byTooltip('Права роли «Администратор»'));
      await tester.pumpAndSettle();
      // AC:RL-chat-refinements/10d
      final expanded = tester.getRect(dialog);
      expect(expanded.width, box.width);
      expect(expanded.height, greaterThan(box.height));
      expect(expanded.center, box.center);
      expect(find.text('Снять роль может только владелец'), findsOneWidget);
      expect(find.text('Изменить видимость истории чата'), findsOneWidget);
      expect(find.text('Закреплять сообщения'), findsOneWidget);
      final back = tester.getRect(find.byTooltip('Назад'));
      final heading = tester.getRect(find.text('Администратор').last);
      expect(heading.left - back.right, greaterThanOrEqualTo(8));
      final bar = find.ancestor(
        of: find.text('Закреплять сообщения'),
        matching: find.byType(Scrollbar),
      );
      final scrollbar = tester.widget<Scrollbar>(bar);
      expect(scrollbar.thumbVisibility, isTrue);
      final barContext = tester.element(bar);
      expect(
        ScrollbarTheme.of(barContext).thumbColor?.resolve({}),
        Theme.of(barContext).colorScheme.outline,
      );
      final controller = scrollbar.controller!;
      expect(controller.position.maxScrollExtent, 0);
      // При избытке места окно заканчивается сразу за списком.
      final last = tester.getRect(find.byKey(const ValueKey('kept')));
      expect(expanded.bottom - last.bottom, closeTo(20, 0.1));
      await tester.binding.setSurfaceSize(const Size(340, 360));
      await tester.pumpAndSettle();
      final constrained = tester.getRect(dialog);
      expect(constrained.width, expanded.width);
      expect(constrained.top, greaterThanOrEqualTo(8));
      expect(constrained.bottom, lessThanOrEqualTo(352));
      expect(controller.position.maxScrollExtent, greaterThan(0));
      expect(controller.offset, 0);
      final fixedBack = tester.getRect(find.byTooltip('Назад'));
      await tester.drag(
        find.text('Снять роль может только владелец'),
        const Offset(0, -100),
      );
      await tester.pumpAndSettle();
      expect(controller.offset, greaterThan(0));
      expect(tester.getRect(find.byTooltip('Назад')), fixedBack);
      await tester.binding.setSurfaceSize(tall);
      await tester.pumpAndSettle();
      expect(tester.getRect(dialog), expanded);
      expect(controller.position.maxScrollExtent, 0);
      expect(controller.offset, 0);
      expect(find.text('Сохранить').hitTestable(), findsNothing);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(tester.getRect(dialog), box);
      expect(tester.getRect(save), button);
      expect(
        tester
            .widget<ListTile>(find.widgetWithText(ListTile, 'Модератор'))
            .selected,
        isTrue,
      );
      expect(writes, isEmpty);
      await tester.tap(save);
      await tester.pumpAndSettle();
      expect(writes, [moderatorPowerLevel]);
    });

    // AC:RL-chat-refinements/10e
    testWidgets('При смене ширины Esc остаётся в диалоге прав', (tester) async {
      final background = FocusNode();
      addTearDown(background.dispose);
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.binding.setSurfaceSize(const Size(390, 780));
      await tester.pumpWidget(
        _wrap(
          Builder(
            builder: (context) => TextButton(
              focusNode: background,
              onPressed: () =>
                  showPermissionChooser(context, powerLevels: const {}),
              child: const Text('выбрать'),
            ),
          ),
          client,
          store,
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('выбрать'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Права роли «Администратор»'));
      await tester.pumpAndSettle();
      // При возврате второй колонки вложенный навигатор запрашивает фокус.
      await tester.binding.setSurfaceSize(const Size(988, 780));
      background.requestFocus();
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.byTooltip('Назад'), findsNothing);
      expect(find.text('Сохранить').hitTestable(), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.byType(Dialog), findsNothing);
    });

    testWidgets('Справка учитывает права канала и предел назначения', (
      tester,
    ) async {
      await tester.pumpWidget(
        _wrap(
          Builder(
            builder: (context) => TextButton(
              onPressed: () => showPermissionChooser(
                context,
                isChannel: true,
                encrypted: true,
                maxLevel: moderatorPowerLevel,
                powerLevels: const {
                  'events': {EventTypes.Encrypted: moderatorPowerLevel},
                },
              ),
              child: const Text('выбрать'),
            ),
          ),
          client,
          store,
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('выбрать'));
      await tester.pumpAndSettle();
      expect(find.text('Права в канале'), findsOneWidget);
      expect(find.byTooltip('Права роли «Администратор»'), findsNothing);
      expect(find.byIcon(Icons.info_outline), findsNWidgets(2));
      await tester.tap(find.byTooltip('Права роли «Пользователь»'));
      await tester.pumpAndSettle();
      expect(find.text('Публиковать в канале'), findsNothing);
      await tester.tap(find.byTooltip('Назад'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Права роли «Модератор»'));
      await tester.pumpAndSettle();
      expect(find.text('Публиковать в канале'), findsOneWidget);
      expect(find.text('Исключить из канала'), findsOneWidget);
      expect(find.text('Исключить из чата'), findsNothing);
      await tester.tap(find.byTooltip('Назад'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Отмена'));
      await tester.pumpAndSettle();
    });

    // AC:RL-chat-refinements/10 AC:RL-chat-refinements/11
    for (final (before, threshold, visible) in [
      (0, 50, true),
      (50, 50, true),
      (0, 99, false),
      (0, 0, false),
    ]) {
      testWidgets('Закрепление с порогом $threshold, текущая роль $before', (
        tester,
      ) async {
        await tester.binding.setSurfaceSize(const Size(340, 580));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        final writes = <int>[];
        await tester.pumpWidget(
          _wrap(
            Builder(
              builder: (context) => TextButton(
                onPressed: () => showPermissionChooser(
                  context,
                  currentLevel: before,
                  powerLevels: {
                    'state_default': 99,
                    'events': {EventTypes.RoomPinnedEvents: threshold},
                  },
                  onSave: (power) async => writes.add(power),
                ),
                child: const Text('выбрать'),
              ),
            ),
            client,
            store,
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('выбрать'));
        await tester.pumpAndSettle();
        await tester.tap(find.text(before == 0 ? 'Модератор' : 'Пользователь'));
        await tester.pumpAndSettle();
        expect(find.textContaining('Закреплять сообщения'), findsNothing);
        expect(find.textContaining('Исчезнут права'), findsNothing);
        expect(find.textContaining('Esc'), findsNothing);
        expect(find.text('Текущая роль'), findsOneWidget);
        expect(find.byIcon(Icons.check), findsOneWidget);
        final role = before == 0 ? 'Модератор' : 'Пользователь';
        await tester.tap(find.byTooltip('Права роли «$role»'));
        await tester.pumpAndSettle();
        final changes = find.byKey(ValueKey(before == 0 ? 'added' : 'removed'));
        expect(
          find.descendant(
            of: changes,
            matching: find.text('Закреплять сообщения'),
          ),
          visible ? findsOneWidget : findsNothing,
        );
        if (threshold == 0) {
          expect(find.text('Закреплять сообщения'), findsOneWidget);
        }
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();
        expect(find.text('Сохранить'), findsOneWidget);
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();
        expect(writes, isEmpty);
        expect(find.byType(AlertDialog), findsNothing);
      });
    }

    testWidgets('владелец: Администратор + Модератор/Пользователь', (
      tester,
    ) async {
      expect(await chooserLabels(tester, own: 100), [
        'Администратор',
        'Модератор',
      ]);
      expect(await chooserLabels(tester, own: 100, current: 50), [
        'Администратор',
        'Пользователь',
      ]);
    });

    testWidgets('админ: без «Администратор»', (tester) async {
      expect(await chooserLabels(tester, own: 99), ['Модератор']);
      expect(await chooserLabels(tester, own: 99, current: 50), [
        'Пользователь',
      ]);
    });
  });

  testWidgets('AC:RL-room-owner-transfer/7 бейдж роли: Владелец/'
      'Администратор/Модератор', (tester) async {
    late L10n l10n;
    await tester.pumpWidget(
      _wrap(
        Builder(
          builder: (context) {
            l10n = L10n.of(context);
            return const SizedBox();
          },
        ),
        client,
        store,
      ),
    );
    await tester.pumpAndSettle();
    expect(memberRoleLabel(l10n, 100), 'Владелец');
    expect(memberRoleLabel(l10n, 99), 'Администратор');
    expect(memberRoleLabel(l10n, 50), 'Модератор');
    expect(memberRoleLabel(l10n, 0), '');
  });
}

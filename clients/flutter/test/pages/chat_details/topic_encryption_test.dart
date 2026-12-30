// ledger:RL-chat-audit-december
// ignore_for_file: depend_on_referenced_packages

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';
import 'package:provider/provider.dart';

import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/config/setting_keys.dart';
import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat_details/chat_capsules_section.dart';
import 'package:liza/pages/chat_details/chat_details.dart';
import 'package:liza/pages/chat_details/chat_details_view.dart';
import 'package:liza/pages/chat_encryption_settings/chat_encryption_settings.dart';
import 'package:liza/pages/chat_encryption_settings/chat_encryption_settings_view.dart';
import 'package:liza/pages/new_group/new_group.dart';
import 'package:liza/pages/new_group/new_group_view.dart';
import 'package:liza/utils/invite_target.dart';
import 'package:liza/widgets/avatar.dart';
import 'package:liza/widgets/chat_settings_popup_menu.dart';
import 'package:liza/widgets/matrix.dart' as liza_matrix;

import '../../utils/test_client.dart';

// В этих проверках прав и описания у комнаты нет раздела Капсул.
Future<ChatCapsules?> _noCapsules(Room _) async => null;

class _TestMatrixState extends liza_matrix.MatrixState {
  _TestMatrixState(this._client);
  final Client _client;
  @override
  Client get client => _client;
}

Widget _wrap(Widget child, Client client) => MaterialApp(
  locale: const Locale('ru'),
  localizationsDelegates: L10n.localizationsDelegates,
  supportedLocales: L10n.supportedLocales,
  builder: (_, app) => Provider<liza_matrix.MatrixState>.value(
    value: _TestMatrixState(client),
    child: app!,
  ),
  home: Scaffold(
    body: Align(alignment: Alignment.bottomCenter, child: child),
  ),
);

class _EncryptionController extends ChatEncryptionSettingsController {
  @override
  final Room room;
  _EncryptionController(this.room);
  @override
  String get roomId => room.id;
}

class _GroupController extends NewGroupController {
  @override
  CreateGroupType get createGroupType => CreateGroupType.group;
  @override
  bool get showPlacePicker => false;
  @override
  InviteTarget? get destination => const InviteTarget(
    spaceId: null,
    companyName: null,
    canInvite: true,
    canSearchPeople: true,
    personalAccount: true,
  );
}

class _DetailsController extends ChatDetailsController {
  @override
  final ChatDetails widget;
  _DetailsController(Room room, {bool embedded = true})
    : widget = ChatDetails(
        roomId: room.id,
        detailsOnly: true,
        embeddedCloseButton: embedded ? const SizedBox.shrink() : null,
      );
  final edits = <String>[];
  int callLinkEdits = 0;
  @override
  void setDisplaynameAction() => edits.add(EventTypes.RoomName);
  @override
  void setTopicAction() => edits.add(EventTypes.RoomTopic);
  @override
  void setAvatarAction() => edits.add(EventTypes.RoomAvatar);
  @override
  void setCallLinkAction() => callLinkEdits++;
}

void main() {
  late Client client;
  late Room room;
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await AppSettings.init(loadWebConfigFile: false);
    client = await prepareTestClient(loggedIn: true);
    room = Room(id: '!settings:example.invalid', client: client);
    client.rooms.add(room);
  });
  tearDown(() => client.dispose(closeDatabase: true));

  void state(String type, Map<String, dynamic> content) {
    room.setState(
      Event(
        type: type,
        stateKey: '',
        eventId: 'event-$type',
        senderId: client.userID!,
        room: room,
        originServerTs: DateTime(2026),
        content: content,
      ),
    );
  }

  // AC:RL-chat-audit-december/13
  testWidgets('В новой группе нет управления шифрованием', (tester) async {
    final group = _GroupController();
    addTearDown(group.nameController.dispose);
    await tester.pumpWidget(_wrap(NewGroupView(group), client));
    await tester.pumpAndSettle();
    expect(find.byType(TextField), findsOneWidget);
    expect(find.byIcon(Icons.lock_outlined), findsNothing);
    expect(
      find.byType(SwitchListTile),
      findsOneWidget,
      reason: 'Изменить можно только публичность',
    );
    expect(find.byIcon(Icons.public_outlined), findsOneWidget);
  });
  for (final encrypted in [false, true]) {
    testWidgets(
      'Режим существующего чата $encrypted доступен только для чтения',
      (tester) async {
        if (encrypted) {
          state(EventTypes.Encryption, {'algorithm': 'm.megolm.v1.aes-sha2'});
        }
        await tester.pumpWidget(
          _wrap(
            ChatEncryptionSettingsView(_EncryptionController(room)),
            client,
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        final tile = tester.widget<SwitchListTile>(find.byType(SwitchListTile));
        expect(tile.value, encrypted);
        expect(tile.onChanged, isNull);
        await tester.tap(find.byType(SwitchListTile));
        await tester.pump();
        expect(room.encrypted, encrypted);
      },
    );
  }

  // AC:RL-chat-audit-december/7a
  testWidgets('Пустая ссылка на созвон не занимает вторую строку', (
    tester,
  ) async {
    final details = _DetailsController(room);
    const url = 'https://example.org/meet';
    final title = find.text('Ссылка на созвон');
    final edit = find.byTooltip('Задать ссылку на созвон');
    final remove = find.byTooltip('Удалить ссылку на созвон');

    Future<void> show(String? link, {required bool canEdit}) async {
      state(EventTypes.RoomPowerLevels, {
        'users': {client.userID!: canEdit ? 100 : 0},
        'state_default': 50,
      });
      state(ChatDetailsController.callLinkEventType, {
        if (link != null) 'url': link,
      });
      await tester.pumpWidget(
        _wrap(
          ChatDetailsView(
            details,
            key: UniqueKey(),
            capsulesLoader: _noCapsules,
          ),
          client,
        ),
      );
      await tester.pumpAndSettle();
    }

    await show(null, canEdit: true);
    expect(title, findsOneWidget);
    expect(find.text('Ссылка на созвон не задана.'), findsNothing);
    expect(find.byType(CallLinkRow), findsNothing);
    expect(remove, findsNothing);
    final tile = find.ancestor(of: title, matching: find.byType(ListTile));
    final section = find
        .ancestor(of: tile, matching: find.byType(Column))
        .first;
    expect(tester.getRect(section).bottom, tester.getRect(tile).bottom);
    await tester.tap(edit);
    expect(details.callLinkEdits, 1);

    for (final canEdit in [true, false]) {
      await show(url, canEdit: canEdit);
      expect(find.text(url), findsOneWidget);
      expect(find.byTooltip('Копировать ссылку'), findsOneWidget);
      expect(edit, canEdit ? findsOneWidget : findsNothing);
      expect(remove, canEdit ? findsOneWidget : findsNothing);
    }
    await show('   ', canEdit: false);
    expect(title, findsNothing);
    expect(find.byType(CallLinkRow), findsNothing);
  });

  // AC:RL-chat-audit-december/704
  test('Счётчик участников в шапке согласуется с числом', () async {
    final ru = await L10n.delegate.load(const Locale('ru'));
    expect(ru.countParticipants(1), '1 участник');
    expect(ru.countParticipants(2), '2 участника');
    expect(ru.countParticipants(6), '6 участников');
    expect(ru.countParticipants(11), '11 участников');
    expect(ru.countParticipants(21), '21 участник');
  });

  for (final (channel, name) in [
    (false, 'Laba: память Лизы и реестр навыков команды'),
    (true, 'КаналБазыЗнанийКомандыРазработкиБезПробелов'),
  ]) {
    testWidgets('Компактная шапка показывает полное название «$name»', (
      tester,
    ) async {
      if (channel) {
        state(EventTypes.RoomCreate, {'com.liza.chat.type': 'channel'});
      }
      state(EventTypes.RoomName, {'name': name});
      state(EventTypes.RoomPowerLevels, {
        'users': {client.userID!: channel ? 100 : 0},
        'state_default': 50,
      });
      final details = _DetailsController(room, embedded: !channel);
      addTearDown(() => tester.binding.setSurfaceSize(null));
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      final title = find.text(name);
      final action = find.byIcon(
        channel ? Icons.edit_outlined : Icons.copy_outlined,
      );
      for (final (width, scale) in [
        (378.0, 1.0),
        (320.0, 1.6),
        (360.0, 1.0),
        (430.0, 1.0),
        (900.0, 1.0),
      ]) {
        await tester.binding.setSurfaceSize(Size(width, 900));
        tester.platformDispatcher.textScaleFactorTestValue = scale;
        await tester.pumpWidget(
          _wrap(ChatDetailsView(details, capsulesLoader: _noCapsules), client),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        // AC:RL-chat-audit-december/701
        final avatar = find.byType(Avatar);
        expect(tester.widget<Avatar>(avatar).size, width < 360 ? 64 : 72);
        // AC:RL-chat-audit-december/702
        final paragraph = tester.renderObject<RenderParagraph>(title);
        expect(paragraph.didExceedMaxLines, isFalse);
        expect(
          tester.getRect(avatar).right,
          lessThan(tester.getRect(title).left),
        );
        expect(
          tester.getRect(action).left,
          greaterThan(tester.getRect(title).right),
        );
        expect(tester.getRect(action).right, lessThan(width));
        expect(
          tester.getRect(find.byIcon(Icons.group_outlined)).top,
          greaterThan(tester.getRect(title).bottom),
        );
      }
      // AC:RL-chat-audit-december/703
      String? copied;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            copied = (call.arguments as Map)['text'] as String?;
          }
          return null;
        },
      );
      await tester.tap(title);
      await tester.pumpAndSettle();
      expect(copied, channel ? isNull : name);
      expect(details.edits, channel ? [EventTypes.RoomName] : isEmpty);
    });
  }

  // AC:RL-chat-audit-december/7
  const description = 'Изменить описание';
  final editName = find.descendant(
    of: find.bySubtype<TextButton>(),
    matching: find.byIcon(Icons.edit_outlined),
  );
  final editAvatar = find.byIcon(Icons.camera_alt_outlined);
  Future<void> openMenu(
    WidgetTester tester, {
    required bool canEditTopic,
  }) async {
    expect(find.text('Изменить'), findsNothing);
    expect(find.byTooltip('Изменить'), findsNothing);
    expect(find.byType(ChatSettingsPopupMenu), findsOneWidget);
    await tester.tap(find.byIcon(Icons.adaptive.more));
    // У группы меню дожидается ответа о доступности импорта истории.
    await tester.pump();
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();
    expect(find.text('Поиск'), findsOneWidget);
    expect(find.text('Изменить название'), findsNothing);
    expect(find.text('Изменить аватар'), findsNothing);
    expect(
      find.text(description),
      canEditTopic ? findsOneWidget : findsNothing,
    );
    expect(
      find.byIcon(Icons.notes_rounded),
      canEditTopic ? findsOneWidget : findsNothing,
    );
    expect(find.byType(PopupMenuDivider), findsNWidgets(canEditTopic ? 2 : 1));
  }

  for (final channel in [false, true]) {
    testWidgets(
      'Канал $channel, пустое описание, редактор, читатель, заполнение и очистка',
      (tester) async {
        if (channel) {
          state(EventTypes.RoomCreate, {'com.liza.chat.type': 'channel'});
        }
        final details = _DetailsController(room, embedded: false);
        Future<void> show(String topic, int power) async {
          state(EventTypes.RoomPowerLevels, {
            'users': {client.userID!: power},
            'state_default': 50,
          });
          state(EventTypes.RoomTopic, {'topic': topic});
          await tester.pumpWidget(
            _wrap(
              ChatDetailsView(
                details,
                key: UniqueKey(),
                capsulesLoader: _noCapsules,
              ),
              client,
            ),
          );
          await tester.pumpAndSettle();
        }

        final heading = find.text(
          channel ? 'Описание канала' : 'Описание чата',
        );
        await show('   ', 0);
        expect(heading, findsNothing);
        expect(editName, findsNothing);
        expect(editAvatar, findsNothing);
        await openMenu(tester, canEditTopic: false);
        await tester.tapAt(const Offset(5, 550));
        await tester.pumpAndSettle();
        await show('', 100);
        expect(heading, findsNothing);
        // AC:RL-chat-refinements/7
        await tester.tap(editName);
        await tester.tap(editAvatar);
        await tester.pumpAndSettle();
        await openMenu(tester, canEditTopic: true);
        final positions = [
          tester.getCenter(find.text(description)).dy,
          tester.getCenter(find.textContaining('уведомления')).dy,
          tester.getCenter(find.text('Поиск')).dy,
        ];
        expect(positions, orderedEquals([...positions]..sort()));
        await tester.tap(find.text(description));
        await tester.pumpAndSettle();
        expect(details.edits, [
          EventTypes.RoomName,
          EventTypes.RoomAvatar,
          EventTypes.RoomTopic,
        ]);
        await show('Важные новости', 100);
        expect(heading, findsOneWidget);
        await openMenu(tester, canEditTopic: true);
        await tester.tapAt(const Offset(5, 550));
        await tester.pumpAndSettle();
        await show(' ', 100);
        expect(heading, findsNothing);
      },
    );
  }

  for (final allowed in [
    EventTypes.RoomName,
    EventTypes.RoomTopic,
    EventTypes.RoomAvatar,
  ]) {
    testWidgets('Узкая боковая панель с правом только на $allowed', (
      tester,
    ) async {
      await tester.binding.setSurfaceSize(const Size(320, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      state(EventTypes.RoomPowerLevels, {
        'users': {client.userID!: 0},
        'state_default': 50,
        'events': {allowed: 0},
      });
      final details = _DetailsController(room);
      await tester.pumpWidget(
        _wrap(ChatDetailsView(details, capsulesLoader: _noCapsules), client),
      );
      await tester.pumpAndSettle();
      final canEditName = allowed == EventTypes.RoomName;
      final canEditAvatar = allowed == EventTypes.RoomAvatar;
      expect(editName, canEditName ? findsOneWidget : findsNothing);
      expect(editAvatar, canEditAvatar ? findsOneWidget : findsNothing);
      if (canEditName || canEditAvatar) {
        await tester.tap(canEditName ? editName : editAvatar);
        await tester.pumpAndSettle();
      }
      final canEditTopic = allowed == EventTypes.RoomTopic;
      await openMenu(tester, canEditTopic: canEditTopic);
      if (canEditTopic) {
        await tester.tap(find.text(description));
        await tester.pumpAndSettle();
      }
      expect(details.edits, [allowed]);
    });
  }
}

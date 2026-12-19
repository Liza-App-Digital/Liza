// ledger:RL-force-update-staged-policy
//
// Режим чтения обязательного обновления держится ОДНОЙ проверкой в начале
// каждого действия ChatController, которое пишет в комнату. Поднять полный
// ChatPage в widget-тесте здесь нельзя (Matrix, timeline, go_router), поэтому
// полный список действий сверяем по исходнику. Для send() дополнительно
// вызываем сам обработчик и проверяем состояние композера после отказа.
import 'dart:io';

import 'package:flutter/material.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat/chat.dart';
import 'package:liza/utils/update_policy.dart';

class _ReadOnlyChat extends ChatController {
  _ReadOnlyChat(this.context);

  @override
  final BuildContext context;
}

class _Reply extends Fake implements Event {}

const _guardedActions = [
  'Future<void> send() async {',
  'Future<void> addChannelStory() async {',
  'void sendFileAction({FileType type = FileType.any}) async {',
  'void sendFileSourceAction() async {',
  'void openGalleryAction() async {',
  'void openCameraAction() async {',
  'void sendLocationAction() async {',
  'void redactEventsAction() async {',
  'void forwardEventsAction() async {',
  'Future<void> sendAgainAction() async {',
  'void replyAction({Event? replyTo}) {',
  'void editSelectedEventAction() {',
  'void editEventAction(Event event) {',
  'void replyToEvent(Event event) {',
  'Future<void> forwardEvent(Event event) async {',
  'Future<void> redactEvent(Event event) async {',
  'Future<void> resendEvent(Event event) async {',
  'void togglePinEvent(Event event) {',
  'void toggleReaction(Event event, String emoji) {',
  'void pinEvent() {',
  'void unpinEvent(String eventId) async {',
  'void onPhoneButtonTap() async {',
  'void onDragDone(DropDoneDetails details) async {',
  'void _shareItems([dynamic _]) {',
];

void main() {
  final chat = File(
    'lib/pages/chat/chat.dart',
  ).readAsStringSync().replaceAll('\r\n', '\n');

  // AC:RL-force-update-staged-policy/10
  for (final signature in _guardedActions) {
    test('действие начинается с проверки режима чтения: $signature', () {
      final at = chat.indexOf('  $signature\n');
      expect(at, isNot(-1), reason: 'сигнатура не найдена — обнови список');
      // Проверка — среди первых строк тела (раньше неё могут стоять только
      // другие гейты-отказы вроде isContentProtected), до любого действия.
      final head = chat
          .substring(at + signature.length + 3)
          .split('\n')
          .take(4)
          .map((l) => l.trim())
          .toList();
      expect(head, contains('if (_blockedByUpdate()) return;'));
    });
  }

  test('вставка картинки и голосовое отбиваются', () {
    for (final (signature, guard) in [
      (
        'Future<bool> handleImagePaste() async {',
        'if (_blockedByUpdate()) return true;',
      ),
      ('Future<void> onVoiceMessageSend(', 'if (_blockedByUpdate()) return;'),
    ]) {
      final body = chat.substring(chat.indexOf(signature));
      final end = body.indexOf('\n  }\n');
      expect(
        body.substring(0, end).split('\n').take(9).join('\n'),
        contains(guard),
      );
    }
  });

  // AC:RL-force-update-staged-policy/11
  testWidgets('send() в режиме чтения оставляет текст и выбранный ответ', (
    tester,
  ) async {
    final previous = UpdatePolicyController.current.value;
    addTearDown(() => UpdatePolicyController.current.value = previous);
    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('ru'),
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        home: const Scaffold(),
      ),
    );
    await tester.pumpAndSettle();
    final controller = _ReadOnlyChat(tester.element(find.byType(Scaffold)));
    addTearDown(controller.sendController.dispose);
    final reply = _Reply();
    controller.replyEvent = reply;
    controller.sendController.text = 'Набранный ответ';
    final draft = controller.sendController.value;
    UpdatePolicyController.current.value = const UpdatePolicy(
      stage: UpdateStage.hard,
    );

    await controller.send();
    await tester.pump();

    expect(find.byKey(const Key('update_read_only_snackbar')), findsOneWidget);
    expect(controller.sendController.value, draft);
    expect(controller.replyEvent, same(reply));
  });

  test('композер заменяется плашкой в режиме чтения', () {
    final view = File('lib/pages/chat/chat_view.dart').readAsStringSync();
    expect(view, contains('showUpdateReadOnlyBar(controller.room)'));
    expect(view, contains('const UpdateReadOnlyBar()'));
    // Ветка режима чтения стоит ПЕРЕД веткой композера, иначе не сработает.
    expect(
      view.indexOf('showUpdateReadOnlyBar(controller.room)'),
      lessThan(view.indexOf('controller.room.canSendDefaultMessages &&')),
    );
  });

  test('быстрый ответ из шторки в режиме чтения уходит в черновик', () {
    final handler = File(
      'lib/utils/notification_background_handler.dart',
    ).readAsStringSync();
    final guard = handler.indexOf('UpdatePolicyController.readOnlyAnywhere(');
    expect(guard, isNot(-1));
    expect(guard, lessThan(handler.indexOf('room.sendTextEvent(')));
  });

  test('в режиме чтения кнопки «Ответить» в пуше нет', () {
    final push = File('lib/utils/push_helper.dart').readAsStringSync();
    final guard = push.indexOf('if (!updateReadOnly)');
    expect(guard, isNot(-1));
    expect(
      push.indexOf('LizaNotificationActions.reply.name', guard) - guard,
      lessThan(120),
    );
  });

  test('шаринг в Liza в режиме чтения отбивается', () {
    final list = File('lib/pages/chat_list/chat_list.dart').readAsStringSync();
    final guard = list.indexOf('blockedByUpdateReadOnly(context)');
    expect(guard, isNot(-1));
    expect(guard, lessThan(list.indexOf('ShareScaffoldDialog(')));
  });

  // AC:RL-force-update-staged-policy/12
  test('на web, в debug и на локальном стеке политика не применяется', () {
    final matrix = File('lib/widgets/matrix.dart').readAsStringSync();
    // Сравниваем выражение без учёта переносов: dart format их двигает.
    expect(
      matrix.replaceAll(RegExp(r'\s+'), ' '),
      contains(
        '!kIsWeb && (_forceUpdatePolicy || (!kDebugMode && !AppConfig.isLocal))',
      ),
    );
    expect(matrix, contains('if (!updatePolicyEnabled) return;'));
    final service = File(
      'lib/utils/version_gate_service.dart',
    ).readAsStringSync();
    final fetch = service.substring(service.indexOf('fetchPolicy() async {'));
    expect(fetch.split('\n')[1].trim(), 'if (kIsWeb) return null;');
  });
}

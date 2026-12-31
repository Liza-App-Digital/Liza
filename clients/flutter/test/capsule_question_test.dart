import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:matrix/matrix.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat/capsule_question.dart';
import 'package:liza/pages/chat/events/capsule_question_message.dart';
import 'package:liza/widgets/matrix.dart';

import 'utils/test_client.dart';

const id = '5f0c2a1e-0000-4000-8000-000000000001';
const platforms = TargetPlatformVariant(<TargetPlatform>{
  TargetPlatform.iOS,
  TargetPlatform.android,
  TargetPlatform.macOS,
  TargetPlatform.windows,
});

void main() {
  test('only a recording id and a single-line display title', () {
    expect(
      CapsuleQuestion.parse({'capsule_id': 'not-an-id', 'title': 'A'}),
      isNull,
    );
    expect(CapsuleQuestion.parse({'capsule_id': id, 'title': 42}), isNull);
    final ref = CapsuleQuestion.parse({
      'capsule_id': id,
      'title': ' Встреча\nдизайна ',
    })!;
    expect(ref.title, 'Встреча дизайна');
    expect(ref.id, id);
  });

  test(
    'seeks to minutes or hours, ignores malformed values and deduplicates quotes',
    () {
      expect(
        CapsuleQuestion.timecodes(
          '27:45, 01:02:03. Снова 27:45, 27:69, 1:63:20',
        ),
        {'27:45': 1665, '01:02:03': 3723},
      );
      expect(CapsuleQuestion.timecodes('Запись недоступна'), isEmpty);
      expect(
        CapsuleQuestion.fromMessage({CapsuleQuestion.eventKey: '../another'}),
        isNull,
      );
      final ref = CapsuleQuestion.fromMessage({
        CapsuleQuestion.eventKey: id,
        CapsuleQuestion.titleKey: 'Обзор',
      });
      expect(ref?.title, 'Обзор');
      expect(ref?.id, id);
    },
  );

  test(
    'only the main assistant room and current account can send a selection',
    () async {
      final client = await prepareTestClient(loggedIn: true);
      addTearDown(() => client.dispose(closeDatabase: true));
      final peer = MatrixState.lizaMxid;
      final self = client.userID!;
      final dm = Room(
        id: '!dm:test.invalid',
        client: client,
        summary: RoomSummary.fromJson({
          'm.joined_member_count': 2,
          'm.invited_member_count': 0,
          'm.heroes': [peer],
        }),
      );
      client.rooms
        ..clear()
        ..add(dm);
      client.accountData['m.direct'] = BasicEvent(
        type: 'm.direct',
        content: {
          peer: [dm.id],
        },
      );
      void join(String user) => dm.setState(
        Event(
          type: EventTypes.RoomMember,
          eventId: '\$join$user',
          senderId: user,
          stateKey: user,
          originServerTs: DateTime.now(),
          room: dm,
          content: {'membership': 'join'},
        ),
      );
      join(self);
      join(peer);
      final ref = CapsuleQuestion.parse({
        'capsule_id': id,
        'title': 'Планёрка',
      })!;
      final choice = CapsuleQuestion.of(client);
      choice.select(dm, ref);
      expect(CapsuleQuestion.forRoom(dm), ref);
      expect(CapsuleQuestion.forRoom(dm), ref);
      expect(
        CapsuleQuestion.forRoom(
          Room(id: '!other:test.invalid', client: client),
        ),
        isNull,
      );
      final own = Event(
        type: EventTypes.Message,
        eventId: r'$meeting',
        senderId: self,
        originServerTs: DateTime.now(),
        room: dm,
        content: {
          'msgtype': MessageTypes.Text,
          'body': 'Кто?',
          CapsuleQuestion.eventKey: id,
          CapsuleQuestion.titleKey: ref.title,
        },
      );
      final timeline = _MeetingTimeline([own]);
      Event answer(String sender, String target) => Event(
        type: EventTypes.Message,
        eventId: r'$answer',
        senderId: sender,
        originServerTs: DateTime.now(),
        room: dm,
        content: {
          'msgtype': MessageTypes.Text,
          'body': 'Мария, 27:45',
          'm.relates_to': {
            'm.in_reply_to': {'event_id': target},
          },
        },
      );
      expect(capsuleQuestionSource(own, timeline)?.id, id);
      expect(
        capsuleQuestionSource(answer(peer, own.eventId), timeline)?.id,
        id,
      );
      expect(
        capsuleQuestionSource(answer(peer, r'$different'), timeline),
        isNull,
      );
      expect(
        capsuleQuestionSource(
          answer('@other:test.invalid', own.eventId),
          timeline,
        ),
        isNull,
      );
      choice.clear();
      expect(CapsuleQuestion.forRoom(dm), isNull);
      choice.select(dm, ref);
      join('@other:test.invalid');
      expect(CapsuleQuestion.forRoom(dm), isNull);
    },
  );

  testWidgets('selection stays above input until dismissed', (tester) async {
    tester.view.physicalSize = const Size(320, 680);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final value = ValueNotifier(
      CapsuleQuestion.parse({
        'capsule_id': id,
        'title': 'Длинное название встречи ' * 9,
      }),
    );
    addTearDown(value.dispose);
    final opened = <String>[];
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        locale: const Locale('ru'),
        home: Scaffold(
          body: Column(
            children: [
              ValueListenableBuilder<CapsuleQuestion?>(
                valueListenable: value,
                builder: (context, question, child) => question == null
                    ? const SizedBox.shrink()
                    : CapsuleQuestionChip(
                        question: question,
                        onOpen: () => opened.add(question.id),
                        onRemove: () => value.value = null,
                      ),
              ),
              const TextField(),
            ],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Вопрос по капсуле'), findsOneWidget);
    await tester.enterText(find.byType(TextField), 'Кто проверит?');
    await tester.tap(find.textContaining('Длинное название'));
    await tester.pump();
    expect(opened, [id]);
    expect(value.value?.id, id);
    expect(find.text('Кто проверит?'), findsOneWidget);
    await tester.tap(find.byIcon(Icons.description_outlined));
    await tester.pump();
    expect(opened, [id, id]);
    await tester.tap(find.byTooltip('Убрать капсулу'));
    await tester.pump();
    expect(opened, [id, id]);
    expect(find.text('Вопрос по капсуле'), findsNothing);
    expect(find.text('Кто проверит?'), findsOneWidget);
    expect(tester.takeException(), isNull);
  }, variant: platforms);
}

class _MeetingTimeline extends Fake implements Timeline {
  @override
  final List<Event> events;
  _MeetingTimeline(this.events);
}

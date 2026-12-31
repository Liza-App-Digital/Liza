// ignore_for_file: depend_on_referenced_packages
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:go_router/go_router.dart';
import 'package:matrix/matrix.dart';
import 'package:provider/provider.dart';

import 'package:liza/config/routes.dart';
import 'package:liza/pages/chat/capsule_question.dart';
import 'package:liza/pages/chat/mini_app_interactive.dart';
import 'package:liza/pages/chat/mini_app_manager.dart';
import 'package:liza/pages/chat/mini_app_window.dart';
import 'package:liza/widgets/liza_app.dart';
import 'package:liza/widgets/matrix.dart';

import '../../utils/test_client.dart';

class _Account extends MatrixState {
  _Account(this.client);
  @override
  final Client client;
}

void main() {
  late Client client;
  setUpAll(() async {
    client = await prepareTestClient(loggedIn: true);
    addTearDown(() => client.dispose());
  });
  testWidgets(
    'отдельное окно передаёт вопрос в главный чат Лизы',
    (tester) async {
      final manager = MiniAppManager.instance..windowsSupported = true;
      final original = List.of(AppRoutes.routes);
      addTearDown(() {
        CapsuleQuestion.of(client).clear();
        manager.closeAll();
        manager.windowsSupported = false;
        AppRoutes.routes
          ..clear()
          ..addAll(original);
      });
      final peer = MatrixState.lizaMxid;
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
      void membership(String user, String value) {
        dm.setState(
          Event(
            type: EventTypes.RoomMember,
            eventId: '\$$value$user',
            senderId: user,
            stateKey: user,
            originServerTs: DateTime.now(),
            room: dm,
            content: {'membership': value},
          ),
          notifyRoomState: false,
        );
      }

      membership(client.userID!, 'join');
      membership(peer, 'join');
      AppRoutes.routes
        ..clear()
        ..addAll([
          GoRoute(path: '/', builder: (ctx, s) => const SizedBox()),
          GoRoute(
            path: '/rooms/:id',
            builder: (ctx, s) => Text(s.pathParameters['id']!),
          ),
        ]);
      await tester.pumpWidget(
        Provider<MatrixState>.value(
          value: _Account(client),
          child: MaterialApp.router(routerConfig: LizaApp.router),
        ),
      );
      await tester.pumpAndSettle();
      manager.open(
        appUrl: 'https://example.invalid/',
        appId: 'capsules',
        appName: 'Капсулы',
        room: dm,
      );
      final app = manager.detachedApps.single;
      app.interactiveState.authenticated = true;
      final config = MiniAppWindowConfig.of(app, null);
      final rpc = {
        'app_id': config.appId,
        'content_key': config.contentKey,
        'session_id': config.interactiveSessionId,
        'account_user_id': config.accountUserId,
      };
      final doc = miniAppCapability();
      Future<Object?> request(String action) =>
          MiniAppWindows.instance.debugHandleHostCall(
            MethodCall('interactive', {
              ...rpc,
              'action': action,
              'data': {
                'document_id': doc,
                'capsule_id': '5f0c2a1e-0000-4000-8000-000000000001',
                'title': 'Design',
              },
            }),
          );
      await request('activateDocument');
      await expectLater(request('askLiza'), throwsStateError);
      await MiniAppWindows.instance.debugHandleHostCall(
        MethodCall('windowVisibility', {
          ...rpc,
          'snapshot': {
            'sequence': 1,
            'visibility_epoch': 0,
            'focus_epoch': 0,
            'main_focus_epoch': 0,
            'closed': false,
            'visible': true,
            'minimized': false,
            'focused': true,
            'main_focused': false,
          },
        }),
      );
      final raised = <String>[];
      final platform = defaultTargetPlatform == TargetPlatform.windows
          ? 'windows'
          : 'macos';
      final channel = MethodChannel('liza/${platform}_window');
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        raised.add('${call.method}:${CapsuleQuestion.forRoom(dm)?.title}');
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      // После получения id комнаты событие о вступлении Лизы может
      // прийти лишь в следующей пачке синхронизации.
      membership(peer, 'invite');
      final interrupted = request('askLiza');
      await tester.pump();
      app.interactiveState.setVisible(false);
      await tester.pump(const Duration(milliseconds: 350));
      membership(peer, 'join');
      await tester.pump(const Duration(milliseconds: 350));
      expect(await interrupted, {'status': 'cancelled'});
      expect(CapsuleQuestion.forRoom(dm), isNull);
      expect(raised, isEmpty);

      app.interactiveState.setVisible(true);
      membership(peer, 'invite');
      final pending = request('askLiza');
      await tester.pump();
      expect(raised, isEmpty);
      membership(peer, 'join');
      await tester.pump(const Duration(milliseconds: 350));
      expect(await pending, {'status': 'opened'});
      expect(raised, ['bringToFront:Design']);
      await tester.pumpAndSettle();
      expect(find.text(dm.id), findsOneWidget);
      expect(CapsuleQuestion.forRoom(dm)?.title, 'Design');
    },
    variant: TargetPlatformVariant({
      TargetPlatform.windows,
      TargetPlatform.macOS,
    }),
  );
}

// ledger:RL-invitation-consent
// AC:RL-invitation-consent/1 AC:RL-invitation-consent/2 AC:RL-invitation-consent/3
// AC:RL-invitation-consent/4 AC:RL-invitation-consent/5 AC:RL-invitation-consent/6
import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:matrix/matrix.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/utils/invite_link_parser.dart';
import 'package:liza/utils/pending_invite_code.dart';
import 'package:liza/utils/deep_link_target.dart';
import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat_details/invite_link_dialog.dart';
import 'package:liza/pages/opening/invitation_card.dart';
import 'package:liza/pages/opening/invitation_gate.dart';
import 'package:liza/pages/opening/invitation_login.dart';
import 'package:liza/utils/auth_proxy_service.dart';
import 'package:liza/utils/invitation_preview.dart';
import 'package:liza/utils/join_request_decision.dart';
import 'package:liza/widgets/matrix.dart' as app;

class _Room extends Fake implements Room {
  @override
  Membership get membership => Membership.join;
  @override
  bool get isSpace => false;
}

class _TestClient extends Fake implements Client {
  _TestClient([this.account = _account]);
  final String account;
  @override
  Room? getRoomById(String roomId) => roomId == _room ? _Room() : null;
  @override
  String get userID => account;
  @override
  String get accessToken => 'fixture';
  @override
  bool isLogged() => true;
  @override
  Future<Profile> fetchOwnProfile({
    bool getFromRooms = true,
    bool cache = true,
  }) async => Profile(userId: userID, displayName: 'Анна');
}

class _DecisionClient extends _TestClient {
  _DecisionClient(this._transport);
  final http.Client _transport;
  @override
  http.Client get httpClient => _transport;
  @override
  Uri get homeserver => Uri.parse('https://laba.example');
}

class _ShareRoom extends _Room {
  _ShareRoom(this.ownPowerLevel, this.joinRules);
  @override
  String get id => _room;
  @override
  bool get canInvite => true;
  @override
  bool get canChangeJoinRules => ownPowerLevel >= PowerLevel.moderator;
  @override
  final PowerLevel ownPowerLevel;
  @override
  final JoinRules joinRules;
}

class _InvitedClient extends _TestClient {
  final reads = <Uri>[];
  final joins = <String>[];
  String company = 'М2';
  @override
  Uri get homeserver => Uri.parse('https://local.example');

  @override
  http.Client get httpClient => MockClient((req) async {
    expect(req.method, 'GET');
    expect(req.url.host, 'local.example');
    expect(req.url.path, '/_synapse/client/user_search/v1/invite_target');
    expect(req.url.queryParameters, {
      'preview': '1',
      'room_id': _room,
      'via': 'm2.example',
    });
    reads.add(req.url);
    return _json({
      ..._terms(),
      'space_id': '!company:m2.example',
      'company_name': company,
      'room_type': null,
      'is_direct': false,
      'is_channel': false,
      'join_rule': 'knock',
      'can_join': true,
      'membership': 'invite',
    });
  });
  @override
  Future<String> joinRoom(
    Object? roomIdOrAlias, {
    List<String>? via,
    String? reason,
    ThirdPartySigned? thirdPartySigned,
  }) async {
    expect(roomIdOrAlias, _room);
    expect(via, ['m2.example']);
    joins.add(_room);
    return _room;
  }
}

class _User extends app.MatrixState {
  _User(this.client);
  @override
  Client client;
}

const _account = '@anna:laba.example';
const _room = '!project:m2.example';

Map<String, dynamic> _terms({
  String user = _account,
  String state = 'confirmation_required',
}) => {
  'status': state,
  'account_mxid': user,
  'account_type': 'company',
  'account_company_name': 'Лаба',
  'inviter_name': 'Александр',
  'room_id': _room,
  'room_name': 'Лаба — новая задача',
  'company_id': '!company:m2.example',
  'company_name': 'М2',
  'target_kind': 'group',
  'action': 'join_chat',
  'consent_token': 'fixture',
};

http.Response _json(Map<String, dynamic> data, [int status = 200]) =>
    http.Response.bytes(
      utf8.encode(jsonEncode(data)),
      status,
      headers: {'content-type': 'application/json'},
    );

const _platforms = TargetPlatformVariant(<TargetPlatform>{
  TargetPlatform.windows,
  TargetPlatform.macOS,
  TargetPlatform.android,
  TargetPlatform.iOS,
});

Future<void> _pump(
  WidgetTester tester,
  Widget body, {
  Size size = const Size(780, 980),
  Brightness brightness = Brightness.light,
  double scale = 1,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.runAsync(() => L10n.delegate.load(const Locale('ru')));
  await tester.pumpWidget(
    MaterialApp(
      locale: const Locale('ru'),
      localizationsDelegates: L10n.localizationsDelegates,
      supportedLocales: L10n.supportedLocales,
      theme: ThemeData(brightness: brightness),
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(
          context,
        ).copyWith(textScaler: TextScaler.linear(scale)),
        child: child!,
      ),
      home: Scaffold(body: body),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('Общая ссылка меняет режим только после подтверждения', (
    tester,
  ) async {
    const code = 'p_example01';
    final writes = <Map<String, dynamic>>[];
    var needsApproval = false;
    final service = AuthProxyService(
      httpClient: MockClient((req) async {
        if (req.method == 'GET') {
          return _json({
            ..._terms(state: 'already_joined'),
            'action': needsApproval ? 'request' : 'join_chat',
          });
        }
        final data = jsonDecode(req.body) as Map<String, dynamic>;
        writes.add(data);
        needsApproval = data['creates_join_request'] ?? needsApproval;
        return _json({
          'code': code,
          'url': 'https://me.liza.ru/i/$code',
          'created_at': '2026-12-29T01:00:00Z',
          'created_by_mxid': _account,
        });
      }),
    );
    Future<void> open(PowerLevel level, JoinRules rule) => _pump(
      tester,
      Builder(
        builder: (ctx) => InviteLinkDialog(
          key: UniqueKey(),
          room: _ShareRoom(level, rule),
          client: _TestClient(),
          authProxy: service,
          scaffoldMessenger: ScaffoldMessenger.of(ctx),
        ),
      ),
    );
    final label = find.text('Требовать одобрения администратора');
    await open(PowerLevel.user, JoinRules.knock);
    expect(label, findsNothing);
    await open(PowerLevel.admin, JoinRules.invite);
    expect(find.textContaining('Сначала выберите'), findsOneWidget);
    expect(
      tester.widget<SwitchListTile>(find.byType(SwitchListTile)).onChanged,
      isNull,
    );
    await open(PowerLevel.admin, JoinRules.knock);
    expect(writes.every((w) => !w.containsKey('creates_join_request')), isTrue);
    await tester.tap(label);
    await tester.pumpAndSettle();
    expect(find.text('Включить одобрение?'), findsOneWidget);
    await tester.tap(find.text('Отмена'));
    await tester.pumpAndSettle();
    expect(writes, hasLength(3));
    for (final enabled in [true, false]) {
      await tester.tap(label);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Подтвердить'));
      await tester.pumpAndSettle();
      expect(writes.last, {
        'server_name': 'm2.example',
        'room_id': _room,
        'expected_code': code,
        'creates_join_request': enabled,
      });
      expect(
        tester.widget<SwitchListTile>(find.byType(SwitchListTile)).value,
        enabled,
      );
      expect(find.byTooltip('Показать QR-код'), findsOneWidget);
    }
    expect(writes, hasLength(5));
  }, variant: _platforms);

  testWidgets('Отзыв требует подтверждения, сбой не убирает заявку', (
    tester,
  ) async {
    final decisions = <http.Request>[];
    final client = _DecisionClient(
      MockClient((req) async {
        decisions.add(req);
        if (decisions.length == 1) return _json({}, 503);
        return _json({'room_id': _room, 'status': 'withdrawn'});
      }),
    );
    var closed = false;
    final service = AuthProxyService(
      httpClient: MockClient((req) async {
        if (req.method == 'POST') {
          return _json({
            'room_id': _room,
            'status': 'join_requested',
            'chat_request': true,
          });
        }
        return _json({..._terms(), 'action': 'request'});
      }),
    );
    await _pump(
      tester,
      Provider<app.MatrixState>.value(
        value: _User(client),
        child: InvitationGate(
          client: client,
          service: service,
          code: 'p_example01',
          onClose: () => closed = true,
          onOpen: (_, _) => fail('Участие не подтверждено'),
        ),
      ),
    );
    final withdraw = find.text('Отозвать заявку');
    expect(withdraw, findsNothing);
    await tester.tap(find.text('Отправить заявку'));
    await tester.pumpAndSettle();
    expect(find.text('Заявка отправлена'), findsOneWidget);
    expect(find.text('Лаба — новая задача'), findsOneWidget);
    Future<void> decide(bool confirm) async {
      await tester.tap(withdraw);
      await tester.pumpAndSettle();
      expect(find.text('Отозвать заявку на вступление?'), findsOneWidget);
      await tester.tap(confirm ? withdraw.last : find.text('Отмена'));
      await tester.pumpAndSettle();
    }

    await decide(false);
    expect(decisions, isEmpty);
    await decide(true);
    expect(find.textContaining('Сервер не подтвердил отзыв'), findsOneWidget);
    expect(find.text('Заявка отозвана'), findsNothing);
    await decide(true);
    expect(find.text('Заявка отозвана'), findsOneWidget);
    expect(withdraw, findsNothing);
    expect(decisions, hasLength(2));
    for (final req in decisions) {
      expect(req.url.host, 'laba.example');
      expect(req.url.pathSegments, [
        '_matrix',
        'client',
        'v3',
        'join_requests',
        _room,
        'withdraw',
      ]);
      expect(jsonDecode(req.body), {'account': _account});
    }
    expect(closed, isFalse);
    await tester.tap(find.text('Закрыть'));
    expect(closed, isTrue);
  }, variant: _platforms);

  testWidgets(
    'Одобрение во время отзыва показывает приглашение без автоматического входа',
    (tester) async {
      var approved = false;
      final client = _DecisionClient(
        MockClient((req) async {
          approved = true;
          return _json({}, 409);
        }),
      );
      final service = AuthProxyService(
        httpClient: MockClient((req) async {
          expect(req.method, 'GET');
          return _json(
            approved
                ? _terms()
                : {..._terms(state: 'join_requested'), 'action': 'request'},
          );
        }),
      );
      await _pump(
        tester,
        Provider<app.MatrixState>.value(
          value: _User(client),
          child: InvitationGate(
            client: client,
            service: service,
            code: 'p_example01',
            onClose: () {},
            onOpen: (_, _) => fail('Нужно подтверждение пользователя'),
          ),
        ),
      );
      final withdraw = find.text('Отозвать заявку');
      await tester.tap(withdraw);
      await tester.pumpAndSettle();
      await tester.tap(withdraw.last);
      await tester.pumpAndSettle();
      expect(find.text('Вступить в чат'), findsOneWidget);
      expect(find.text('Заявка отозвана'), findsNothing);
      expect(withdraw, findsNothing);
    },
  );

  test('Одобрение относится к конкретной заявке и аккаунту', () async {
    final writes = <http.Request>[];
    final client = _DecisionClient(
      MockClient((req) async {
        writes.add(req);
        return _json({'room_id': _room, 'status': 'approved'});
      }),
    );
    const applicant = '@maxim:partner.example';
    const event = r'$pending';
    for (final account in [_account, applicant]) {
      await expectLater(
        decideJoinRequest(
          client: client,
          account: account,
          roomId: _room,
          applicant: applicant,
          knockEventId: account == _account ? null : event,
        ),
        throwsA(isA<JoinRequestChanged>()),
      );
    }
    expect(writes, isEmpty);
    await decideJoinRequest(
      client: client,
      account: _account,
      roomId: _room,
      applicant: applicant,
      knockEventId: event,
    );
    expect(writes.single.url.pathSegments.last, 'approve');
    expect(jsonDecode(writes.single.body), {
      'account': _account,
      'user_id': applicant,
      'knock_event_id': event,
    });
  });

  test(
    'В2, В6 — новый запуск восстанавливает только код, отмена переживает рестарт',
    () async {
      SharedPreferences.setMockInitialValues({});
      PendingInviteCode.debugResetInMemory();
      addTearDown(PendingInviteCode.debugResetInMemory);
      const code = 'p_example01';
      for (final url in [
        'https://me.liza.ru/i/$code',
        'liza://invite/$code',
        'https://liza.laba.pro/project/$code',
      ]) {
        expect(parseInviteCode(Uri.parse(url)), code);
      }
      for (final bad in [
        'https://me.liza.ru/i/a%2Fb',
        'liza://invite/%2E%2E',
        'liza://invite/abc/123',
      ]) {
        expect(parseInviteCode(Uri.parse(bad)), isNull);
      }
      PendingInviteCode.set(code);
      await Future<void>.delayed(Duration.zero);
      PendingInviteCode.debugResetInMemory();
      expect(await PendingInviteCode.restore(), code);
      expect(PendingInviteCode.shouldOpen(code, initial: true), isTrue);
      PendingInviteCode.clear();
      expect(PendingInviteCode.shouldOpen(code, initial: true), isFalse);
      expect(PendingInviteCode.shouldOpen(code, initial: false), isTrue);
      await Future<void>.delayed(Duration.zero);
      PendingInviteCode.debugResetInMemory();
      expect(await PendingInviteCode.restore(), isNull);
      final reading = PendingInviteCode.restore();
      PendingInviteCode.set('new');
      expect(await reading, 'new');
      PendingInviteCode.clear();
    },
  );

  test(
    'Ссылка v12 использует сервер авторизованного участника, сохраняя порт',
    () {
      expect(
        InviteLinkDialog.inviteServerName(
          '!opaque',
          account: '@guest:local.example:8448',
        ),
        'local.example:8448',
      );
      expect(
        InviteLinkDialog.inviteServerName(
          '!abc:m2.example:8448',
          account: _account,
        ),
        'm2.example:8448',
      );
      expect(
        () => InviteLinkDialog.inviteServerName('!opaque'),
        throwsFormatException,
      );
    },
  );

  testWidgets(
    'В7 — недействительная ссылка, запрет и неизвестная цель не дают входа',
    (tester) async {
      final client = _TestClient();
      for (final status in [403, 404, 410, 503, 200]) {
        var reads = 0;
        final service = AuthProxyService(
          httpClient: MockClient((req) async {
            expect(req.method, 'GET');
            reads++;
            return _json(
              status == 200 ? {'status': 'unknown'} : {'error': 'unavailable'},
              status,
            );
          }),
        );
        await _pump(
          tester,
          Provider<app.MatrixState>.value(
            value: _User(client),
            child: InvitationGate(
              key: ValueKey(status),
              client: client,
              service: service,
              code: 'p_error001',
              onClose: () {},
              onOpen: (_, _) => fail('Вход недоступен'),
            ),
          ),
        );
        expect(find.text('Вступить в чат'), findsNothing);
        final retryable = status == 503 || status == 200;
        expect(
          find.text(
            status == 403
                ? 'Вступление недоступно'
                : retryable
                ? 'Сейчас не удалось проверить доступ. Попробуйте ещё раз'
                : 'Приглашение больше не действует',
          ),
          findsOneWidget,
        );
        expect(find.text('Закрыть'), findsOneWidget);
        expect(reads, 1);
        if (retryable) {
          await tester.tap(find.byType(InvitationButton));
          await tester.pumpAndSettle();
          expect(reads, 2);
        }
      }
    },
    variant: _platforms,
  );

  testWidgets(
    'В3, В5, В10 — смена аккаунта сбрасывает согласие, участнику доступно только открытие',
    (tester) async {
      final client = _TestClient();
      final other = _TestClient('@anna:other.example');
      final active = _User(client);
      final reads = <String>[];
      DeepLinkTarget? opened;
      final service = AuthProxyService(
        httpClient: MockClient((req) async {
          expect(req.method, 'GET');
          reads.add(active.client.userID!);
          return _json(
            _terms(
              user: active.client.userID!,
              state: active.client == client
                  ? 'confirmation_required'
                  : 'already_joined',
            ),
          );
        }),
      );
      await _pump(
        tester,
        Provider<app.MatrixState>.value(
          value: active,
          child: InvitationGate(
            client: client,
            service: service,
            code: 'p_example01',
            onClose: () {},
            onOpen: (c, target) {
              expect(c, other);
              opened = target;
            },
          ),
        ),
      );
      active.client = other;
      await tester.tap(find.text('Вступить в чат'));
      await tester.pumpAndSettle();
      expect(opened, isNull);
      expect(reads, [_account, other.userID]);
      expect(find.text(other.userID), findsOneWidget);
      expect(find.text('Вступить в чат'), findsNothing);
      await tester.tap(find.byType(InvitationButton));
      // В приложении onOpen меняет маршрут и закрывает индикатор.
      await tester.pump();
      expect(opened, isA<DeepLinkRoom>());
      await tester.pumpWidget(const SizedBox.shrink());
      expect(reads.length, 2);
    },
    variant: _platforms,
  );

  testWidgets(
    'Б3, В1, В8 — персональное приглашение в Чатах, сверка перед join',
    (tester) async {
      final client = _InvitedClient();
      DeepLinkTarget? opened;
      await _pump(
        tester,
        Provider<app.MatrixState>.value(
          value: _User(client),
          child: InvitationGate(
            client: client,
            roomId: _room,
            via: const ['m2.example'],
            onClose: () {},
            onOpen: (_, target) => opened = target,
          ),
        ),
      );
      expect(client.reads, hasLength(1));
      expect(client.joins, isEmpty);
      expect(find.text('Отправить заявку'), findsNothing);
      client.company = 'М2 после переименования';
      await tester.tap(find.text('Вступить в чат'));
      await tester.pumpAndSettle();
      expect(find.text(client.company), findsOneWidget);
      expect(client.joins, isEmpty);
      await tester.tap(find.text('Вступить в чат'));
      await tester.pump();
      expect(client.reads, hasLength(3));
      expect(client.joins, [_room]);
      expect(opened, isA<DeepLinkRoom>());
      await tester.pumpWidget(const SizedBox.shrink());
    },
    variant: _platforms,
  );

  test('В5, В8, В11 — разный аккаунт, цель и неизвестная компания', () {
    final terms = _terms();
    final preview = InvitationPreview.fromServer(terms, account: _account);
    for (final field in [
      'room_id',
      'room_name',
      'company_id',
      'company_name',
    ]) {
      final changed = InvitationPreview.fromServer({
        ...terms,
        field: '!другая:other.example',
      }, account: _account);
      expect(preview.sameTerms(changed), isFalse);
    }
    for (final key in [
      'company_id',
      'company_name',
      'account_type',
      'account_mxid',
      'action',
      'room_id',
      'consent_token',
    ]) {
      expect(
        () => InvitationPreview.fromServer(
          {...terms}..remove(key),
          account: _account,
        ),
        throwsFormatException,
        reason: key,
      );
    }
    expect(
      () => InvitationPreview.fromServer(terms, account: '@anna:other.example'),
      throwsFormatException,
    );
  });

  test('А5, А6 — у одной личной группы разные действия для двух аккаунтов', () {
    for (final personal in [false, true]) {
      final account = personal ? '@anya:global.example' : _account;
      final data = {
        ..._terms(user: account),
        'company_id': null,
        'company_name': null,
        'account_type': personal ? 'personal' : 'company',
      };
      expect(
        InvitationPreview.fromServer(data, account: account).status,
        personal ? InvitationState.ready : InvitationState.personalOnly,
      );
    }
  });

  testWidgets(
    'В1, В6, В8, В9 — GET до согласия, одна отправка, новые условия',
    (tester) async {
      final client = _TestClient();
      final replies = <http.Request>[];
      final post = Completer<http.Response>();
      var closed = false;
      final service = AuthProxyService(
        httpClient: MockClient((req) async {
          replies.add(req);
          if (req.method == 'POST') return post.future;
          return _json({
            ..._terms(user: client.userID),
            if (replies.length > 1) 'company_name': 'Лаба-2',
          });
        }),
      );
      await _pump(
        tester,
        Provider<app.MatrixState>.value(
          value: _User(client),
          child: InvitationGate(
            client: client,
            service: service,
            code: 'p_example01',
            onClose: () => closed = true,
            onOpen: (_, _) => fail('Цель изменилась'),
          ),
        ),
      );
      expect(replies.single.url.path, endsWith('/preview'));
      expect(find.text('М2'), findsOneWidget);
      expect(find.text(client.userID), findsOneWidget);
      expect(find.text('Александр'), findsOneWidget);
      expect(
        find.text('Вас приглашают в чат «Лаба — новая задача»'),
        findsOneWidget,
      );
      expect(find.text('Вступление в чат'), findsNothing);
      final button = find.text('Вступить в чат');
      await tester.tap(button);
      await tester.tap(button);
      await tester.pump();
      expect(replies.length, 2);
      expect(replies.last.url.path, endsWith('/redeem'));
      expect(jsonDecode(replies.last.body), {
        'confirm': true,
        'consent_token': 'fixture',
      });
      post.complete(_json({'errcode': 'invitation_changed'}, 409));
      await tester.pumpAndSettle();
      expect(replies.map((r) => r.method), ['GET', 'POST', 'GET']);
      expect(find.text('Лаба-2'), findsOneWidget);
      expect(
        find.textContaining('Условия приглашения изменились'),
        findsOneWidget,
      );
      await tester.tap(find.text('Отказаться'));
      expect(closed, isTrue);
      expect(replies.length, 3);
    },
    variant: _platforms,
  );

  testWidgets('В7, В9 — ответ потерян, сверяем статус без повтора', (
    tester,
  ) async {
    final client = _TestClient();
    var sent = 0;
    final service = AuthProxyService(
      httpClient: MockClient((req) async {
        if (req.method == 'POST') {
          sent++;
          throw http.ClientException('offline');
        }
        return _json({
          ..._terms(
            user: client.userID,
            state: sent == 0 ? 'confirmation_required' : 'join_requested',
          ),
          'action': 'request',
        });
      }),
    );
    await _pump(
      tester,
      Provider<app.MatrixState>.value(
        value: _User(client),
        child: InvitationGate(
          client: client,
          service: service,
          code: 'p_example02',
          onClose: () {},
          onOpen: (_, _) => fail('Заявка не даёт доступ'),
        ),
      ),
    );
    expect(find.text('Вступление в чат'), findsOneWidget);
    expect(find.text('Лаба — новая задача'), findsOneWidget);
    expect(find.textContaining('Вас приглашают'), findsNothing);
    expect(find.text('Вступить в чат'), findsNothing);
    await tester.tap(find.text('Отправить заявку'));
    await tester.pumpAndSettle();
    expect(sent, 1);
    expect(find.text('Заявка отправлена'), findsOneWidget);
    expect(find.text('Лаба — новая задача'), findsOneWidget);
    expect(find.textContaining('Вас приглашают'), findsNothing);
    expect(find.text('Отправить заявку'), findsNothing);
  }, variant: _platforms);

  testWidgets('В4, В12, В13 — выбор до регистрации не создаёт членство', (
    tester,
  ) async {
    for (final company in [false, true]) {
      var registration = false;
      var closed = false;
      final service = AuthProxyService(
        httpClient: MockClient((req) async {
          expect(req.method, 'GET');
          return _json({
            'status': 'login_required',
            'target_kind': company ? 'space' : 'group',
            'registration_type': company ? 'company' : 'personal',
            if (company) 'company_name': 'М2',
            'registration_token': 'once',
          });
        }),
      );
      await _pump(
        tester,
        InvitationLogin(
          key: ValueKey(company),
          code: 'p_example03',
          service: service,
          onSignIn: () => fail('Нет согласия'),
          onRegister: (_) => registration = true,
          onClose: () => closed = true,
          busy: false,
        ),
      );
      expect(
        find.textContaining(company ? '«М2»' : 'глобальном сервере'),
        findsOneWidget,
      );
      final signIn = find.byType(FilledButton);
      final register = find.byType(OutlinedButton);
      final close = find.widgetWithText(TextButton, 'Отказаться');
      expect(
        tester.getTopLeft(register).dy - tester.getBottomLeft(signIn).dy,
        greaterThanOrEqualTo(16),
      );
      expect(
        tester.getTopLeft(close).dy - tester.getBottomLeft(register).dy,
        greaterThanOrEqualTo(8),
      );
      await tester.tap(close);
      expect(closed, isTrue);
      expect(registration, isFalse);
    }
  }, variant: _platforms);

  testWidgets('Отступы между способами входа при раскрытии формы телефона', (
    tester,
  ) async {
    final service = AuthProxyService(
      httpClient: MockClient(
        (_) async => _json({
          'status': 'login_required',
          'target_kind': 'space',
          'registration_type': 'company',
          'company_name': 'М2',
          'registration_token': 'once',
        }),
      ),
    );
    final signIn = find.byType(FilledButton);
    final phone = find.widgetWithText(TextButton, 'Войти по номеру телефона');
    final register = find.byType(OutlinedButton);
    final input = find.byType(TextField);
    double gap(Finder a, Finder b) =>
        tester.getTopLeft(b).dy - tester.getBottomLeft(a).dy;
    for (final brightness in Brightness.values) {
      await _pump(
        tester,
        InvitationLogin(
          key: ValueKey(brightness),
          code: 'p_example03',
          service: service,
          onSignIn: () => fail('Вход не выбран'),
          onRegister: (_) => fail('Регистрация не выбрана'),
          onClose: () {},
          busy: false,
          phone: const TextField(),
        ),
        size: const Size(320, 568),
        scale: 1.55,
        brightness: brightness,
      );
      expect(gap(signIn, phone), greaterThanOrEqualTo(8));
      expect(gap(phone, register), greaterThanOrEqualTo(8));
      await tester.ensureVisible(phone);
      await tester.pumpAndSettle();
      await tester.tap(phone);
      await tester.pumpAndSettle();
      expect(gap(phone, input), greaterThanOrEqualTo(8));
      expect(gap(input, register), greaterThanOrEqualTo(16));
      expect(tester.takeException(), isNull);
    }
  }, variant: _platforms);

  testWidgets('А5, В10, В11 — темы, узкий экран, длинные данные и выбор', (
    tester,
  ) async {
    for (final brightness in Brightness.values) {
      final account = '@${'a' * 85}:work.example';
      final p = InvitationPreview.fromServer({
        ..._terms(user: account, state: 'personal_only'),
        'room_name': 'М2 — ${'длинное название ' * 6}',
        'company_name': null,
        'company_id': null,
      }, account: account);
      var switched = false;
      await _pump(
        tester,
        InvitationCard(
          preview: p,
          onClose: () {},
          onConfirm: () => fail('Вступление запрещено'),
          onSwitch: () => switched = true,
        ),
        size: const Size(320, 568),
        scale: 1.75,
        brightness: brightness,
      );
      expect(find.text('Личная группа вне компании'), findsOneWidget);
      expect(find.text('Вступить в чат'), findsNothing);
      final pick = find.text('Выбрать личный аккаунт');
      await tester.ensureVisible(pick);
      await tester.pumpAndSettle();
      await tester.tap(pick);
      expect(switched, isTrue);
      expect(tester.takeException(), isNull);
    }
  }, variant: _platforms);

  testWidgets('Ссылка и QR доступны только с проверенной компанией', (
    tester,
  ) async {
    for (final brightness in Brightness.values) {
      await _pump(
        tester,
        ShareInvitationCard(
          key: ValueKey(brightness),
          preview: InvitationPreview.fromServer(_terms(), account: _account),
          url: 'https://me.liza.ru/i/p_example01',
          onCopy: () {},
          onRevoke: () {},
          onApprovalChanged: (_) {},
          acceptsRequests: true,
          onClose: () {},
        ),
        size: const Size(320, 568),
        scale: 1.6,
        brightness: brightness,
      );
      expect(find.text('М2'), findsOneWidget);
      expect(find.text('Лаба — новая задача'), findsOneWidget);
      final show = find.byTooltip('Показать QR-код');
      await tester.ensureVisible(show);
      await tester.pumpAndSettle();
      await tester.tap(show);
      await tester.pumpAndSettle();
      expect(find.byTooltip('Скрыть QR-код'), findsOneWidget);
      expect(tester.takeException(), isNull);
    }
  }, variant: _platforms);
}

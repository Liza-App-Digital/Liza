// ledger:RL-remote-log-pull
import 'dart:convert';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'package:liza/utils/file_logger.dart';
import 'package:liza/utils/log_pull.dart';
import 'package:liza/utils/log_redact.dart';

const _id = '0123456789abcdef';
final _hs = Uri.parse('https://synapse.liza.laba.prodamus.tech');

/// Канарейки: ни одна не должна дойти до сервера.
const _canaries = <String, String>{
  'токен в заголовке': 'Authorization: Bearer syt_YWxpY2U_CANARYhdr_1a2b3c',
  'токен в URL':
      'GET https://h/_matrix/client/v3/sync?access_token=CANARYurl99&since=s1',
  'refresh в JSON': '{"refresh_token": "CANARYrefresh"}',
  'пароль словарём Dart': '{type: m.login.password, password: CANARYpass word}',
  'ключ медиа k/iv':
      '{"key": {"k": "CANARYmediaK", "alg": "A256CTR"}, "iv": "CANARYiv"}',
  'session_key словарём Dart':
      '{algorithm: m.megolm.v1.aes-sha2, room_id: !room:liza.ru, session_id: sid, session_key: AQAAAACANARYsessionKEY}',
  'ключ восстановления':
      'recovery EsTc 9XJm a1bc d2ef g3hj k4mn p5qr s6tu v7wx y8zA B9CD EFGH',
  'телефон +7 скобки': 'phone +7 (912) 345-67-89 sent',
  'телефон 8 слитно': 'user 89123456789 ok',
  'телефон 8 пробелы': 'call 8 912 345 67 89 now',
  'email': 'mail ivan.CANARY@example.ru',
  'текст сообщения': '{"msgtype": "m.text", "body": "CANARYтайный текст"}',
  'название комнаты': '{"name": "CANARYТайный чат"}',
  'JWT': 'id_hint eyJhbGciOiJSUzI1NiJ9.eyJzdWIiOiJDQU5BUllqd3QifQ.c2lnQ0FOQVJZ',
  'тело ответа':
      'bot-checkout: 400 {"phone":"CANARYphone","code":"CANARYcode"}',
};

const _secretFragments = [
  'CANARY',
  '345-67-89',
  '89123456789',
  '912 345 67 89',
  '9XJm',
  'eyJzdWIi',
];

String _unpack(String gzB64) =>
    utf8.decode(GZipCodec().decode(base64Decode(gzB64)));

class _Server {
  final requests = <http.Request>[];
  Map<String, Object?>? uploaded;
  int pollStatus = 200;
  Map<String, String> pollHeaders = const {};
  bool hasRequest = true;

  MockClient get client => MockClient((request) async {
    requests.add(request);
    if (request.method == 'GET') {
      if (pollStatus != 200) {
        return http.Response('{}', pollStatus, headers: pollHeaders);
      }
      return http.Response(
        jsonEncode(
          hasRequest
              ? {
                  'request': {'id': _id, 'max_bytes': 1048576},
                }
              : {},
        ),
        200,
      );
    }
    uploaded = jsonDecode(request.body) as Map<String, Object?>;
    return http.Response('{"stored": true}', 200);
  });

  int get polls => requests.where((r) => r.method == 'GET').length;
  int get uploads => requests.where((r) => r.method == 'POST').length;
}

LogPull _pull(
  _Server server, {
  required Future<String> Function(int) tail,
  DateTime Function()? now,
  bool foreground = true,
  bool enabled = true,
  bool supported = true,
  Future<LogPullPayload> Function(String)? pack,
  List<LogPullAccount>? accounts,
}) {
  final pull = LogPull(
    httpClient: () => server.client,
    now: now,
    foreground: () => foreground,
    enabled: () => enabled,
    tail: tail,
    pack: pack,
    clientInfo: () async => {'platform': 'test', 'build': '1'},
    supported: supported,
  );
  pull.startWithAccounts(
    () =>
        accounts ?? [(userId: '@a:liza.ru', token: 'syt_tok', homeserver: _hs)],
  );
  return pull;
}

void main() {
  group('AC-4 редакция исходящего журнала', () {
    // AC:RL-remote-log-pull/4
    test(
      '∀ канарейки нет в payload реального LogPull после распаковки',
      () async {
        final log = [
          '[2026-11-26T10:00:00.000] [INFO] @alice:liza.ru in !room:liza.ru ts=1764151200000',
          for (final line in _canaries.values)
            '[2026-11-26T10:00:01.000] [VERBOSE] $line',
        ].join('\n');
        final server = _Server();
        await _pull(server, tail: (_) async => log).poll();

        expect(server.uploads, 1);
        final text = _unpack(server.uploaded!['gz_b64']! as String);
        for (final entry in _canaries.entries) {
          for (final fragment in _secretFragments) {
            final line = text
                .split('\n')
                .firstWhere(
                  (l) => l.contains(entry.value.substring(0, 6)),
                  orElse: () => '',
                );
            expect(
              line.contains(fragment),
              isFalse,
              reason: '${entry.key}: «$fragment» утёк в строке «$line»',
            );
          }
        }
        expect(text.contains('CANARY'), isFalse, reason: text);
        // Без Matrix ID, room ID и меток времени журнал бесполезен.
        expect(text, contains('@alice:liza.ru'));
        expect(text, contains('!room:liza.ru'));
        expect(text, contains('1764151200000'));
        expect(text, contains('m.megolm.v1.aes-sha2'));
      },
    );

    // AC:RL-remote-log-pull/4
    test('каждая канарейка по отдельности', () {
      for (final entry in _canaries.entries) {
        final out = redactLog(entry.value);
        for (final fragment in _secretFragments) {
          expect(out.contains(fragment), isFalse, reason: '${entry.key}: $out');
        }
      }
    });
  });

  group('AC-5 сбой редактора или чтения', () {
    // AC:RL-remote-log-pull/5
    test(
      'упал редактор/упаковка — ничего не уходит, исключение не выходит',
      () async {
        final server = _Server();
        await _pull(
          server,
          tail: (_) async => 'line',
          pack: (_) async => throw StateError('redactor'),
        ).poll();
        expect(server.polls, 1);
        expect(server.uploads, 0);
      },
    );

    // AC:RL-remote-log-pull/5
    test('упало чтение журнала — ничего не уходит', () async {
      final server = _Server();
      await _pull(
        server,
        tail: (_) async => throw const FileSystemException('read'),
      ).poll();
      expect(server.uploads, 0);
    });

    test('пустой журнал — ответ empty:true', () async {
      final server = _Server();
      await _pull(server, tail: (_) async => '  \n').poll();
      expect(server.uploaded, {'request_id': _id, 'empty': true});
    });

    test('нет заявки — ничего не читаем и не шлём', () async {
      final server = _Server()..hasRequest = false;
      var read = 0;
      await _pull(
        server,
        tail: (_) async {
          read++;
          return 'x';
        },
      ).poll();
      expect(read, 0);
      expect(server.uploads, 0);
    });
  });

  group('AC-7 пауза клиента', () {
    for (final code in [401, 403, 404]) {
      // AC:RL-remote-log-pull/7
      test('$code — пауза 6 ч, раньше не спрашиваем', () async {
        var now = DateTime(2026, 11, 26, 10);
        final server = _Server()
          ..pollStatus = code
          ..pollHeaders = {'retry-after': '21600'};
        final pull = _pull(server, tail: (_) async => 'x', now: () => now);
        await pull.poll();
        now = now.add(const Duration(hours: 5, minutes: 59));
        await pull.poll();
        expect(server.polls, 1);
        now = now.add(const Duration(minutes: 2));
        server.pollStatus = 200;
        await pull.poll();
        expect(server.polls, 2);
      });
    }
  });

  group('AC-7 пауза по аккаунтам', () {
    // AC:RL-secure-storage-migration/7
    test('∀ аккаунт: 429 у A не блокирует B в том же poll()', () async {
      final seen = <String>[];
      final client = MockClient((request) async {
        final token = request.headers['Authorization']!;
        seen.add('${request.method} $token');
        if (token.endsWith('tokA')) {
          return http.Response('{}', 429, headers: {'retry-after': '3600'});
        }
        return http.Response('{}', 200);
      });
      var now = DateTime(2026, 12, 1, 10);
      final accounts = [
        (userId: '@a:liza.ru', token: 'tokA', homeserver: _hs),
        (userId: '@b:liza.ru', token: 'tokB', homeserver: _hs),
      ];
      final pull = LogPull(
        httpClient: () => client,
        now: () => now,
        foreground: () => true,
        enabled: () => true,
        tail: (_) async => 'x',
        clientInfo: () async => {},
        supported: true,
      )..startWithAccounts(() => accounts);
      await pull.poll();
      expect(seen, ['GET Bearer tokA', 'GET Bearer tokB']);

      // A на паузе, B спрашивается дальше.
      seen.clear();
      now = now.add(const Duration(minutes: 16));
      await pull.poll();
      expect(seen, ['GET Bearer tokB']);

      // Выход A снимает паузу: вернулся — спрашиваем сразу.
      accounts.removeAt(0);
      now = now.add(const Duration(minutes: 16));
      await pull.poll();
      accounts.insert(0, (
        userId: '@a:liza.ru',
        token: 'tokA',
        homeserver: _hs,
      ));
      seen.clear();
      now = now.add(const Duration(minutes: 16));
      await pull.poll();
      expect(seen, ['GET Bearer tokA', 'GET Bearer tokB']);
    });

    // AC:RL-secure-storage-migration/7
    test('исключение у A не мешает B', () async {
      final seen = <String>[];
      final client = MockClient((request) async {
        final token = request.headers['Authorization']!;
        seen.add(token);
        if (token.endsWith('tokA')) throw http.ClientException('boom');
        return http.Response('{}', 200);
      });
      final pull =
          LogPull(
            httpClient: () => client,
            foreground: () => true,
            enabled: () => true,
            tail: (_) async => 'x',
            clientInfo: () async => {},
            supported: true,
          )..startWithAccounts(
            () => [
              (userId: '@a:liza.ru', token: 'tokA', homeserver: _hs),
              (userId: '@b:liza.ru', token: 'tokB', homeserver: _hs),
            ],
          );
      await pull.poll();
      expect(seen, ['Bearer tokA', 'Bearer tokB']);
    });
  });

  group('AC-10 когда спрашиваем', () {
    // AC:RL-remote-log-pull/10
    test('фон, Web, выключенный переключатель — опроса нет', () async {
      for (final pull in [
        (_Server(), false, true, true),
        (_Server(), true, false, true),
        (_Server(), true, true, false),
      ]) {
        await _pull(
          pull.$1,
          tail: (_) async => 'x',
          foreground: pull.$2,
          enabled: pull.$3,
          supported: pull.$4,
        ).poll();
        expect(pull.$1.requests, isEmpty);
      }
    });

    // AC:RL-remote-log-pull/10
    test('не чаще раза в 15 минут, resume тоже под потолком', () async {
      var now = DateTime(2026, 11, 26, 10);
      final server = _Server()..hasRequest = false;
      final pull = _pull(server, tail: (_) async => 'x', now: () => now);
      await pull.poll();
      now = now.add(const Duration(minutes: 14));
      pull.lifecycleChanged(AppLifecycleState.resumed);
      await pull.poll();
      expect(server.polls, 1);
      now = now.add(const Duration(minutes: 2));
      await pull.poll();
      expect(server.polls, 2);
    });
  });

  test('ответ идёт с идентичностью аккаунта и request_id заявки', () async {
    final server = _Server();
    await _pull(server, tail: (_) async => 'hello').poll();
    final post = server.requests.last;
    expect(post.headers['Authorization'], 'Bearer syt_tok');
    expect(post.headers['X-Liza-Homeserver'], _hs.origin);
    expect(server.uploaded!['request_id'], _id);
    expect(_unpack(server.uploaded!['gz_b64']! as String), 'hello');
  });

  group('хвост журнала', () {
    test('обрезанный хвост начинается с целой строки', () {
      expect(
        logTailText(utf8.encode('рвано\nцелая\nещё'), cut: true),
        'целая\nещё',
      );
      expect(logTailText(utf8.encode('всё\nцелое'), cut: false), 'всё\nцелое');
      expect(logTailText(utf8.encode('без перевода'), cut: true), '');
    });
  });
}

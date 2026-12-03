import 'dart:async';

import 'package:flutter/foundation.dart' show visibleForTesting;

import 'package:matrix/encryption.dart' show DecryptException;
import 'package:matrix/matrix.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/utils/chat_topology.dart';
import 'package:liza/utils/journey.dart';
import 'package:liza/utils/media_qoe_reporter.dart';
import 'package:liza/utils/media_qoe_session.dart';
import 'package:liza/utils/notification_health.dart';
import 'package:liza/utils/push_acks.dart';
import 'package:liza/utils/push_journal.dart';

/// Точки «Эталона» уровня клиента Matrix: отправка сообщения (`msg_send`) и
/// нерасшифрованное при получении (`utd`). Подписка одна на клиента, живёт от
/// входа до выхода. SDK — пакет с pub.dev, обернуть `Room.sendEvent` нельзя,
/// поэтому отправку видно по локальному эху в `onTimelineEvent`: SDK шлёт то
/// же событие со статусом sending → sent | error под одним transaction_id.
/// txid, roomId и eventId живут только в памяти; на сервер уходят лишь их
/// хэш-метки [MediaQoe.tags].
abstract final class JourneyClientPoints {
  static final _subs = <String, List<StreamSubscription<Object?>>>{};

  /// Ожидающие итога отправки: ключ `клиент|txid`. Дедлайн — с запасом над
  /// `sendTimelineEventTimeout` (30 с): дольше SDK не держит статус sending.
  static final _sends = JourneyPending<_Send>(
    ttl: const Duration(seconds: 90),
    onExpire: (_, s) => s.expire(),
    maxEntries: 300,
  );

  /// UTD ждёт ключ сессии 60 с (подход Element / matrix-rust-sdk).
  static final _utds = JourneyPending<_Utd>(
    ttl: const Duration(seconds: 60),
    onExpire: (_, u) => u.expire(),
    maxEntries: 100,
  );
  static final _utdSeen = <String>{};

  static void attach(Client client) {
    final name = client.clientName;
    if (_subs.containsKey(name)) return;
    _subs[name] = [
      client.onTimelineEvent.stream.listen((event) {
        try {
          onTimelineEvent(client, event);
        } catch (_) {}
      }),
      client.onCancelSendEvent.stream.listen((txid) {
        try {
          _sends.take('$name|$txid')?.attempt.finish('canceled');
        } catch (_) {}
      }),
    ];
  }

  static void detach(String clientName) {
    _sends.removeWhere((k) => k.startsWith('$clientName|'));
    _utds.removeWhere((k) => k.startsWith('$clientName|'));
    for (final sub in _subs.remove(clientName) ?? const []) {
      unawaited(sub.cancel());
    }
  }

  @visibleForTesting
  static void resetForTest() {
    for (final name in _subs.keys.toList()) {
      detach(name);
    }
    _sends.clear();
    _utds.clear();
    _utdSeen.clear();
  }

  /// Журнал уходит с токеном одного аккаунта: события остальных приписались
  /// бы ему, поэтому пишем только за тот клиент, от имени которого шлём.
  static bool Function(Client client) reportsFor =
      MediaQoeReporter.journey.reportsFor;

  @visibleForTesting
  static void onTimelineEvent(Client client, Event event) {
    if (!reportsFor(client)) return;
    if (event.type == EventTypes.Encrypted && event.senderId != client.userID) {
      _onUndecryptable(client, event);
      return;
    }
    final txid = event.transactionId;
    if (txid == null ||
        event.senderId != client.userID ||
        event.type != EventTypes.Message) {
      return;
    }
    final key = '${client.clientName}|$txid';
    final status = event.status;
    final pending = _sends[key];
    if (status.isSending) {
      if (pending == null) {
        final attempt = Journey.start('msg_send');
        if (!attempt.live) return;
        _sends.put(key, _Send(attempt, _sendFields(event)));
      } else if (pending.failedOnce) {
        // «Повторить» переиспользует txid: та же попытка, ещё один заход.
        pending.retries++;
        _sends.put(key, pending);
      }
      return;
    }
    if (pending == null) return;
    if (status.isError) {
      pending.failedOnce = true;
      // Ждём ручной повтор: итог failed — по дедлайну, если его не будет.
      _sends.put(key, pending);
      return;
    }
    if (status.isSent) {
      _sends.take(key);
      pending.attempt.finish(
        pending.failedOnce || pending.retries > 0 ? 'sent_after_retry' : 'sent',
        {
          ...pending.fields,
          'echo_to_sent_ms': pending.attempt.elapsedMs,
          'retries': pending.retries,
          ...MediaQoe.tags(eventId: event.eventId),
        },
      );
    }
  }

  static Map<String, Object> _sendFields(Event event) {
    final room = event.room;
    final msgtype = event.content['msgtype'];
    return {
      'e2ee': room.encrypted,
      'has_media': const {
        MessageTypes.Image,
        MessageTypes.Video,
        MessageTypes.Audio,
        MessageTypes.File,
      }.contains(msgtype),
      'offline_at_start': MediaQoe.net == 'none',
      'room_type': room.isDirectChat
          ? 'dm'
          : room.isChannel
          ? 'channel'
          : 'group',
      ...MediaQoe.tags(roomId: event.roomId),
    };
  }

  static void _onUndecryptable(Client client, Event event) {
    final session =
        event.content['session_id'] ??
        event.originalSource?.content['session_id'];
    final key =
        '${client.clientName}|${event.roomId}|${session ?? event.eventId}';
    if (!_utdSeen.add(key)) return;
    if (_utdSeen.length > 2000) _utdSeen.clear();
    _utds.put(
      key,
      _Utd(
        client,
        event.roomId ?? '',
        event.eventId,
        session is String ? session : null,
        utdCause(event.content['body']),
        _beforeJoin(event),
        Journey.clock(),
      ),
    );
  }

  /// Событие не «живое» для человека: старше суток (история после
  /// clearCache/initial sync, а не новое сообщение), из чата, где он не
  /// участник (вышел, приглашение, чат-призрак) или раньше его входа. Такие
  /// сбои — не дефект расшифровки: вешать их на 1% стандарта нельзя.
  static bool _beforeJoin(Event event) {
    final room = event.room;
    if (room.membership != Membership.join) return true;
    if (Journey.clock() - event.originServerTs.millisecondsSinceEpoch >
        historyAgeMs) {
      return true;
    }
    final userId = room.client.userID;
    if (userId == null) return false;
    final member = room.getState(EventTypes.RoomMember, userId);
    return member is Event &&
        event.originServerTs.isBefore(member.originServerTs);
  }

  static const historyAgeMs = 24 * 60 * 60 * 1000;
}

/// Текст `DecryptException` → закрытое перечисление причин сервера.
@visibleForTesting
String utdCause(Object? body) {
  final text = body is String ? body : '';
  if (text.startsWith(DecryptException.unknownSession)) {
    return 'unknown_session';
  }
  if (text.startsWith(DecryptException.channelCorrupted)) {
    return 'index_reused';
  }
  return 'other';
}

class _Send {
  _Send(this.attempt, this.fields);
  final JourneyAttempt attempt;
  final Map<String, Object> fields;
  bool failedOnce = false;
  int retries = 0;

  void expire() => attempt.finish('failed', {
    ...fields,
    'retries': retries,
    'error_kind': failedOnce ? 'not_retried' : 'stuck_sending',
  });
}

class _Utd {
  _Utd(
    this.client,
    this.roomId,
    this.eventId,
    this.sessionId,
    this.cause,
    this.beforeJoin,
    this.started,
  );
  final Client client;
  final String roomId;
  final String eventId;
  final String? sessionId;
  final String cause;
  final bool beforeJoin;
  final int started;

  /// Через 60 с: ключ сессии появился — расшифровалось поздно; нет — сбой
  /// (или ожидаемо, если сообщение старше нашего входа в чат).
  void expire() {
    final session = sessionId;
    final late =
        session != null &&
        client.encryption?.keyManager.getInboundGroupSession(roomId, session) !=
            null;
    Journey.record(
      'utd',
      late
          ? 'decrypted_late'
          : beforeJoin
          ? 'expected'
          : 'unexpected',
      {
        'cause': beforeJoin && !late ? 'before_join' : cause,
        'wait_ms': (Journey.clock() - started).clamp(0, 86400000),
        ...MediaQoe.tags(roomId: roomId, eventId: eventId),
      },
    );
  }
}

/// `push_ack`: проекция уже собранных подтверждений пуша (нативный журнал
/// NSE/FCM и локальный [PushAckLog]) в журнал «Эталона». Пуш-контракт и
/// push-report не трогаем — читаем те же источники на переднем плане. Ключ
/// попытки — хэш `event_hash|исход`: повторное чтение журнала даёт тот же
/// attempt_id, сервер отбрасывает дубль. Курсор по времени — чтобы не гнать
/// одно и то же на каждом возврате.
abstract final class JourneyPushAcks {
  static const _cursorKey = 'etalon.push_ack_cursor';
  static const minGapMs = 10 * 60 * 1000;
  static const lateAfterMs = 2 * 60 * 1000;
  static int _lastRun = 0;
  static bool _running = false;

  static Future<void> forward({
    Future<List<Map<String, Object>>> Function()? native,
    Future<List<Map<String, Object>>> Function()? local,
  }) async {
    final now = Journey.clock();
    if (_running || now - _lastRun < minGapMs) return;
    _running = true;
    _lastRun = now;
    try {
      final prefs = await SharedPreferences.getInstance();
      final cursor = prefs.getInt(_cursorKey) ?? now - 24 * 3600 * 1000;
      final platform = pushReportPlatform();
      final events = projectPushAcks(
        nativeJournal: await (native ?? NativePushDiagnostics.readJournal)(),
        local: await (local ?? PushAckLog.instance.read)(),
        since: cursor,
        nativeVia: platform == 'android' ? 'fcm' : 'apns',
        nse: platform == 'ios' || platform == 'macos',
      );
      var newest = cursor;
      for (final e in events) {
        Journey.record('push_ack', e.outcome, e.fields, e.attemptId);
        if (e.t > newest) newest = e.t;
      }
      await prefs.setInt(_cursorKey, newest);
    } catch (_) {
    } finally {
      _running = false;
    }
  }

  @visibleForTesting
  static void resetForTest() {
    _lastRun = 0;
    _running = false;
  }
}

typedef PushAckEvent = ({
  String attemptId,
  String outcome,
  Map<String, Object> fields,
  int t,
});

/// Исходы подтверждений → исходы `push_ack`. Промежуточные (received,
/// duplicate, skipped) — не итог показа, их не шлём.
@visibleForTesting
List<PushAckEvent> projectPushAcks({
  required List<Map<String, Object>> nativeJournal,
  required List<Map<String, Object>> local,
  required int since,
  required String nativeVia,
  required bool nse,
}) {
  final out = <PushAckEvent>[];
  final seen = <String>{};
  void add(String hash, String ackOutcome, int t, int? sent, bool native) {
    if (t <= since) return;
    final delay = sent != null && sent > 0 && t >= sent ? t - sent : null;
    final outcome = switch (ackOutcome) {
      'shown' =>
        delay != null && delay > JourneyPushAcks.lateAfterMs ? 'late' : 'shown',
      'suppressed' => 'suppressed_read',
      'expired' || 'error' || 'failed' => 'dropped',
      _ => null,
    };
    if (outcome == null) return;
    final id = pushAckHash('etalon|$hash|$outcome');
    if (!seen.add(id)) return;
    out.add((
      attemptId: id,
      outcome: outcome,
      t: t,
      fields: {
        'via': native ? nativeVia : 'sync',
        'nse': native && nse,
        if (delay != null) 'delay_ms': delay,
      },
    ));
  }

  for (final entry in nativeJournal) {
    final hash = entry['event_hash'];
    final t = entry['t'];
    final outcome = nativeAckOutcome(entry['s']);
    if (hash is! String || t is! int || outcome == null) continue;
    final sent = entry['sent'];
    add(hash, outcome.name, t, sent is int ? sent : null, true);
  }
  for (final entry in local) {
    final hash = entry['e'];
    final t = entry['t'];
    final o = entry['o'];
    if (hash is! String || t is! int || o is! String) continue;
    add(hash, o, t, null, false);
  }
  return out;
}

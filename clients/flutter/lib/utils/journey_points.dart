import 'dart:async';

import 'package:flutter/foundation.dart' show visibleForTesting;

import 'package:matrix/encryption.dart' show DecryptException;
import 'package:matrix/matrix.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/utils/app_foreground_clock.dart';
import 'package:liza/utils/chat_topology.dart';
import 'package:liza/utils/failover_routing_http_client.dart';
import 'package:liza/utils/journey.dart';
import 'package:liza/utils/journey_bot_wait.dart';
import 'package:liza/utils/matrix_sdk_extensions/history_import_event.dart';
import 'package:liza/utils/media_qoe_reporter.dart';
import 'package:liza/utils/media_qoe_session.dart';
import 'package:liza/utils/net_error_class.dart';
import 'package:liza/utils/pending_media_ledger.dart';
import 'package:liza/utils/resend_failed_media.dart';
import 'package:liza/utils/session_key_request_coordinator.dart';
import 'package:liza/utils/notification_health.dart';
import 'package:liza/utils/pending_send_echo.dart';
import 'package:liza/utils/push_acks.dart';
import 'package:liza/utils/push_journal.dart';
import 'package:liza/utils/reach_probe.dart';
import 'package:liza/utils/upload_stall_guard.dart';

/// Точки «Эталона» уровня клиента Matrix: отправка сообщения (`msg_send`) и
/// нерасшифрованное при получении (`utd`). Подписка одна на клиента, живёт от
/// входа до выхода. SDK — пакет с pub.dev, обернуть `Room.sendEvent` нельзя,
/// поэтому отправку видно по локальному эху в `onTimelineEvent`: SDK шлёт то
/// же событие со статусом sending → sent | error под одним transaction_id.
/// txid, roomId и eventId живут только в памяти; на сервер уходят лишь их
/// хэш-метки [MediaQoe.tags].
abstract final class JourneyClientPoints {
  static final _subs = <String, List<StreamSubscription<Object?>>>{};

  /// Ожидающие итога отправки: ключ `клиент|txid`. Дедлайн — 90 с без
  /// событий. Живую заливку дольше он не обрывает: пока txid удерживает
  /// отправка (`isSendingTxidHeld`, предел `sendingTxidHoldLimit`), запись
  /// продлевается с `slow`, а итог приходит настоящим `sent`/`error`. Раньше
  /// любая заливка дольше 90 с писалась `failed/stuck_sending`.
  static final _sends = JourneyPending<_Send>(
    ttl: const Duration(seconds: 90),
    onExpire: _expireSend,
    maxEntries: 300,
  );

  static void _expireSend(String key, _Send send) {
    final activeRetry =
        send.room.isSendingTxidHeld(send.txid) ||
        FailedMediaResender.isInFlight(send.txid);
    // Учитываем фон (LABA-3373 P1-14): время в фоне не должно съедать
    // 90-секундный TTL и 30-минутный предел ожидания подтверждения отправки,
    // чтобы поздний успех после длительного сна не превращался в ложный `failed`.
    final bgMs = send.clockMark.bgMs;
    final effectiveFgMs = (send.attempt.elapsedMs - bgMs).clamp(0, 86400000);
    final waitingInBg =
        AppForegroundClock.inBackground ||
        (bgMs > 0 && effectiveFgMs < const Duration(seconds: 90).inMilliseconds);
    if ((activeRetry || waitingInBg) &&
        effectiveFgMs < sendingTxidHoldLimit.inMilliseconds) {
      if (activeRetry) send.slow = true;
      _sends.put(key, send);
      return;
    }
    if (!send.failedOnce) send.netDown = _syncDown.contains(send.clientName);
    unawaited(send.expire());
  }

  /// UTD ждёт ключ сессии 60 с (подход Element / matrix-rust-sdk).
  static final _utds = JourneyPending<_Utd>(
    ttl: const Duration(seconds: 60),
    onExpire: (_, u) => u.expire(),
    maxEntries: 100,
  );
  static final _utdSeen = <String>{};

  /// Клиенты, у которых sync сейчас в СЕТЕВОЙ ошибке ([isSyncNetworkError]:
  /// отказ соединения или повисший long-poll). `net_down` попытки — состояние
  /// В МОМЕНТ провала (а не «хоть раз за попытку»): липкий флаг нейтрализовал
  /// в Эталоне отказы, у которых sync давно восстановился. Время sync в
  /// ошибке за попытку — диагностическое `net_down_ms`, ничего не
  /// нейтрализует. Ошибка sync на 4xx (`MatrixException`) — не «нет сети».
  static final _syncDown = <String>{};
  static final _syncDownSince = <String, int>{};
  static final _syncDownMsClosed = <String, int>{};

  /// Суммарное время sync клиента в сетевой ошибке (мс), включая текущее.
  static int _syncDownMs(String name) {
    final since = _syncDownSince[name];
    return (_syncDownMsClosed[name] ?? 0) +
        (since == null ? 0 : Journey.clock() - since);
  }

  /// Когда ЭТО устройство появилось (свежий вход без накопленного sync):
  /// ключи сообщений, отправленных раньше, ему никто не слал, а резервная
  /// копия за 60 с не дала их — это «историческое» (Element: HistoricalMessage),
  /// а не сбой доставки. Для устройств, обновлённых до этой сборки, значения
  /// нет — правило не действует, чтобы не скрыть настоящий сбой.
  static final _deviceSince = <String, int>{};
  static const _deviceSinceKey = 'etalon.device_since.';

  /// Знаменатель UTD для суточной переписи: сколько зашифрованных сообщений от
  /// других пришло в ленту и сколько из них не расшифровалось с первого раза.
  static int _e2eeRx = 0;
  static int _e2eeUtdSeen = 0;
  static final _rxSeen = <String>{};

  /// Счётчики с прошлой переписи; читаются и обнуляются одним вызовом.
  static ({int rx, int utdSeen}) takeE2eeCounts() {
    final counts = (rx: _e2eeRx, utdSeen: _e2eeUtdSeen);
    _e2eeRx = 0;
    _e2eeUtdSeen = 0;
    return counts;
  }

  static Future<void> _noteDevice(Client client) async {
    final id = client.deviceID;
    if (id == null) return;
    final fresh = client.prevBatch == null;
    final prefs = await SharedPreferences.getInstance();
    var since = prefs.getInt('$_deviceSinceKey$id');
    if (since == null && fresh) {
      since = Journey.clock();
      await prefs.setInt('$_deviceSinceKey$id', since);
    }
    if (since != null) _deviceSince[client.clientName] = since;
  }

  @visibleForTesting
  static void setDeviceSinceForTest(String clientName, int? ms) => ms == null
      ? _deviceSince.remove(clientName)
      : _deviceSince[clientName] = ms;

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
          final send = _sends.take('$name|$txid');
          if (send == null) return;
          // Отделяем пользовательскую отмену от технического удаления
          // локального события SDK при потере кэша байтов (LABA-3373 P0-7).
          if (send.fields['has_media'] == true &&
              !PendingMediaLedger.instance.isCanceled(txid) &&
              send.failedOnce) {
            send.attempt.finish('failed', {
              ...send.fields,
              ...send.netFields(),
              'retries': send.retries,
              'fail_phase': send.stats?.phase ?? 'prepare',
              'error_kind': 'missing_bytes_removed',
            });
            return;
          }
          send.attempt.finish('canceled');
        } catch (_) {}
      }),
      client.onSyncStatus.stream.listen((update) {
        try {
          onSyncStatus(client, update);
        } catch (_) {}
      }),
      client.onLoginStateChanged.stream.listen((state) {
        if (state == LoginState.loggedIn) unawaited(_noteDevice(client));
      }),
    ];
  }

  @visibleForTesting
  static void onSyncStatus(Client client, SyncStatusUpdate update) {
    final name = client.clientName;
    if (update.status == SyncStatus.error && isSyncNetworkError(update)) {
      if (_syncDown.add(name)) _syncDownSince[name] = Journey.clock();
      UploadStallGuard.setSyncDown(name, true);
    } else if (update.status == SyncStatus.finished) {
      if (_syncDown.remove(name)) {
        _syncDownMsClosed[name] = _syncDownMs(name);
        _syncDownSince.remove(name);
      }
      UploadStallGuard.setSyncDown(name, false);
    }
  }

  static void detach(String clientName) {
    _syncDown.remove(clientName);
    _syncDownSince.remove(clientName);
    _syncDownMsClosed.remove(clientName);
    UploadStallGuard.setSyncDown(clientName, false);
    _sends.removeWhere((k) => k.startsWith('$clientName|'));
    _utds.removeWhere((k) => k.startsWith('$clientName|'));
    _deviceSince.remove(clientName);
    JourneyBotWait.detach(clientName);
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
    _syncDown.clear();
    _syncDownSince.clear();
    _syncDownMsClosed.clear();
    _deviceSince.clear();
    _rxSeen.clear();
    JourneyBotWait.resetForTest();
    _e2eeRx = 0;
    _e2eeUtdSeen = 0;
  }

  /// Журнал уходит с токеном одного аккаунта: события остальных приписались
  /// бы ему, поэтому пишем только за тот клиент, от имени которого шлём.
  static bool Function(Client client) reportsFor =
      MediaQoeReporter.journey.reportsFor;

  @visibleForTesting
  static void onTimelineEvent(Client client, Event event) {
    if (!reportsFor(client)) return;
    try {
      JourneyBotWait.onTimelineEvent(client, event);
    } catch (_) {}
    if (event.senderId != client.userID &&
        (event.type == EventTypes.Encrypted ||
            event.originalSource?.type == EventTypes.Encrypted) &&
        _rxSeen.add(event.eventId)) {
      if (_rxSeen.length > 4000) _rxSeen.clear();
      _e2eeRx++;
    }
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
      // Фиксируем текстовые сообщения в журнале исходящих (LABA-3373 P1-2/P1-3),
      // чтобы они переживали холодный старт и автоматически досылались после
      // первого подтверждённого sync с контролем deviceId и 24ч окна.
      if (event.messageType == MessageTypes.Text ||
          event.messageType == MessageTypes.Notice ||
          event.messageType == MessageTypes.Emote) {
        PendingMediaLedger.instance.track(
          event.room.id,
          txid,
          clientName: client.clientName,
          deviceId: client.deviceID,
          kind: 'text',
        );
      }
      var send = pending;
      if (send == null) {
        final attempt = Journey.start('msg_send');
        if (!attempt.live) return;
        send = _Send(
          attempt,
          _sendFields(event),
          room: event.room,
          txid: txid,
          clientName: client.clientName,
          downMsAtStart: _syncDownMs(client.clientName),
        );
        _sends.put(key, send);
      } else if (send.failedOnce && !send.inRetry) {
        // «Повторить» переиспользует txid: та же попытка, ещё один заход.
        send.retries++;
        send.inRetry = true;
        _sends.put(key, send);
      }
      final stage = sendStageOf(event);
      if (stage != null) send.attempt.stage(stage);
      return;
    }
    if (status.isSent) {
      PendingMediaLedger.instance.forget(txid);
    }
    if (pending == null) return;
    if (status.isError) {
      pending.failedOnce = true;
      pending.inRetry = false;
      pending.netDown = _syncDown.contains(client.clientName);
      pending.probeReach();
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
          ...pending.netFields(),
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
      if (sendMediaKind(event) case final kind?) 'media_kind': kind,
      'room_type': JourneyBotWait.surfaceOf(room) != null
          ? 'bot'
          : room.isDirectChat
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
    _e2eeUtdSeen++;
    final cause = utdCause(event.content['body']);
    final ctx = utdContext(client, event);
    if (cause == 'other') {
      // Без сырого текста body в журнале (P-10): фиксируем только закрытый enum.
      Logs().w('[utd] причина other: detail=${ctx['detail']}');
    }
    _utds.put(
      key,
      _Utd(
        client,
        event.roomId ?? '',
        event.eventId,
        session is String ? session : null,
        cause,
        _beforeJoin(event),
        Journey.clock(),
        event.originServerTs.millisecondsSinceEpoch,
        ctx,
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

/// Что известно о сбое в момент, когда его увидели: подробная причина из
/// текста ошибки (vodozemac прячет её под общим исключением), индексы Megolm
/// («ключ пришёл с более позднего места» — признак сбоя у отправителя), есть
/// ли у нас сессия, знаем ли устройство отправителя, проверено ли своё
/// устройство, тип чата и возраст сообщения. Только перечисления и числа.
@visibleForTesting
Map<String, Object> utdContext(Client client, Event event) {
  final body = event.content['body'];
  final out = <String, Object>{'detail': utdDetailForEvent(event)};
  final index = RegExp(
    r'first known index (\d+), index of the message (\d+)',
    caseSensitive: false,
  ).firstMatch(body is String ? body : '');
  if (index != null) {
    out['first_index'] = int.parse(index.group(1)!);
    out['msg_index'] = int.parse(index.group(2)!);
  }
  final roomId = event.roomId;
  final session =
      event.content['session_id'] ??
      event.originalSource?.content['session_id'];
  if (roomId != null && session is String) {
    out['has_session'] =
        client.encryption?.keyManager.getInboundGroupSession(roomId, session) !=
        null;
  }
  final senderKey =
      event.content['sender_key'] ??
      event.originalSource?.content['sender_key'];
  final senderKeys = client.userDeviceKeys[event.senderId];
  out['sender_device_known'] =
      senderKey is String &&
      senderKeys != null &&
      senderKeys.deviceKeys.values.any((k) => k.curve25519Key == senderKey);
  final own = client.userDeviceKeys[client.userID]?.deviceKeys[client.deviceID];
  if (own != null) out['own_verified'] = own.verified;
  final room = event.room;
  out['room_type'] = room.isDirectChat
      ? 'dm'
      : room.isChannel
      ? 'channel'
      : 'group';
  out['age_ms'] =
      (Journey.clock() - event.originServerTs.millisecondsSinceEpoch).clamp(
        0,
        400 * 86400000,
      );
  return out;
}

/// Подробная причина UTD по целому событию (P-10): отличает redacted,
/// отсутствие ciphertext / session_id / body от ошибок формата и прочих
/// исключений, чтобы `cause=other` перестал быть слепой зоной.
@visibleForTesting
String utdDetailForEvent(Event event) {
  var isRedacted = false;
  try {
    isRedacted = event.redacted;
  } catch (_) {
    isRedacted = event.unsigned?['redacted_because'] != null;
  }
  if (isRedacted) return 'redacted';
  final body = event.content['body'];
  final fromBody = utdDetail(body);
  if (fromBody != 'other') return fromBody;
  final hasCiphertext =
      event.content['ciphertext'] != null ||
      event.originalSource?.content['ciphertext'] != null;
  final session =
      event.content['session_id'] ??
      event.originalSource?.content['session_id'];
  if (!hasCiphertext && (body == null || (body is String && body.trim().isEmpty))) {
    return 'missing_ciphertext';
  }
  if (session is! String || session.isEmpty) return 'missing_session_id';
  if (body == null || (body is String && body.trim().isEmpty)) {
    return 'missing_body';
  }
  return fromBody;
}

/// Подробная причина: что именно сказал SDK или vodozemac.
@visibleForTesting
String utdDetail(Object? body) {
  final text = body is String ? body : '';
  final lower = text.toLowerCase();
  if (text.startsWith(DecryptException.unknownSession)) return 'no_session';
  if (text.startsWith(DecryptException.channelCorrupted)) {
    return 'index_reused';
  }
  if (text.startsWith(DecryptException.unknownAlgorithm)) {
    return 'unknown_algorithm';
  }
  if (lower.contains('unknown message index')) return 'unknown_index';
  if (lower.contains('invalid mac')) return 'invalid_mac';
  if (lower.contains('signature')) return 'invalid_signature';
  if (lower.contains('padding') ||
      lower.contains('ciphertext') ||
      lower.contains('decode') ||
      lower.contains('base64')) {
    return 'bad_ciphertext';
  }
  if (lower.contains('formatexception') ||
      lower.contains('malformed') ||
      lower.contains('json')) {
    return 'format_error';
  }
  if (lower.contains('exception') || lower.contains('error')) {
    return 'unclassified_exception';
  }
  return 'other';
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

/// Вид вложения для `media_kind`; null — не медиа.
@visibleForTesting
String? sendMediaKind(Event event) {
  switch (event.content['msgtype']) {
    case MessageTypes.Image:
      return 'image';
    case MessageTypes.Video:
      return 'video';
    case MessageTypes.Audio:
      return event.isVoiceAudioEvent ? 'voice' : 'audio';
    case MessageTypes.File:
      return 'file';
  }
  return null;
}

/// Стадия отправки для `last_stage`: SDK пишет её в
/// `unsigned.fileSendingStatus` (`generatingThumbnail`/`encrypting`/
/// `uploading`); после заливки — `send_event`.
@visibleForTesting
String? sendStageOf(Event event) {
  final txid = event.transactionId;
  if (txid != null && (UploadStallGuard.statsFor(txid)?.uploadDone ?? false)) {
    return 'send_event';
  }
  switch (event.unsigned?['fileSendingStatus']) {
    case 'generatingThumbnail':
      return 'thumbnail';
    case 'encrypting':
      return 'encrypting';
    case 'uploading':
      return 'uploading';
  }
  return null;
}

class _Send {
  _Send(
    this.attempt,
    this.fields, {
    required this.room,
    required this.txid,
    required this.clientName,
    required this.downMsAtStart,
  });
  final JourneyAttempt attempt;
  final Map<String, Object> fields;
  final Room room;
  final String txid;
  final String clientName;
  final int downMsAtStart;
  final AppClockMark clockMark = AppForegroundClock.mark();
  bool failedOnce = false;
  bool inRetry = false;

  /// sync в сетевой ошибке в момент провала (последнего `error` или дедлайна).
  bool netDown = false;

  /// Пережила дедлайн 90 с живой заливкой.
  bool slow = false;
  int retries = 0;
  Future<String>? _reach;
  String? _reachValue;
  ConnDiagnosis? _diagnosis;

  SendNetStats? get stats => UploadStallGuard.statsFor(txid);

  /// Запросы к homeserver сейчас идут через запасной адрес.
  bool get _viaAlias {
    final host = room.client.homeserver?.host;
    return host != null && FailoverState.onAlias(host);
  }

  /// Проба доступности сразу при сетевом провале — пока сеть в том же
  /// состоянии; итог failed придёт позже, по дедлайну.
  void probeReach() {
    if (_reach != null) return;
    final errClass = stats?.errClass;
    final homeserver = room.client.homeserver;
    if (homeserver == null ||
        errClass == null ||
        !netTransportErrorClasses.contains(errClass)) {
      return;
    }
    _reach = ReachProbe.check(homeserver)
      ..then<void>((v) => _reachValue = v, onError: (_) {});
    // Разбор обрыва по фазе соединения и запасному адресу (спека
    // 2026-12-18-voice-send-resilience): итог failed приходит по дедлайну,
    // к нему проба (≤ 30 с) успевает.
    unawaited(ConnProbe.check(homeserver).then((d) => _diagnosis = d));
  }

  Map<String, Object> netFields() {
    final s = stats;
    final reach = _reachValue;
    return {
      ...?s?.journeyFields(),
      'net_down': netDown,
      'net_down_ms':
          (JourneyClientPoints._syncDownMs(clientName) - downMsAtStart).clamp(
            0,
            86400000,
          ),
      'slow': slow,
      if (reach != null) 'reach': reach,
      if (reach != null) 'all_down': reach == 'all_down',
      ...?_diagnosis?.toFields(),
      if (_viaAlias) 'via_alias': true,
      'route_mode': FailoverState.isOnMirror ? 'mirror' : 'primary',
    };
  }

  Future<void> expire() async {
    final reach = _reach;
    if (reach != null && _reachValue == null) {
      try {
        _reachValue = await reach.timeout(ReachProbe.timeout);
      } catch (_) {}
    }
    final hasMedia = fields['has_media'] == true;
    attempt.finish('failed', {
      ...fields,
      ...netFields(),
      'retries': retries,
      'fail_phase': stats?.phase ?? (hasMedia ? 'prepare' : 'send_event'),
      'error_kind': failedOnce ? 'not_retried' : 'stuck_sending',
    });
  }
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
    this.originTs,
    this.context,
  );
  final Client client;
  final String roomId;
  final String eventId;
  final String? sessionId;
  final String cause;
  final bool beforeJoin;
  final int started;
  final int originTs;
  final Map<String, Object> context;

  /// Через 60 с: ключ сессии появился — расшифровалось поздно; нет — сбой
  /// (или ожидаемо, если сообщение старше нашего входа в чат).
  void expire() => unawaited(_report());

  /// Резервная копия ключей: включена ли на аккаунте и открыт ли её ключ на
  /// этом устройстве. Без ключа старые сообщения новому устройству не достать.
  Future<Map<String, Object>> _backup() async {
    final keys = client.encryption?.keyManager;
    if (keys == null) return const {};
    try {
      final on = keys.enabled;
      final cached = on
          ? await keys.isCached().timeout(const Duration(seconds: 5))
          : false;
      return {'backup_on': on, 'backup_key_cached': cached};
    } catch (_) {
      return const {};
    }
  }

  /// Проверяет, действительно ли ЭТО событие расшифровано в комнате, а не
  /// просто появилась сессия в keyManager (P-10: наличие сессии без успешной
  /// расшифровки события давало ложный `decrypted_late`).
  Future<bool> _isEventActuallyDecrypted() async {
    try {
      final room = client.getRoomById(roomId);
      if (room == null) return false;
      final refreshed = await room.getEventById(eventId);
      if (refreshed == null) return false;
      return refreshed.type != EventTypes.Encrypted &&
          refreshed.messageType != MessageTypes.BadEncrypted;
    } catch (_) {
      return false;
    }
  }

  Future<void> _report() async {
    final backup = await _backup();
    final session = sessionId;
    final hasSessionNow =
        session != null &&
        client.encryption?.keyManager.getInboundGroupSession(roomId, session) !=
            null;
    final late = await _isEventActuallyDecrypted();
    if (late && session != null) {
      SessionKeyRequestCoordinator.instance.markSessionRecovered(
        client.clientName,
        roomId,
        session,
      );
    }
    final since = JourneyClientPoints._deviceSince[client.clientName];
    // Ключ из резервной копии должен был достаться — это настоящий сбой.
    final backupCouldHelp =
        backup['backup_on'] == true && backup['backup_key_cached'] == true;
    final beforeDevice =
        !beforeJoin && !backupCouldHelp && since != null && originTs < since;
    Journey.record(
      'utd',
      late
          ? 'decrypted_late'
          : beforeJoin || beforeDevice
          ? 'expected'
          : 'unexpected',
      {
        'cause': late
            ? cause
            : beforeJoin
            ? 'before_join'
            : beforeDevice
            ? 'backup_missing'
            : cause,
        ...context,
        if (session != null) 'has_session': hasSessionNow,
        ...backup,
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
  // Двойной баннер — худший исход события: его «показан» не считаем отдельно.
  final doubled = {
    for (final entry in local)
      if (entry['o'] == 'doubleBanner') entry['e'],
  };
  void add(
    String hash,
    String ackOutcome,
    int t,
    int? sent,
    bool native, [
    Map<String, Object> entry = const {},
  ]) {
    if (t <= since) return;
    final delay = sent != null && sent > 0 && t >= sent ? t - sent : null;
    if (doubled.contains(hash) &&
        (ackOutcome == 'shown' || ackOutcome == 'systemShown')) {
      return;
    }
    final outcome = switch (ackOutcome) {
      'systemShown' => 'shown',
      'yieldedUnconfirmed' => 'system_unconfirmed',
      'waitTimeout' => 'wait_timeout',
      'retractMissed' => 'retract_missed',
      'shown' =>
        delay != null && delay > JourneyPushAcks.lateAfterMs ? 'late' : 'shown',
      'suppressed' => 'suppressed_read',
      'expired' || 'error' || 'failed' => 'dropped',
      'doubleBanner' => 'double_banner',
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
        if (entry['w'] case final int waited) 'wait_ms': waited,
        if (entry['x'] case final bool encrypted) 'e2ee': encrypted,
        if (entry['k'] case final String skip) 'skip': skip,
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
    // `systemShown` — баннер нарисовала система из APNs, а не Dart.
    add(hash, o, t, null, o == 'systemShown', entry);
  }
  return out;
}
